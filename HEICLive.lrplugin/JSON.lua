-- Minimal JSON decoder (Lightroom's Lua 5.1 has none). Decode only.

local JSON = {}

JSON.null = setmetatable({}, { __tostring = function() return 'null' end })

local escapes = { ['"'] = '"', ['\\'] = '\\', ['/'] = '/', b = '\b', f = '\f', n = '\n', r = '\r', t = '\t' }

local function fail(pos, msg)
	error(string.format('JSON error at position %d: %s', pos, msg), 0)
end

local function utf8char(cp)
	local floor = math.floor
	if cp < 0x80 then
		return string.char(cp)
	elseif cp < 0x800 then
		return string.char(0xC0 + floor(cp / 0x40), 0x80 + cp % 0x40)
	elseif cp < 0x10000 then
		return string.char(0xE0 + floor(cp / 0x1000), 0x80 + floor(cp / 0x40) % 0x40, 0x80 + cp % 0x40)
	end
	return string.char(0xF0 + floor(cp / 0x40000), 0x80 + floor(cp / 0x1000) % 0x40,
		0x80 + floor(cp / 0x40) % 0x40, 0x80 + cp % 0x40)
end

local function skip(str, pos)
	return str:find('[^ \t\r\n]', pos) or (#str + 1)
end

local parseValue

local function parseString(str, pos)
	local buf, i = {}, pos + 1
	while true do
		local c = str:sub(i, i)
		if c == '' then fail(pos, 'unterminated string') end
		if c == '"' then return table.concat(buf), i + 1 end
		if c == '\\' then
			local e = str:sub(i + 1, i + 1)
			if e == 'u' then
				local hex = str:sub(i + 2, i + 5)
				if not hex:match('^%x%x%x%x$') then fail(i, 'bad \\u escape') end
				local cp = tonumber(hex, 16)
				i = i + 6
				if cp >= 0xD800 and cp <= 0xDBFF and str:sub(i, i + 1) == '\\u' then
					local lo = tonumber(str:sub(i + 2, i + 5), 16)
					if lo and lo >= 0xDC00 and lo <= 0xDFFF then
						cp = 0x10000 + (cp - 0xD800) * 0x400 + (lo - 0xDC00)
						i = i + 6
					end
				end
				buf[#buf + 1] = utf8char(cp)
			elseif escapes[e] then
				buf[#buf + 1] = escapes[e]
				i = i + 2
			else
				fail(i, 'bad escape')
			end
		else
			local j = str:find('["\\]', i)
			if not j then fail(pos, 'unterminated string') end
			buf[#buf + 1] = str:sub(i, j - 1)
			i = j
		end
	end
end

local function parseNumber(str, pos)
	local s = str:match('^-?%d+%.?%d*[eE][-+]?%d+', pos) or str:match('^-?%d+%.?%d*', pos)
	local n = s and tonumber(s)
	if not n then fail(pos, 'bad number') end
	return n, pos + #s
end

local function parseArray(str, pos)
	local arr, n = {}, 0
	pos = skip(str, pos + 1)
	if str:sub(pos, pos) == ']' then return arr, pos + 1 end
	while true do
		local v
		v, pos = parseValue(str, pos)
		n = n + 1
		arr[n] = v
		pos = skip(str, pos)
		local c = str:sub(pos, pos)
		if c == ']' then return arr, pos + 1 end
		if c ~= ',' then fail(pos, "expected ',' or ']'") end
		pos = skip(str, pos + 1)
	end
end

local function parseObject(str, pos)
	local obj = {}
	pos = skip(str, pos + 1)
	if str:sub(pos, pos) == '}' then return obj, pos + 1 end
	while true do
		if str:sub(pos, pos) ~= '"' then fail(pos, 'expected string key') end
		local k
		k, pos = parseString(str, pos)
		pos = skip(str, pos)
		if str:sub(pos, pos) ~= ':' then fail(pos, "expected ':'") end
		local v
		v, pos = parseValue(str, skip(str, pos + 1))
		obj[k] = v
		pos = skip(str, pos)
		local c = str:sub(pos, pos)
		if c == '}' then return obj, pos + 1 end
		if c ~= ',' then fail(pos, "expected ',' or '}'") end
		pos = skip(str, pos + 1)
	end
end

local literals = { ['true'] = true, ['false'] = false }

parseValue = function(str, pos)
	pos = skip(str, pos)
	local c = str:sub(pos, pos)
	if c == '{' then return parseObject(str, pos) end
	if c == '[' then return parseArray(str, pos) end
	if c == '"' then return parseString(str, pos) end
	if c == '-' or c:match('%d') then return parseNumber(str, pos) end
	for word, value in pairs(literals) do
		if str:sub(pos, pos + #word - 1) == word then return value, pos + #word end
	end
	if str:sub(pos, pos + 3) == 'null' then return JSON.null, pos + 4 end
	fail(pos, c == '' and 'unexpected end of input' or ("unexpected '" .. c .. "'"))
end

-- Encoding -------------------------------------------------------------------

local encodeEscapes = { ['"'] = '\\"', ['\\'] = '\\\\', ['\b'] = '\\b', ['\f'] = '\\f', ['\n'] = '\\n', ['\r'] = '\\r', ['\t'] = '\\t' }

local function encodeString(s)
	return '"' .. s:gsub('[%c"\\]', function(c)
		return encodeEscapes[c] or string.format('\\u%04x', c:byte())
	end) .. '"'
end

local function isArray(t)
	if next(t) == nil then return getmetatable(t) == JSON.arrayMeta end
	local n = 0
	for k in pairs(t) do
		if type(k) ~= 'number' or k < 1 or k % 1 ~= 0 then return false end
		n = n + 1
	end
	return n == #t
end

JSON.arrayMeta = {}

--- Marks an (possibly empty) table to encode as a JSON array.
function JSON.array(t)
	return setmetatable(t or {}, JSON.arrayMeta)
end

local function encodeValue(v, out)
	local t = type(v)
	if v == nil or v == JSON.null then
		out[#out + 1] = 'null'
	elseif t == 'boolean' then
		out[#out + 1] = v and 'true' or 'false'
	elseif t == 'number' then
		if v ~= v or v == math.huge or v == -math.huge then error('cannot encode non-finite number', 0) end
		out[#out + 1] = (v % 1 == 0 and math.abs(v) < 1e15) and string.format('%d', v) or string.format('%.14g', v)
	elseif t == 'string' then
		out[#out + 1] = encodeString(v)
	elseif t == 'table' then
		if isArray(v) then
			out[#out + 1] = '['
			for i = 1, #v do
				if i > 1 then out[#out + 1] = ',' end
				encodeValue(v[i], out)
			end
			out[#out + 1] = ']'
		else
			local keys = {}
			for k in pairs(v) do
				if type(k) ~= 'string' then error('object keys must be strings', 0) end
				keys[#keys + 1] = k
			end
			table.sort(keys)
			out[#out + 1] = '{'
			for i, k in ipairs(keys) do
				if i > 1 then out[#out + 1] = ',' end
				out[#out + 1] = encodeString(k)
				out[#out + 1] = ':'
				encodeValue(v[k], out)
			end
			out[#out + 1] = '}'
		end
	else
		error('cannot encode ' .. t, 0)
	end
end

--- Encodes a Lua value as JSON (object keys sorted for deterministic output).
function JSON.encode(v)
	local out = {}
	encodeValue(v, out)
	return table.concat(out)
end

--- Decodes a JSON document. JSON null becomes JSON.null (so arrays keep their length).
function JSON.decode(str)
	if type(str) ~= 'string' then error('JSON.decode expects a string', 0) end
	local value, pos = parseValue(str, 1)
	pos = skip(str, pos)
	if pos <= #str then fail(pos, 'trailing characters') end
	return value
end

return JSON
