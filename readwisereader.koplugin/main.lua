-- ===============================================================================
-- KOREADER READWISE READER PLUGIN WITH HIGHLIGHTS EXPORT
-- ===============================================================================
-- This plugin synchronizes articles from Readwise Reader to KOReader and
-- exports highlights/notes back to Readwise
--
-- MAIN FEATURES:
-- - Downloads articles from Readwise Reader "later" and "shortlist" locations
-- - Converts articles to HTML format with embedded images
-- - Generates KOReader metadata sidecars (.sdr) for enhanced library integration
-- - Automatically manages KOReader collections based on article location
-- - Offers filtering by article tags, location, type and site name (via series)
-- - Archives finished articles back to Readwise
-- - Exports highlights and notes to Readwise
-- - Handles incremental sync with cleanup of archived content
-- - Fixed author metadata handling for proper highlight export
-- - Enhanced URL corruption detection and repair for all image sources
-- - Simple adaptive rate limiting to prevent API errors
-- - Configurable article download limit to control sync size
-- ===============================================================================

-- logger is required first: it is used by the ReadCollection fallback below
local logger = require("logger")

local BD = require("ui/bidi")
local DataStorage = require("datastorage")
local Dispatcher = require("dispatcher")
local DocSettings = require("docsettings")
local Event = require("ui/event")
local FFIUtil = require("ffi/util")
local FileManager = require("apps/filemanager/filemanager")
local FileManagerBookInfo = require("apps/filemanager/filemanagerbookinfo")
local InfoMessage = require("ui/widget/infomessage")
local InputDialog = require("ui/widget/inputdialog")
local JSON = require("json")
local LuaSettings = require("luasettings")
local ButtonDialog = require("ui/widget/buttondialog")
local ConfirmBox = require("ui/widget/confirmbox")
local MultiConfirmBox = require("ui/widget/multiconfirmbox")
local ok, ReadCollection = pcall(require, "readcollection")
if not ok then
    logger.warn("ReadwiseReader: ReadCollection module not available, collection management disabled")
    ReadCollection = nil
end
local MyClipping = require("clip")
local NetworkMgr = require("ui/network/manager")
local Trapper = require("ui/trapper")
local ReadHistory = require("readhistory")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")

local Device = require("device")
local filemanagerutil = require("apps/filemanager/filemanagerutil")
local http = require("socket.http")
local lfs = require("libs/libkoreader-lfs")
local ltn12 = require("ltn12")
local mime = require("mime")
local rapidjson = require("rapidjson")
local socket = require("socket")
local socketutil = require("socketutil")
local util = require("util")
local Covers = require("library/covers")
local Epub = require("library/epub")
local LocalLinks = require("library/local_links")
local ReaderHighlightImport = require("library/reader_highlight_import")
local Paths = require("library/paths")
local Progress = require("library/progress")
local ProgressNote = require("library/progress_note")
local ReaderNote = require("library/reader_note")
local TagFilter = require("library/tag_filter")
local Ledger = require("library/highlight_ledger")
local ReaderHighlightIds = require("library/reader_highlight_ids")
local RateLimit = require("library/rate_limit")
local BackgroundJob = require("library/background_job")
local ExportJournal = require("library/export_journal")
local SyncModes = require("sync_modes")
local ReaderAPI = require("api/reader")
local HighlightsAPI = require("api/highlights")
local ReaderHighlightsAPI = require("api/reader_highlights")
local HighlightsReadAPI = require("api/highlights_read")
local Browser = require("ui/browser")
local HighlightsBrowser = require("ui/highlights")
local DownloadProgress = require("ui/downloadprogress")
local _ = require("gettext")
local T = FFIUtil.template

-- constants
local API_ENDPOINT = "https://readwise.io/api/v3"
local HIGHLIGHTS_API_ENDPOINT = "https://readwise.io/api/v2"
local article_id_prefix = "[rw-id_"
local article_id_postfix = "] "
local article_id_suffix_start = " [rw-"

-- Both JSON decoders represent null as a *truthy* sentinel (LuaJSON a function,
-- rapidjson a lightuserdata), so `x or "default"` guards silently pass it through.
local JSON_NULL = JSON.util and JSON.util.null
local RAPIDJSON_NULL = rapidjson.null

local function stripJsonNulls(value)
    if value == JSON_NULL or value == RAPIDJSON_NULL then
        return nil
    end
    if type(value) ~= "table" then
        return value
    end
    for k, v in pairs(value) do
        if v == JSON_NULL or v == RAPIDJSON_NULL then
            value[k] = nil
        elseif type(v) == "table" then
            stripJsonNulls(v)
        end
    end
    return value
end

local function roundedPercent(percent)
    return math.floor(percent * 100 + 0.5)
end

local ReadwiseReader = WidgetContainer:extend{
    name = "readwisereader",
    is_doc_only = false,
    is_stub = false,
}

-- Readwise Books sync and the Automatic / Ask / Manual modes (books_sync.lua).
require("books_sync").install(ReadwiseReader, {
    logger = logger,
    DocSettings = DocSettings,
    UIManager = UIManager,
    ConfirmBox = ConfirmBox,
    InfoMessage = InfoMessage,
    NetworkMgr = NetworkMgr,
    Trapper = Trapper,
    lfs = lfs,
    getReadCollection = function() return ReadCollection end,
    DataStorage = DataStorage,
    Device = Device,
    util = util,
})
require("book_notes").install(ReadwiseReader, {
    logger = logger,
    lfs = lfs,
    DataStorage = DataStorage,
    json = rapidjson,
})
SyncModes.install(ReadwiseReader, {
    logger = logger,
    UIManager = UIManager,
    InfoMessage = InfoMessage,
    NetworkMgr = NetworkMgr,
    Trapper = Trapper,
    FileManager = FileManager,
})
require("finish_options").install(ReadwiseReader, {
    DocSettings = DocSettings,
    FileManager = FileManager,
    UIManager = UIManager,
    InfoMessage = InfoMessage,
})
require("highlight_tags").install(ReadwiseReader, {
    logger = logger,
    UIManager = UIManager,
    InfoMessage = InfoMessage,
    TagPicker = require("ui/tagpicker"),
    HIGHLIGHTS_API_ENDPOINT = HIGHLIGHTS_API_ENDPOINT,
})

function ReadwiseReader:onDispatcherRegisterActions()
    Dispatcher:registerAction("readwisereader_download", {
        category = "none",
        event = "SynchronizeReadwiseReader",
        title = "Readwise Reader: sync all",
        general = true,
    })
    Dispatcher:registerAction("readwisereader_reading_data", {
        category = "none",
        event = "SynchronizeReadwiseReadingData",
        title = "Readwise Reader: sync reading data",
        general = true,
    })
    Dispatcher:registerAction("readwisereader_books", {
        category = "none",
        event = "SynchronizeReadwiseBooks",
        title = "Readwise Reader: sync books",
        general = true,
    })
end

function ReadwiseReader:onSynchronizeReadwiseReadingData()
    self:startSync("reading")
    return true
end

function ReadwiseReader:onSynchronizeReadwiseBooks()
    self:startSync("books")
    return true
end

function ReadwiseReader:init()
    self:onDispatcherRegisterActions()

    self.readwise_settings = LuaSettings:open(DataStorage:getSettingsDir().."/readwisereader.lua")
    
    local settings = self.readwise_settings:readSetting("readwisereader") or {}
    self.access_token = settings.access_token
    -- `directory` remains the compatibility source of truth for users upgrading
    -- from the one-folder plugin. New keys are optional and never relocate files.
    self.directory = settings.directory
    self.article_directory = settings.article_directory or settings.directory
    self.book_directory = settings.book_directory
    -- on by default; `~= false` keeps an explicit opt-out working
    self.archive_finished = settings.archive_finished ~= false
    self.export_highlights_at_sync = settings.export_highlights_at_sync or false
    self.last_sync_time = settings.last_sync_time
    
    self.available_tags = settings.available_tags or {}
    self.excluded_tags = settings.excluded_tags or {}
    self.document_tags = settings.document_tags or {}
    self.document_categories = settings.document_categories or {}
    
    -- Bootstrap so "Include in sync" has something to show before the first sync.
    -- These are exactly the locations getDocumentList fetches; updateAvailableTags
    -- replaces the list wholesale once a sync has discovered the real library.
    self.available_locations = settings.available_locations or {"new", "later", "shortlist"}
    self.excluded_locations = settings.excluded_locations or {}
    self.document_locations = settings.document_locations or {}
    
    -- Initialize author metadata storage
    self.document_authors = settings.document_authors or {}

    -- Initialize source URL metadata storage (for highlight export)
    self.document_source_urls = settings.document_source_urls or {}
    self.reader_metadata = settings.reader_metadata or {}
    -- Explicit associations for sideloaded books. These use the exact local
    -- path, never a title match, so two editions with the same name cannot be
    -- silently routed to the wrong Reader document.
    self.local_book_links = settings.local_book_links or {}
    self.reader_highlight_import = settings.reader_highlight_import or {}

    -- Initialize image download settings
    self.download_images = settings.download_images == nil and true or settings.download_images
    self.max_image_size_mb = settings.max_image_size_mb or 10

    -- Covers are separate binary files managed by KOReader sidecars, not inline HTML images.
    self.download_covers = settings.download_covers == nil and true or settings.download_covers
    self.document_cover_urls = settings.document_cover_urls or {}

    -- Reader documents in the "epub" category are downloaded as the original
    -- uploaded EPUB (withRawSourceUrl) instead of Reader's HTML rendering.
    self.download_original_epubs = settings.download_original_epubs ~= false
    -- Per Reader id: { attempts = <retryable failures>, unavailable = true }
    -- once Reader has no usable original. See downloadOriginalEpub.
    self.epub_downloads = settings.epub_downloads or {}

    -- Reading position travels both ways and the furthest position wins (see
    -- library/progress.lua): opening a document pulls Reader's position,
    -- closing it or putting the device to sleep pushes this device's, and sync
    -- does both for downloaded articles. Off by default because the mapping
    -- is approximate.
    self.sync_reading_progress = settings.sync_reading_progress or false
    -- Older versions wrote a "KOReader progress: N%" line into linked books'
    -- Reader notes. Set once every such line has been stripped.
    self.progress_notes_cleaned = settings.progress_notes_cleaned or false
    -- Library browsing only; podcasts and audiobooks are always hidden there.
    self.show_videos = settings.show_videos ~= false
    -- What Reader reported the last time each document was examined, so an
    -- unchanged position is not replayed on every sync.
    self.progress_state = settings.progress_state or {}
    -- Seeds wait here until the document is actually opened; persisted so a
    -- restart between sync and reading does not lose them.
    self.pending_progress_seeds = settings.pending_progress_seeds or {}

    -- Links saved while offline wait here until the network is back
    -- (onNetworkConnected) or the next sync runs.
    self.pending_link_saves = settings.pending_link_saves or {}
    -- Tag edits made while offline: { id, add = {...}, remove = {...} } per
    -- document, re-applied on top of Reader's current tags at the next sync.
    self.pending_tag_updates = settings.pending_tag_updates or {}
    -- Reader document notes, edited from KOReader. The note each local
    -- article or linked book had at the last sync is kept so it can be edited
    -- offline; edits made offline wait in pending_note_updates as
    -- { id, title, base, text }, base being the note the edit started from.
    self.document_notes = settings.document_notes or {}
    self.pending_note_updates = settings.pending_note_updates or {}

    -- Highlights in Reader documents are placed in Reader itself (see
    -- api/reader_highlights.lua). Only those made from the first launch of this
    -- version onward qualify, since older ones may already be in Readwise
    -- through v2 and placing them too would duplicate them.
    self.reader_placement_since = settings.reader_placement_since or os.time()
    -- Reader document id -> annotation key -> placement record.
    self.reader_highlight_records = settings.reader_highlight_records or {}

    self:initBooks(settings)
    self:initFinishOptions(settings)
    self:initSyncModes(settings)
    self:initBookNotes(settings)
    -- Highlights already sent (library/highlight_ledger.lua). Filled from the
    -- Readwise export on first use, then checked for remote deletions.
    self.highlight_ledger = settings.highlight_ledger or {}
    self.highlight_ledger_migrated = settings.highlight_ledger_migrated or false
    self.highlight_deletions_checked_at = settings.highlight_deletions_checked_at
    self.chapter_heading_level = settings.chapter_heading_level or "h2"
    BackgroundJob.setup{
        scheduler = {
            scheduleIn = function(seconds, fn) UIManager:scheduleIn(seconds, fn) end,
            nextTick = function(fn) UIManager:nextTick(fn) end,
            unschedule = function(fn) UIManager:unschedule(fn) end,
        },
        logger = logger,
    }
    self:initHighlightTags(settings)
    -- These two switches became Automatic / Ask / Manual modes; the booleans
    -- remain as "is it on at all" for older code paths.
    self.export_highlights_at_sync = self:automationMode("send_highlights") ~= "manual"
    self.archive_finished = self:automationMode("archive_finished") ~= "manual"

    -- Initialize max articles download limit
    self.max_articles_to_download = settings.max_articles_to_download or 0 -- 0 = unlimited

    -- Initialize koreader tag filter (only sync articles tagged "koreader")
    self.sync_only_koreader_tag = settings.sync_only_koreader_tag or false

    -- Initialize highlights parser with a mock UI to satisfy new clip.lua
    -- requirements. extendProps is the one real dependency clip.lua pulls off
    -- ui.bookinfo: it layers a book's user-edited custom metadata (set via
    -- KOReader's own Book Info screen) over the doc_props KOReader already
    -- extracted from the file itself, so a sideloaded EPUB's real title/author
    -- (or a manual correction) reaches Readwise instead of just a filename
    -- guess. It is a static function, so it needs no live UI instance.
    local mock_ui = {
        bookinfo = {
            extendProps = FileManagerBookInfo.extendProps
        }
    }
    self.parser = MyClipping:new{ ui = mock_ui, settings = {} }
    self.reader_api = ReaderAPI:new{
        request = function(method, endpoint, body)
            return self:callAPI(method, endpoint, body, true)
        end,
    }
    self.highlights_api = HighlightsAPI:new{
        request = function(endpoint, method, body)
            return self:makeJsonRequest(HIGHLIGHTS_API_ENDPOINT .. endpoint, method, body, {
                ["Authorization"] = "Token " .. self.access_token,
            })
        end,
    }
    self.reader_highlights_api = ReaderHighlightsAPI:new{
        request = function(method, endpoint, body)
            return self:callAPI(method, endpoint, body, true)
        end,
    }
    self.highlights_read_api = HighlightsReadAPI:new{
        request = function(endpoint, method, body)
            return self:callAPI(method, endpoint, body, true, HIGHLIGHTS_API_ENDPOINT)
        end,
    }
    self.highlights_browser = HighlightsBrowser:new{
        highlights_api = self.highlights_read_api,
        is_configured = function()
            return type(self.access_token) == "string" and self.access_token ~= ""
        end,
        show_progress = function(text) self:showProgress(text) end,
        hide_progress = function() self:hideProgress() end,
        known_tags = function()
            local names = self.reader_api:listTags()
            return names or self:getKnownTagNames()
        end,
        parse_tags = ReaderAPI.parseTags,
    }
    self.browser = Browser:new{
        reader_api = self.reader_api,
        is_configured = function()
            return type(self.access_token) == "string" and self.access_token ~= ""
        end,
        downloaded_ids = function()
            return self:getDownloadedDocumentIds()
        end,
        download_documents = function(documents)
            return self:downloadReaderDocuments(documents)
        end,
        show_videos = function() return self.show_videos end,
        show_progress = function(text) self:showProgress(text) end,
        hide_progress = function() self:hideProgress() end,
        link_local_book = function(filepath, document)
            return self:linkLocalBookToReader(filepath, document)
        end,
        known_tags = function() return self:getKnownTagNames() end,
        queue_tag_update = function(document_id, add, remove)
            self:queueTagUpdate(document_id, add, remove)
        end,
        on_tags_changed = function(document, tags)
            self:applyTagsLocally(document, tags)
        end,
        archive_document = function(document)
            return self:archiveFromBrowser(document)
        end,
        load_shelves = function()
            return self:loadBooksShelves()
        end,
        edit_note = function(document)
            self:editReaderNote({ id = document.id, title = document.title })
        end,
    }
    
    self.ui.menu:registerToMainMenu(self)
    self:registerExternalLinkAction()
    self:registerFileDialogButtons()

    -- An export that stopped part-way (KOReader closed, or no instance was
    -- on screen when it ended) left its progress in the journal. While one is
    -- running, it hands its state over itself when it ends.
    if not BackgroundJob.running() then
        self:mergeExportJournal(false)
    end
end

-- Holding a file in KOReader's library offers Reader tags and note for a
-- downloaded article or a linked book. addFileDialogButtons exists only on
-- the File Manager (and only in KOReader versions that have it).
function ReadwiseReader:registerFileDialogButtons()
    if type(self.ui.addFileDialogButtons) ~= "function" then
        return
    end
    self.ui:addFileDialogButtons("readwisereader", function(file, is_file)
        if not is_file then
            return nil
        end
        local target = self:getReaderTarget(file)
        if not target then
            return nil
        end
        local function closeDialog()
            local chooser = self.ui.file_chooser
            if chooser and chooser.file_dialog then
                UIManager:close(chooser.file_dialog)
            end
        end
        return {
            {
                text = _("Reader tags"),
                callback = function()
                    closeDialog()
                    self:editReaderTags(target)
                end,
            },
            {
                text = _("Reader note"),
                callback = function()
                    closeDialog()
                    self:editReaderNote(target)
                end,
            },
            {
                text = self:isKeptOnDevice(target.id) and _("Stop keeping on device") or _("Keep on device"),
                callback = function()
                    closeDialog()
                    local keep = not self:isKeptOnDevice(target.id)
                    self:setKeptOnDevice(target.id, keep, target.title)
                    UIManager:show(InfoMessage:new{
                        text = keep and _("Kept on this device: never deleted automatically.")
                            or _("No longer kept on this device."),
                        timeout = 2,
                    })
                end,
            },
        }
    end)
end

-- Adds "Save to Readwise Later" to KOReader's own external-link dialog
-- (the one that normally offers Copy / Show QR code / Open in browser /
-- Cancel when a link is tapped), via ReaderLink's public
-- addToExternalLinkDialog extension point. Only the ReaderUI instance of
-- this plugin has self.ui.link; the FileManager instance does not.
function ReadwiseReader:registerExternalLinkAction()
    if not (self.ui.link and self.ui.link.addToExternalLinkDialog) then
        return
    end
    self.ui.link:addToExternalLinkDialog("35_readwisereader_later", function(reader_link, link_url)
        return {
            text = _("Save to Readwise Later"),
            callback = function()
                UIManager:close(reader_link.external_link_dialog)
                self:saveLinkToReadwiseLater(link_url)
            end,
        }
    end)
end

-- ===============================================================================
-- SIMPLE ADAPTIVE RATE LIMITING
-- ===============================================================================

-- Runs fn with fast requests (see callAPI) and returns its first result.
function ReadwiseReader:withFastRequests(fn)
    local previous = self.fast_requests
    self.fast_requests = true
    local ok, result = pcall(fn)
    self.fast_requests = previous
    if not ok then
        error(result, 0)
    end
    return result
end

-- Waits until `url`'s request budget allows another call
-- (library/rate_limit.lua), then counts it. Inside the background export the
-- wait hands KOReader its turn instead of sleeping.
function ReadwiseReader:awaitRateLimit(method, url)
    local bucket = RateLimit.bucket(method, url)
    local delay = RateLimit.delay(bucket)
    if delay > 0 then
        logger.dbg("ReadwiseReader: rate limit, waiting", delay, "s for", bucket)
        BackgroundJob.wait(delay, socket.sleep)
    end
    RateLimit.record(bucket)
    return bucket
end

-- After a 429: wait Retry-After (default 60 s). Returns true to retry.
function ReadwiseReader:handleRetryAfter(code, headers, bucket)
    if code ~= 429 then return false end
    local retry_after = 60
    if headers and headers["retry-after"] then
        retry_after = tonumber(headers["retry-after"]) or 60
    end
    if bucket then RateLimit.block(bucket, retry_after) end
    logger.warn("ReadwiseReader: hit rate limit, waiting", retry_after, "seconds")
    local background = BackgroundJob.inside()
    if not background then
        self:showProgress(string.format("Rate limited, waiting %d seconds…", retry_after))
    end
    BackgroundJob.wait(retry_after, socket.sleep)
    if not background then self:hideProgress() end
    return true
end

-- Logs requests slow enough to matter, to find what holds the screen.
local function logSlowRequest(method, url, started)
    local took = RateLimit.clock() - started
    if took >= 3 then
        logger.info("ReadwiseReader: slow request", method, (tostring(url):gsub("%?.*$", "")),
            string.format("%.1f s", took))
    end
end

-- ===============================================================================
-- AUTHOR METADATA STORAGE AND RETRIEVAL FUNCTIONS
-- ===============================================================================

function ReadwiseReader:storeAuthorMetadata(document_id, author)
    -- Store author metadata against document ID
    if not self.document_authors then
        self.document_authors = {}
    end
    
    if author and type(author) == "string" and author ~= "" then
        self.document_authors[document_id] = author
        logger.dbg("ReadwiseReader:storeAuthorMetadata: stored author for document", document_id, ":", author)
    else
        self.document_authors[document_id] = nil
        logger.dbg("ReadwiseReader:storeAuthorMetadata: no valid author for document", document_id)
    end
    
    self:saveSettings()
end

function ReadwiseReader:getStoredAuthor(document_id)
    -- Retrieve stored author metadata for a document
    if self.document_authors and self.document_authors[document_id] then
        return self.document_authors[document_id]
    end
    return nil
end

function ReadwiseReader:removeAuthorMetadata(document_id)
    -- Remove author metadata when document is archived
    if self.document_authors and self.document_authors[document_id] then
        self.document_authors[document_id] = nil
        logger.dbg("ReadwiseReader:removeAuthorMetadata: removed author metadata for document", document_id)
        self:saveSettings()
    end
end

function ReadwiseReader:getDocumentAuthorFromFile(filepath)
    -- Extract document ID from filepath and get stored author
    local doc_id = self:getDocumentIdFromPath(filepath)
    if doc_id then
        return self:getStoredAuthor(doc_id)
    end
    return nil
end

-- ===============================================================================
-- SOURCE URL METADATA STORAGE AND RETRIEVAL FUNCTIONS
-- ===============================================================================

function ReadwiseReader:storeSourceUrlMetadata(document_id, source_url)
    if not self.document_source_urls then
        self.document_source_urls = {}
    end

    if source_url and type(source_url) == "string" and source_url ~= "" then
        self.document_source_urls[document_id] = source_url
        logger.dbg("ReadwiseReader:storeSourceUrlMetadata: stored source_url for document", document_id)
    else
        self.document_source_urls[document_id] = nil
    end

    self:saveSettings()
end

function ReadwiseReader:getStoredSourceUrl(document_id)
    if self.document_source_urls and self.document_source_urls[document_id] then
        return self.document_source_urls[document_id]
    end
    return nil
end

function ReadwiseReader:removeSourceUrlMetadata(document_id)
    if self.document_source_urls and self.document_source_urls[document_id] then
        self.document_source_urls[document_id] = nil
        logger.dbg("ReadwiseReader:removeSourceUrlMetadata: removed source_url metadata for document", document_id)
        self:saveSettings()
    end
end

function ReadwiseReader:getDocumentSourceUrlFromFile(filepath)
    local doc_id = self:getDocumentIdFromPath(filepath)
    if doc_id then
        return self:getStoredSourceUrl(doc_id)
    end
    return nil
end

-- Store the Reader fields that are useful after KOReader has only a local HTML
-- file and its annotations. This is intentionally settings-backed like the
-- existing author/source maps; older files simply use the established fallback.
function ReadwiseReader:storeReaderMetadata(document)
    if type(document) ~= "table" or type(document.id) ~= "string" or document.id == "" then
        return
    end
    self.reader_metadata = self.reader_metadata or {}
    self.reader_metadata[document.id] = {
        id = document.id,
        title = document.title,
        author = document.author,
        source_url = document.source_url,
        reader_url = document.url,
        category = document.category,
        site_name = document.site_name,
        image_url = document.image_url,
    }
    self:saveSettings()
end

function ReadwiseReader:getReaderMetadataFromFile(filepath)
    local doc_id = self:getDocumentIdFromPath(filepath)
    return doc_id and self.reader_metadata and self.reader_metadata[doc_id] or nil
end

function ReadwiseReader:removeReaderMetadata(document_id)
    if self.reader_metadata and self.reader_metadata[document_id] then
        self.reader_metadata[document_id] = nil
        self:saveSettings()
    end
end

function ReadwiseReader:getLocalBookLink(filepath)
    local direct = LocalLinks.get(self.local_book_links, filepath)
    if direct or type(filepath) ~= "string" or not Paths.isEpubFile(filepath)
        or not next(self.local_book_links or {}) then return direct end
    self.local_link_path_cache = self.local_link_path_cache or {}
    local cached = self.local_link_path_cache[filepath]
    if cached ~= nil then return cached or nil end
    local found, fingerprint
    for old_path, raw in pairs(self.local_book_links) do
        if raw.fingerprint and lfs.attributes(old_path, "mode") ~= "file" then
            fingerprint = fingerprint or util.partialMD5(filepath)
            if fingerprint == raw.fingerprint then
                if found and found.id ~= raw.id then
                    self.local_link_path_cache[filepath] = false
                    return nil
                end
                found = LocalLinks.get(self.local_book_links, old_path)
            end
        end
    end
    self.local_link_path_cache[filepath] = found or false
    if found then
        self.local_book_links[filepath] = found
        self:saveSettings()
        self:publishDeviceInventorySoon()
    end
    return found
end

function ReadwiseReader:linkLocalBookToReader(filepath, document)
    local link = LocalLinks.set(self.local_book_links, filepath, document, util.partialMD5(filepath))
    if not link then
        return nil
    end
    self.local_link_path_cache = nil
    self:saveSettings()
    self:publishDeviceInventorySoon()
    if self.sync_reading_progress then
        local percent, _, finished
        if self:isDocumentOpen(filepath) then
            percent, finished = self:getCurrentLocalProgress(filepath)
        else
            percent, _, finished = self:readLocalProgressState(filepath)
        end
        if percent or finished then
            self:queueReaderWork(filepath, link.id, {
                position = true, percent = percent or 1, category = link.category or false, finished = finished == true,
            })
            UIManager:scheduleIn(2, function()
                local live = self:liveInstance()
                if live then live:retryReaderWork() end
            end)
        end
    end
    return link
end

-- Reader ids that a sideloaded book on this device is linked to. Sync does
-- not download a second copy of those: the linked book already is the
-- user's copy, and two files would push competing positions to one document.
-- A link whose file is gone no longer counts.
function ReadwiseReader:getLinkedReaderIds()
    local ids = {}
    for filepath in pairs(self.local_book_links or {}) do
        local link = self:getLocalBookLink(filepath)
        if link and lfs.attributes(filepath, "mode") == "file" then
            ids[link.id] = true
        end
    end
    return ids
end

function ReadwiseReader:removeLocalBookLink(filepath)
    local link = self:getLocalBookLink(filepath)
    if not link then return false end
    LocalLinks.remove(self.local_book_links, filepath)
    if link.fingerprint then
        for old_path, old_link in pairs(self.local_book_links) do
            if old_link.id == link.id and old_link.fingerprint == link.fingerprint
                and lfs.attributes(old_path, "mode") ~= "file" then
                self.local_book_links[old_path] = nil
            end
        end
    end
    self.local_link_path_cache = nil
    self:saveSettings()
    self:publishDeviceInventorySoon()
    return true
