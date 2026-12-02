-- Rebuild native KOReader annotations only when the quotation has one
-- verified location in this rendering. Reader's DOM positions aren't
-- KOReader XPointers.
local Import = {}

local function normalized(text)
    return (text:gsub("%s+", " "):gsub("^ ", ""):gsub(" $", ""))
end

function Import.anchor(document, quote)
    if type(quote) ~= "string" or not document.findAllText or not document.getTextFromXPointers then return end
    quote = normalized(quote)
    if #quote < 12 then return end
    local ok, matches = pcall(document.findAllText, document, quote, false, 0, 2, false, 0)
    if not ok or type(matches) ~= "table" or #matches ~= 1 then return end
    local from, to = matches[1].start, matches[1]["end"]
    if type(from) ~= "string" or type(to) ~= "string" then return end
    local read_ok, text = pcall(document.getTextFromXPointers, document, from, to)
    if read_ok and type(text) == "string" and normalized(text) == quote then return from, to end
end

function Import.mergeNote(local_note, remote_note, previous)
    local mine, theirs = local_note or "", remote_note or ""
    if mine == theirs or mine == (previous or "") then return theirs end
    if theirs == (previous or "") then return mine end
    return mine .. "\n\n⚠ Also changed in Reader:\n\n" .. theirs
end

return Import
