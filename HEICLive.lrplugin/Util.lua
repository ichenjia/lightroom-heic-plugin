-- Path and formatting helpers (macOS paths only; the plugin is macOS-only).

local Util = {}

Util.STILL_EXTENSIONS = { heic = true, heif = true, hif = true, jpg = true, jpeg = true }

function Util.shellQuote(s)
	return "'" .. (tostring(s):gsub("'", "'\\''")) .. "'"
end

function Util.extension(path)
	return (path:match('%.([^./]+)$') or ''):lower()
end

function Util.leafName(path)
	return path:match('([^/]+)/*$') or path
end

function Util.dirName(path)
	return path:match('^(.*)/[^/]*$') or '.'
end

function Util.stem(path)
	local leaf = Util.leafName(path)
	return leaf:match('^(.+)%.[^.]*$') or leaf
end

function Util.isStill(path)
	return Util.STILL_EXTENSIONS[Util.extension(path)] == true
end

--- Folder next to the photo, e.g. /x/IMG_1234.HEIC + '_live' → /x/IMG_1234_live
function Util.outputDir(photoPath, suffix)
	return Util.dirName(photoPath) .. '/' .. Util.stem(photoPath) .. suffix
end

function Util.round(x, places)
	local m = 10 ^ (places or 0)
	return math.floor(x * m + 0.5) / m
end

function Util.formatSummary(s)
	local lines = {}
	local function list(label, items)
		if #items == 0 then return end
		lines[#lines + 1] = ''
		lines[#lines + 1] = string.format('%s (%d):', label, #items)
		for i = 1, math.min(#items, 12) do lines[#lines + 1] = '  • ' .. items[i] end
		if #items > 12 then lines[#lines + 1] = string.format('  … and %d more', #items - 12) end
	end
	lines[1] = string.format('Processed %d photo(s).', s.processed)
	if s.added and s.added > 0 then
		lines[1] = lines[1] .. string.format(' Added %d file(s) to the catalog.', s.added)
	end
	if s.cancelled then lines[#lines + 1] = 'Cancelled before finishing.' end
	list('Skipped', s.skipped)
	list('Errors', s.errors)
	return table.concat(lines, '\n')
end

return Util