end

function ReadwiseReader:getDirectorySettings()
    return {
        directory = self.directory,
        article_directory = self.article_directory,
        book_directory = self.book_directory,
    }
end

function ReadwiseReader:getDocumentDirectory(document)
    return Paths.getDocumentDirectory(document, self:getDirectorySettings())
end

function ReadwiseReader:getAllDocumentDirectories()
    return Paths.getAllDocumentDirectories(self:getDirectorySettings())
end

-- ===============================================================================
-- METADATA SIDECAR FILE MANAGEMENT
-- ===============================================================================

function ReadwiseReader:setDocumentMetadata(filepath, document)
    local custom_doc_settings = DocSettings.openSettingsFile()
    local props = {}

    if type(document.title) == "string" and document.title ~= "" then
        props.title = document.title
    end

    if type(document.author) == "string" and document.author ~= "" then
        props.authors = document.author
    end

    if self.document_tags and self.document_tags[document.id] and #self.document_tags[document.id] > 0 then
        props.keywords = table.concat(self.document_tags[document.id], "\n")
        logger.dbg("ReadwiseReader:setDocumentMetadata: set keywords:", props.keywords)
    end

    -- An original EPUB carries its own description, series and language.
    -- Custom props override field by field, so only the fields Reader owns
    -- (title, author, tags) are set and the book's own metadata shows through.
    local is_epub = Paths.isEpubFile(filepath)

    if not is_epub and type(document.summary) == "string" and document.summary ~= "" then
        props.description = document.summary
    end

    if not is_epub and type(document.site_name) == "string" and document.site_name ~= "" then
        props.series = document.site_name
    end

    -- Both doc_props and custom_props need to exist, otherwise KOReader will crash
    custom_doc_settings:saveSetting("doc_props", props)
    custom_doc_settings:saveSetting("custom_props", props)

    local success = custom_doc_settings:flushCustomMetadata(filepath)

    if success then
        -- Broadcast events to ensure metadata is reliably picked up
        UIManager:broadcastEvent(Event:new("InvalidateMetadataCache", filepath))
        UIManager:broadcastEvent(Event:new("BookMetadataChanged"))
        logger.dbg("ReadwiseReader:setDocumentMetadata: wrote custom metadata for", filepath)
    else
        logger.warn("ReadwiseReader:setDocumentMetadata: failed to write custom metadata for", filepath)
    end
end

-- ===============================================================================
-- COLLECTION MANAGEMENT
-- ===============================================================================

function ReadwiseReader:initCollectionTracking()
    self.modified_collections = {}
end

function ReadwiseReader:saveCollections()
    if not ReadCollection then
        return
    end
    if next(self.modified_collections) then
        local count = 0
        for _ in pairs(self.modified_collections) do count = count + 1 end
        logger.dbg("ReadwiseReader:saveCollections: saving", count, "modified collections")
        ReadCollection:write(self.modified_collections)
        self.modified_collections = {}
    end
end

function ReadwiseReader:getCollectionNameForLocation(location)
    if not location or location == "" then
        return nil
    end

    local location_display = location:sub(1,1):upper() .. location:sub(2)
    return "Readwise: " .. location_display
end

function ReadwiseReader:ensureCollectionExists(location)
    if not ReadCollection or not location then
        return false
    end

    local collection_name = self:getCollectionNameForLocation(location)

    if not ReadCollection.coll[collection_name] then
        logger.dbg("ReadwiseReader:ensureCollectionExists: creating collection", collection_name)
        ReadCollection:addCollection(collection_name)
        return true
    end

    return false
end

function ReadwiseReader:removeFromAllCollections(filepath)
    if not ReadCollection or not filepath then
        return
    end

    local collections = ReadCollection:getCollectionsWithFile(filepath)
    if collections and #collections > 0 then
        for _, coll_name in ipairs(collections) do
            if coll_name:match("^Readwise: ") then
                logger.dbg("ReadwiseReader:removeFromAllCollections: removing", filepath, "from", coll_name)
                ReadCollection:removeItem(filepath, coll_name, true)
                self.modified_collections[coll_name] = true
            end
        end
    end
end

function ReadwiseReader:updateDocumentCollections(filepath, document)
    if not ReadCollection then
        return false
    end

    if not filepath or not document then
        logger.dbg("ReadwiseReader:updateDocumentCollections: missing filepath or document")
        return false
    end

    local new_location = document.location

    if not new_location then
        logger.dbg("ReadwiseReader:updateDocumentCollections: no location for document", document.id)
        return false
    end

    self:ensureCollectionExists(new_location)

    local new_collection = self:getCollectionNameForLocation(new_location)

    if not new_collection then
        return false
    end

    local all_readwise_collections = {}
    if self.available_locations then
        for _, location in ipairs(self.available_locations) do
            local coll_name = self:getCollectionNameForLocation(location)
            if ReadCollection.coll[coll_name] and ReadCollection:isFileInCollection(filepath, coll_name) then
                table.insert(all_readwise_collections, coll_name)
            end
        end
    end

    for _, old_collection in ipairs(all_readwise_collections) do
        if old_collection ~= new_collection then
            ReadCollection:removeItem(filepath, old_collection, true)
            self.modified_collections[old_collection] = true
        end
    end

    local is_in_collection = ReadCollection.coll[new_collection] and ReadCollection:isFileInCollection(filepath, new_collection)

    if not is_in_collection then
        ReadCollection:addItem(filepath, new_collection)
        self.modified_collections[new_collection] = true
        return true
    end

    return false
end

-- ===============================================================================
-- HIGHLIGHTS EXPORT FUNCTIONALITY
-- ===============================================================================

function ReadwiseReader:makeJsonRequest(endpoint, method, body, headers)
    local sink = {}
    local extra_headers = headers or {}
    local body_json, response, err

    body_json, err = rapidjson.encode(body)
    if not body_json then
        return nil, "Cannot encode body: " .. (err or "unknown error")
    end
    
    local source = ltn12.source.string(body_json)
    self:awaitRateLimit(method, endpoint)
    socketutil:set_timeout(socketutil.LARGE_BLOCK_TIMEOUT, socketutil.LARGE_TOTAL_TIMEOUT)

    local request = {
        url = endpoint,
        method = method,
        sink = ltn12.sink.table(sink),
        source = source,
        headers = {
            ["Content-Length"] = #body_json,
            ["Content-Type"] = "application/json",
        },
    }

    -- fill in extra headers
    for k, v in pairs(extra_headers) do
        request.headers[k] = v
    end

    local started = RateLimit.clock()
    local code, __, status = socket.skip(1, http.request(request))
    socketutil:reset_timeout()
    logSlowRequest(method, endpoint, started)
    BackgroundJob.wait(0)

    if code ~= 200 then
        return nil, "Request failed: " .. (status or code or "network unreachable")
    end

    -- ltn12 delivers the body in BLOCKSIZE (2048 byte) chunks, so sink[1] is only the
    -- first one; anything larger has to be joined before it will parse.
    local content = table.concat(sink)
    if content == "" then
        return nil, "No response from server"
    end

    response, err = rapidjson.decode(content)
    if not response then
        return nil, "Unable to decode server response: " .. (err or "unknown error")
    end

    return stripJsonNulls(response)
end

function ReadwiseReader:getDocumentClippings()
    return self.parser:parseCurrentDoc(self.view) or {}
end

function ReadwiseReader:getCurrentLocalBook()
    local filepath = self.ui and self.ui.document and self.ui.document.file
    if type(filepath) ~= "string" or filepath == "" then
        return nil
    end
    local _, filename = util.splitFilePathName(filepath)
    local title = filename:gsub("%.[^%.]+$", "")
    return {
        filepath = filepath,
        title = title ~= "" and title or filename,
    }
end

function ReadwiseReader:getLinkedCurrentLocalBook()
    local local_book = self:getCurrentLocalBook()
    local link = local_book and self:getLocalBookLink(local_book.filepath) or nil
    if local_book and not link then
        local id = self:getDocumentIdFromPath(local_book.filepath)
        if id then link = (self.reader_metadata or {})[id] or { id = id } end
    end
    return local_book, link
end

function ReadwiseReader:getCurrentLocalProgress(filepath)
    if self.ui and self.ui.saveSettings then
        pcall(function() self.ui:saveSettings() end)
    end
    local percent, _, finished = self:readLocalProgressState(filepath)
    if type(percent) ~= "number" or percent < 0 or percent > 1 then
        percent = nil
    end
    -- Marked finished in KOReader counts as 100%, wherever the page is.
    if finished then
        percent = 1
    end
    return percent, finished
end

function ReadwiseReader:getLinkedReaderDocument(link)
    if type(link) ~= "table" or type(link.id) ~= "string" or link.id == "" then
        return nil, "missing_link"
    end
    -- Progress/note actions need only metadata (including notes and
    -- reading_progress), never the linked Reader book's HTML.
    return self.reader_api:getDocument(link.id, false)
end

function ReadwiseReader:updateReaderDocumentNotes(document_id, notes)
    if type(document_id) ~= "string" or document_id == "" then
        return nil, "missing_document_id"
    end
    return self:callAPI("PATCH", "/update/" .. document_id .. "/", { notes = notes }, true)
end

function ReadwiseReader:showLinkedReaderDocumentError(err, status)
    local message
    if err == "not_found" then
        message = "The linked Reader book was not found. Remove the link and choose it again."
    elseif status == 401 or status == 403 then
        message = "Reader authentication failed. Check your Readwise access token."
    else
        message = "Could not load the linked Reader book. Check your connection and try again."
    end
    UIManager:show(InfoMessage:new{ text = message, timeout = 4 })
end

-- Manual send for a linked book: sets Reader to this device's position even
-- when Reader is further ahead (the user asked for it), and strips the old
-- KOReader progress note line in the same request.
function ReadwiseReader:sendCurrentProgressToReader()
    self:runSyncAction(function()
        local local_book, link = self:getLinkedCurrentLocalBook()
        if not local_book or not link then
            UIManager:show(InfoMessage:new{ text = "Link the current local book to Reader first.", timeout = 3 })
            return
        end
        local percent = self:getCurrentLocalProgress(local_book.filepath)
        if percent == nil then
            UIManager:show(InfoMessage:new{
                text = "KOReader has not recorded a reading percentage for this book yet.",
                timeout = 3,
            })
            return
        end
        local document, err, status = self:getLinkedReaderDocument(link)
        if not document then
            self:showLinkedReaderDocumentError(err, status)
            return
        end
        if document.category == "pdf" then
            UIManager:show(InfoMessage:new{
                text = "Readwise Reader can't store a reading position for PDFs yet.",
                timeout = 4,
            })
            return
        end
        local notes, had_note_line = ProgressNote.remove(document.notes)
        local sent, update_err, update_status = self.reader_api:updateReadingProgress(document.id, percent,
            had_note_line and notes or nil)
        if not sent then
            self:showLinkedReaderDocumentError(update_err, update_status)
            return
        end
        self:recordProgressState(document.id, { pushed_percent = percent, remote_percent = percent })
        self:saveSettings()
        UIManager:show(InfoMessage:new{
            text = string.format("Readwise Reader now opens this book at about %d%%.", roundedPercent(percent)),
            timeout = 3,
        })
    end)
end

function ReadwiseReader:applyReaderProgressToCurrentBook()
    self:runSyncAction(function()
        local local_book, link = self:getLinkedCurrentLocalBook()
        if not local_book or not link then
            UIManager:show(InfoMessage:new{ text = "Link the current local book to Reader first.", timeout = 3 })
            return
        end
        local document, err, status = self:getLinkedReaderDocument(link)
        if not document then
            self:showLinkedReaderDocumentError(err, status)
            return
        end
        local percent = tonumber(document.reading_progress)
        if percent == nil or percent < 0 or percent > 1 then
            UIManager:show(InfoMessage:new{
                text = "Readwise Reader has no usable reading percentage for this book.",
                timeout = 3,
            })
            return
        end
        UIManager:show(ConfirmBox:new{
            text = string.format(
                "Move the current KOReader book to about %d%%, using the Reader position?\n\n"
                    .. "The two apps paginate differently, so this is approximate.", roundedPercent(percent)),
            ok_text = "Move to position",
            ok_callback = function()
                UIManager:nextTick(function()
                    local ok, jump_err = pcall(function()
                        self.ui:handleEvent(Event:new("GotoPercent", percent * 100))
                    end)
                    if not ok then
                        logger.warn("ReadwiseReader:applyReaderProgressToCurrentBook: could not apply position", jump_err)
                        UIManager:show(InfoMessage:new{
                            text = "Could not apply the Reader position to this book.",
                            timeout = 3,
                        })
                        return
                    end
                    UIManager:show(InfoMessage:new{
                        text = string.format("Moved to the Reader position (about %d%%).", roundedPercent(percent)),
                        timeout = 3,
                    })
                end)
            end,
        })
    end)
end

-- Entry point shared by the Advanced sync actions. They bypass synchronize(), so they
-- must do for themselves what it does at its top: get online, validate settings, and
-- reset the per-session rate-limit counters.
function ReadwiseReader:runSyncAction(action)
    NetworkMgr:runWhenOnline(function()
        if not self:validateSettings() then
            return
        end
        action()
    end)
end

-- When a document's sidecar last changed (epoch), or nil when unknown.
function ReadwiseReader:sidecarModified(filepath)
    local ok, sidecar = pcall(function()
        if DocSettings.findSidecarFile then
            return (DocSettings:findSidecarFile(filepath))
        end
        return DocSettings:getSidecarFile(filepath)
    end)
    if not ok or type(sidecar) ~= "string" then return nil end
    return lfs.attributes(sidecar, "modification")
end

-- History documents whose sidecar changed at or after `since` (epoch), as a
-- set; unknown modification times count as changed.
function ReadwiseReader:historyFilesChangedSince(since)
    local files = {}
    for _, item in ipairs(require("readhistory").hist or {}) do
        if item.file and not item.dim then
            local modified = self:sidecarModified(item.file)
            if modified == nil or modified >= since then
                files[item.file] = true
            end
        end
    end
    return files
end

-- options.files: only these documents (set of paths). options.since: only
-- documents whose sidecar changed since then (epoch). Neither: every book
-- in the history. Kindle's own My Clippings is read only when it changed.
function ReadwiseReader:parseAllBooks(options)
    options = options or {}
    local clippings = {}

    -- parseHistory reads annotations from the .sdr files on disk, so we need to flush
    if self.ui and self.ui.document and self.ui.saveSettings then
        logger.dbg("ReadwiseReader:parseAllBooks: flushing open document before parsing")
        local ok, err = pcall(function() self.ui:saveSettings() end)
        if not ok then
            logger.warn("ReadwiseReader:parseAllBooks: could not flush open document:", err)
        end
    end

    -- Parse from history
    local history_clippings
    if (options.files or options.since) and self.parser.parseFiles then
        local files = options.files or self:historyFilesChangedSince(options.since)
        history_clippings = next(files) and self.parser:parseFiles(files) or {}
    else
        history_clippings = self.parser:parseHistory()
    end
    for title, booknotes in pairs(history_clippings) do
        clippings[title] = booknotes
    end

    -- Parse from Kindle My Clippings if available and changed
    local my_clippings = "/mnt/us/documents/My Clippings.txt"
    local my_clippings_modified = Device:isKindle() and lfs.attributes(my_clippings, "modification") or nil
    if my_clippings_modified and not options.files
        and (not options.since or my_clippings_modified >= options.since) then
        local kindle_clippings = self.parser:parseMyClippings()
        for title, booknotes in pairs(kindle_clippings) do
            if clippings[title] == nil or #clippings[title] < #booknotes then
                logger.dbg("ReadwiseReader: found new notes in MyClipping", booknotes.title)
                clippings[title] = booknotes
            end
        end
    end
    
    -- Remove empty books
    for title, booknotes in pairs(clippings) do
        if #booknotes == 0 then
            clippings[title] = nil
        end
    end
    
    return clippings
end

-- Builds the book-level fields that decide which Readwise book a highlight
-- joins. Readwise groups by title/author/source_url, so reproducing the Reader
-- document's values verbatim is what gives the export its best chance of
-- landing under the existing article rather than opening a parallel one.
function ReadwiseReader:buildHighlightContext(booknotes)
    -- Prefer the persisted Reader record. It is the only reliable link once
    -- KOReader's clipping parser has reduced the source to a local filename.
    local reader_metadata = booknotes.file and self:getReaderMetadataFromFile(booknotes.file) or nil
    -- A downloaded Reader HTML file has its own canonical metadata. A local
    -- book only receives Reader fields after the user explicitly links it.
    local local_book_link = not reader_metadata and booknotes.file
        and self:getLocalBookLink(booknotes.file) or nil
    local linked_metadata = reader_metadata or local_book_link
    local correct_author = nil
    local source_url = nil
    if linked_metadata then
        correct_author = linked_metadata.author
        source_url = linked_metadata.source_url
    elseif booknotes.file then
        correct_author = self:getDocumentAuthorFromFile(booknotes.file)
        source_url = self:getDocumentSourceUrlFromFile(booknotes.file)
    end
    
    -- Fallback to booknotes.author if no stored metadata, but clean it up
    if not correct_author and booknotes.author and booknotes.author ~= "" then
        -- Check if the author looks like a filename (contains file extensions)
        if not booknotes.author:match("%.%w+$") and not booknotes.author:match("[/\\]") then
            correct_author = booknotes.author:gsub("\n", ", ")
        end
    end

    return {
        title = (linked_metadata and linked_metadata.title) or booknotes.title,
        author = correct_author,
        source_url = source_url,
        image_url = linked_metadata and linked_metadata.image_url or nil,
        -- Only claim a category for documents we actually know came from
        -- Reader. For a sideloaded EPUB the documented v2 default -- "articles"
        -- if a source_url was given, otherwise "books" -- is more accurate than
        -- anything we could infer, and the old code's blanket "articles" filed
        -- every Kindle book under the wrong dashboard section.
        category = linked_metadata and HighlightsAPI.mapCategory(linked_metadata.category) or nil,
        -- The Reader read URL is the only stable, clickable base we have. For a
        -- local book with no Reader record we fall back to its source URL, and
        -- with neither we send no highlight_url at all -- Readwise's own
        -- title/author/text/source_url de-duplication still applies.
        highlight_url_base = (linked_metadata and linked_metadata.reader_url) or source_url,
        -- Set only for a known Reader document, which is what lets its
        -- highlights be placed in Reader instead of exported through v2.
        reader_document_id = linked_metadata and linked_metadata.id or nil,
    }
end

-- Every v2 export page since `updated_after` (nil: the whole library),
-- deleted highlights included. Returns books or nil, err.
function ReadwiseReader:fetchV2Export(updated_after)
    local books, cursor = {}, nil
    for _ = 1, 200 do
        local endpoint = "/export/?includeDeleted=true"
        if updated_after then
            endpoint = endpoint .. "&updatedAfter=" .. updated_after
        end
        if cursor then
            endpoint = endpoint .. "&pageCursor=" .. tostring(cursor)
        end
        local response, err, code = self:callAPI("GET", endpoint, nil, true, HIGHLIGHTS_API_ENDPOINT)
        if type(response) ~= "table" or type(response.results) ~= "table" then
            return nil, err or "invalid_response", code
        end
        for _, book in ipairs(response.results) do table.insert(books, book) end
        cursor = response.nextPageCursor
        if cursor == nil or cursor == "" then break end
    end
    return books
end

-- Brings the ledger up to date before an export: on first use it is filled
-- from Readwise (what's there counts as sent, what was deleted stays
-- deleted); afterwards only deletions since the last check are read.
-- Returns false when Readwise couldn't be read, in which case nothing is
-- sent this time rather than risk re-sending deleted highlights.
function ReadwiseReader:prepareHighlightLedger(entries)
    local started = os.date("!%Y-%m-%dT%H:%M:%SZ")
    if not self.highlight_ledger_migrated then
        self:showProgress("Checking which highlights Readwise already has…")
        local export, err = self:fetchV2Export(nil)
        if not export then
            logger.warn("ReadwiseReader:prepareHighlightLedger: export failed", err)
            return false
        end
        local counts = Ledger.migrate(self.highlight_ledger, Ledger.indexExport(export), entries)
        logger.info("ReadwiseReader: highlight ledger filled", counts.sent, "sent", counts.deleted,
            "deleted", counts.new, "new")
        self.highlight_ledger_migrated = true
    else
        local export, err = self:fetchV2Export(self.highlight_deletions_checked_at)
        if not export then
            logger.warn("ReadwiseReader:prepareHighlightLedger: deletion check failed", err)
            return false
        end
        local index = Ledger.indexExport(export)
        local marked = Ledger.applyRemoteDeletions(self.highlight_ledger, index)
        Ledger.recordRemoteIds(self.highlight_ledger, index)
        if marked > 0 then
            logger.info("ReadwiseReader: highlights deleted in Readwise, won't be re-sent:", marked)
        end
    end
    self.highlight_deletions_checked_at = started
    self:writeExportJournal()
    return true
end

-- -------------------------------------------------------------------------------
-- Export journal and background export
-- -------------------------------------------------------------------------------
-- The export writes its progress to a small journal after every request
-- (library/export_journal.lua), so closing KOReader part-way loses nothing
-- and never places a highlight in Reader twice. The background export runs
-- through library/background_job.lua.

local function exportJournalStore()
    return LuaSettings:open(DataStorage:getSettingsDir() .. "/readwisereader_export.lua")
end

function ReadwiseReader:readExportJournal()
    local ok, journal = pcall(function() return exportJournalStore():readSetting("journal") end)
    return ok and type(journal) == "table" and journal or nil
end

-- Writes the export's state now, with the in-flight placement markers.
function ReadwiseReader:writeExportJournal()
    local ok, err = pcall(function()
        local store = exportJournalStore()
        store:saveSetting("journal", ExportJournal.snapshot(self, self.export_inflight))
        store:flush()
    end)
    if not ok then logger.warn("ReadwiseReader: could not write the export journal", err) end
end

-- Drops the journal once its state is in the main settings, keeping any
-- in-flight markers still unconfirmed.
function ReadwiseReader:clearExportJournal(inflight)
    pcall(function()
        local store = exportJournalStore()
        if type(inflight) == "table" and next(inflight) then
            store:saveSetting("journal", { inflight = inflight })
        else
            store:delSetting("journal")
        end
        store:flush()
    end)
end

-- Folds a leftover journal into this instance. With save, also writes the
-- main settings and empties the journal.
function ReadwiseReader:mergeExportJournal(save)
    local journal = self:readExportJournal()
    if not journal then return end
    ExportJournal.merge(self, journal)
    if journal.parsed_at and (self.highlights_parsed_at or 0) < journal.parsed_at then
        self.highlights_parsed_at = journal.parsed_at
    end
    if save then
        self:saveSettings()
        self:clearExportJournal(journal.inflight)
    end
end

-- The plugin instance on screen: the reader's while a book is open,
-- otherwise the file browser's. A background export can outlive the
-- instance that started it.
function ReadwiseReader:liveInstance()
    local ReaderUI = require("apps/reader/readerui")
    local ui = ReaderUI.instance or FileManager.instance
    return ui and ui.readwisereader or nil
end

-- At the end of an export: its state goes into the main settings of the
-- instance on screen. With none (between screens), the journal keeps it
-- and the next instance merges it on start.
function ReadwiseReader:finishExportState()
    local live = self:liveInstance()
    if live == self then
        self:saveSettings()
        self:clearExportJournal(self.export_inflight)
    elseif live then
        self:writeExportJournal()
        live:mergeExportJournal(true)
    else
        self:writeExportJournal()
    end
end

