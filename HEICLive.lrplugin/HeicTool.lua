--[[ Runs the bundled heictool binary and decodes its JSON.

The environment is injected so this module runs both inside Lightroom (see
LrEnv.lua) and in the plain-Lua test suite:
  env.toolPath            absolute path to heictool
  env.execute(cmd)        runs a shell command, returns exit status
  env.readFile(path)      file contents or nil
  env.tempFile(name)      unique temp path
  env.deleteFile(path)
]]

local JSON = require 'JSON'
local Util = require 'Util'

local HeicTool = {}
HeicTool.__index = HeicTool

function HeicTool.new(env)
	return setmetatable({ env = env }, HeicTool)
end

function HeicTool:command(args, outFile, errFile)
	local parts = { Util.shellQuote(self.env.toolPath) }
	for _, a in ipairs(args) do parts[#parts + 1] = Util.shellQuote(a) end
	return table.concat(parts, ' ') .. ' > ' .. Util.shellQuote(outFile) .. ' 2> ' .. Util.shellQuote(errFile)
end

--- Returns decoded result table, or nil + error message.
function HeicTool:run(args)
	local env = self.env
	local outFile, errFile = env.tempFile('out.json'), env.tempFile('err.txt')
	local status = env.execute(self:command(args, outFile, errFile))
	local text, stderr = env.readFile(outFile), env.readFile(errFile)
	env.deleteFile(outFile)
	env.deleteFile(errFile)

	if not text or text:match('^%s*$') then
		local msg = 'heictool produced no output (exit status ' .. tostring(status) .. ')'
		if stderr and stderr:match('%S') then msg = msg .. ': ' .. stderr:gsub('%s+$', '') end
		if status == 126 or status == 32256 then msg = msg .. ' — is bin/heictool executable?' end
		return nil, msg
	end
	local ok, data = pcall(JSON.decode, text)
	if not ok or type(data) ~= 'table' then
		return nil, 'could not parse heictool output: ' .. tostring(data)
	end
	if data.ok ~= true then
		return nil, type(data.error) == 'string' and data.error or 'heictool failed'
	end
	return data
end

function HeicTool:info(path, opts)
	local args = { 'info', path }
	if opts and opts.noScan then args[#args + 1] = '--no-scan' end
	return self:run(args)
end

local function outputArgs(args, opts)
	if opts.format then args[#args + 1] = '--format'; args[#args + 1] = opts.format end
	if opts.quality then args[#args + 1] = '--quality'; args[#args + 1] = string.format('%.2f', opts.quality) end
	if opts.prefix then args[#args + 1] = '--prefix'; args[#args + 1] = opts.prefix end
	if opts.overwrite then args[#args + 1] = '--overwrite' end
	return args
end

function HeicTool:frames(video, outDir, opts)
	opts = opts or {}
	local args = outputArgs({ 'frames', video, '--out', outDir }, opts)
	if opts.every then args[#args + 1] = '--every'; args[#args + 1] = tostring(math.floor(opts.every)) end
	if opts.max and opts.max > 0 then args[#args + 1] = '--max'; args[#args + 1] = tostring(math.floor(opts.max)) end
	if opts.still then args[#args + 1] = '--still'; args[#args + 1] = opts.still end
	return self:run(args)
end

function HeicTool:images(path, outDir, opts)
	return self:run(outputArgs({ 'images', path, '--out', outDir }, opts or {}))
end

function HeicTool:layers(path, outDir, opts)
	opts = opts or {}
	local args = { 'layers', path, '--out', outDir }
	if opts.prefix then args[#args + 1] = '--prefix'; args[#args + 1] = opts.prefix end
	if opts.nativeSize then args[#args + 1] = '--no-match-size' end
	if opts.overwrite then args[#args + 1] = '--overwrite' end
	return self:run(args)
end

return HeicTool