-- Placements that were in flight when KOReader stopped: Reader is asked
-- which of them arrived. Returns doc -> key -> true for those still unknown
-- (Reader couldn't be asked), which are not placed this time.
function ReadwiseReader:reconcileInflightPlacements()
    local inflight = self.export_inflight
    if not next(inflight) then return {} end
    local oldest
    for _, marker in pairs(inflight) do
        if not oldest or (marker.at or 0) < oldest then oldest = marker.at or 0 end
    end
    local list = self.reader_highlights_api:listSince(os.date("!%Y-%m-%dT%H:%M:%SZ", oldest - 300))
    if not list then
        local blocked = {}
        for _, marker in pairs(inflight) do
            blocked[marker.doc] = blocked[marker.doc] or {}
            blocked[marker.doc][marker.key] = true
        end
        logger.warn("ReadwiseReader: couldn't check interrupted Reader placements; holding them")
        return blocked
    end
    local found = ExportJournal.reconcile(self.reader_highlight_records, inflight, list)
    logger.info("ReadwiseReader: interrupted Reader placements checked:", found, "arrived")
    self.export_inflight = {}
    self:writeExportJournal()
    return {}
end

-- Reads the books and decides what to send; no network. Returns a plan for
-- sendHighlights, or nil and (on a parse failure) the error.
function ReadwiseReader:planHighlightExport(only_ids, options)
    local success, clippings = pcall(function() return self:parseAllBooks(options) end)
    if not success then
        logger.warn("ReadwiseReader:exportHighlights: error parsing books for highlights:", clippings)
        return nil, clippings
    end

    if only_ids then
        for title, booknotes in pairs(clippings) do
            local doc_id = booknotes.file and self:getReaderIdentity(booknotes.file)
            if not (doc_id and only_ids[doc_id]) then
                clippings[title] = nil
            end
        end
    end

    if next(clippings) == nil then
        return nil
    end

    -- Ledger keys for every clipping, under the title it is sent with.
    local contexts, entries = {}, {}
    for title, booknotes in pairs(clippings) do
        local context = self:buildHighlightContext(booknotes)
        contexts[title] = context
        for _, chapter in ipairs(booknotes) do
            for _, clipping in ipairs(chapter) do
                local annotation_key = HighlightsAPI.annotationKey(clipping)
                table.insert(entries, {
                    key = Ledger.keyFor(annotation_key, context.title, clipping.text),
                    annotation_key = annotation_key,
                    title = context.title,
                    text = clipping.text,
                    note = clipping.note,
                })
            end
        end
    end

    -- Chapter headings for books Reader doesn't hold (D.6 / H). Asked here,
    -- before anything goes to the background.
    local want_headings = false
    if not only_ids then
        self:runAutomated("chapter_headings", "Add chapter headings to your highlights in Readwise?",
            function() want_headings = true end)
    end

    return {
        clippings = clippings,
        contexts = contexts,
        entries = entries,
        want_headings = want_headings,
        only_ids = only_ids,
        options = options,
        stamped_files = {},
    }
end

-- The network half of the export. Returns the number of highlights sent,
-- an error (nil on success) and the number that failed.
function ReadwiseReader:sendHighlights(plan)
    local clippings, contexts, options = plan.clippings, plan.contexts, plan.options
    local journal = self:readExportJournal()
    self.export_inflight = journal and type(journal.inflight) == "table" and journal.inflight or {}

    if not self:prepareHighlightLedger(plan.entries) then
        return 0, "Couldn't check Readwise for deleted highlights, so none were sent.", 0
    end
    local blocked = self:reconcileInflightPlacements()
    -- Sidecars and open documents belong to the instance on screen.
    local files_owner = self:liveInstance() or self

    local books = {}
    local since = self.reader_placement_since
    local placement = { placed = 0, updated = 0, unplaced = 0, failures = {} }
    for title, booknotes in pairs(clippings) do
        local context = contexts[title]
        local document_id = context.reader_document_id
        if plan.want_headings and not document_id then
            local headings = Ledger.chapterHeadings(booknotes, self.chapter_heading_level)
            if #headings > 0 then
                table.insert(booknotes, headings)
            end
        end
        if document_id then
            -- Reader placement runs first so a passage Reader refuses is
            -- already marked as a v2 fallback when the v2 export below runs.
            local records = self.reader_highlight_records[document_id] or {}
            self.reader_highlight_records[document_id] = records
            -- A highlight that came from another reader with its Reader id
            -- is already in Reader: adopt it instead of placing a copy.
            local key_for = require("highlight_tags").keyForAnnotation
            local annotations = files_owner:annotationsForFile(booknotes.file)
            ReaderHighlightIds.adopt(annotations, records, key_for)
            local hooks = {
                blocked = blocked[document_id],
                before = function(key, text, note)
                    self.export_inflight[ExportJournal.inflightKey(document_id, key)] = {
                        doc = document_id, key = key, text = text, note = note, at = os.time(),
                    }
                    self:writeExportJournal()
                end,
                after = function(key)
                    self.export_inflight[ExportJournal.inflightKey(document_id, key)] = nil
                    self:writeExportJournal()
                end,
            }
            local book_report = self.reader_highlights_api:exportBook(
                document_id, context.title or "Untitled", booknotes, records, since, hooks)
            -- Read again: the book may have been opened or closed meanwhile.
            files_owner = self:liveInstance() or self
            local fresh, save_annotations = files_owner:annotationsForFile(booknotes.file)
            local stamped = fresh and ReaderHighlightIds.stamp(fresh, records, key_for) or 0
            if stamped > 0 then
                save_annotations()
                self.reader_ids_stamped = (self.reader_ids_stamped or 0) + stamped
                plan.stamped_files[booknotes.file] = true
            end
            placement.placed = placement.placed + book_report.placed
            placement.updated = placement.updated + book_report.updated
            placement.unplaced = placement.unplaced + book_report.unplaced
            for _, failure in ipairs(book_report.failures) do
                table.insert(placement.failures, failure)
            end
            local book_blocked = blocked[document_id] or {}
            context.include_reader = function(clipping)
                local key = HighlightsAPI.annotationKey(clipping)
                if key and book_blocked[key] then return false end
                return ReaderHighlightsAPI.sendsToV2(clipping, records, since)
            end
        end
        local ledger = self.highlight_ledger
        local function ledgerEntry(clipping)
            local key = Ledger.keyFor(HighlightsAPI.annotationKey(clipping), context.title, clipping.text)
            return key, Ledger.hashFor(clipping.text, clipping.note)
        end
        context.include = function(clipping)
            if context.include_reader and not context.include_reader(clipping) then
                return false
            end
            return Ledger.shouldSend(ledger, ledgerEntry(clipping))
        end
        context.meta = function(clipping)
            local key, hash = ledgerEntry(clipping)
            return key and { key = key, hash = hash } or nil
        end
        table.insert(books, {
            booknotes = booknotes,
            context = context,
        })
    end
    logger.dbg("ReadwiseReader:exportHighlights: placed in Reader", placement.placed,
        "notes updated", placement.updated, "unplaced", placement.unplaced,
        "failed", #placement.failures)

    local report = self.highlights_api:export(books, function(accepted)
        for _, meta in ipairs(accepted) do
            Ledger.recordSent(self.highlight_ledger, meta.key, meta.hash)
        end
        if #accepted > 0 then self:writeExportJournal() end
    end)
    logger.dbg("ReadwiseReader:exportHighlights: sent", report.sent, "confirmed", report.confirmed,
        "skipped", #report.skipped, "failed", #report.failures)
    for _, failure in ipairs(placement.failures) do
        table.insert(report.failures, failure)
    end

    -- Readwise silently ignores a highlight it considers a duplicate, so
    -- `confirmed` being lower than `sent` is the normal steady state on a
    -- re-sync and is not worth reporting as a problem. Only genuine rejections
    -- are surfaced, along with passages Reader could not place, which still
    -- reached Readwise through v2 but without a position in the article.
    local messages = {}
    local problems, problem_count = HighlightsAPI.summarizeProblems(report, 3)
    if problems then
        logger.warn("ReadwiseReader:exportHighlights: highlight export problems:", problems)
        table.insert(messages,
            string.format("%d highlight(s) could not be exported:\n%s", problem_count, problems))
    end
    if placement.unplaced > 0 then
        table.insert(messages, string.format(
            "%d highlight(s) could not be placed in Reader and were exported without a position.",
            placement.unplaced))
    end
    if #messages > 0 then
        UIManager:show(InfoMessage:new{
            text = table.concat(messages, "\n\n"),
            timeout = 5
        })
    end

    -- Moving the mark only after a clean run means an interrupted or partly
    -- failed export reads the same books again next time.
    if options.checkpoint and not plan.only_ids and #report.failures == 0 and not next(blocked) then
        self.highlights_parsed_at = options.checkpoint
    end
    self:finishExportState()
    return report.confirmed + placement.placed + placement.updated, nil, #report.failures
end

-- A background export asked for while one is running: remembered and run
-- when it ends. Files add up; a library-wide request covers everything.
local function queueExportRequest(options)
    local pending = BackgroundJob.pending or {}
    if options.files and not pending.all then
        pending.files = pending.files or {}
        for file in pairs(options.files) do pending.files[file] = true end
    elseif not options.files then
        pending.all, pending.files = true, nil
    end
    pending.announce = pending.announce or options.announce
    BackgroundJob.pending = pending
end

-- Runs sendHighlights as the background job, then reports, passes new
-- Reader ids to Device Sync and starts any export asked for meanwhile.
function ReadwiseReader:startBackgroundExport(plan)
    local result = {}
    local announce = plan.options.announce
    logger.info("ReadwiseReader: highlight export continues in the background")
    BackgroundJob.start("highlights", function()
        local started = os.time()
        result = { self:sendHighlights(plan) }
        logger.info("ReadwiseReader: background highlight export took", os.time() - started, "s")
    end, function(ok, err)
        local live = self:liveInstance()
        if not ok then
            -- Whatever was sent is in the journal; the rest goes next time.
            pcall(self.finishExportState, self)
            UIManager:show(InfoMessage:new{
                text = "Sending highlights stopped part-way. The rest will be sent next sync.",
                timeout = 3,
            })
            logger.warn("ReadwiseReader: background export failed", err)
        else
            local count, export_err = result[1] or 0, result[2]
            if export_err then
                UIManager:show(InfoMessage:new{ text = tostring(export_err), timeout = 3 })
            elseif count > 0 or announce then
                UIManager:show(InfoMessage:new{
                    text = count > 0 and string.format("Highlights sent to Readwise: %d", count)
                        or "No new highlights to send.",
                    timeout = 2,
                })
            end
        end
        local pending = BackgroundJob.pending
        BackgroundJob.pending = nil
        if pending and live and NetworkMgr:isOnline() then
            UIManager:nextTick(function()
                local options = pending.all and {
                    since = live.highlights_parsed_at and (live.highlights_parsed_at - 5) or nil,
                    checkpoint = os.time(),
                } or { files = pending.files }
                options.background, options.announce = true, pending.announce
                live:exportHighlights(nil, options)
            end)
        end
    end)
end

-- Runs the highlight export. Returns the number of highlights sent, on a
-- parse failure the error -- the caller words that message, since
-- "continuing with article sync" is only true on the sync path -- how many
-- highlights failed to export, and with options.background, "started",
-- "queued" or nil (nothing to send).
--
-- only_ids (Reader id -> true) limits the export to those downloaded
-- articles, for removing one safely. Matched by id rather than path, since
-- history may spell the path differently. options: passed to parseAllBooks
-- (files / since). With options.checkpoint (epoch), a fully successful
-- export records it as highlights_parsed_at, so the next one reads only
-- documents changed since. options.background: the network part runs in the
-- background (see startBackgroundExport); options.announce: say so even
-- when there was nothing to send.
function ReadwiseReader:exportHighlights(only_ids, options)
    options = options or {}
    if BackgroundJob.running() then
        if options.background and not only_ids then
            queueExportRequest(options)
            return 0, nil, 0, "queued"
        end
        return 0, "Highlights are still being sent in the background.", 1
    end

    if not options.background then
        self:showProgress("Exporting highlights to Readwise...")
    end
    local plan, parse_err = self:planHighlightExport(only_ids, options)
    if not plan then
        self:hideProgress()
        if parse_err then return 0, parse_err, 0 end
        if options.checkpoint and not only_ids then
            self.highlights_parsed_at = options.checkpoint
            self:saveSettings()
        end
        return 0, nil, 0
    end

    if options.background then
        self:startBackgroundExport(plan)
        return 0, nil, 0, "started"
    end
    local sent, err, failures = self:sendHighlights(plan)
    self:hideProgress()
    return sent, err, failures
end

function ReadwiseReader:isDocReady()
    return self.ui.document and true or false
end

-- ===============================================================================
-- MAIN MENU AND UI
-- ===============================================================================

-- _meta.lua is the single source of the version; KOReader's plugin loader sets
-- self.path to the plugin directory.
function ReadwiseReader:getVersion()
    if not self.path then
        return "unknown"
    end
    local ok, meta = pcall(dofile, self.path .. "/_meta.lua")
    return ok and type(meta) == "table" and meta.version or "unknown"
end

-- A Font Awesome symbol from the icon font KOReader ships (the same glyphs
-- Writer Deck uses), as UTF-8, followed by two spaces.
local function menuIcon(codepoint)
    return string.char(
        0xE0 + math.floor(codepoint / 4096),
        0x80 + math.floor(codepoint / 64) % 64,
        0x80 + codepoint % 64) .. "  "
end

function ReadwiseReader:addToMainMenu(menu_items)
    menu_items.readwisereader = {
        text = "Readwise Reader",
        sub_item_table = {
            {
                text = menuIcon(0xF021) .. "Quick sync",
                help_text = "Sync reading position, send highlights to Readwise, and sync the document note. "
                    .. "With a document open, syncs only that document.",
                callback = function()
                    self:startSync("reading")
                end,
            },
            {
                text = menuIcon(0xF02D) .. "Sync highlights between devices",
                help_text = "Sync KOReader highlights, attached notes and bookmarks through Device Sync.",
                enabled_func = function() return self:deviceSync() ~= nil end,
                callback = function()
                    local device = self:deviceSync()
                    if device then device:syncAllReadingData("annotations") end
                end,
            },
            {
                text = menuIcon(0xF0C2) .. "Sync all",
                help_text = "Reading data, then books, then articles: everything Readwise Reader syncs.",
                callback = function()
                    self.ui:handleEvent(Event:new("SynchronizeReadwiseReader"))
                end,
            },
            self:getAutoSyncMenuItem(true),
            {
                text = menuIcon(0xF002) .. "Search Library",
                keep_menu_open = true,
                callback = function(touchmenu_instance)
                    self.browser:showSearchDialog(touchmenu_instance)
                end,
            },
            {
                text = menuIcon(0xF07C) .. "Browse Reader",
                sub_item_table_func = function()
                    return self.browser:getLocationItems()
                end,
            },
            {
                text = menuIcon(0xF02E) .. "Readwise Books shelves",
                help_text = "Your Readwise Books shelves, showing the books that are in Reader. "
                    .. "Pick books to download them, whatever the automatic download setting.",
                sub_item_table_func = function()
                    return self.browser:getShelvesMenuItems()
                end,
            },
            {
                text = menuIcon(0xF0B0) .. "Views",
                help_text = "Quick Reads, Long Reads, and In Progress scan your Inbox, Later, Shortlist, "
                    .. "and Archive metadata so you can pick what to download. Nothing downloads automatically.",
                sub_item_table_func = function()
                    return self.browser:getViewsMenuItems()
                end,
            },
            {
                text = menuIcon(0xF0C5) .. "Articles on my other devices",
                help_text = "Reader articles your other readers downloaded and this one hasn't. "
                    .. "Download them from Readwise, or ignore them. Needs the Device Sync plugin.",
                enabled_func = function() return self:deviceSync() ~= nil end,
                callback = function()
                    local device_sync = self:deviceSync()
                    if device_sync then device_sync:showReaderOnOtherDevices("articles") end
                end,
            },
            {
                text = menuIcon(0xF02D) .. "Books on my other devices",
                help_text = "Reader books your other readers downloaded and this one hasn't. "
                    .. "Download them from Readwise, or ignore them. Needs the Device Sync plugin.",
                enabled_func = function() return self:deviceSync() ~= nil end,
                callback = function()
                    local device_sync = self:deviceSync()
                    if device_sync then device_sync:showReaderOnOtherDevices("books") end
                end,
            },
            {
                text = menuIcon(0xF10D) .. "Highlights",
                help_text = "Read-only access to your Readwise highlights, grouped by Books/Articles/"
                    .. "Tweets/Podcasts. Search stays local to this device; Daily Review shows today's "
                    .. "review as sent by Readwise.",
                sub_item_table_func = function()
                    return self.highlights_browser:getMenuItems()
                end,
                separator = true,
            },
            {
                text = "Readwise Books",
                sub_item_table_func = function()
                    return self:getBooksMenuItems()
                end,
            },
            {
                text = "Finished documents",
                help_text = "What happens to documents you finish here, and which ones are never "
                    .. "deleted automatically.",
                sub_item_table_func = function()
                    return self:getFinishMenuItems()
                end,
            },
            {
                text = "Automation",
                help_text = "Choose for each automatic action: Automatic (runs on its own), Ask "
                    .. "(asks each time) or Manual (only from its menu entry). Use Ask or Manual "
                    .. "for anything that slows down opening a book.",
                sub_item_table_func = function()
                    local items = self:getAutomationMenuItems()
                    table.insert(items, {
                        text = "Run now",
                        separator = true,
                        sub_item_table = {
                            { text = "Download Readwise books", callback = function() self:runActionsNow({ "download_books" }) end },
                            { text = "Download articles", callback = function() self:runActionsNow({ "download_articles" }) end },
                            { text = "Send highlights", callback = function() self:runActionsNow({ "send_highlights" }) end },
                            { text = "Archive and delete finished documents", callback = function() self:runActionsNow({ "archive_finished" }) end },
                            { text = "Sync Readwise Books", callback = function() self:runActionsNow({ "books_status", "books_remote" }) end },
                            { text = "Post reading sessions", callback = function() self:runActionsNow({ "sessions" }) end },
                            { text = "Apply highlight tags", callback = function() self:runActionsNow({ "highlight_tags" }) end },
                            { text = "Export chapter headings", callback = function() self:runActionsNow({ "send_highlights", "chapter_headings" }) end },
                        },
                    })
                    return items
                end,
            },
            {
                text = "Link current book to Reader…",
                -- The result list is rendered into this menu after the input
                -- dialog closes, just like Search Library. Keep it alive so
                -- the results are visible rather than updating a closed menu.
                keep_menu_open = true,
                help_text = "Choose the exact Reader book for the local book currently open in KOReader. "
                    .. "This does not download HTML and never links by title automatically.",
                enabled_func = function()
                    local local_book = self:getCurrentLocalBook()
                    return local_book and self:getReaderMetadataFromFile(local_book.filepath) == nil
                end,
                callback = function(touchmenu_instance)
                    local local_book = self:getCurrentLocalBook()
                    if not local_book then
                        UIManager:show(InfoMessage:new{
                            text = "Open the local book you want to link first.",
                            timeout = 3,
                        })
                        return
                    end
                    if self:getReaderMetadataFromFile(local_book.filepath) then
                        UIManager:show(InfoMessage:new{
                            text = "This downloaded Reader document is already linked to Reader.",
                            timeout = 3,
                        })
                        return
                    end
                    self.browser:showLinkSearchDialog(local_book, touchmenu_instance)
                end,
            },
            {
                text = "Remove Reader link for current book",
                enabled_func = function()
                    local local_book = self:getCurrentLocalBook()
                    return local_book and self:getLocalBookLink(local_book.filepath) ~= nil
                end,
                callback = function()
                    local local_book = self:getCurrentLocalBook()
                    if not local_book then
                        return
                    end
                    UIManager:show(ConfirmBox:new{
                        text = "Remove the Reader link for:\n" .. local_book.title
                            .. "\n\nFuture highlights from this local book will use its own metadata instead.",
                        ok_text = "Remove link",
                        ok_callback = function()
                            self:removeLocalBookLink(local_book.filepath)
                            UIManager:show(InfoMessage:new{
                                text = "Removed the Reader link for this local book.",
                                timeout = 3,
                            })
                        end,
                    })
                end,
            },
            {
                text = "Reader tags for this document",
                help_text = "Edit the Readwise Reader tags of the open article or linked book. You can also hold a file in the library and choose Reader tags.",
                enabled_func = function()
                    return self:readerNoteTarget() ~= nil
                end,
                callback = function(touchmenu_instance)
                    if touchmenu_instance then touchmenu_instance:closeMenu() end
                    self:editReaderTags(self:readerNoteTarget())
                end,
            },
            {
                text = "Reader note for this document",
                help_text = "Edit the Readwise Reader note of the open article or linked book, in Writer Deck when it is installed. Offline edits are sent at the next sync.",
                enabled_func = function()
                    return self:readerNoteTarget() ~= nil
                end,
                callback = function(touchmenu_instance)
                    if touchmenu_instance then touchmenu_instance:closeMenu() end
                    self:editReaderNote(self:readerNoteTarget())
                end,
            },
            {
                text = "Linked book progress",
                help_text = "Manual actions for the current linked local book. To do this automatically, turn on Settings → Sync reading position with Readwise Reader.",
                enabled_func = function()
                    local _, link = self:getLinkedCurrentLocalBook()
                    return link ~= nil
                end,
                sub_item_table = {
                    {
                        text = "Send KOReader progress to Reader",
                        help_text = "Sets the Readwise Reader position to this book's KOReader position, even if Reader is further ahead. Not available for PDFs.",
                        callback = function()
                            self:sendCurrentProgressToReader()
                        end,
                    },
                    {
                        text = "Apply Reader progress to current book",
                        help_text = "Moves the open book to Reader's percentage after confirmation. The position is approximate.",
                        callback = function()
                            self:applyReaderProgressToCurrentBook()
                        end,
                    },
                },
            },
            {
                text = "Remove local download",
                enabled_func = function()
                    local book = self:getCurrentLocalBook()
                    return book and self:getDocumentIdFromPath(book.filepath) ~= nil
                end,
                callback = function()
                    local book = self:getCurrentLocalBook()
                    if not book then return end
                    UIManager:show(ConfirmBox:new{
                        text = "Remove this download from this device? It stays in Readwise Reader and can be downloaded again.",
                        ok_callback = function()
                            local device = self:deviceSync()
                            if not device or not device.preserveOpenReading or not device:preserveOpenReading() then
                                UIManager:show(InfoMessage:new{ text = "Could not save the reading data. The download was kept." })
                                return
                            end
                            self.ui:onClose()
                            UIManager:scheduleIn(1, function()
                                if not FileManager:deleteFile(book.filepath, true) then
                                    UIManager:show(InfoMessage:new{ text = "Could not remove the local download." })
                                end
                                local live = self:liveInstance()
                                if live then live:publishDeviceInventorySoon() end
                            end)
                        end,
                    })
                end,
            },
            {
                text = "Go to download folder",
                callback = function()
                    if self.ui.document then
                        self.ui:onClose()
                    end
                    if FileManager.instance then
                        FileManager.instance:reinit(self.directory)
                    else
                        FileManager:showFiles(self.directory)
                    end
                end,
                enabled_func = function()
                    return self.directory and self.directory ~= ""
                end,
            },
            {
                -- Advanced sync runs one step of the sync pipeline on demand.
                -- INVARIANT: every item here runs unconditionally. The toggles in
                -- Settings gate what "Sync now" does; picking an item here is an
                -- explicit request, so it must not consult the matching toggle.
                text = "Advanced sync",
                sub_item_table = {
                    {
                        text = "Export highlights to Readwise",
                        callback = function()
                            self:runSyncAction(function()
                                -- Only books changed since the last full
                                -- export are read; the ledger skips what
                                -- Readwise already has. Sending runs in the
                                -- background and reports when done.
                                local _, parse_err, _, state = self:exportHighlights(nil, {
                                    since = self.highlights_parsed_at and (self.highlights_parsed_at - 5) or nil,
                                    checkpoint = os.time(),
                                    background = true,
                                    announce = true,
                                })
                                local text
                                if parse_err then
                                    text = string.format("Highlight export failed.\n%s", tostring(parse_err))
                                elseif state == "started" then
                                    text = "Sending highlights to Readwise in the background…"
                                elseif state == "queued" then
                                    text = "Highlights are already being sent; these will follow."
                                else
                                    text = "No new highlights to export."
                                end
                                UIManager:show(InfoMessage:new{ text = text, timeout = parse_err and 5 or 2 })
                            end)
                        end,
                    },
                    {
                        text_func = function()
                            local count = self.pending_link_saves and #self.pending_link_saves or 0
                            return count > 0
                                and string.format("Send queued links to Readwise Later (%d)", count)
                                or "Send queued links to Readwise Later"
                        end,
                        help_text = "Links saved while offline from the reader's external-link dialog wait here until sent.",
                        enabled_func = function()
                            return self.pending_link_saves and #self.pending_link_saves > 0
                        end,
                        callback = function()
                            self:runSyncAction(function()
                                self:flushPendingLinkSaves(true)
                            end)
                        end,
                    },
                    {
                        text_func = function()
                            local count = self.pending_tag_updates and #self.pending_tag_updates or 0
                            return count > 0
                                and string.format("Send queued tag changes (%d)", count)
                                or "Send queued tag changes"
                        end,
                        help_text = "Tag changes made while offline wait here until sent. They also send automatically at the next sync or when the network returns.",
                        enabled_func = function()
                            return self.pending_tag_updates and #self.pending_tag_updates > 0
                        end,
                        callback = function()
                            self:runSyncAction(function()
                                self:flushPendingTagUpdates(true)
                            end)
                        end,
                    },
                    {
                        text_func = function()
                            local count = #self.pending_note_updates
                            return count > 0
                                and string.format("Send queued note changes (%d)", count)
                                or "Send queued note changes"
                        end,
                        help_text = "Reader note edits made while offline wait here until sent. They also send automatically at the next sync or when the network returns.",
                        enabled_func = function()
                            return #self.pending_note_updates > 0
                        end,
                        callback = function()
                            self:runSyncAction(function()
                                self:flushPendingNoteUpdates(true)
                            end)
                        end,
                    },
                    {
                        text = "Archive finished articles on Readwise",
                        help_text = "Articles you have marked finished here are archived on Readwise and removed from this device.",
                        callback = function()
                            self:runSyncAction(function()
                                local pending = self:countFinishedDocuments()
                                if pending == 0 then
                                    UIManager:show(InfoMessage:new{
                                        text = "No finished articles to archive.",
                                        timeout = 3
                                    })
                                    return
                                end
                                UIManager:show(ConfirmBox:new{
                                    text = string.format(
                                        "Archive %d finished article(s) on Readwise and remove them from this device?",
                                        pending),
                                    ok_text = "Archive",
                                    ok_callback = function()
                                        self:showProgress("Processing finished articles…")
                                        local archived_count = self:processFinishedDocuments()
                                        self:hideProgress()
                                        UIManager:show(InfoMessage:new{
                                            text = string.format("Archived %d article(s).", archived_count),
                                            timeout = 3
                                        })
                                    end,
                                })
                            end)
                        end,
                    },
                    {
                        text = "Delete local copies of archived articles",
                        help_text = "Removes downloads for articles you archived in Reader. Only those archived since your last sync.",
                        -- cleanupArchivedDocuments asks the server for documents archived
                        -- since last_sync_time, so it has nothing to compare against
                        -- before the first sync. Grey out rather than silently no-op.
                        enabled_func = function()
                            return self.last_sync_time ~= nil
                        end,
                        callback = function()
                            self:runSyncAction(function()
                                local targets = self:collectArchivedForCleanup()
                                self:hideProgress()
                                if not targets then
                                    UIManager:show(InfoMessage:new{
                                        text = "Could not reach Readwise to check for archived articles.",
                                        timeout = 3
                                    })
                                    return
                                end
                                if #targets == 0 then
                                    UIManager:show(InfoMessage:new{
                                        text = "No local copies to remove.",
                                        timeout = 3
                                    })
                                    return
                                end
                                UIManager:show(ConfirmBox:new{
                                    text = string.format("Delete %d local article(s)?", #targets),
                                    ok_text = "Delete",
                                    ok_callback = function()
                                        local cleaned = self:deleteArchivedDocuments(targets)
                                        UIManager:show(InfoMessage:new{
                                            text = string.format("Removed %d local article(s).", cleaned),
                                            timeout = 3
                                        })
                                    end,
                                })
                            end)
                        end,
                    },
                },
            },
            {
                text = "Settings",
                sub_item_table = {
                    {
                        text = "Configure Readwise Reader",
                        keep_menu_open = true,
                        callback = function()
                            self:editSettings()
                        end,
                    },
                    {
                        text_func = function()
                            local path
                            if not self.article_directory or self.article_directory == "" then
                                path = "Not set"
                            else
                                path = filemanagerutil.abbreviate(self.article_directory)
                            end
                            return string.format("Article download directory: %s", BD.dirpath(path))
                        end,
                        keep_menu_open = true,
                        callback = function(touchmenu_instance)
                            self:setDownloadDirectory("article", touchmenu_instance)
                        end,
                    },
                    {
                        text_func = function()
                            local path = self.book_directory and filemanagerutil.abbreviate(self.book_directory)
                                or "Same as article directory"
                            return string.format("Book download directory: %s", BD.dirpath(path))
                        end,
                        keep_menu_open = true,
                        callback = function(touchmenu_instance)
                            self:setDownloadDirectory("book", touchmenu_instance)
                        end,
                    },
                    {
                        text = "Sync reading position with Readwise Reader",
                        help_text = "For downloaded articles and linked books. Opening one jumps to "
                            .. "your Readwise Reader position if you read further there. Closing it, "
                            .. "or putting the device to sleep, sends your KOReader position to Reader "
                            .. "if you read further here. Sync does both for downloaded articles. "
                            .. "The furthest position always wins and nothing is moved backwards. "
                            .. "Only works while Wi-Fi is on; the next sync catches up otherwise. "
                            .. "Positions are approximate. PDFs only receive Reader's position.",
                        checked_func = function()
                            return self.sync_reading_progress
                        end,
                        callback = function()
                            self.sync_reading_progress = not self.sync_reading_progress
                            self:saveSettings()
                        end,
                    },
                    {
                        text = "Show videos when browsing",
                        help_text = "Videos open as their transcript. Turn this off to hide them "
                            .. "from Browse Reader, Views, and Search. Podcasts and audiobooks "
                            .. "are always hidden there: Reader provides no transcript for them.",
                        checked_func = function()
                            return self.show_videos
                        end,
                        callback = function()
                            self.show_videos = not self.show_videos
                            self:saveSettings()
                        end,
                    },
                    {
                        text = "Download books as EPUB",
                        help_text = "Books you uploaded to Readwise Reader download as the original EPUB file, "
                            .. "with its own layout, images and table of contents, instead of Reader's HTML version. "
                            .. "If Reader has no original file for a book, the HTML version is used. "
                            .. "HTML copies already on this device that were never opened are replaced at the next sync.",
                        checked_func = function()
                            return self.download_original_epubs
                        end,
                        callback = function()
                            self.download_original_epubs = not self.download_original_epubs
                            self:saveSettings()
                        end,
                    },
                    {
                        text = "Image Download",
                        sub_item_table = {
                            {
                                text = "Download images",
                                checked_func = function() 
                                    return self.download_images 
                                end,
                                callback = function()
                                    self.download_images = not self.download_images
                                    self:saveSettings()
                                end,
                            },
                            {
                                text = "Download covers",
                                checked_func = function()
                                    return self.download_covers
                                end,
                                callback = function()
                                    self.download_covers = not self.download_covers
                                    self:saveSettings()
                                end,
                            },
                            {
                                text = "Maximum file size MB",
                                keep_menu_open = true,
                                callback = function()
                                    self:showImageSizeDialog()
                                end,
                            },
                        }
                    },
                    {
                        text_func = function()
                            if self.max_articles_to_download == 0 then
                                return "Max articles per sync: Unlimited"
                            else
                                return string.format("Max articles per sync: %d", self.max_articles_to_download)
                            end
                        end,
                        keep_menu_open = true,
                        callback = function()
                            self:showMaxArticlesDialog()
                        end,
                    },
                    {
                        text = "Only sync articles tagged 'koreader'",
                        checked_func = function()
                            return self.sync_only_koreader_tag
                        end,
                        callback = function()
                            self.sync_only_koreader_tag = not self.sync_only_koreader_tag
                            self:saveSettings()
                        end,
                    },
                    {
                        text = "Include in sync",
                        sub_item_table_func = function()
                            return self:getExclusionMenuItems()
                        end,
                    },
                }
            },
            {
                text = "Version " .. self:getVersion(),
                enabled = false,
            },
        },
    }
end

-- ===============================================================================
-- READER SYNC FUNCTIONALITY 
-- ===============================================================================

function ReadwiseReader:getExclusionMenuItems()
    local menu_items = {}
    
    table.insert(menu_items, {
        text = "Sync documents of these types and tags:",
    })
    
    if #self.available_locations > 0 then
        table.insert(menu_items, {
            text = "--- Locations ---",
            enabled = false,
        })
        
        for _, location in ipairs(self.available_locations) do
            local display_location
            if location == "new" then
                display_location = "Inbox"
            else
                display_location = location:sub(1,1):upper() .. location:sub(2)
            end
            
            table.insert(menu_items, {
                text = display_location,
                checked_func = function()
                    -- Ticked means included. Storage stays exclusion-based, so a
                    -- location absent from excluded_locations is one we sync.
                    for _, excluded_location in ipairs(self.excluded_locations) do
                        if excluded_location == location then
                            return false
                        end
                    end
                    return true
                end,
                callback = function()
                    -- Toggle location exclusion
                    local found_index = nil
                    for i, excluded_location in ipairs(self.excluded_locations) do
                        if excluded_location == location then
                            found_index = i
                            break
                        end
                    end
                    
                    if found_index then
                        table.remove(self.excluded_locations, found_index)
                        logger.dbg("ReadwiseReader:toggleLocationExclusion: removed location from exclusion:", location)
                    else
                        table.insert(self.excluded_locations, location)
                        logger.dbg("ReadwiseReader:toggleLocationExclusion: added location to exclusion:", location)
                        self:deleteArticlesWithLocation(location)
                    end
                    
                    self:saveSettings()
                end,
            })
        end
    end
    
    local category_tags = {}
    local regular_tags = {}
    
    for _, tag in ipairs(self.available_tags) do
        local is_category = self:isDocumentCategory(tag)
        if is_category then
            table.insert(category_tags, tag)
        else
            table.insert(regular_tags, tag)
        end
    end
    
    if #category_tags > 0 then
        table.insert(menu_items, {
            text = "--- Types ---",
            enabled = false,
        })
        
        for _, tag in ipairs(category_tags) do
            local display_tag = tag:sub(1,1):upper() .. tag:sub(2)
            
            table.insert(menu_items, {
                text = display_tag,
                checked_func = function()
                    return not self:isTagExcluded(tag)
                end,
                callback = function()
                    self:toggleTagExclusion(tag)
                end,
            })
        end
    end
    
    if #regular_tags > 0 then
        table.insert(menu_items, {
            text = "--- Tags ---",
            enabled = false,
        })
        
        for _, tag in ipairs(regular_tags) do
            local display_tag = tag:sub(1,1):upper() .. tag:sub(2)
            
            table.insert(menu_items, {
                text = display_tag,
                checked_func = function()
                    return not self:isTagExcluded(tag)
                end,
                callback = function()
                    self:toggleTagExclusion(tag)
                end,
            })
        end
    end
    
    if #self.available_tags == 0 and #self.available_locations == 0 then
        table.insert(menu_items, {
            text = "No tags or locations found",
            enabled = false,
        })
        table.insert(menu_items, {
            text = "Sync articles first to discover options",
            enabled = false,
        })
    end
    
    return menu_items
end

function ReadwiseReader:toggleLocationExclusion(location)
    local found_index = nil
    for i, excluded_location in ipairs(self.excluded_locations) do
        if excluded_location == location then
            found_index = i
            break
        end
    end
    
    if found_index then
        table.remove(self.excluded_locations, found_index)
        logger.dbg("ReadwiseReader:toggleLocationExclusion: removed location from exclusion:", location)
    else
        table.insert(self.excluded_locations, location)
        logger.dbg("ReadwiseReader:toggleLocationExclusion: added location to exclusion:", location)
        self:deleteArticlesWithLocation(location)
    end
    
    self:saveSettings()
end

-- Unticking a location in "Include in sync" removes its downloads. Destructive enough
-- to ask, and rare enough that asking is not tedious. Confirmed on the user gesture
-- only; the sync path never prompts.
function ReadwiseReader:deleteArticlesWithLocation(location)
    local pending = self:countDocumentsWithLocation(location)
    if pending == 0 then
        return
    end

    UIManager:show(ConfirmBox:new{
        text = string.format("Remove %d downloaded article(s) in '%s' from this device?",
            pending, location),
        ok_text = "Remove",
        ok_callback = function()
            self:performDeleteArticlesWithLocation(location)
        end,
    })
end

function ReadwiseReader:performDeleteArticlesWithLocation(location)
    local deleted_count = 0
    
    self:forEachLocalDocument(function(doc_id, filepath)
        if self:documentHasLocation(doc_id, location) then
            logger.dbg("ReadwiseReader:deleteArticlesWithLocation: deleting", filepath, "with location", location)
            FileManager:deleteFile(filepath, true)
            deleted_count = deleted_count + 1
        end
    end)
    
    if deleted_count > 0 then
        UIManager:show(InfoMessage:new{
            text = string.format("Deleted %d articles from location '%s'", deleted_count, location)
        })
        
        if FileManager.instance then
            FileManager.instance:onRefresh()
        end
    end
end

function ReadwiseReader:countDocumentsWithLocation(location)
    local count = 0
    self:forEachLocalDocument(function(doc_id, _filepath)
        if self:documentHasLocation(doc_id, location) then
            count = count + 1
        end
    end)
    return count
end

function ReadwiseReader:documentHasLocation(doc_id, location)
    if self.document_locations and self.document_locations[doc_id] then
        return self.document_locations[doc_id] == location
    end
    return false
end

function ReadwiseReader:isTagExcluded(tag)
    for _, excluded_tag in ipairs(self.excluded_tags) do
        if excluded_tag == tag then
            return true
        end
    end
    return false
end

function ReadwiseReader:toggleTagExclusion(tag)
    local found_index = nil
    for i, excluded_tag in ipairs(self.excluded_tags) do
        if excluded_tag == tag then
            found_index = i
            break
        end
    end
    
    if found_index then
        table.remove(self.excluded_tags, found_index)
        logger.dbg("ReadwiseReader:toggleTagExclusion: removed tag from exclusion:", tag)
    else
        table.insert(self.excluded_tags, tag)
        logger.dbg("ReadwiseReader:toggleTagExclusion: added tag to exclusion:", tag)
        self:deleteArticlesWithTag(tag)
    end
    
    self:saveSettings()
end

function ReadwiseReader:deleteArticlesWithTag(tag)
    local deleted_count = 0
    
    self:forEachLocalDocument(function(doc_id, filepath)
        if self:documentHasTag(doc_id, tag) then
            logger.dbg("ReadwiseReader:deleteArticlesWithTag: deleting", filepath, "with tag", tag)
            FileManager:deleteFile(filepath, true)
            deleted_count = deleted_count + 1
        end
    end)
    
    if deleted_count > 0 then
        UIManager:show(InfoMessage:new{
            text = string.format("Deleted %d articles with tag '%s'", deleted_count, tag)
        })
        
        if FileManager.instance then
            FileManager.instance:onRefresh()
        end
    end
end

function ReadwiseReader:documentHasTag(doc_id, tag)
    if self.document_tags and self.document_tags[doc_id] then
        for _, doc_tag in ipairs(self.document_tags[doc_id]) do
            if doc_tag:lower() == tag:lower() then
                return true
            end
        end
    end
    return false
end

function ReadwiseReader:isDocumentCategory(tag)
    if self.document_categories and self.document_categories[tag] then
        return true
    end
    return false
end

function ReadwiseReader:updateDocumentCategories(documents)
    self.document_categories = {}
    
    for _, doc in ipairs(documents) do
        if doc.category and type(doc.category) == "string" and doc.category ~= "" then
            self.document_categories[doc.category] = true
            logger.dbg("ReadwiseReader:updateDocumentCategories: found category:", doc.category)
        end
    end
    
    local category_list = {}
    for category, _ in pairs(self.document_categories) do
        table.insert(category_list, category)
    end
    table.sort(category_list)
    
    if #category_list > 0 then
        logger.dbg("ReadwiseReader:updateDocumentCategories: discovered categories:", table.concat(category_list, ", "))
    else
        logger.dbg("ReadwiseReader:updateDocumentCategories: no categories found in documents")
    end
end

function ReadwiseReader:updateAvailableTags(documents)
    local new_tags = {}
    local tag_set = {}
    local new_locations = {}
    local location_set = {}
    
    self.document_tags = {}
    self.document_locations = {}
    
    logger.dbg("ReadwiseReader:updateAvailableTags: processing", #documents, "documents")
    
    self:updateDocumentCategories(documents)
    
    for _, doc in ipairs(documents) do
        logger.dbg("ReadwiseReader:updateAvailableTags: processing document", doc.id)
        
        self.document_tags[doc.id] = {}
        
        if doc.location then
            self.document_locations[doc.id] = doc.location
            
            if not location_set[doc.location] then
                location_set[doc.location] = true
                table.insert(new_locations, doc.location)
            end
        end
        
        if doc.category then
            local category_tag = doc.category
            logger.dbg("ReadwiseReader:updateAvailableTags: found category tag:", category_tag)
            
            table.insert(self.document_tags[doc.id], category_tag)
            
            if not tag_set[category_tag] then
                tag_set[category_tag] = true
                table.insert(new_tags, category_tag)
            end
        end
        
        -- Fixed tag processing - handle the actual API structure
        if doc.tags and type(doc.tags) == "table" then
            logger.dbg("ReadwiseReader:updateAvailableTags: found tags object for document", doc.id)
            
            -- Iterate through tag objects and extract the 'name' field
            for tag_id, tag_data in pairs(doc.tags) do
                if type(tag_data) == "table" and tag_data.name and type(tag_data.name) == "string" and tag_data.name ~= "" then
                    local tag_name = tag_data.name
                    logger.dbg("ReadwiseReader:updateAvailableTags: found tag:", tag_name, "with id:", tag_id)
                    
                    table.insert(self.document_tags[doc.id], tag_name)
                    
                    if not tag_set[tag_name] then
                        tag_set[tag_name] = true
                        table.insert(new_tags, tag_name)
                    end
                end
            end
        else
            logger.dbg("ReadwiseReader:updateAvailableTags: no tags found for document", doc.id)
        end
        
        logger.dbg("ReadwiseReader:updateAvailableTags: document", doc.id, "has", #self.document_tags[doc.id], "tags:", table.concat(self.document_tags[doc.id], ", "))
    end
    
    table.sort(new_tags, function(a, b)
        local a_is_category = self:isDocumentCategory(a)
        local b_is_category = self:isDocumentCategory(b)
        
        if a_is_category and not b_is_category then
            return true
        elseif not a_is_category and b_is_category then
            return false
        else
            return a < b
        end
    end)
    
    table.sort(new_locations)
    
    self.available_tags = new_tags
    self.available_locations = new_locations
    
    logger.dbg("ReadwiseReader:updateAvailableTags: total available tags:", #self.available_tags)
    logger.dbg("ReadwiseReader:updateAvailableTags: total available locations:", #self.available_locations)
    if #self.available_tags > 0 then
        logger.dbg("ReadwiseReader:updateAvailableTags: tags found:", table.concat(self.available_tags, ", "))
    else
        logger.warn("ReadwiseReader:updateAvailableTags: no tags found in any documents")
    end
    if #self.available_locations > 0 then
        logger.dbg("ReadwiseReader:updateAvailableTags: locations found:", table.concat(self.available_locations, ", "))
    end
end

-- Excluded types and tags are matched against the document's own tags, as
-- the current sync received them, ignoring case (library/tag_filter.lua).
-- They used to be matched against the tags saved at the previous sync, so a
-- new article with an excluded tag was downloaded once and removed a sync
-- later.
function ReadwiseReader:shouldSkipDocument(document)
    local location = document.location or (self.document_locations and self.document_locations[document.id])
    if location then
        for _, excluded_location in ipairs(self.excluded_locations) do
            if location == excluded_location then
                logger.dbg("ReadwiseReader:shouldSkipDocument: skipping document", document.id, "due to excluded location:", excluded_location)
                return true
            end
        end
    end

    local match = TagFilter.excludedBy(document, self.excluded_tags,
        self.document_tags and self.document_tags[document.id])
    if match then
        logger.dbg("ReadwiseReader:shouldSkipDocument: skipping document", document.id, "due to excluded tag:", match)
        return true
    end
    return false
end

function ReadwiseReader:validateSettings()
    local function isEmpty(s)
        return s == nil or s == ""
    end

    local token_empty = isEmpty(self.access_token)
    local directory_empty = isEmpty(self.article_directory or self.directory)
    
    if token_empty or directory_empty then
        UIManager:show(MultiConfirmBox:new{
            text = "Please configure your Readwise Reader access token and download folder.",
            choice1_text_func = function()
                if token_empty then
                    return "Token (★)"
                else
                    return "Token"
                end
            end,
            choice1_callback = function() 
                self:editSettings() 
            end,
            choice2_text_func = function()
                if directory_empty then
                    return "Folder (★)"
                else
                    return "Folder"
                end
            end,
            choice2_callback = function() 
                self:setDownloadDirectory("article")
            end,
        })
        return false
    end

    for _, directory in ipairs(self:getAllDocumentDirectories()) do
        if lfs.attributes(directory, "mode") ~= "directory" then
            util.makePath(directory)
            if lfs.attributes(directory, "mode") ~= "directory" then
                UIManager:show(InfoMessage:new{
                    text = "Could not create the download directory:\n" .. directory
                })
                return false
            end
        end
    end

    -- Keep old callers that use self.directory on the article path.
    self.article_directory = Paths.getArticleDirectory(self:getDirectorySettings())
    self.directory = self.article_directory
    if self.book_directory then
        self.book_directory = Paths.getBookDirectory(self:getDirectorySettings())
    end
    self:saveSettings()

    return true
end

function ReadwiseReader:editSettings()
    self.settings_dialog = InputDialog:new {
        title = "Readwise Reader settings",
        input = self.access_token or "",
        input_hint = "Access Token",
        description = "Enter your Readwise Reader access token.\nYou can get it from: https://readwise.io/access_token",
        buttons = {
            {
                {
                    text = "Cancel",
                    id = "close",
                    callback = function()
                        UIManager:close(self.settings_dialog)
                    end
                },
                {
                    text = "Save",
                    callback = function()
                        self.access_token = self.settings_dialog:getInputText()
                        self:saveSettings()
                        UIManager:close(self.settings_dialog)
                    end
                },
            },
        },
    }
    UIManager:show(self.settings_dialog)
    self.settings_dialog:onShowKeyboard()
end

function ReadwiseReader:setDownloadDirectory(kind, touchmenu_instance)
    -- Compatibility for third-party callers which used the old one-argument API.
    if type(kind) ~= "string" then
        touchmenu_instance = kind
        kind = "article"
    end
    require("ui/downloadmgr"):new{
        onConfirm = function(path)
            if kind == "book" then
                self.book_directory = path
            else
                self.article_directory = path
                self.directory = path
            end
            self:saveSettings()
            if touchmenu_instance then
                touchmenu_instance:updateItems()
            end
        end,
    }:chooseDir()
end

function ReadwiseReader:showImageSizeDialog()
    local SpinWidget = require("ui/widget/spinwidget")
    local UIManager = require("ui/uimanager")
    
    local spin = SpinWidget:new{
        value = self.max_image_size_mb,
        value_min = 1,
        value_max = 50,
        value_step = 1,
        value_hold_step = 5,
        title_text = "Maximum Image Size (MB)",
        ok_text = _("Save"),
        callback = function(spin_widget)
            self.max_image_size_mb = spin_widget.value
            self:saveSettings()
        end,
    }
    UIManager:show(spin)
end

function ReadwiseReader:showMaxArticlesDialog()
    local SpinWidget = require("ui/widget/spinwidget")
    local UIManager = require("ui/uimanager")

    local spin = SpinWidget:new{
        value = self.max_articles_to_download,
        value_min = 0,
        value_max = 500,
        value_step = 5,
        value_hold_step = 25,
        title_text = "Max Articles Per Sync",
        info_text = "0 = unlimited\n\nDownloads first X articles from API.\nExisting local articles are skipped first.",
        ok_text = _("Save"),
        callback = function(spin_widget)
            self.max_articles_to_download = spin_widget.value
            self:saveSettings()
        end,
    }
    UIManager:show(spin)
end

-- `base_url` defaults to the Reader v3 endpoint; api/highlights_read.lua's
-- adapter passes HIGHLIGHTS_API_ENDPOINT to reuse this same retry/rate-limit/
-- error-handling path against the v2 highlights API instead.
function ReadwiseReader:callAPI(method, endpoint, body, quiet, base_url)
    quiet = quiet or false
    local headers = {
        ["Authorization"] = "Token " .. self.access_token,
        ["Content-Type"] = "application/json",
    }

    local sink = {}
    local request = {
        url = (base_url or API_ENDPOINT) .. endpoint,
        method = method,
        headers = headers,
    }

    -- kept in scope so every attempt can rebuild the single-use source
    local json_body
    if body then
        json_body = JSON.encode(body)
        request.headers["Content-Length"] = tostring(#json_body)
    end

    logger.dbg("ReadwiseReader:callAPI:", method, endpoint)

    -- Fast requests run while a book is open (open, close, sleep): one try,
    -- short timeouts and no rate-limit waits, so a bad connection costs the
    -- reader a few seconds at most. Sync and menu actions keep the patient path.
    local fast = self.fast_requests
    local max_attempts = fast and 1 or 3
    local code, resp_headers, status
    local bucket

    for attempt = 1, max_attempts do
        sink = {}
        request.sink = ltn12.sink.table(sink)
        if body then
            request.source = ltn12.source.string(json_body)
        end

        if fast then
            socketutil:set_timeout(3, 6)
            RateLimit.record(RateLimit.bucket(method, request.url))
        else
            bucket = self:awaitRateLimit(method, request.url)
            socketutil:set_timeout(10, 60)
        end
        local started = RateLimit.clock()
        code, resp_headers, status = socket.skip(1, http.request(request))
        socketutil:reset_timeout()
        logSlowRequest(method, request.url, started)
        -- In the background export, KOReader gets a turn after every request.
        BackgroundJob.wait(0)

        if attempt == max_attempts then break end

        if resp_headers == nil then
            -- network layer: only the Kindle TLS "wantread" error is worth retrying
            if not tostring(status or code or ""):match("wantread") then break end
            logger.dbg("ReadwiseReader:callAPI: wantread error, attempt", attempt, "of", max_attempts)
            BackgroundJob.wait(2, socket.sleep)
        elseif code == 429 then
            self:handleRetryAfter(code, resp_headers, bucket)  -- waits for Retry-After
        else
            break
        end
    end

    if resp_headers == nil then
        logger.err("ReadwiseReader:callAPI: network error", status or code)
        if not quiet then
            UIManager:show(InfoMessage:new{ text = "Network error connecting to Readwise Reader." })
        end
        return nil, "network_error"
    end
    
    if code == 200 or code == 201 or code == 204 then
        local content = table.concat(sink)
        if content ~= "" then
            local ok, result = pcall(JSON.decode, content)
            if ok then
                result = stripJsonNulls(result)
            end
            if ok and result ~= nil then
                return result
            else
                logger.err("ReadwiseReader:callAPI: invalid JSON response")
                return nil, "json_error"
            end
        else
            return true
        end
    else
        logger.err("ReadwiseReader:callAPI: HTTP error", code, status)
        if not quiet then
            UIManager:show(InfoMessage:new{ 
                text = string.format("Error connecting to Readwise Reader: %s", code) 
            })
        end
        return nil, "http_error", code
    end
end

-- ===============================================================================
-- SAVE LINK TO READWISE READER "LATER"
-- ===============================================================================
-- Entry point for the "Save to Readwise Later" button added to KOReader's
-- external-link dialog (see registerExternalLinkAction). Sends immediately
-- when online; otherwise queues the URL locally. Queued links are retried
-- quietly the next time the network reconnects (onNetworkConnected) or a
-- sync runs, and can also be retried manually from Advanced sync.

function ReadwiseReader:queueLinkSave(url)
    for _, item in ipairs(self.pending_link_saves) do
        if item.url == url then
            return false
        end
    end
    table.insert(self.pending_link_saves, { url = url, queued_at = os.time() })
    self:saveSettings()
    return true
end

-- v3 /save/ returns 201 (created) or 200 (document already existed).
function ReadwiseReader:sendLinkToReader(url)
    local result = self:callAPI("POST", "/save/", { url = url, location = "later" }, true)
    return result ~= nil
end

function ReadwiseReader:saveLinkToReadwiseLater(url)
    if type(url) ~= "string" or url == "" then
        return
    end
    if type(self.access_token) ~= "string" or self.access_token == "" then
        UIManager:show(InfoMessage:new{
            text = "Configure your Readwise access token first (Readwise Reader → Settings).",
            timeout = 4,
        })
        return
    end

    -- isOnline() only checks current status; it never prompts to connect,
    -- which matters for a quick reading-flow action like this one.
    if not NetworkMgr:isOnline() then
        self:queueLinkSave(url)
        UIManager:show(InfoMessage:new{
            text = "No connection - queued to send to Readwise Later.",
            timeout = 3,
        })
        return
    end

    if self:sendLinkToReader(url) then
        UIManager:show(InfoMessage:new{ text = "Saved to Readwise Later.", timeout = 2 })
    else
        self:queueLinkSave(url)
        UIManager:show(InfoMessage:new{
            text = "Couldn't reach Readwise - queued to retry later.",
            timeout = 3,
        })
    end
end

-- announce=false is used for the automatic triggers (reconnect, sync) so a
-- quiet retry does not interrupt reading; the manual "Advanced sync" action
-- passes true so the user gets a result either way.
function ReadwiseReader:flushPendingLinkSaves(announce)
    if #self.pending_link_saves == 0 then
        if announce then
            UIManager:show(InfoMessage:new{ text = "No queued links to send.", timeout = 3 })
        end
        return
    end
    if type(self.access_token) ~= "string" or self.access_token == "" then
        return
    end
    if not NetworkMgr:isOnline() then
        if announce then
            UIManager:show(InfoMessage:new{ text = "Still offline - queued links will send later.", timeout = 3 })
        end
        return
    end

    local remaining = {}
    local sent = 0
    for _, item in ipairs(self.pending_link_saves) do
        if self:sendLinkToReader(item.url) then
            sent = sent + 1
        else
            table.insert(remaining, item)
        end
    end
    self.pending_link_saves = remaining
    self:saveSettings()

    if announce then
        if sent > 0 and #remaining == 0 then
            UIManager:show(InfoMessage:new{
                text = string.format("Sent %d queued link(s) to Readwise Later.", sent),
                timeout = 3,
            })
        elseif sent > 0 then
            UIManager:show(InfoMessage:new{
                text = string.format("Sent %d queued link(s); %d still queued.", sent, #remaining),
                timeout = 3,
            })
        else
            UIManager:show(InfoMessage:new{ text = "Could not send queued links yet.", timeout = 3 })
        end
    end
end

-- KOReader broadcasts this to every live widget when the network comes back,
-- so a link queued while offline is retried without the user having to do
-- anything.
function ReadwiseReader:onNetworkConnected()
    if self.books_sync_enabled and self.books_uploads and next(self.books_uploads) then
        self:scheduleUploadLinkCheck(8, 3)
    end
    UIManager:scheduleIn(1, function() self:retryReaderWork() end)
    UIManager:scheduleIn(8, function() self:retryReaderWork(true) end)
    if self.pending_link_saves and #self.pending_link_saves > 0 then
        self:flushPendingLinkSaves(false)
    end
    if self.pending_tag_updates and #self.pending_tag_updates > 0 then
        self:flushPendingTagUpdates(false)
    end
    if self.pending_note_updates and #self.pending_note_updates > 0 then
        self:flushPendingNoteUpdates(false)
    end
end

-- ===============================================================================
-- TAG EDITS
-- ===============================================================================

-- The Reader document behind a local file, for tag and note actions: a
-- downloaded article (Reader id in the filename) or a linked local book.
-- Cheap (filename and link lookup only), because it runs every time a file is
-- held in the library and every time Writer Deck builds its menu.
function ReadwiseReader:getReaderTarget(filepath)
    if type(filepath) ~= "string" or filepath == "" then
        return nil
    end
    local doc_id = self:getDocumentIdFromPath(filepath)
    if doc_id then
        local _dir, filename = util.splitFilePathName(filepath)
        local title = filename:match("^(.*) %[rw%-[%w]+%]%.[^%.]+$") or filename:match("%] (.*)%.[^%.]+$") or filename
        return { id = doc_id, title = title, filepath = filepath, is_book = self:isBookFile(doc_id, filepath) }
    end
    local link = self:getLocalBookLink(filepath)
    if link then
        return { id = link.id, title = link.title, filepath = filepath, is_book = self:isBookFile(link.id, filepath) }
    end
    return nil
end

-- For Writer Deck and the menu: the open document's Reader target, or nil.
function ReadwiseReader:readerNoteTarget()
    local document = self.ui and self.ui.document
    return document and self:getReaderTarget(document.file) or nil
end

-- Tag picker for any Reader target. The browser's flow fetches the current
-- tags first and falls back to the ones saved at the last sync when offline.
function ReadwiseReader:editReaderTags(target)
    if not target then
        return
    end
    local tags = {}
    for _, tag in ipairs(self.document_tags[target.id] or {}) do
        if not self:isDocumentCategory(tag) then
            table.insert(tags, tag)
        end
    end
    self.browser:editTags({ id = target.id, title = target.title, tags = tags }, nil)
end

-- READER NOTE ------------------------------------------------------------------

function ReadwiseReader:findQueuedNote(doc_id)
    for index, item in ipairs(self.pending_note_updates) do
        if item.id == doc_id then
            return item, index
        end
    end
    return nil
end

function ReadwiseReader:dropQueuedNote(doc_id)
    local _, index = self:findQueuedNote(doc_id)
    if index then
        table.remove(self.pending_note_updates, index)
    end
end

-- A later edit replaces a queued one but keeps the note it started from, so
-- the eventual send still knows what Reader had then.
function ReadwiseReader:queueNoteUpdate(target, base, text)
    local item = self:findQueuedNote(target.id)
    if item then
        item.text = text
    else
        table.insert(self.pending_note_updates, {
            id = target.id, title = target.title, base = base, text = text, queued_at = os.time(),
        })
    end
    self:saveSettings()
end

-- Opens text in Writer Deck's editor when that plugin offers one, otherwise
-- in KOReader's full-screen text box. on_save(text) runs once, on save.
function ReadwiseReader:openNoteEditor(title, text, on_save)
    local writer_deck = self.ui and self.ui.writer_deck
    if writer_deck and type(writer_deck.openExternal) == "function" then
        local ok, err = pcall(writer_deck.openExternal, writer_deck, {
            title = title,
            text = text,
            on_save = on_save,
        })
        if ok then
            return
        end
        logger.warn("ReadwiseReader:openNoteEditor: Writer Deck failed, using the built-in editor", err)
    end
    local dialog
    dialog = InputDialog:new{
        title = title,
        input = text,
        fullscreen = true,
        condensed = true,
        allow_newline = true,
        cursor_at_end = true,
        add_nav_bar = true,
        buttons = {{
            {
                text = _("Cancel"),
                id = "close",
                callback = function() UIManager:close(dialog) end,
            },
            {
                text = _("Save"),
                callback = function()
                    local edited = dialog:getInputText()
                    UIManager:close(dialog)
                    on_save(edited)
                end,
            },
        }},
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

-- Edit the Reader note of a target. Online, the note is read fresh; offline,
-- the copy from the last sync is used, or, with none, the edit starts empty
-- and is added to the end of the note. A queued offline edit is picked up
-- where it was left. extra (a quote from Writer Deck) is added to the end.
function ReadwiseReader:editReaderNote(target, extra)
    if not target then
        return
    end
    if not self:hasAccessToken() then
        UIManager:show(InfoMessage:new{ text = _("Configure your Readwise access token first."), timeout = 3 })
        return
    end

    local base, text
    local queued = self:findQueuedNote(target.id)
    if queued then
        base, text = queued.base, queued.text
    else
        local document
        if NetworkMgr:isOnline() then
            self:showProgress(_("Loading Reader note…"))
            local ok, result = pcall(function()
                return self:withFastRequests(function()
                    return self.reader_api:getDocument(target.id, false)
                end)
            end)
            self:hideProgress()
            document = ok and result or nil
        end
        if document then
            base = document.notes or ""
            self.document_notes[target.id] = base
            self:saveSettings()
        elseif self.document_notes[target.id] ~= nil then
            base = self.document_notes[target.id]
            UIManager:show(InfoMessage:new{
                text = _("Offline: editing the note saved at the last sync. Your changes will be sent later."),
                timeout = 3,
            })
        else
            UIManager:show(InfoMessage:new{
                text = _("Offline: what you write will be added to the end of the Reader note when it is sent."),
                timeout = 4,
            })
        end
        text = base or ""
    end
    if type(extra) == "string" and extra ~= "" then
        text = ReaderNote.append(text, extra)
    end

    self:openNoteEditor(_("Reader note · ") .. (target.title or ""), text, function(edited)
        UIManager:nextTick(function()
            self:saveReaderNote(target, base, edited)
        end)
    end)
end

function ReadwiseReader:sendReaderNote(target, text)
    self:showProgress(_("Saving Reader note…"))
    local sent, err, status = self.reader_api:updateNotes(target.id, text)
    self:hideProgress()
    if sent then
        self:dropQueuedNote(target.id)
        self.document_notes[target.id] = text
        self:saveSettings()
        UIManager:show(InfoMessage:new{ text = _("Reader note saved."), timeout = 2 })
        return true
    end
    if ReaderAPI.isRetryable(err, status) then
        return false, "retry"
    end
    UIManager:show(InfoMessage:new{
        text = (status == 401 or status == 403) and _("Reader authentication failed. Check your Readwise access token.")
            or _("Could not save the Reader note."),
        timeout = 4,
    })
    return false, "failed"
end

-- Save an edit. Reader is read first: unchanged since the edit began, the
-- edit replaces the note; changed meanwhile, the user chooses. Offline (or
-- on a retryable failure) the edit is queued.
function ReadwiseReader:saveReaderNote(target, base, edited)
    local function queue()
        self:queueNoteUpdate(target, base, edited)
        UIManager:show(InfoMessage:new{
            text = _("Couldn't reach Readwise. The note is saved here and will be sent at the next sync."),
            timeout = 4,
        })
    end
    if base ~= nil and edited == base and not self:findQueuedNote(target.id) then
        return
    end
    if not NetworkMgr:isOnline() then
        queue()
        return
    end

    self:showProgress(_("Saving Reader note…"))
    local remote, err, status = self.reader_api:getDocument(target.id, false)
    self:hideProgress()
    if not remote then
        if ReaderAPI.isRetryable(err, status) then
            queue()
        else
            UIManager:show(InfoMessage:new{ text = _("Could not load the Reader document to save its note."), timeout = 4 })
        end
        return
    end

    local function send(text)
        local _sent, why = self:sendReaderNote(target, text)
        if why == "retry" then
            queue()
        end
    end

    local result = ReaderNote.resolve(base, remote.notes, edited)
    if result.action == "none" then
        self:dropQueuedNote(target.id)
        self.document_notes[target.id] = remote.notes or ""
        self:saveSettings()
        return
    end
    if result.action == "send" then
        send(result.text)
        return
    end

    local dialog
    dialog = ButtonDialog:new{
        title = _("The Reader note changed while you were editing it."),
        title_align = "center",
        buttons = {
            {{ text = _("Add mine to the end"), callback = function()
                UIManager:close(dialog)
                send(result.merged)
            end }},
            {{ text = _("Replace with mine"), callback = function()
                UIManager:close(dialog)
                send(edited)
            end }},
            {{ text = _("Keep Reader's"), callback = function()
                UIManager:close(dialog)
                self:dropQueuedNote(target.id)
                self.document_notes[target.id] = remote.notes or ""
                self:saveSettings()
            end }},
        },
    }
    UIManager:show(dialog)
end

-- Sends queued offline note edits. Nobody is asked here: if Reader changed
-- meanwhile, both versions are kept (ReaderNote.merge).
function ReadwiseReader:flushPendingNoteUpdates(announce)
    if #self.pending_note_updates == 0 then
        if announce then
            UIManager:show(InfoMessage:new{ text = _("No queued note changes to send."), timeout = 3 })
        end
        return
    end
    if not self:hasAccessToken() or not NetworkMgr:isOnline() then
        if announce then
            UIManager:show(InfoMessage:new{ text = _("Still offline - queued note changes will send later."), timeout = 3 })
        end
        return
    end
    local remaining, sent = {}, 0
    for _, item in ipairs(self.pending_note_updates) do
        local remote, err, status = self.reader_api:getDocument(item.id, false)
        local keep = false
        if remote then
            local result = ReaderNote.resolve(item.base, remote.notes, item.text)
            local text = result.action == "send" and result.text or result.merged
            if text then
                local ok, update_err, update_status = self.reader_api:updateNotes(item.id, text)
                if ok then
                    sent = sent + 1
                    self.document_notes[item.id] = text
                else
                    keep = ReaderAPI.isRetryable(update_err, update_status)
                end
            else
                self.document_notes[item.id] = remote.notes or ""
            end
        else
            keep = ReaderAPI.isRetryable(err, status)
        end
        if keep then
            table.insert(remaining, item)
        elseif not remote then
            logger.warn("ReadwiseReader:flushPendingNoteUpdates: dropping note for", item.id, err, status)
        end
    end
    self.pending_note_updates = remaining
    self:saveSettings()
    if announce then
        UIManager:show(InfoMessage:new{
            text = #remaining == 0 and string.format(_("Sent %d queued note change(s)."), sent)
                or string.format(_("Sent %d queued note change(s); %d still queued."), sent, #remaining),
            timeout = 3,
        })
    end
end

-- Keeps the note of every downloaded article and linked book from the sync
-- list, so it can be edited offline. Linked books are usually not in the
-- list, so their last known note is kept.
function ReadwiseReader:cacheDocumentNotes(documents)
    local local_ids = {}
    self:forEachLocalDocument(function(doc_id)
        local_ids[doc_id] = true
    end)
    local cache = {}
    for filepath in pairs(self.local_book_links or {}) do
        local link = self:getLocalBookLink(filepath)
        if link and self.document_notes[link.id] ~= nil then
            cache[link.id] = self.document_notes[link.id]
        end
    end
    for _, doc in ipairs(documents) do
        if doc.id and local_ids[doc.id] then
            cache[doc.id] = type(doc.notes) == "string" and doc.notes or ""
        end
    end
    self.document_notes = cache
end

-- Tag names for the picker when Reader's tag list can't be fetched: the tags
-- seen on documents during sync, minus the category pseudo-tags.
function ReadwiseReader:getKnownTagNames()
    local names = {}
    for _, tag in ipairs(self.available_tags or {}) do
        if not self:isDocumentCategory(tag) then
            table.insert(names, tag)
        end
    end
    return names
end

-- Keeps the local tag map (used for filters and file keywords) and, when the
-- article is on this device, its Book Info keywords in step with Reader.
function ReadwiseReader:applyTagsLocally(document, tags)
    if type(document) ~= "table" or type(document.id) ~= "string" then
        return
    end
    local combined = {}
    if type(document.category) == "string" and document.category ~= "" then
        table.insert(combined, document.category)
    end
    for _, tag in ipairs(tags or {}) do
        table.insert(combined, tag)
    end
    self.document_tags[document.id] = combined
    local filepath = self:findLocalDocumentByReadwiseId(document.id)
    if filepath then
        self:setDocumentMetadata(filepath, document)
    end
    self:saveSettings()
end

function ReadwiseReader:queueTagUpdate(document_id, add, remove)
    local change = { add = add or {}, remove = remove or {} }
    for _, item in ipairs(self.pending_tag_updates) do
        if item.id == document_id then
            local merged = ReaderAPI.mergeTagDiffs(item, change)
            item.add, item.remove = merged.add, merged.remove
            self:saveSettings()
            return
        end
    end
    table.insert(self.pending_tag_updates, {
        id = document_id, add = change.add, remove = change.remove, queued_at = os.time(),
    })
    self:saveSettings()
end

-- announce=false for the automatic triggers (reconnect, sync), like
-- flushPendingLinkSaves. A retryable failure keeps the entry for next time; a
-- permanent one (document deleted, bad token) drops it so it cannot block the
-- queue forever.
function ReadwiseReader:flushPendingTagUpdates(announce)
    if #self.pending_tag_updates == 0 then
        if announce then
            UIManager:show(InfoMessage:new{ text = "No queued tag changes to send.", timeout = 3 })
        end
        return
    end
    if type(self.access_token) ~= "string" or self.access_token == "" then
        return
    end
    if not NetworkMgr:isOnline() then
        if announce then
            UIManager:show(InfoMessage:new{ text = "Still offline - queued tag changes will send later.", timeout = 3 })
        end
        return
    end

    local remaining, sent, dropped = {}, 0, 0
    for _, item in ipairs(self.pending_tag_updates) do
        local document, err, status = self.reader_api:applyTagChange(item.id, item.add, item.remove)
        if document then
            sent = sent + 1
            self:applyTagsLocally(document, document.tags or {})
        elseif ReaderAPI.isRetryable(err, status) then
            table.insert(remaining, item)
        else
            dropped = dropped + 1
            logger.warn("ReadwiseReader:flushPendingTagUpdates: dropping change for", item.id, err, status)
        end
    end
    self.pending_tag_updates = remaining
    self:saveSettings()

    if announce then
        local text
        if sent > 0 and #remaining == 0 then
            text = string.format("Sent %d queued tag change(s).", sent)
        elseif sent > 0 then
            text = string.format("Sent %d queued tag change(s); %d still queued.", sent, #remaining)
        elseif dropped > 0 then
            text = string.format("%d queued tag change(s) could not be applied and were discarded.", dropped)
        else
            text = "Could not send queued tag changes yet."
        end
        UIManager:show(InfoMessage:new{ text = text, timeout = 3 })
    end
end

-- Returns the documents to sync and, separately, the ones Reader reports as
-- finished (reading_progress 1). Finished ones are never downloaded and don't
-- count toward the per-sync limit, but a copy already on the device is kept:
-- finishing an article is not the same as archiving it.
function ReadwiseReader:getDocumentList()
    local documents = {}
    local finished_documents = {}
    local next_cursor = nil
    -- Shared across locations: once the cap is hit, later locations must not
    -- add another article each before noticing.
    local limit_reached = false

    local locations = {"new", "later", "shortlist"}
    
    for _, location in ipairs(locations) do
        -- Check if this location is excluded before fetching
        local skip_location = false
        for _, excluded_location in ipairs(self.excluded_locations) do
            if excluded_location == location then
                skip_location = true
                break
            end
        end
        
        if skip_location then
            logger.dbg("ReadwiseReader:getDocumentList: skipping excluded location:", location)
        else
            logger.dbg("ReadwiseReader:getDocumentList: fetching documents from location:", location)
            next_cursor = nil
            local page_count = 0

            repeat
                page_count = page_count + 1

                -- Update progress message with location and count
                local location_display = location == "new" and "Inbox" or (location:sub(1,1):upper() .. location:sub(2))
                self:showProgress(string.format("Getting %s articles (%d kept)…", location_display, #documents))

                -- Metadata only: content is fetched per document, and only for
                -- the ones actually downloaded (downloadDocument). Asking for
                -- HTML here would pull every listed document's full text,
                -- whole books included, on every sync.
                local endpoint = "/list/?location=" .. location .. "&withHtmlContent=false&withTags=true"
                if self.sync_only_koreader_tag then
                    endpoint = endpoint .. "&tag=koreader"
                end
                if next_cursor and type(next_cursor) == "string" and next_cursor ~= "" then
                    endpoint = endpoint .. "&pageCursor=" .. next_cursor
                end
                
                local result, err = self:callAPI("GET", endpoint)
                
                if not result then
                    logger.err("ReadwiseReader:getDocumentList: error getting document list for location", location, ":", err)
                    return nil
                end
                
                if result.results then
                    for _, doc in ipairs(result.results) do
                        -- stripJsonNulls turns a JSON null into nil, so an absent
                        -- reading_progress must not reach a numeric comparison.
                        -- Treat a missing value as unread rather than dropping the
                        -- document.
                        local progress = tonumber(doc.reading_progress)
                        if progress and progress >= 1 then
                            if not self:shouldSkipDocument(doc) then
                                table.insert(finished_documents, doc)
                            end
                        else
                            -- Apply tag/location filtering during collection
                            if not self:shouldSkipDocument(doc) then
                                table.insert(documents, doc)

                                -- Check if limit reached
                                if self.max_articles_to_download > 0 and
                                   #documents >= self.max_articles_to_download then
                                    limit_reached = true
                                    break
                                end
                            end
                        end
                    end
                end
                
                if result.nextPageCursor and type(result.nextPageCursor) == "string" and result.nextPageCursor ~= "" then
                    next_cursor = result.nextPageCursor
                else
                    next_cursor = nil
                end

                logger.dbg("ReadwiseReader:getDocumentList: processed page", page_count, "for location", location, ", next_cursor:", next_cursor)
            until not next_cursor or limit_reached
        end
        if limit_reached then
            break
        end
    end

    logger.dbg("ReadwiseReader:getDocumentList: total documents retrieved:", #documents,
        "finished:", #finished_documents)
    return documents, finished_documents
end

function ReadwiseReader:getArchivedDocuments(since_date)
    local documents = {}
    local next_cursor = nil
    
    repeat
        local endpoint = "/list/?location=archive"
        if since_date then
            endpoint = endpoint .. "&updatedAfter=" .. since_date
        end
        if next_cursor and type(next_cursor) == "string" and next_cursor ~= "" then
            endpoint = endpoint .. "&pageCursor=" .. next_cursor
        end
        
        local result, err = self:callAPI("GET", endpoint)
        
        if not result then
            logger.err("ReadwiseReader:getArchivedDocuments: error getting archived document list:", err)
            return nil
        end
        
        if result.results then
            for _, doc in ipairs(result.results) do
                table.insert(documents, doc)
            end
        end
        
        if result.nextPageCursor and type(result.nextPageCursor) == "string" and result.nextPageCursor ~= "" then
            next_cursor = result.nextPageCursor
        else
            next_cursor = nil
        end
        
        logger.dbg("ReadwiseReader:getArchivedDocuments: processed page, next_cursor:", next_cursor)
    until not next_cursor
    
    return documents
end

function ReadwiseReader:forEachLocalDocument(callback)
    for _, directory in ipairs(self:getAllDocumentDirectories()) do
        if lfs.attributes(directory, "mode") == "directory" then
            for entry in lfs.dir(directory) do
                if Paths.isDocumentFile(entry) then
                    local filepath = directory .. entry
                    if lfs.attributes(filepath, "mode") == "file" then
                        local doc_id = self:getDocumentIdFromPath(filepath)
                        if doc_id then
                            local result = callback(doc_id, filepath)
                            if result ~= nil then
                                return result
                            end
                        end
                    end
                end
            end
        end
    end
end

-- The local copy of a Reader document, or nil. If an HTML copy and an EPUB
-- are both present (briefly, while one replaces the other), the EPUB wins.
function ReadwiseReader:findLocalDocumentByReadwiseId(readwise_id)
    local found
    self:forEachLocalDocument(function(doc_id, filepath)
        if doc_id == readwise_id then
            found = Paths.preferredDocumentPath(found, filepath)
        end
    end)
    return found
end

-- Reader id -> local path for every downloaded document, in one scan.
function ReadwiseReader:getLocalDocumentPaths(include_links)
    local paths = {}
    self:forEachLocalDocument(function(doc_id, filepath)
        paths[doc_id] = Paths.preferredDocumentPath(paths[doc_id], filepath)
    end)
    if include_links then
        for filepath, link in pairs(self.local_book_links or {}) do
            if not paths[link.id] and lfs.attributes(filepath, "mode") == "file" then
                paths[link.id] = filepath
            end
        end
    end
    return paths
end

-- Which local files belong to documents archived on Readwise since the last sync.
-- Split out from the delete so a caller can show an exact count before destroying
-- anything. Returns {} when there is nothing to do, nil when the server was unreachable.
function ReadwiseReader:collectArchivedForCleanup()
    if not self.last_sync_time then
        logger.dbg("ReadwiseReader:collectArchivedForCleanup: no previous sync time, skipping cleanup")
        return {}
    end

    self:showProgress("Checking for archived articles…")

    local archived_docs = self:getArchivedDocuments(self.last_sync_time)

    if not archived_docs then
        logger.err("ReadwiseReader:collectArchivedForCleanup: failed to get archived documents")
        return nil
    end

    local targets = {}
    for _, doc in ipairs(archived_docs) do
        local local_filepath = self:findLocalDocumentByReadwiseId(doc.id)
        if local_filepath and not self:keepsOnDevice(doc.id, local_filepath) then
            table.insert(targets, { id = doc.id, filepath = local_filepath })
        end
    end

    return targets
end

function ReadwiseReader:deleteArchivedDocuments(targets)
    -- Initialize collection tracking if not already done
    if not self.modified_collections then
        self:initCollectionTracking()
    end

    local deleted_count = 0
    for _, target in ipairs(targets) do
        if self:highlightsSafeToRemove(target.filepath) then
            logger.dbg("ReadwiseReader:deleteArchivedDocuments: deleting locally archived document", target.id, target.filepath)
            self:removeFromAllCollections(target.filepath)
            -- Save collections immediately before deleting file to prevent orphaned references
            self:saveCollections()
            FileManager:deleteFile(target.filepath, true)
            -- Remove metadata for archived documents
            self:removeAuthorMetadata(target.id)
            self:removeSourceUrlMetadata(target.id)
            self:removeReaderMetadata(target.id)
            deleted_count = deleted_count + 1
        end
    end

    logger.dbg("ReadwiseReader:deleteArchivedDocuments: deleted", deleted_count, "locally archived documents")
    return deleted_count
end

function ReadwiseReader:cleanupArchivedDocuments()
    local targets = self:collectArchivedForCleanup()
    if not targets then
        return 0
    end
    return self:deleteArchivedDocuments(targets)
end

function ReadwiseReader:hasLocalHighlights(filepath)
    if not DocSettings:hasSidecarFile(filepath) then
        return false
    end
    local doc_settings = DocSettings:open(filepath)
    for _, key in ipairs({ "annotations", "highlight", "bookmarks" }) do
        local value = doc_settings:readSetting(key)
        if type(value) == "table" and next(value) ~= nil then
            return true
        end
    end
    return false
end

-- Deleting a file deletes its sidecar, and with it any highlight not yet in
-- Readwise. When highlights are exported at sync, a file with highlights is
-- only removed once they have been exported: by this sync's full export, or
-- else by an export of just this file. If that fails the file stays, and the
-- removal is retried next sync.
function ReadwiseReader:highlightsSafeToRemove(filepath)
    if not self.export_highlights_at_sync then
        return true
    end
    if self.sync_highlights_ok or not self:hasLocalHighlights(filepath) then
        return true
    end
    local doc_id = self:getDocumentIdFromPath(filepath)
    if not doc_id then
        return true
    end
    local _count, err, failures = self:exportHighlights({ [doc_id] = true }, { files = { [filepath] = true } })
    if err or (failures or 0) > 0 then
        logger.warn("ReadwiseReader:highlightsSafeToRemove: keeping", filepath, "- highlight export failed", err)
        self.removals_held = (self.removals_held or 0) + 1
        return false
    end
    return true
end

-- Archive from the browser. Highlights are exported first (when export is on)
-- because archiving drops the Reader metadata they are placed with; the local
-- copy is removed unless it is open, in which case the next sync's archive
-- cleanup takes it. Returns ok, message.
function ReadwiseReader:archiveFromBrowser(document)
    local filepath = self:findLocalDocumentByReadwiseId(document.id)
    if filepath and not self:highlightsSafeToRemove(filepath) then
        return false, "Could not export this article's highlights, so it was not archived. Try again later."
    end
    if not self:archiveDocument(document.id) then
        return false, "Could not archive. Check your connection and try again."
    end
    if filepath and not self:isDocumentOpen(filepath) then
        if not self.modified_collections then
            self:initCollectionTracking()
        end
        self:removeFromAllCollections(filepath)
        self:saveCollections()
        FileManager:deleteFile(filepath, true)
        self:removeAuthorMetadata(document.id)
        self:removeSourceUrlMetadata(document.id)
        self:removeReaderMetadata(document.id)
        self:saveSettings()
        if FileManager.instance then
            FileManager.instance:onRefresh()
        end
        return true, "Archived and removed from this device."
    end
    return true, "Archived."
end

-- Book Info keywords for articles already on the device follow tag changes
-- made in Reader. previous_tags is document_tags from before this sync's
-- updateAvailableTags; only articles whose tag list changed are rewritten.
function ReadwiseReader:refreshLocalTags(documents, previous_tags)
    local local_paths = self:getLocalDocumentPaths()
    local refreshed = 0
    for _, doc in ipairs(documents) do
        local filepath = local_paths[doc.id]
        local before = previous_tags and previous_tags[doc.id] or {}
        local after = self.document_tags[doc.id] or {}
        if filepath and table.concat(before, "\n") ~= table.concat(after, "\n") then
            local ok, err = pcall(function() self:setDocumentMetadata(filepath, doc) end)
            if ok then
                refreshed = refreshed + 1
            else
                logger.warn("ReadwiseReader:refreshLocalTags: could not update", filepath, err)
            end
        end
    end
    return refreshed
end

function ReadwiseReader:reconcileLocalDocuments(server_documents)
    -- Remove local articles that no longer exist on server or no longer match filters
    self:showProgress("Checking for removed articles…")

    -- Build a set of document IDs that should exist locally
    local server_ids = {}
    for _, doc in ipairs(server_documents) do
        server_ids[doc.id] = true
    end

    local removed_count = 0

    -- Scan local directory for Readwise articles
    self:forEachLocalDocument(function(doc_id, filepath)
        if not server_ids[doc_id] and not self:keepsOnDevice(doc_id, filepath)
            and self:highlightsSafeToRemove(filepath) then
            logger.dbg("ReadwiseReader:reconcileLocalDocuments: removing", filepath, "- no longer matches server state")
            FileManager:deleteFile(filepath, true)
            self:removeAuthorMetadata(doc_id)
            self:removeSourceUrlMetadata(doc_id)
            self:removeReaderMetadata(doc_id)
            removed_count = removed_count + 1
        end
    end)

    logger.dbg("ReadwiseReader:reconcileLocalDocuments: removed", removed_count, "articles no longer on server")
    return removed_count
end

function ReadwiseReader:documentExists(doc_id)
    return self:findLocalDocumentByReadwiseId(doc_id) ~= nil
end

-- Browser-session lookup: one scan across the centralized article/book paths,
-- rather than a filesystem traversal for each metadata row.
function ReadwiseReader:getDownloadedDocumentIds()
    local ids = {}
    self:forEachLocalDocument(function(doc_id)
        ids[doc_id] = true
    end)
    -- A sideloaded book linked to Reader is this device's copy too.
    for doc_id in pairs(self:getLinkedReaderIds()) do
        ids[doc_id] = true
    end
    return ids
end

-- Retryable failures (network, throttling, an expired link) leave a book for
-- the next sync. After this many in a row the HTML version is used instead, so
-- a book that never gets through still arrives.
local MAX_EPUB_ATTEMPTS = 3

function ReadwiseReader:wantsOriginalEpub(document)
    return self.download_original_epubs and type(document) == "table" and document.category == "epub"
end

-- New downloads are "Title [rw-<id>].ext" so the title is what shows first.
-- Older files keep "[rw-id_<id>] Title.ext"; getDocumentIdFromPath reads both.
function ReadwiseReader:documentFilePath(document, directory, extension)
    local title = util.getSafeFilename(document.title or "Untitled", directory, 200, 0)
    return directory .. title .. article_id_suffix_start .. document.id .. "]." .. extension
end

-- Downloads the original EPUB behind an "epub" document. Returns:
--   "downloaded", filepath  the EPUB is in place
--   "fallback", reason      Reader has no usable original: use the HTML
--   "failed", reason        retryable; try again next sync
--   "cancelled"
function ReadwiseReader:downloadOriginalEpub(document, directory)
    local id = document.id
    local state = self.epub_downloads[id] or {}
    if state.unavailable then
        return "fallback", "original previously unavailable"
    end
    if self.active_progress and self.active_progress:isCancelled() then
        return "cancelled"
    end

    local function retryable(reason)
        state.attempts = (state.attempts or 0) + 1
        self.epub_downloads[id] = state
        if state.attempts >= MAX_EPUB_ATTEMPTS then
            logger.warn("ReadwiseReader:downloadOriginalEpub: giving up on the original for", id,
                "after", state.attempts, "attempts:", reason)
            return "fallback", reason
        end
        logger.warn("ReadwiseReader:downloadOriginalEpub: will retry", id, "next sync:", reason)
        return "failed", reason
    end
    local function unavailable(reason)
        logger.info("ReadwiseReader:downloadOriginalEpub: no usable original for", id, "-", reason)
        self.epub_downloads[id] = { unavailable = true }
        return "fallback", reason
    end

    -- A link handed in with the document is only seconds old (the browser
    -- asks for it with the document); otherwise ask now, since links expire.
    local url = document.raw_source_url
    local fetched_now = false
    local function fetchLink()
        fetched_now = true
        local link, err, status = self.reader_api:getRawSourceUrl(id)
        if not link then
            if err == "no_raw_source" or err == "not_found" then
                return nil, unavailable("Reader returned no original file")
            end
            if ReaderAPI.isRetryable(err, status) then
                return nil, retryable("link request failed: " .. tostring(err) .. " " .. tostring(status or ""))
            end
            return nil, unavailable("link request refused: " .. tostring(err) .. " " .. tostring(status or ""))
        end
        return link
    end
    if not url then
        local link, status, reason = fetchLink()
        if not link then
            return status, reason
        end
        url = link
    end
    if not Epub.isDownloadableUrl(url) then
        return unavailable("unsupported link")
    end

    local filepath = self:documentFilePath(document, directory, "epub")
    local progress = self.active_progress
    local function attempt(link)
        logger.dbg("ReadwiseReader:downloadOriginalEpub: fetching", id, "from", Epub.describeUrl(link))
        return Epub.download(link, filepath, {
            on_bytes = progress and function(count) progress:addBytes(count) end or nil,
        })
    end

    local ok, reason, http_code = attempt(url)
    if not ok and Epub.isExpiredLinkStatus(http_code) and not fetched_now then
        -- The link went stale between listing and downloading: one fresh try.
        local link, status, link_reason = fetchLink()
        if not link then
            return status, link_reason
        end
        url = link
        ok, reason, http_code = attempt(url)
    end

    if ok then
        self.epub_downloads[id] = nil
        logger.dbg("ReadwiseReader:downloadOriginalEpub: saved", id, "to", filepath)
        return "downloaded", filepath
    end
    if Epub.isRetryable(reason) then
        return retryable(reason)
    end
    return unavailable(reason)
end

-- Article HTML for a document that was listed without it (sync lists
-- metadata only). Returns the HTML (possibly empty when Reader has none), or
-- nil when the request failed and the download should be retried later.
function ReadwiseReader:fetchDocumentHtml(document)
    if type(document.html_content) == "string" and document.html_content ~= "" then
        return document.html_content
    end
    local full, err, status = self.reader_api:getDocument(document.id, true)
    if full then
        return full.html_content or ""
    end
    if err == "not_found" then
        return ""
    end
    logger.warn("ReadwiseReader:fetchDocumentHtml: could not fetch content for", document.id, err, status)
    return nil
end

function ReadwiseReader:writeHtmlDocument(document, directory)
    local content = self:fetchDocumentHtml(document)
    if content == nil then
        return "failed"
    end

    if content == "" then
        logger.warn("ReadwiseReader:downloadDocument: no HTML content available for", document.id)

        content = string.format([[
<h1>%s</h1>
<p><strong>Author:</strong> %s</p>
<p><strong>Source:</strong> <a href="%s">%s</a></p>
<p><strong>Summary:</strong> %s</p>
<p><strong>Note:</strong> Full content was not available via API. Please visit the source URL above.</p>
]],
            document.title or "Untitled",
            document.author or "Unknown",
            document.source_url or "",
            document.source_url or "",
            document.summary or "No summary available"
        )
    end

    local filepath = self:documentFilePath(document, directory, "html")

    -- The article text itself came over the wire from Readwise; images add to
    -- this as they are fetched inside processHtmlContent.
    if self.active_progress then
        self.active_progress:addBytes(#content)
    end

    local processed_content = self:processHtmlContent(content, document)

    -- Cancelling during image fetching leaves a half-assembled document. Stop
    -- before writing anything, so a cancelled sync never leaves a partial file.
    if self.active_progress and self.active_progress:isCancelled() then
        logger.dbg("ReadwiseReader:downloadDocument: cancelled before writing", document.id)
        return "cancelled"
    end

    local file, err = io.open(filepath, "w")
    if not file then
        logger.err("ReadwiseReader:downloadDocument: failed to open file for writing:", err)
        return "failed"
    end

    local success = file:write(processed_content)
    file:close()

    if not success then
        logger.err("ReadwiseReader:downloadDocument: failed to write file")
        os.remove(filepath)
        return "failed"
    end
    logger.dbg("ReadwiseReader:downloadDocument: saved", document.id, "to", filepath)
    return "downloaded", filepath
end

-- Everything after the file itself: cover, Book Info metadata, collections
-- and the Reader position. Each step is best-effort and never fails the
-- download.
function ReadwiseReader:finishDownloadedDocument(document, filepath, directory)
    -- An original EPUB has its own cover, which KOReader reads from the file.
    -- Generated HTML has none, so Reader's cover is installed through
    -- KOReader's native custom-cover sidecar support.
    if self.download_covers and not Paths.isEpubFile(filepath) then
        local cover_ok, cover_result = pcall(Covers.apply, document, filepath, {
            cache_dir = directory .. ".readwise/covers",
            cached_url = self.document_cover_urls[document.id],
        })
        if not cover_ok then
            logger.warn("ReadwiseReader:downloadDocument: cover processing crashed for", document.id,
                cover_result)
        elseif cover_result.cache_url then
            self.document_cover_urls[document.id] = cover_result.cache_url
            self:saveSettings()
        end
    end

    -- Write metadata sidecar file for KOReader library integration
    local status, err = pcall(function() self:setDocumentMetadata(filepath, document) end)
    if not status then
        logger.warn("ReadwiseReader:downloadDocument: metadata writing failed:", err)
    end

    -- Update KOReader collections
    local coll_status, coll_err = pcall(function() self:updateDocumentCollections(filepath, document) end)
    if not coll_status then
        logger.warn("ReadwiseReader:downloadDocument: collection update failed:", coll_err)
    end

    -- Carry over an in-progress Reader position. The file is brand new, so
    -- there is no local position to protect: Reader's applies even if it was
    -- already seen for an earlier copy of this document.
    if self.sync_reading_progress then
        local seed_ok, seeded = pcall(function()
            return self:seedReadingProgress(document, filepath, true)
        end)
        if not seed_ok then
            logger.warn("ReadwiseReader:downloadDocument: progress seeding crashed for", document.id, seeded)
        elseif seeded then
            self:saveSettings()
        end
    end
end

-- options.ignore_filters   picker downloads bypass tag/location exclusions
-- options.already_checked  the caller knows no local copy exists
-- options.replace_path     an unopened HTML copy that an EPUB should replace;
--                          the HTML is kept whenever the EPUB cannot be had
-- Returns "downloaded", "skipped", "failed", "cancelled", "kept" (replace
-- mode only: the HTML copy stays), or "linked" (the EPUB matched a book
-- already on the device, which is now linked to Reader instead).
function ReadwiseReader:downloadDocument(document, options)
    options = options or {}
    if not options.ignore_filters and self:shouldSkipDocument(document) then
        logger.dbg("ReadwiseReader:downloadDocument: skipping", document.id, "- has excluded tags or location")
        return "skipped"
    end

    if not options.already_checked and not options.replace_path and self:documentExists(document.id) then
        logger.dbg("ReadwiseReader:downloadDocument: skipping", document.id, "- already exists")
        return "skipped"
    end

    local directory = self:getDocumentDirectory(document)
    if not directory or lfs.attributes(directory, "mode") ~= "directory" then
        logger.warn("ReadwiseReader:downloadDocument: destination directory is unavailable for", document.id)
        return "failed"
    end

    -- Store source identity before writing the local file, so the exporter can
    -- still use it even when the generated HTML has no recoverable URL metadata.
    self:storeAuthorMetadata(document.id, document.author)
    self:storeSourceUrlMetadata(document.id, document.source_url)
    self:storeReaderMetadata(document)

    local status, filepath
    if self:wantsOriginalEpub(document) then
        status, filepath = self:downloadOriginalEpub(document, directory)
        if options.replace_path then
            if status ~= "downloaded" then
                return status == "cancelled" and "cancelled" or "kept"
            end
            self:retireReplacedHtml(document.id, options.replace_path)
        elseif status == "fallback" then
            status = nil
        elseif status ~= "downloaded" then
            return status
        else
            local ok_twin, twin = pcall(self.findIdenticalLocalBook, self, filepath, directory)
            if ok_twin and twin and self:linkLocalBookToReader(twin, document) then
                os.remove(filepath)
                logger.info("ReadwiseReader:downloadDocument: linked existing", twin, "to", document.id)
                return "linked"
            end
        end
    elseif options.replace_path then
        return "kept"
    end

    if not status then
        status, filepath = self:writeHtmlDocument(document, directory)
        if status ~= "downloaded" then
            return status
        end
    end

    self:finishDownloadedDocument(document, filepath, directory)
    local restored_position = self.restoreDeviceReading and self:restoreDeviceReading(filepath)
    if restored_position then
        self.pending_progress_seeds[document.id] = nil
        self:saveSettings()
    end
    self:publishDeviceInventorySoon()
    return "downloaded"
end

-- A sideloaded book in the same folder with byte-identical contents is the
-- same book the user uploaded to Reader. Identity is the file contents, never
-- the title. Books already linked to some Reader document are left alone.
function ReadwiseReader:findIdenticalLocalBook(epub_path, directory)
    local size = lfs.attributes(epub_path, "size")
    if not size then
        return nil
    end
    local linked = {}
    for filepath in pairs(self.local_book_links or {}) do
        linked[filepath] = true
    end
    for entry in lfs.dir(directory) do
        local candidate = directory .. entry
        if Paths.isEpubFile(entry) and entry:sub(1, 1) ~= "." and candidate ~= epub_path
            and not self:getDocumentIdFromPath(candidate) and not linked[candidate]
            and lfs.attributes(candidate, "mode") == "file"
            and lfs.attributes(candidate, "size") == size
            and Epub.sameContents(candidate, epub_path) then
            return candidate
        end
    end
    return nil
end

-- An HTML copy is replaced by the original EPUB only when nothing on the
-- device depends on it: never opened (or opened at the start and left), no
-- highlights or bookmarks, not finished, not open now. A position seeded from
-- Reader but never read here does not count, and carries over to the EPUB.
function ReadwiseReader:canReplaceHtmlWithEpub(document, filepath)
    if not self:wantsOriginalEpub(document) or Paths.isEpubFile(filepath) then
        return false
    end
    local state = self.epub_downloads[document.id]
    if state and (state.unavailable or (state.attempts or 0) >= MAX_EPUB_ATTEMPTS) then
        return false
    end
    if self:isDocumentOpen(filepath) or self:hasLocalHighlights(filepath) then
        return false
    end
    local percent, _mtime, finished = self:readLocalProgressState(filepath)
    if finished then
        return false
    end
    local seeded = tonumber(self.pending_progress_seeds[document.id])
    return percent == nil or percent <= 0 or (seeded ~= nil and math.abs(percent - seeded) < 1e-6)
end

-- Removes the HTML copy an EPUB has just replaced, with its sidecar and its
-- collection entries (the EPUB is added to the same collections afterwards).
function ReadwiseReader:retireReplacedHtml(document_id, html_path)
    if not self.modified_collections then
        self:initCollectionTracking()
    end
    pcall(function() self:removeFromAllCollections(html_path) end)
    self:saveCollections()
    if not FileManager:deleteFile(html_path, true) then
        -- Both copies stay; the EPUB is preferred wherever the id is looked up.
        logger.warn("ReadwiseReader:retireReplacedHtml: could not delete", html_path)
        return
    end
    logger.dbg("ReadwiseReader:retireReplacedHtml: replaced", html_path, "for", document_id)
end

-- Preserve the metadata maps consumed by the established sidecar, collection,
-- and highlight-export paths. Picker downloads are explicit user actions, so
-- they do not modify the global sync filter lists or last-sync timestamp.
function ReadwiseReader:rememberReaderDocumentClassification(document)
    if type(document) ~= "table" or type(document.id) ~= "string" then
        return
    end
    self.document_locations[document.id] = document.location
    local tags = {}
    if type(document.category) == "string" and document.category ~= "" then
        table.insert(tags, document.category)
        self.document_categories[document.category] = true
    end
    for _, tag in ipairs(document.tags or {}) do
        if type(tag) == "string" and tag ~= "" then
            table.insert(tags, tag)
        end
    end
    self.document_tags[document.id] = tags
end

-- Sequential selected-document adapter around the proven writer. It resolves
-- full HTML through the documented LIST id parameter only after selection,
-- then delegates routing, filename creation, HTML/images, cover, metadata, and
-- collection work to downloadDocument.
-- options.skip_archived: a document archived in Reader since it was listed
-- (Device Sync passes ids another reader saw) is counted in `archived` and
-- not downloaded; one deleted from Reader is counted in `gone`.
function ReadwiseReader:downloadReaderDocuments(documents, options)
    options = options or {}
    local result = {
        downloaded = 0,
        already_downloaded = 0,
        skipped = 0,
        failed = 0,
        archived = 0,
        gone = 0,
        completed_ids = {},
        downloaded_ids = {},
    }
    if type(documents) ~= "table" or #documents == 0 then
        return result
    end
    if not self:validateSettings() then
        result.cancelled = true
        return result
    end

    local local_ids = self:getDownloadedDocumentIds()
    self:initCollectionTracking()

    local progress = DownloadProgress.start{
        title = "Downloading selected",
        total = #documents,
    }
    self.active_progress = progress

    for index, metadata in ipairs(documents) do
        local id = type(metadata) == "table" and metadata.id or nil
        if progress then
            local label = type(metadata) == "table" and metadata.title or nil
            if progress:update({ done = index - 1, item = label, force = true }) then
                result.aborted = true
                break
            end
        else
            self:showProgress(string.format("Downloading %d of %d…", index, #documents))
        end

        if not id then
            result.failed = result.failed + 1
        elseif local_ids[id] then
            result.already_downloaded = result.already_downloaded + 1
            result.completed_ids[id] = true
            result.downloaded_ids[id] = true
        else
            -- A book wanted as EPUB is fetched with its original-file link and
            -- without the HTML, which is only requested if the EPUB is
            -- unavailable (downloadDocument falls back on its own).
            local as_epub = self:wantsOriginalEpub(metadata)
            local request_ok, document, request_err = pcall(
                self.reader_api.getDocument, self.reader_api, id, not as_epub, as_epub)
            if options.skip_archived and request_ok and not document and request_err == "not_found" then
                result.gone = result.gone + 1
            elseif not request_ok or not document then
                logger.warn("ReadwiseReader:downloadReaderDocuments: full-content request failed for", id,
                    request_ok and request_err or document)
                result.failed = result.failed + 1
            elseif options.skip_archived and document.location == "archive" then
                result.archived = result.archived + 1
            else
                -- Keep useful list metadata when a malformed detail field was
                -- omitted, without ever replacing the returned full HTML or
                -- the fresh original-file link.
                for key, value in pairs(metadata) do
                    if document[key] == nil and key ~= "html_content" and key ~= "raw_source_url" then
                        document[key] = value
                    end
                end
                self:rememberReaderDocumentClassification(document)
                local download_ok, status = pcall(self.downloadDocument, self, document, {
                    ignore_filters = true,
                    already_checked = true,
                })
                if not download_ok then
                    logger.warn("ReadwiseReader:downloadReaderDocuments: document pipeline crashed for", id,
                        status)
                    result.failed = result.failed + 1
                elseif status == "downloaded" then
                    result.downloaded = result.downloaded + 1
                    result.completed_ids[id] = true
                    result.downloaded_ids[id] = true
                    local_ids[id] = true
                elseif status == "linked" then
                    -- The book was already here as a sideloaded copy.
                    result.already_downloaded = result.already_downloaded + 1
                    result.completed_ids[id] = true
                    result.downloaded_ids[id] = true
                    local_ids[id] = true
                elseif status == "skipped" then
                    result.skipped = result.skipped + 1
                elseif status == "cancelled" then
                    result.aborted = true
                else
                    result.failed = result.failed + 1
                end
            end
        end

        if result.aborted then
            break
        end

        if index % 10 == 0 then
            self:saveCollections()
        end
    end

    if progress then
        progress:update({ done = result.downloaded + result.already_downloaded + result.skipped + result.failed,
            force = true })
        progress:close()
    end
    self.active_progress = nil

    self:saveCollections()
    self:saveSettings()
    self:hideProgress()
    if FileManager.instance and result.downloaded > 0 then
        FileManager.instance:onRefresh()
    end
    return result
end

function ReadwiseReader:processHtmlContent(content, document)
    -- First decode HTML entities
    local decoded_content = content:gsub("&amp;", "&"):gsub("&lt;", "<"):gsub("&gt;", ">"):gsub("&quot;", '"')
    
    -- Enhanced image processing - extract larger images from responsive picture elements
    decoded_content = self:extractLargerImages(decoded_content)
    
    -- Initialize cumulative size tracking for this article
    local total_article_size = #decoded_content  -- Start with text size
    local max_article_size = self.max_image_size_mb * 1024 * 1024
    local images_stopped = false

    if total_article_size > max_article_size then
        images_stopped = true
        logger.dbg("ReadwiseReader:processHtmlContent: text content already exceeds size limit, skipping all image downloads")
    end

    local html = string.format([[
<!DOCTYPE html>
<html>
<head>
    <meta charset="UTF-8">
    <title>%s</title>
    <style>
        body { 
            font-family: Georgia, serif; 
            line-height: 1.6; 
            margin: 20px; 
        }
        img { 
            max-width: 100%%; 
            height: auto; 
            min-width: 300px;
            margin: 10px 0;
        }
        blockquote { 
            border-left: 3px solid #ccc; 
            margin-left: 0; 
            padding-left: 20px; 
        }
        .image-placeholder {
            background-color: #f0f0f0;
            border: 2px dashed #ccc;
            padding: 20px;
            text-align: center;
            margin: 10px 0;
            color: #666;
            min-height: 100px;
        }
        figcaption {
            font-style: italic;
            color: #666;
            font-size: 0.9em;
            margin-top: 5px;
        }
    </style>
</head>
<body>
    <h1>%s</h1>
    <p><em>%s</em></p>
    <hr>
    %s
</body>
</html>
]], 
    document.title or "Untitled",
    document.title or "Untitled", 
    document.author or "Unknown author",
    decoded_content)
    
    -- Enhanced image processing with general URL corruption fix and size tracking
    local processed_html = html:gsub('(<img[^>]+src=")([^"]+)(")', function(prefix, url, suffix)
        if url:match("^data:") then
            return prefix .. url .. suffix
        elseif url:match("^https?://") and not images_stopped then
            local clean_url = self:fixCorruptedUrl(url)
            local encoded, image_size = self:fetchAndEncodeImageWithSize(clean_url, max_article_size, total_article_size)
            if encoded then
                total_article_size = total_article_size + (image_size or 0)
                if total_article_size >= max_article_size then
                    images_stopped = true
                    logger.dbg("ReadwiseReader:processHtmlContent: reached size limit, stopping further image downloads")
                end
                return prefix .. encoded .. suffix
            else
                local alt_text = html:match('alt="([^"]*)"') or "Image"
                return string.format('<div class="image-placeholder">📷 Image: %s<br><small>Source: %s</small></div>', alt_text, clean_url)
            end
        elseif images_stopped then
            -- Size limit reached, use placeholder
            local alt_text = html:match('alt="([^"]*)"') or "Image"
            local clean_url = url:match("^https?://") and self:fixCorruptedUrl(url) or url
            return string.format('<div class="image-placeholder">📷 Image: %s<br><small>Source: %s<br>⚠️ Size limit reached</small></div>', alt_text, clean_url)
        end
        return prefix .. url .. suffix
    end)
    
    -- Also process images in href attributes (which often contain higher resolution versions)
    processed_html = processed_html:gsub('(<a[^>]+href=")([^"]+)("[^>]*><img[^>]+src=")([^"]+)(")', function(link_prefix, href_url, middle, img_url, img_suffix)
        if href_url:match("^https?://") and not images_stopped then
            -- Try the href URL first (often higher quality)
            local clean_href_url = self:fixCorruptedUrl(href_url)
            local encoded, image_size = self:fetchAndEncodeImageWithSize(clean_href_url, max_article_size, total_article_size)
            if encoded then
                total_article_size = total_article_size + (image_size or 0)
                if total_article_size >= max_article_size then
                    images_stopped = true
                    logger.dbg("ReadwiseReader:processHtmlContent: reached size limit, stopping further image downloads")
                end
                -- Replace both the href and src with the encoded image
                return link_prefix .. "#" .. middle .. encoded .. img_suffix
            else
                -- Fall back to trying the img src
                local clean_img_url = self:fixCorruptedUrl(img_url)
                local img_encoded, img_size = self:fetchAndEncodeImageWithSize(clean_img_url, max_article_size, total_article_size)
                if img_encoded then
                    total_article_size = total_article_size + (img_size or 0)
                    if total_article_size >= max_article_size then
                        images_stopped = true
                        logger.dbg("ReadwiseReader:processHtmlContent: reached size limit, stopping further image downloads")
                    end
                    return link_prefix .. "#" .. middle .. img_encoded .. img_suffix
                else
                    local alt_text = middle:match('alt="([^"]*)"') or "Image"
                    return string.format('<div class="image-placeholder">📷 Image: %s<br><small>Source: %s</small></div>', alt_text, clean_href_url)
                end
            end
        elseif images_stopped then
            local alt_text = middle:match('alt="([^"]*)"') or "Image"
            local clean_href_url = href_url:match("^https?://") and self:fixCorruptedUrl(href_url) or href_url
            return string.format('<div class="image-placeholder">📷 Image: %s<br><small>Source: %s<br>⚠️ Size limit reached</small></div>', alt_text, clean_href_url)
        end
        -- For non-HTTP URLs, process img src normally
        if img_url:match("^https?://") and not images_stopped then
            local clean_img_url = self:fixCorruptedUrl(img_url)
            local encoded, image_size = self:fetchAndEncodeImageWithSize(clean_img_url, max_article_size, total_article_size)
            if encoded then
                total_article_size = total_article_size + (image_size or 0)
                if total_article_size >= max_article_size then
                    images_stopped = true
                    logger.dbg("ReadwiseReader:processHtmlContent: reached size limit, stopping further image downloads")
                end
                return link_prefix .. href_url .. middle .. encoded .. img_suffix
            end
        end
        return link_prefix .. href_url .. middle .. img_url .. img_suffix
    end)
    
    return processed_html
end

-- General function to fix corrupted URLs
function ReadwiseReader:fixCorruptedUrl(url)
    local clean_url = url
    
    -- Fix common URL encoding corruptions that occur during HTML processing
    local url_fixes = {
        ["%%24"] = "$",   -- Dollar sign
        ["%%21"] = "!",   -- Exclamation mark
        ["%%2C"] = ",",   -- Comma
        ["%%2c"] = ",",   -- Comma (lowercase)
        ["%%3A"] = ":",   -- Colon
        ["%%3a"] = ":",   -- Colon (lowercase)
        ["%%2F"] = "/",   -- Forward slash
        ["%%2f"] = "/",   -- Forward slash (lowercase)
        ["%%3F"] = "?",   -- Question mark
        ["%%3f"] = "?",   -- Question mark (lowercase)
        ["%%3D"] = "=",   -- Equals sign
        ["%%3d"] = "=",   -- Equals sign (lowercase)
        ["%%26"] = "&",   -- Ampersand
        ["%%28"] = "(",   -- Opening parenthesis
        ["%%29"] = ")",   -- Closing parenthesis
        ["%%5B"] = "[",   -- Opening bracket
        ["%%5b"] = "[",   -- Opening bracket (lowercase)
        ["%%5D"] = "]",   -- Closing bracket
        ["%%5d"] = "]",   -- Closing bracket (lowercase)
        ["%%7B"] = "{",   -- Opening brace
        ["%%7b"] = "{",   -- Opening brace (lowercase)
        ["%%7D"] = "}",   -- Closing brace
        ["%%7d"] = "}",   -- Closing brace (lowercase)
        ["%%20"] = "%%20", -- Keep spaces encoded (don't fix these)
        ["%%2B"] = "+",   -- Plus sign
        ["%%2b"] = "+",   -- Plus sign (lowercase)
        ["%%23"] = "#",   -- Hash/pound sign
        ["%%25"] = "%%",  -- Percent sign (double-encoded)
        ["%%40"] = "@",   -- At sign
        ["%%5C"] = "\\",  -- Backslash
        ["%%5c"] = "\\",  -- Backslash (lowercase)
        ["%%7C"] = "|",   -- Pipe
        ["%%7c"] = "|",   -- Pipe (lowercase)
        ["%%5E"] = "^",   -- Caret
        ["%%5e"] = "^",   -- Caret (lowercase)
        ["%%60"] = "`",   -- Backtick
        ["%%7E"] = "~",   -- Tilde
        ["%%7e"] = "~",   -- Tilde (lowercase)
    }
    
    -- Apply all the fixes
    for encoded, decoded in pairs(url_fixes) do
        clean_url = clean_url:gsub(encoded, decoded)
    end
    
    -- Remove any trailing fragments that might cause issues
    clean_url = clean_url:gsub("#.*$", "")
    
    -- Fix any double-encoding issues (e.g., %2525 -> %25 -> %)
    -- Do this in a loop until no more changes occur
    local previous_url
    repeat
        previous_url = clean_url
        clean_url = clean_url:gsub("%%%%25", "%%")
    until clean_url == previous_url
    
    -- Fix malformed URLs that might have incomplete encoding
    -- Look for patterns like "fl_progressive:steep/https" which suggest URL corruption
    if clean_url:match("[^/]https%%3A%%2F%%2F") then
        -- Find the start of the embedded URL
        local embedded_start = clean_url:find("https%%3A%%2F%%2F")
        if embedded_start then
            -- Extract and decode the embedded URL
            local embedded_url = clean_url:sub(embedded_start)
            embedded_url = embedded_url:gsub("%%3A", ":"):gsub("%%2F", "/")
            
            -- Check if this looks like a complete URL
            if embedded_url:match("^https://[^/]+/") then
                clean_url = embedded_url
                logger.dbg("ReadwiseReader:fixCorruptedUrl: extracted embedded URL:", clean_url)
            end
        end
    end
    
    -- Log the transformation if it changed
    if clean_url ~= url then
        logger.dbg("ReadwiseReader:fixCorruptedUrl: fixed", url, "to", clean_url)
    end
    
    return clean_url
end

-- Enhanced responsive image extraction
function ReadwiseReader:extractLargerImages(content)
    local processed = content:gsub('<figure[^>]*>%s*<picture[^>]*>(.-)</picture>(.-)</figure>', function(picture_content, caption)
        local largest_url = nil
        local largest_width = 0
        
        for srcset in picture_content:gmatch('srcset="([^"]+)"') do
            for url_part in srcset:gmatch('([^,]+)') do
                local url, width_str = url_part:match('([^%s]+)%s+(%d+)w')
                if not url then
                    url = url_part:match('([^%s]+)')
                end
                
                if url then
                    local width = tonumber(width_str)
                    if not width then
                        width = tonumber(url:match('[?&]width=(%d+)')) or 0
                    end
                    
                    -- Prefer larger images, but cap at 1200px for e-readers
                    if width > largest_width and width <= 1200 then
                        largest_width = width
                        largest_url = url
                    end
                end
            end
        end
        
        if not largest_url then
            largest_url = picture_content:match('<img[^>]+src="([^"]+)"')
        end
        
        if largest_url then
            local alt_text = picture_content:match('alt="([^"]*)"') or ""
            local img_html = string.format('<img src="%s" alt="%s" />', largest_url, alt_text)
            if caption and caption:match('%S') then
                return string.format('<figure>%s%s</figure>', img_html, caption)
            else
                return img_html
            end
        end
        
        return ""
    end)
    
    processed = processed:gsub('<picture[^>]*>(.-)</picture>', function(picture_content)
        local largest_url = nil
        local largest_width = 0
        
        for srcset in picture_content:gmatch('srcset="([^"]+)"') do
            for url_part in srcset:gmatch('([^,]+)') do
                local url, width_str = url_part:match('([^%s]+)%s+(%d+)w')
                if not url then
                    url = url_part:match('([^%s]+)')
                end
                
                if url then
                    local width = tonumber(width_str) or tonumber(url:match('[?&]width=(%d+)')) or 0
                    if width > largest_width and width <= 1200 then
                        largest_width = width
                        largest_url = url
                    end
                end
            end
        end
        
        if not largest_url then
            largest_url = picture_content:match('<img[^>]+src="([^"]+)"')
        end
        
        if largest_url then
            local alt_text = picture_content:match('alt="([^"]*)"') or ""
            return string.format('<img src="%s" alt="%s" />', largest_url, alt_text)
        end
        
        return ""
    end)
    
    return processed
end

-- Enhanced image fetching with size limits and cumulative size tracking
function ReadwiseReader:fetchAndEncodeImageWithSize(url, max_article_size, current_article_size)
    logger.dbg("ReadwiseReader:fetchAndEncodeImageWithSize: attempting to fetch", url)

    -- Once cancelled, stop pulling images so the enclosing gsub unwinds quickly.
    -- The half-built document is discarded by downloadDocument, not written.
    if self.active_progress and self.active_progress:isCancelled() then
        return nil, 0
    end

    -- Check if image downloading is disabled
    if not self.download_images then
        logger.dbg("ReadwiseReader:fetchAndEncodeImageWithSize: image downloading disabled, skipping", url)
        return nil, 0
    end
    
    -- Handle data: URLs - they're already encoded, just return them as-is
    if url:match("^data:") then
        logger.dbg("ReadwiseReader:fetchAndEncodeImageWithSize: data URL detected, returning as-is")
        return url, 0  -- Don't count data URLs against the size limit
    end
    
    local response = {}
    local request = {
        url = url,
        sink = ltn12.sink.table(response),
        method = "GET",
        headers = {
            ["User-Agent"] = "Mozilla/5.0 (compatible; KOReader Readwise Plugin)",
            ["Accept"] = "image/*,*/*;q=0.8"
        }
    }
    
    -- Longer timeouts for better success rate
    socketutil:set_timeout(8, 45)
    local code, headers = socket.skip(1, http.request(request))
    socketutil:reset_timeout()
    
    logger.dbg("ReadwiseReader:fetchAndEncodeImageWithSize: response code", code, "for URL", url)
    
    if code ~= 200 then
        logger.warn("ReadwiseReader:fetchAndEncodeImageWithSize: failed to fetch", url, "code:", code)
        return nil, 0
    end
    
    local image_data = table.concat(response)
    if #image_data == 0 then
        logger.warn("ReadwiseReader:fetchAndEncodeImageWithSize: empty response for", url)
        return nil, 0
    end
    
    -- Check if adding this image would exceed the article size limit
    local encoded_size = math.ceil(#image_data * 1.37)  -- Base64 adds ~37% overhead
    if current_article_size + encoded_size > max_article_size then
        logger.warn("ReadwiseReader:fetchAndEncodeImageWithSize: adding image would exceed article size limit, skipping", url)
        return nil, 0
    end
    
    local encoded = mime.b64(image_data)
    local mime_type = headers and headers["content-type"] or "image/jpeg"
    
    logger.dbg("ReadwiseReader:fetchAndEncodeImageWithSize: successfully encoded image", #image_data, "bytes, mime type:", mime_type)

    -- Count what came over the wire, not the inflated base64, so the figure
    -- shown matches what was actually downloaded. tick() only redraws: a yield
    -- here would cross the enclosing gsub's C-call boundary and raise.
    if self.active_progress then
        self.active_progress:addBytes(#image_data)
    end

    return string.format("data:%s;base64,%s", mime_type, encoded), encoded_size
end

-- Legacy function for compatibility - now calls the new function
function ReadwiseReader:fetchAndEncodeImage(url)
    local encoded, _ = self:fetchAndEncodeImageWithSize(url, math.huge, 0)
    return encoded
end

function ReadwiseReader:showProgress(text)
    -- The background export works while the user reads; it stays quiet.
    if BackgroundJob.inside() then return end
    if self.progress_message then
        UIManager:close(self.progress_message)
    end
    self.progress_message = InfoMessage:new{text = text, timeout = 1}
    UIManager:show(self.progress_message)
    UIManager:forceRePaint()
end

function ReadwiseReader:hideProgress()
    if self.progress_message then 
        UIManager:close(self.progress_message) 
    end
    self.progress_message = nil
end

function ReadwiseReader:archiveDocument(document_id)
    logger.dbg("ReadwiseReader:archiveDocument: archiving", document_id)

    local endpoint = "/update/" .. document_id .. "/"
    local body = {
        location = "archive"
    }
    
    local result, err = self:callAPI("PATCH", endpoint, body, true)
    
    if result then
        logger.dbg("ReadwiseReader:archiveDocument: successfully archived", document_id)
        -- Remove metadata when document is archived
        self:removeAuthorMetadata(document_id)
        self:removeSourceUrlMetadata(document_id)
        self:removeReaderMetadata(document_id)
        return true
    else
        logger.err("ReadwiseReader:archiveDocument: failed to archive", document_id, err)
        return false
    end
end

function ReadwiseReader:getDocumentIdFromPath(filepath)
    local _, filename = util.splitFilePathName(filepath)
    if type(filename) ~= "string" then
        return nil
    end
    -- "Title [rw-<id>].ext" (current)
    local id = filename:match(" %[rw%-([%w]+)%]%.[^.]+$")
    if id then
        return id
    end
    -- "[rw-id_<id>] Title.ext" (before 2026-11-23)
    local prefix_len = article_id_prefix:len()
    if filename:sub(1, prefix_len) ~= article_id_prefix then
        return nil
    end
    local endpos = filename:find(article_id_postfix, prefix_len + 1, true)
    if not endpos then
        return nil
    end
    return filename:sub(prefix_len + 1, endpos - 1)
end

function ReadwiseReader:countFinishedDocuments()
    local count = 0
    self:forEachLocalDocument(function(_doc_id, filepath)
        if DocSettings:hasSidecarFile(filepath) then
            local doc_settings = DocSettings:open(filepath)
            local summary = doc_settings:readSetting("summary")
            if summary and summary.status == "complete" then
                count = count + 1
            end
        end
    end)
    return count
end

-- processFinishedDocuments lives in finish_options.lua.

-- ===============================================================================
-- READING PROGRESS (READER TO DEVICE ONLY)
-- ===============================================================================
-- Reader's UPDATE endpoint documents no percentage or position field, so this is
-- deliberately one-way and the mapping is approximate: Reader measures progress
-- over its own rendering while KOReader paginates the HTML processHtmlContent
-- generates. The policy lives in library/progress.lua; only I/O is here.

-- True while the given file is the document currently open, in which case its
-- sidecar belongs to ReaderUI and must not be written behind its back.
-- KOReader's annotation list for a file and a function that saves it: the
-- live list for the open document, otherwise the sidecar's. nil when the
-- file has none.
function ReadwiseReader:importOpenReaderHighlights(path)
    if not self:isDocumentOpen(path) or not self:hasAccessToken() then return 0 end
    local document, annotation = self.ui.document, self.ui.annotation
    if not document.findAllText or not annotation or not annotation.addItem then return 0 end
    local id = self:getReaderIdentity(path)
    if not id then return 0 end
    local state = self.reader_highlight_import
    local since = state.since or "2000-01-01T00:00:00Z"
    local started = state.started or os.date("!%Y-%m-%dT%H:%M:%SZ", os.time() - 60)
    local now = os.time()
    if state.cursor or not state.checked_at or now - state.checked_at >= 60 then
        local highlights, err, next_cursor = self.reader_highlights_api:listSince(since, 1, state.cursor)
        if not highlights then return nil, err end
        state.documents = state.documents or {}
        for _, remote in ipairs(highlights) do
            if type(remote.parent_id) == "string" and type(remote.id) == "string" then
                local by_id = state.documents[remote.parent_id] or {}
                state.documents[remote.parent_id] = by_id
                by_id[remote.id] = {
                    id = remote.id, notes = remote.notes, content = remote.content or remote.html_content or remote.title,
                    saved_using = remote.saved_using, created_at = remote.created_at,
                }
            end
        end
        state.cursor, state.started = next_cursor, next_cursor and started or nil
        if not next_cursor then state.since, state.checked_at = started, now end
    end
    if not self:isDocumentOpen(path) then return 0 end
    local known = {}
    local field = ReaderHighlightIds.READER_ID_FIELD
    for _, item in ipairs(annotation.annotations) do
        if item[field] then known[item[field]] = item end
    end
    state.attempted = state.attempted or {}
    local attrs = lfs.attributes(path) or {}
    local rendering = path .. ":" .. tostring(attrs.size) .. ":" .. tostring(attrs.modification)
    local attempted = state.attempted[rendering] or {}
    state.attempted[rendering] = attempted
    local added, modified, searches = 0, false, 0
    for _, remote in pairs((state.documents or {})[id] or {}) do
        if type(remote.id) == "string" then
            local item = known[remote.id]
            if item then
                -- Leave KOReader-originated highlights to the export ledger.
                if item.readwise_imported and item.readwise_import_note ~= (remote.notes or "") then
                    item.note = ReaderHighlightImport.mergeNote(item.note, remote.notes, item.readwise_import_note)
                    item.readwise_import_note = remote.notes or ""
                    item.datetime_updated = os.date("%Y-%m-%d %H:%M:%S")
                    modified = true
                end
            elseif remote.saved_using ~= "koreader" and searches < 5 and attempted[remote.id] ~= remote.content then
                local quote = remote.content
                searches = searches + 1
                attempted[remote.id] = quote or false
                if type(quote) == "string" then
                    quote = quote:gsub("<[^>]+>", " "):gsub("&nbsp;", " "):gsub("&quot;", '"')
                        :gsub("&#39;", "'"):gsub("&lt;", "<"):gsub("&gt;", ">"):gsub("&amp;", "&")
                end
                local from, to = ReaderHighlightImport.anchor(document, quote)
                if from then
                    local note = remote.notes or ""
                    local stamp = tonumber(Progress.toEpoch(remote.created_at or remote.saved_at)) or os.time()
                    item = {
                        pos0 = from, pos1 = to, page = from, text = quote, drawer = "lighten",
                        datetime = os.date("%Y-%m-%d %H:%M:%S", stamp),
                        note = note ~= "" and note or nil, [field] = remote.id,
                        readwise_imported = true, readwise_import_note = note,
                    }
                    annotation:addItem(item)
                    known[remote.id], added, modified = item, added + 1, true
                end
            end
        end
    end
    if modified then
        annotation:onSaveSettings()
        self.ui:handleEvent(Event:new("AnnotationsModified", { nb_highlights_added = added }))
    end
    self:saveSettings()
    return added
end

function ReadwiseReader:annotationsForFile(filepath)
    if type(filepath) ~= "string" then return nil end
    if self:isDocumentOpen(filepath) then
        local annotation = self.ui.annotation
        if annotation and type(annotation.annotations) == "table" then
            return annotation.annotations, function()
                pcall(function() annotation:onSaveSettings() end)
            end
        end
        return nil
    end
    if not DocSettings:hasSidecarFile(filepath) then return nil end
    local ok, doc_settings = pcall(DocSettings.open, DocSettings, filepath)
    if not ok or not doc_settings then return nil end
    local list = doc_settings:readSetting("annotations")
    if type(list) ~= "table" then return nil end
    return list, function()
        doc_settings:saveSetting("annotations", list)
        local flushed, err = pcall(function() doc_settings:flush() end)
        if not flushed then logger.warn("ReadwiseReader: could not save Reader highlight ids", filepath, err) end
    end
end

function ReadwiseReader:isDocumentOpen(filepath)
    local document = self.ui and self.ui.document
    return document ~= nil and document.file == filepath
end

function ReadwiseReader:readLocalProgressState(filepath)
    if not DocSettings:hasSidecarFile(filepath) then
        return nil, nil, false
    end

    local finished = false
    local ok_read, percent = pcall(function()
        local doc_settings = DocSettings:open(filepath)
        local summary = doc_settings:readSetting("summary")
        finished = type(summary) == "table" and summary.status == "complete"
        return doc_settings:readSetting("percent_finished")
    end)

    -- The sidecar's mtime is when the device last recorded a position, which is
    -- what decides a tie against Reader's last_opened_at.
    local mtime
    local ok_path, sidecar = pcall(function()
        return DocSettings:findSidecarFile(filepath)
    end)
    if ok_path and type(sidecar) == "string" then
        mtime = lfs.attributes(sidecar, "modification")
    end

    return ok_read and tonumber(percent) or nil, mtime, finished
end

-- Write percent_finished so the File Manager shows Reader's figure before the
-- document is ever opened. The actual jump happens on open, in onReaderReady.
function ReadwiseReader:writeSidecarPercent(filepath, percent)
    if self:isDocumentOpen(filepath) then
        return false
    end
    local ok_write = pcall(function()
        local doc_settings = DocSettings:open(filepath)
        doc_settings:saveSetting("percent_finished", percent)
        doc_settings:flush()
    end)
    return ok_write
end

-- Merges what is known about one document's position on both sides into
-- progress_state: last_opened_at (Reader activity already acted on),
-- remote_percent (Reader's latest position) and pushed_percent (what this
-- device last sent). Fields not given are kept.
function ReadwiseReader:recordProgressState(doc_id, fields)
    local state = self.progress_state[doc_id] or {}
    for key, value in pairs(fields) do
        state[key] = value
    end
    self.progress_state[doc_id] = state
end

-- Finished in Reader: mark the local copy finished too, once, so KOReader
-- shows it as read and "Archive finished articles" can pick it up. Never
-- touches the open document's sidecar, which belongs to ReaderUI.
function ReadwiseReader:markFinishedFromReader(document, filepath, local_finished, sidecar_mtime)
    local state = self.progress_state[document.id] or {}
    local yes, reason = Progress.shouldMarkFinished(document, {
        local_finished = local_finished,
        marked_finished = state.marked_finished,
        sidecar_mtime = sidecar_mtime,
    })
    if not yes then
        logger.dbg("ReadwiseReader:markFinishedFromReader:", document.id, "not marked -", reason)
        return false
    end
    if self:isDocumentOpen(filepath) then
        return false
    end
    local ok = pcall(function()
        local doc_settings = DocSettings:open(filepath)
        local summary = doc_settings:readSetting("summary") or {}
        summary.status = "complete"
        doc_settings:saveSetting("summary", summary)
        doc_settings:saveSetting("percent_finished", 1)
        doc_settings:flush()
    end)
    if ok then
        self:recordProgressState(document.id, { marked_finished = true, pushed_percent = 1, remote_percent = 1 })
    end
    return ok
end

-- Records a seed for later application; never jumps directly, because the
-- document is usually not open when sync runs.
-- fresh: the file was just downloaded, so Reader activity already seen for an
-- earlier copy of the document is no reason to hold its position back.
function ReadwiseReader:seedReadingProgress(document, filepath, fresh)
    if not self.sync_reading_progress then
        return false
    end

    local local_percent, sidecar_mtime, local_finished = self:readLocalProgressState(filepath)
    local seed, reason = Progress.decide(document, {
        seen_last_opened_at = not fresh and (self.progress_state[document.id] or {}).last_opened_at or nil,
        local_percent = local_percent,
        sidecar_mtime = sidecar_mtime,
    })

    if not seed then
        logger.dbg("ReadwiseReader:seedReadingProgress:", document.id, "not seeded -", reason)
        if reason == "remote document is finished" then
            self:markFinishedFromReader(document, filepath, local_finished, sidecar_mtime)
        end
        -- A seed still waiting from a copy this file replaced moves with it.
        local pending = fresh and tonumber(self.pending_progress_seeds[document.id])
        if pending then
            self:writeSidecarPercent(filepath, pending)
        end
        -- Still record what Reader reported, so the next sync compares against
        -- this observation rather than re-evaluating the same activity.
        self:recordProgressState(document.id, {
            last_opened_at = document.last_opened_at,
            remote_percent = tonumber(document.reading_progress),
        })
        return false
    end

    self:writeSidecarPercent(filepath, seed.percent)
    self.pending_progress_seeds[document.id] = seed.percent
    self:recordProgressState(document.id, {
        last_opened_at = seed.last_opened_at,
        remote_percent = seed.percent,
    })
    logger.dbg("ReadwiseReader:seedReadingProgress: seeded", document.id, "at", seed.percent)
    return true
end

-- Sync-time pass over documents already on the device: an article read
-- further in Reader elsewhere since the last sync is seeded here, and one read
-- further on this device (including offline) is pushed. Returns seeded, pushed.
function ReadwiseReader:reconcileReadingProgress(documents)
    if not self.sync_reading_progress or type(documents) ~= "table" then
        return 0, 0
    end

    -- One directory scan for the whole pass, matching the browser's approach.
    local local_paths = self:getLocalDocumentPaths()

    -- Each article goes one way at most per sync: forward to Reader's
    -- position if Reader is ahead, otherwise Reader forward to this device's.
    -- The list already carries Reader's fresh position, so no extra reads.
    local seeded, pushed = 0, 0
    for _, document in ipairs(documents) do
        local filepath = document.id and local_paths[document.id]
        if filepath then
            local ok_seed, result = pcall(function()
                if self:seedReadingProgress(document, filepath) then
                    return "seeded"
                end
                local local_percent, _, finished = self:readLocalProgressState(filepath)
                if self:pushReadingProgress(document.id, local_percent, document, nil, finished) then
                    return "pushed"
                end
            end)
            if not ok_seed then
                logger.warn("ReadwiseReader:reconcileReadingProgress: failed for", document.id, result)
            elseif result == "seeded" then
                seeded = seeded + 1
            elseif result == "pushed" then
                pushed = pushed + 1
            end
        end
    end
    pushed = pushed + self:pushLinkedBooksProgress()

    -- Linked books keep their state under their Reader id, not a local file.
    local keep = {}
    for doc_id in pairs(local_paths) do
        keep[doc_id] = true
    end
    for filepath in pairs(self.local_book_links or {}) do
        local link = self:getLocalBookLink(filepath)
        if link then
            keep[link.id] = true
        end
    end

    -- Articles are deleted locally once archived, so drop the bookkeeping for
    -- anything no longer on the device rather than growing these maps forever.
    for doc_id in pairs(self.pending_progress_seeds) do
        if not keep[doc_id] then
            self.pending_progress_seeds[doc_id] = nil
        end
    end
    for doc_id in pairs(self.progress_state) do
        if not keep[doc_id] then
            self.progress_state[doc_id] = nil
        end
    end

    -- saveSettings flushes the whole settings table, so the maps are mutated in
    -- memory across the entire pass and written exactly once here.
    self:saveSettings()

    logger.dbg("ReadwiseReader:reconcileReadingProgress: seeded", seeded, "pushed", pushed)
    return seeded, pushed
end

-- The Reader document behind a local file: a downloaded article (id in the
-- filename) or a sideloaded book explicitly linked to Reader. The category is
-- known up front only for links; it decides whether a push is possible.
function ReadwiseReader:getReaderIdentity(filepath)
    if type(filepath) ~= "string" or filepath == "" then
        return nil
    end
    local doc_id = self:getDocumentIdFromPath(filepath)
    if doc_id then
        local metadata = (self.reader_metadata or {})[doc_id]
        return doc_id, metadata and metadata.category
    end
    local link = self:getLocalBookLink(filepath)
    if link then
        return link.id, link.category
    end
    return nil
end

function ReadwiseReader:hasAccessToken()
    return type(self.access_token) == "string" and self.access_token ~= ""
end

-- Device Sync asks this before moving a document's position or status: a
-- Reader download or a book linked to Reader gets both from Readwise (when
-- position sync is on), so Device Sync carries only its highlights and notes.
function ReadwiseReader:ownsReadingPosition(filepath)
    return self.sync_reading_progress == true and self:getReaderIdentity(filepath) ~= nil
end

local function jumpToPercent(ui, percent, context)
    UIManager:nextTick(function()
        local ok_jump, err = pcall(function()
            ui:handleEvent(Event:new("GotoPercent", percent * 100))
        end)
        if not ok_jump then
            logger.warn("ReadwiseReader:" .. context .. ": could not apply Reader position", err)
            return
        end
        UIManager:show(InfoMessage:new{
            text = string.format("Moved to your Readwise Reader position (about %d%%).", roundedPercent(percent)),
            timeout = 3,
        })
    end)
end

-- ===============================================================================
-- FOR DEVICE SYNC: READER DOCUMENTS ON OTHER READERS
-- ===============================================================================

-- "Title [rw-<id>].epub" and "[rw-id_<id>] Title.html" -> "Title".
local function titleFromFilename(name)
    local title = name:gsub("%.[%w]+$", ""):gsub("%s*%[rw%-[^%]]+%]%s*", " ")
    title = title:gsub("^%s+", ""):gsub("%s+$", "")
    return title ~= "" and title or name
end
ReadwiseReader._titleFromFilename = titleFromFilename

-- The Reader documents downloaded on this device, so Device Sync can list
-- them for the other readers, which download their own copy from Readwise.
-- Sideloaded books linked to Reader are left out: their files travel through
-- Drive. No network. Returns
--   { [reader id] = { title, kind = "book" | "article", category, size } }.
function ReadwiseReader:downloadedForOtherDevices()
    local documents = {}
    for doc_id, filepath in pairs(self:getLocalDocumentPaths(true)) do
        local metadata = self:getLocalBookLink(filepath) or (self.reader_metadata or {})[doc_id] or {}
        local name = filepath:match("([^/]+)$") or filepath
        local is_book = metadata.category == "epub" or Paths.isEpubFile(filepath)
        documents[doc_id] = {
            title = (type(metadata.title) == "string" and metadata.title ~= "") and metadata.title or titleFromFilename(name),
            kind = is_book and "book" or "article",
            category = metadata.category or (is_book and "epub" or nil),
            size = lfs.attributes(filepath, "size") or 0,
        }
    end
    return documents
end

-- Every Reader id this device already has (downloads and linked books).
function ReadwiseReader:readerIdsHere()
    return self:getDownloadedDocumentIds()
end

-- Downloads Reader documents another reader has: entries are
-- { id, title, category }. One Reader request each (the rate limiter paces
-- them). Archived or deleted ones are skipped and counted. on_done(result)
-- runs after the summary.
function ReadwiseReader:downloadForOtherDevices(entries, on_done)
    if type(entries) ~= "table" or #entries == 0 then return end
    NetworkMgr:runWhenOnline(function()
        if not self:validateSettings() then return end
        Trapper:wrap(function()
            local result = self:downloadReaderDocuments(entries, { skip_archived = true })
            if not result.cancelled then
                local lines = {
                    result.aborted and "Download cancelled. Finished documents were kept:" or "Download complete:",
                    string.format("Downloaded: %d", result.downloaded or 0),
                }
                if (result.already_downloaded or 0) > 0 then
                    table.insert(lines, string.format("Already here: %d", result.already_downloaded))
                end
                if (result.archived or 0) > 0 then
                    table.insert(lines, string.format("Archived in Reader, not downloaded: %d", result.archived))
                end
                if (result.gone or 0) > 0 then
                    table.insert(lines, string.format("No longer in Reader: %d", result.gone))
                end
                if (result.skipped or 0) > 0 then table.insert(lines, string.format("Skipped: %d", result.skipped)) end
                if (result.failed or 0) > 0 then table.insert(lines, string.format("Failed: %d", result.failed)) end
                UIManager:show(InfoMessage:new{ text = table.concat(lines, "\n") })
            end
            if on_done then on_done(result) end
        end)
    end)
end

-- Device Sync, when it is installed and new enough to list Reader documents.
function ReadwiseReader:deviceSync()
    local device_sync = self.ui and self.ui.device_sync
    if type(device_sync) == "table" and type(device_sync.showReaderOnOtherDevices) == "function" then
        return device_sync
    end
    return nil
end

-- A download can finish while the file browser or the reader is active.
function ReadwiseReader:publishDeviceInventorySoon()
    local device = self:deviceSync()
    if device and device.scheduleReaderInventory then
        device:scheduleReaderInventory()
    end
end

function ReadwiseReader:restoreDeviceReading(filepath)
    local device = self:deviceSync()
    if not device or not device.restoreDownloadedReading then return end
    local ok, restored, err = pcall(device.restoreDownloadedReading, device, filepath)
    if not ok or not restored then
        logger.warn("ReadwiseReader: could not restore Device Sync data", ok and err or restored)
        return false
    end
    return (restored.received or 0) > 0
end

-- Moves Reader forward to local_percent when this device is further ahead; a
-- document marked finished here is sent as 100% (it stays on the device until
-- the finished-articles archive action or setting removes it).
-- document is Reader's fresh metadata when the caller already has it (sync's
-- list); otherwise it is fetched, and only if the cheap no-network check says
-- the position moved and the device is online. Reader is read right before
-- the write so a position reached elsewhere is never overwritten. Also strips
-- an old KOReader progress note line in the same request. Returns true when
-- Reader was moved.
function ReadwiseReader:pushReadingProgress(doc_id, local_percent, document, category, finished)
    local state = self.progress_state[doc_id] or {}
    local ready, reason = Progress.decidePush(local_percent, {
        pushed_percent = state.pushed_percent,
        minimum = 0.001, dead_band = 0.0025,
        finished = finished,
        category = category or (document and document.category),
    })
    if not ready then
        logger.dbg("ReadwiseReader:pushReadingProgress:", doc_id, "not sent -", reason)
        return false
    end

    if not document then
        if not NetworkMgr:isOnline() then
            return false, "offline"
        end
        local err, status
        document, err, status = self.reader_api:getDocument(doc_id, false)
        if not document then
            logger.warn("ReadwiseReader:pushReadingProgress: could not read", doc_id, err, status)
            return false, err or "Reader unavailable"
        end
    end

    local remote = tonumber(document.reading_progress)
    self:recordProgressState(doc_id, { remote_percent = remote })
    local value
    value, reason = Progress.decidePush(local_percent, {
        pushed_percent = state.pushed_percent,
        remote_percent = remote,
        minimum = 0.001, dead_band = 0.0025,
        finished = finished,
        category = document.category,
    })
    if not value then
        logger.dbg("ReadwiseReader:pushReadingProgress:", doc_id, "not sent -", reason)
        return false
    end

    local notes, had_note_line = ProgressNote.remove(document.notes)
    local sent, err, status = self.reader_api:updateReadingProgress(doc_id, value,
        had_note_line and notes or nil)
    if not sent then
        logger.warn("ReadwiseReader:pushReadingProgress: could not send", doc_id, err, status)
        return false, err or "Reader update failed"
    end
    self:recordProgressState(doc_id, { pushed_percent = value, remote_percent = value })
    logger.dbg("ReadwiseReader:pushReadingProgress: sent", doc_id, "at", value)
    return true
end

local function readerOutbox()
    return LuaSettings:open(DataStorage:getSettingsDir() .. "/readwisereader_pending.lua")
end

function ReadwiseReader:queueReaderWork(path, id, values)
    local outbox = readerOutbox()
    local queued = outbox:readSetting("documents") or {}
    local work = queued[path] or {}
    for key, value in pairs(values) do work[key] = value end
    work.id = id or work.id
    queued[path] = (work.position or work.highlights or work.note) and work or nil
    outbox:saveSetting("documents", queued)
    outbox:flush()
end

local reader_outbox_running
function ReadwiseReader:retryReaderWork(include_notes)
    if reader_outbox_running or not self:hasAccessToken() or not NetworkMgr:isOnline() then return end
    local queued = readerOutbox():readSetting("documents") or {}
    if not next(queued) then return end
    reader_outbox_running = true
    local ok, err = pcall(function()
        for path, work in pairs(queued) do
            if work.position and work.id then
                local _, failure = self:pushReadingProgress(work.id, work.percent, nil, work.category or nil, work.finished)
                if not failure then self:queueReaderWork(path, nil, { position = false }) end
            end
        end
        if include_notes and not (self.ui and self.ui.document) then
            for path, work in pairs(queued) do
                if work.highlights and lfs.attributes(path, "mode") == "file" then
                    local _, failure, count = self:exportHighlights(nil, { files = { [path] = true } })
                    if not failure and (count or 0) == 0 then self:queueReaderWork(path, nil, { highlights = false }) end
                end
                if work.note and work.id then
                    local summary = self:syncBookNotes(nil, work.id)
                    if summary and (summary.failures or 0) == 0 then
                        self:queueReaderWork(path, nil, { note = false })
                    end
                end
            end
        end
        self:saveSettings()
    end)
    reader_outbox_running = false
    if not ok then logger.warn("ReadwiseReader: retrying reading progress", err) end
end

-- Close and sleep: send the open document's position. Never turns Wi-Fi on;
-- when offline the next sync catches up.
function ReadwiseReader:pushOpenDocumentProgress(trigger)
    if not self.sync_reading_progress or not self:hasAccessToken() then
        return
    end
    local filepath = self.ui and self.ui.document and self.ui.document.file
    local doc_id, category = self:getReaderIdentity(filepath)
    if not doc_id then
        return
    end
    local decision = self:actionDecision("push_progress")
    -- No dialog while the device is going to sleep or while reading: Ask
    -- means "not now" there.
    if decision == "skip" or (decision == "ask" and (trigger == "suspend" or trigger == "pages")) then
        return
    end
    local percent, finished = self:getCurrentLocalProgress(filepath)
    local function push()
        if percent == nil and not finished then return end
        self:queueReaderWork(filepath, doc_id, {
            position = true, percent = percent or 1, category = category or false, finished = finished == true,
        })
        if trigger == "pages" then self:retryReaderWork() end
    end
    self:runAutomated("push_progress", "Send your reading position to Readwise Reader?", push)
end

function ReadwiseReader:onCloseDocument()
    if self.pending_reader_annotations then
        UIManager:unschedule(self.pending_reader_annotations)
        self.pending_reader_annotations = nil
    end
    if self.pending_pull then
        UIManager:unschedule(self.pending_pull)
        self.pending_pull = nil
    end
    if self.pending_books_open then
        UIManager:unschedule(self.pending_books_open)
        self.pending_books_open = nil
    end
    self:pushOpenDocumentProgress("close")
    UIManager:scheduleIn(1, function()
        local live = self:liveInstance()
        if live then live:retryReaderWork() end
    end)
    local filepath = self.ui and self.ui.document and self.ui.document.file
    if filepath and self.close_sync_mode ~= "off" and self:hasAccessToken() then
        local doc_id = self:getReaderIdentity(filepath)
        self:queueReaderWork(filepath, doc_id, {
            highlights = self:automationMode("send_highlights") == "auto",
            note = doc_id ~= nil,
        })
    end
    if filepath then
        UIManager:scheduleIn(6, function()
            local live = self:liveInstance()
            if not live then return end
            local ok, err = pcall(function() live:retryReaderWork(true) end)
            if not ok then logger.warn("ReadwiseReader:onCloseDocument: reading data update failed", err) end
        end)
        -- These calls capture a session from the reader before it is detached.
        -- The Books plugin has its own pending updates.
        local ok, err = pcall(function()
            self:booksOnClose(filepath)
            self:sessionsOnClose(filepath)
        end)
        if not ok then logger.warn("ReadwiseReader:onCloseDocument: Books update failed", err) end
    end
    if self.close_sync_mode ~= "book" then self:scheduleAutoSync(filepath) end
end

function ReadwiseReader:onSuspend()
    -- A background export stops between requests and carries on after
    -- wake-up, once Wi-Fi is back (or tries anyway after 30 s).
    BackgroundJob.pause()
    self:pushOpenDocumentProgress("suspend")
end

function ReadwiseReader:onResume()
    UIManager:scheduleIn(3, function() self:retryReaderWork() end)
    UIManager:scheduleIn(8, function() self:retryReaderWork(true) end)
    BackgroundJob.resume(function() return NetworkMgr:isOnline() end, 30)
end

-- Seconds after opening before Reader is asked for its position: long enough
-- for the first page to be drawn, short enough that little reading happens.
local PULL_DELAY_SECONDS = 2

-- The open document's page, to tell whether the user has turned a page since
-- it opened. nil when KOReader doesn't say, in which case we jump as before.
function ReadwiseReader:currentPageNumber()
    local ok, page = pcall(function()
        if self.ui.getCurrentPage then
            return self.ui:getCurrentPage()
        end
        if self.ui.paging then
            return self.ui.paging.current_page
        end
        return self.ui.document:getCurrentPage()
    end)
    return ok and page or nil
end

-- Shortly after a document opens: fetch Reader's position and move there if
-- Reader is further ahead (Progress.decide). Only when already online. If the
-- user has turned a page meanwhile, ask instead of moving them.
function ReadwiseReader:pullProgressOnOpen(doc_id, filepath, page_at_open)
    self.pending_pull = nil
    if not self:isDocumentOpen(filepath) then
        return
    end
    if not self:hasAccessToken() or not NetworkMgr:isOnline() then
        return
    end
    local document, err, status = self:withFastRequests(function()
        return self.reader_api:getDocument(doc_id, false)
    end)
    if not document then
        logger.dbg("ReadwiseReader:pullProgressOnOpen: could not read", doc_id, err, status)
        return
    end
    -- The request blocks, so the user may have closed the book meanwhile.
    if not self:isDocumentOpen(filepath) then
        return
    end
    local local_percent, sidecar_mtime = self:readLocalProgressState(filepath)
    local previous = self.progress_state[doc_id] or {}
    local seed, reason = Progress.decide(document, {
        seen_last_opened_at = previous.last_opened_at,
        local_percent = local_percent,
        sidecar_mtime = sidecar_mtime,
        minimum = 0.001, dead_band = 0.0025,
    })
    self:recordProgressState(doc_id, {
        last_opened_at = document.last_opened_at,
        remote_percent = tonumber(document.reading_progress),
    })
    self:saveSettings()
    if not seed then
        logger.dbg("ReadwiseReader:pullProgressOnOpen:", doc_id, "not moved -", reason)
        return
    end

    local page_now = self:currentPageNumber()
    if page_at_open == nil or page_now == nil or page_now == page_at_open then
        jumpToPercent(self.ui, seed.percent, "pullProgressOnOpen")
        return
    end
    UIManager:show(ConfirmBox:new{
        text = string.format("You read further in Readwise Reader (about %d%%).\n\nJump there?",
            roundedPercent(seed.percent)),
        ok_text = "Jump",
        cancel_text = "Stay here",
        ok_callback = function()
            if self:isDocumentOpen(filepath) then
                jumpToPercent(self.ui, seed.percent, "pullProgressOnOpen")
            end
        end,
    })
end

-- Apply Reader's position when the document is opened: a seed recorded at
-- sync if there is one (no network, so straight away), otherwise a fresh look
-- at Reader once the first page is up. GotoPercent is used rather than the
-- sidecar's last_percent because readerrolling honours last_percent only when
-- last_xpointer is absent, and that branch is marked deprecated upstream.
-- Seconds after opening before Readwise Books is told, so the first page is
-- drawn before any network wait.
local BOOKS_OPEN_DELAY_SECONDS = 3

function ReadwiseReader:onReaderReady()
    local document = self.ui and self.ui.document
    local filepath = document and document.file
    pcall(function() self:registerHighlightTagsButton() end)
    if filepath and self:getReaderIdentity(filepath) then
        local page = self:currentPageNumber()
        self.pending_reader_annotations = function()
            self.pending_reader_annotations = nil
            if NetworkMgr:isOnline() and self:isDocumentOpen(filepath)
                    and self:currentPageNumber() == page then
                local ok, err = pcall(self.importOpenReaderHighlights, self, filepath)
                if not ok then logger.warn("ReadwiseReader: annotation import failed", err) end
            end
        end
        UIManager:scheduleIn(20, self.pending_reader_annotations)
    end

    if filepath and self.books_sync_enabled then
        self.pending_books_open = function()
            self.pending_books_open = nil
            local ok, err = pcall(function() self:booksOnOpen(filepath) end)
            if not ok then
                logger.warn("ReadwiseReader:onReaderReady: Readwise Books update failed", err)
            end
        end
        UIManager:scheduleIn(BOOKS_OPEN_DELAY_SECONDS, self.pending_books_open)
    end

    if not self.sync_reading_progress then
        return
    end
    if self:actionDecision("pull_progress") == "skip" then
        return
    end
    local doc_id = self:getReaderIdentity(filepath)
    if not doc_id then
        return
    end

    local percent = tonumber(self.pending_progress_seeds[doc_id])
    if percent then
        -- Cleared before the jump so a failure here cannot make the seed
        -- replay on every open of this document.
        self.pending_progress_seeds[doc_id] = nil
        self:saveSettings()
        jumpToPercent(self.ui, percent, "onReaderReady")
        return
    end

    local page_at_open = self:currentPageNumber()
    self.pending_pull = function()
        self.pending_pull = nil
        local ok, err = pcall(function()
            self:runAutomated("pull_progress", "Check Readwise Reader for a further reading position?",
                function() self:pullProgressOnOpen(doc_id, filepath, page_at_open) end)
        end)
        if not ok then
            logger.warn("ReadwiseReader:onReaderReady: pull failed", err)
        end
    end
    UIManager:scheduleIn(PULL_DELAY_SECONDS, self.pending_pull)
end

-- Sync: send positions of linked books read since their last push. Their
-- Reader documents are usually not in the sync list, so each is read first.
function ReadwiseReader:pushLinkedBooksProgress()
    local pushed = 0
    for filepath in pairs(self.local_book_links or {}) do
        local link = self:getLocalBookLink(filepath)
        if link and lfs.attributes(filepath, "mode") == "file" then
            local ok, result = pcall(function()
                local local_percent, _, finished = self:readLocalProgressState(filepath)
                return self:pushReadingProgress(link.id, local_percent, nil, link.category, finished)
            end)
            if not ok then
                logger.warn("ReadwiseReader:pushLinkedBooksProgress: failed for", link.id, result)
            elseif result then
                pushed = pushed + 1
            end
        end
    end
    return pushed
end

-- One-time cleanup of the "KOReader progress: N%" note lines older versions
-- wrote into linked books' Reader notes. Retried at later syncs until every
-- linked document has been checked.
function ReadwiseReader:cleanupProgressNotes()
    if self.progress_notes_cleaned then
        return
    end
    local done = true
    for filepath in pairs(self.local_book_links or {}) do
        local link = self:getLocalBookLink(filepath)
        if link then
            local document, err, status = self.reader_api:getDocument(link.id, false)
            if document then
                local notes, had_line = ProgressNote.remove(document.notes)
                if had_line then
                    local result, update_err, update_status = self:updateReaderDocumentNotes(document.id, notes)
                    if not result and ReaderAPI.isRetryable(update_err, update_status) then
                        done = false
                    end
                end
            elseif ReaderAPI.isRetryable(err, status) then
                done = false
            end
        end
    end
    if done then
        self.progress_notes_cleaned = true
        self:saveSettings()
    end
end

-- mode: "reading" (Sync reading data), "books" (Sync books) or "all"
-- (default, Sync all); see sync_modes.lua. quiet: automatic sync, no
-- summary when nothing changed.
function ReadwiseReader:synchronize(mode, quiet, checkpoint)
    -- The download loop blocks, so UIManager never gets to dispatch a Cancel
    -- tap unless the work runs in a coroutine that can yield back to it.
    -- Trapper:wrap also keeps the device awake and logs any error with a
    -- stacktrace, which a bare coroutine would swallow.
    local co, is_main = coroutine.running()
    if not co or is_main then
        Trapper:wrap(function() self:synchronize(mode, quiet, checkpoint) end)
        return
    end
    if self.sync_running then
        return
    end

    -- sync_highlights_ok vouches for this sync's export only; a later manual
    -- removal must check highlights again.
    self.sync_highlights_ok = false
    self.removals_held = 0
    self.sync_running = true
    self.sync_quiet = quiet == true
    local run = mode == "reading" and self.runReadingDataSync
        or mode == "books" and self.runBooksSync
        or self.runSynchronize
    local ok, err = pcall(run, self, checkpoint)
    self.sync_running = false
    self.sync_quiet = false
    self.sync_highlights_ok = false
    if not ok then
        error(err, 0)
    end
end

function ReadwiseReader:runSynchronize(checkpoint)
    local info = not self.sync_quiet and InfoMessage:new{ text = "Connecting to Readwise Reader…" } or nil
    if info then UIManager:show(info) end

    if not self:validateSettings() then
        if info then UIManager:close(info) end
        return
    end

    if info then UIManager:close(info) end

    local sync_start_time = os.date("!%Y-%m-%dT%H:%M:%SZ")

    -- Reading data first (positions, highlights, notes, Readwise Books),
    -- then what Sync books and the articles add: downloads and removals.
    local reading = self:syncReadingData("all", checkpoint)
    if reading.cancelled or (checkpoint and checkpoint(5, 6, "Book and article files")) then return end
    local highlights_exported = reading.highlights or 0
    local tags_applied = reading.tags or 0
    local books_shelves, books_report = reading.books_shelves, reading.books_report

    local cleaned_count = self:cleanupArchivedDocuments()

    if books_report then
        local ok_uploads, uploads_result = pcall(function() return self:syncUploads() end)
        books_report.uploaded = ok_uploads and uploads_result or 0
        if not ok_uploads then
            logger.warn("ReadwiseReader:synchronize: uploads failed", uploads_result)
        end
    end

    local archived_count, deleted_count = 0, 0
    local archive_now = false
    self:runAutomated("archive_finished", "Archive and delete finished documents now?",
        function() archive_now = true end)
    if archive_now then
        self:showProgress("Processing finished articles…")
        archived_count, deleted_count = self:processFinishedDocuments()
    end
    
    self:showProgress("Getting document list…")
    local documents, finished_documents = self:getDocumentList()
    
    if not documents then
        self:hideProgress()
        UIManager:show(InfoMessage:new{ text = "Failed to get document list from Readwise Reader." })
        return
    end

    -- Everything Reader still lists for this device, finished or not. Only
    -- `documents` is downloaded; local copies of finished ones are kept.
    local listed_documents = {}
    for _, doc in ipairs(documents) do table.insert(listed_documents, doc) end
    for _, doc in ipairs(finished_documents or {}) do table.insert(listed_documents, doc) end

    local previous_tags = self.document_tags
    self:updateAvailableTags(listed_documents)
    self:cacheDocumentNotes(listed_documents)

    -- Remove local articles that no longer match server state
    local reconciled_count = self:reconcileLocalDocuments(listed_documents)
    self:refreshLocalTags(listed_documents, previous_tags)

    -- Positions were exchanged first, in syncReadingData.

    self:hideProgress()

    local filtered_documents = {}
    local existing_count = 0
    -- Reader id -> unopened HTML copy that the original EPUB should replace.
    local replace_paths = {}

    local local_paths = self:getLocalDocumentPaths()
    local linked_ids = self:getLinkedReaderIds()
    for _, document in ipairs(documents) do
        local existing = local_paths[document.id]
        if linked_ids[document.id] and not existing then
            existing_count = existing_count + 1
        elseif not existing then
            table.insert(filtered_documents, document)
        elseif self:canReplaceHtmlWithEpub(document, existing) then
            replace_paths[document.id] = existing
            table.insert(filtered_documents, document)
        else
            existing_count = existing_count + 1
        end
    end

    -- Books (EPUBs) are filtered by Readwise Books shelf and by the "Download
    -- books" automation mode. Only new downloads: files already here stay.
    local held_by_shelf, held_by_mode, held_articles = 0, 0, 0
    do
        local others, books_to_get = {}, {}
        if books_shelves then
            local candidates = {}
            for _, document in ipairs(filtered_documents) do
                if document.category == "epub" and not replace_paths[document.id] then
                    table.insert(candidates, document.id)
                end
            end
            if #candidates > 0 then
                local ok, result = pcall(function() return self:addCandidateShelves(books_shelves, candidates) end)
                if not ok then logger.warn("ReadwiseReader:synchronize: matching new books failed", result) end
            end
        end
        for _, document in ipairs(filtered_documents) do
            if document.category == "epub" and not replace_paths[document.id] then
                local shelf = books_shelves and books_shelves[document.id]
                if books_shelves and not (shelf and self.books_download_shelves[shelf]) then
                    held_by_shelf = held_by_shelf + 1
                else
                    table.insert(books_to_get, document)
                end
            else
                table.insert(others, document)
            end
        end
        -- Articles (and HTML-only books) follow their own automation mode.
        local articles_to_get = {}
        do
            local kept = {}
            for _, document in ipairs(others) do
                if document.category ~= "epub" and not replace_paths[document.id] then
                    table.insert(articles_to_get, document)
                else
                    table.insert(kept, document)
                end
            end
            others = kept
        end
        if #articles_to_get > 0 then
            local wanted = false
            self:runAutomated("download_articles",
                string.format("Download %d article(s) from Readwise?", #articles_to_get),
                function() wanted = true end)
            if wanted then
                for _, document in ipairs(articles_to_get) do table.insert(others, document) end
            else
                held_articles = #articles_to_get
            end
        end
        if #books_to_get > 0 then
            local wanted = false
            self:runAutomated("download_books",
                string.format("Download %d book(s) from Readwise?", #books_to_get),
                function() wanted = true end)
            if wanted then
                for _, document in ipairs(books_to_get) do table.insert(others, document) end
            else
                held_by_mode = #books_to_get
            end
        end
        -- Books before articles.
        filtered_documents = SyncModes.booksFirst(others, function(document)
            return document.category == "epub"
        end)
    end

    -- Forget EPUB attempt bookkeeping for documents Reader no longer lists.
    local listed_ids = {}
    for _, doc in ipairs(listed_documents) do listed_ids[doc.id] = true end
    for doc_id in pairs(self.epub_downloads) do
        if not listed_ids[doc_id] then
            self.epub_downloads[doc_id] = nil
        end
    end

    local held_count = self.removals_held or 0
    if #filtered_documents == 0 and cleaned_count == 0 and archived_count == 0 and highlights_exported == 0
        and reconciled_count == 0 and held_count == 0
        and not (books_report and (books_report.sent > 0 or books_report.applied > 0
            or (books_report.sessions or 0) > 0)) then
        self:hideProgress()
        self.last_sync_time = sync_start_time
        self:saveSettings()
        if #reading.lines > 0 then
            self:showSyncSummary("Sync complete:", reading.lines)
        elseif not self.sync_quiet then
            local msg = held_articles > 0 and "Nothing downloaded and no changes to process."
                or "No new articles found and no changes to process."
            if existing_count > 0 then
                msg = msg .. "\n" .. string.format("Skipped %d existing articles.", existing_count)
            end
            if held_articles > 0 then
                msg = msg .. "\n" .. string.format("Articles in Reader not downloaded: %d (Automation, or pick them in Browse Reader)", held_articles)
            end
            UIManager:show(InfoMessage:new{ text = msg })
        end
        return
    end
    
    local downloaded = 0
    local replaced = 0
    local linked = 0
    local kept = 0
    local skipped = 0
    local failed = 0
    local cancelled = false

    self:initCollectionTracking()

    -- Only raise the dialog when there is something to download; cleanup-only
    -- runs reach here with an empty list and should not flash a bar.
    local progress
    if #filtered_documents > 0 and not checkpoint then
        progress = DownloadProgress.start{
            title = "Downloading articles",
            total = #filtered_documents,
        }
    end
    self.active_progress = progress

    for i, document in ipairs(filtered_documents) do
        if checkpoint then
            if checkpoint(i + 4, #filtered_documents + 5, document.title) then
                cancelled = true
                break
            end
        elseif progress then
            if progress:update({ done = i - 1, item = document.title, force = true }) then
                cancelled = true
                break
            end
        else
            self:showProgress(string.format("Downloading %d of %d: %s", i, #filtered_documents, document.title))
        end

        local result = self:downloadDocument(document, {
            already_checked = true,
            replace_path = replace_paths[document.id],
        })

        if result == "downloaded" and replace_paths[document.id] then
            replaced = replaced + 1
        elseif result == "downloaded" then
            downloaded = downloaded + 1
        elseif result == "linked" then
            linked = linked + 1
        elseif result == "kept" then
            -- The HTML copy stays; the EPUB is tried again next sync.
            kept = kept + 1
            existing_count = existing_count + 1
        elseif result == "skipped" then
            skipped = skipped + 1
        elseif result == "cancelled" then
            cancelled = true
        else
            failed = failed + 1
        end

        if cancelled then
            break
        end

        -- Periodically save collection changes to prevent data loss on crash
        if i % 10 == 0 then
            self:saveCollections()
        end
    end

    if progress then
        progress:update({ done = downloaded + replaced + linked + kept + skipped + failed, force = true })
        progress:close()
    end
    self.active_progress = nil

    -- Final save for any remaining collection changes
    self:saveCollections()

    self:hideProgress()

    -- A cancelled run never saw the whole library, so leaving last_sync_time
    -- untouched keeps the next archive-cleanup pass reasoning from the last
    -- complete sync rather than from a partial one.
    if not cancelled then
        self.last_sync_time = sync_start_time
    end
    self:saveSettings()

    local msg = cancelled and "Sync cancelled:" or "Sync complete:"

    if cancelled then
        msg = msg .. "\n" .. string.format("Stopped after %d of %d article(s). Everything already downloaded was kept.",
            downloaded + replaced, #filtered_documents)
    end

    -- Positions, highlights, notes (syncReadingData).
    for _, line in ipairs(reading.lines) do
        msg = msg .. "\n" .. line
    end
    
    if downloaded > 0 then
        msg = msg .. "\n" .. string.format("Downloaded: %d", downloaded)
    end

    if replaced > 0 then
        msg = msg .. "\n" .. string.format("Replaced with original EPUB: %d", replaced)
    end

    if linked > 0 then
        msg = msg .. "\n" .. string.format("Linked to books already on this device: %d", linked)
    end
    
    if existing_count > 0 then
        msg = msg .. "\n" .. string.format("Skipped (already exists): %d", existing_count)
    end
    
    if skipped > 0 then
        msg = msg .. "\n" .. string.format("Skipped (tags or location): %d", skipped)
    end
    
    if failed > 0 then
        msg = msg .. "\n" .. string.format("Failed: %d", failed)
    end

    if cleaned_count > 0 then
        msg = msg .. "\n" .. string.format("Cleaned up archived: %d", cleaned_count)
    end

    if reconciled_count > 0 then
        msg = msg .. "\n" .. string.format("Removed (no longer on server): %d", reconciled_count)
    end

    if held_count > 0 then
        msg = msg .. "\n" .. string.format(
            "Kept until their highlights can be exported: %d", held_count)
    end

    if held_by_shelf > 0 then
        msg = msg .. "\n" .. string.format("Books not downloaded (shelf not selected): %d", held_by_shelf)
    end
    if held_by_mode > 0 then
        msg = msg .. "\n" .. string.format("Books waiting to be downloaded (Automation): %d", held_by_mode)
    end
    if held_articles > 0 then
        msg = msg .. "\n" .. string.format("Articles in Reader not downloaded: %d (Automation, or pick them in Browse Reader)", held_articles)
    end
    if books_report and (books_report.sent > 0 or books_report.applied > 0 or books_report.queued > 0
        or (books_report.sessions or 0) > 0 or (books_report.uploaded or 0) > 0) then
        msg = msg .. "\n" .. string.format("Readwise Books: %d sent, %d applied here%s%s",
            books_report.sent, books_report.applied,
            ((books_report.sessions or 0) > 0 and string.format(", %d session(s)", books_report.sessions) or "")
            .. ((books_report.uploaded or 0) > 0 and string.format(", %d uploaded", books_report.uploaded) or ""),
            books_report.queued > 0 and string.format(", %d waiting", books_report.queued) or "")
    end

    if archived_count > 0 then
        msg = msg .. "\n" .. string.format("Archived in Readwise: %d", archived_count)
        msg = msg .. "\n" .. string.format("Deleted locally: %d", deleted_count)
    end
    
    if not cancelled and downloaded == 0 and replaced == 0 and linked == 0 and skipped == 0 and failed == 0 and cleaned_count == 0 and archived_count == 0 and reconciled_count == 0 and existing_count == 0 and highlights_exported == 0 and held_count == 0 then
        msg = msg .. "\n" .. "No changes to process."
        if self.sync_quiet and #reading.lines == 0 then
            return
        end
    end

    UIManager:show(InfoMessage:new{ text = msg })
    
    if FileManager.instance then
        FileManager.instance:onRefresh()
    end
end

function ReadwiseReader:onSynchronizeReadwiseReader()
    self:startSync("all")
    return true
end

function ReadwiseReader:saveSettings()
    local settings = {
        access_token = self.access_token,
        directory = self.directory,
        article_directory = self.article_directory,
        book_directory = self.book_directory,
        archive_finished = self.archive_finished,
        export_highlights_at_sync = self.export_highlights_at_sync,
        last_sync_time = self.last_sync_time,
        available_tags = self.available_tags,
        excluded_tags = self.excluded_tags,
        document_tags = self.document_tags,
        document_categories = self.document_categories,
        available_locations = self.available_locations,
        excluded_locations = self.excluded_locations,
        document_locations = self.document_locations,
        document_authors = self.document_authors,
        document_source_urls = self.document_source_urls,
        reader_metadata = self.reader_metadata,
        local_book_links = self.local_book_links,
        reader_highlight_import = self.reader_highlight_import,
        download_images = self.download_images,
        max_image_size_mb = self.max_image_size_mb,
        download_covers = self.download_covers,
        document_cover_urls = self.document_cover_urls,
        download_original_epubs = self.download_original_epubs,
        epub_downloads = self.epub_downloads,
        max_articles_to_download = self.max_articles_to_download,
        sync_only_koreader_tag = self.sync_only_koreader_tag,
        sync_reading_progress = self.sync_reading_progress,
        progress_notes_cleaned = self.progress_notes_cleaned,
        show_videos = self.show_videos,
        progress_state = self.progress_state,
        pending_progress_seeds = self.pending_progress_seeds,
        pending_link_saves = self.pending_link_saves,
        pending_tag_updates = self.pending_tag_updates,
        document_notes = self.document_notes,
        pending_note_updates = self.pending_note_updates,
        reader_placement_since = self.reader_placement_since,
        reader_highlight_records = self.reader_highlight_records,
        highlight_ledger = self.highlight_ledger,
        highlight_ledger_migrated = self.highlight_ledger_migrated,
        highlight_deletions_checked_at = self.highlight_deletions_checked_at,
        chapter_heading_level = self.chapter_heading_level,
    }
    self:booksSettingsForSave(settings)
    self:finishSettingsForSave(settings)
    self:syncModesSettingsForSave(settings)
    self:bookNotesSettingsForSave(settings)
    self:highlightTagsSettingsForSave(settings)
    self.readwise_settings:saveSetting("readwisereader", settings)
    self.readwise_settings:flush()
end

function ReadwiseReader:readSettings()
    local readwise_settings = LuaSettings:open(DataStorage:getSettingsDir().."/readwisereader.lua")
    return readwise_settings
end

return ReadwiseReader
