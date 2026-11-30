-- HeicTool.lua against a fake environment (no binary needed).
local T = _G.T

local function fakeEnv(output, status, stderr)
	local env = { toolPath = '/Plug ins/HEIC.lrplugin/bin/heictool', commands = {}, deleted = {} }
	local files = {}
	env.tempFile = function(name) return '/tmp/t-' .. name end
	env.execute = function(cmd)
		env.commands[#env.commands + 1] = cmd
		files['/tmp/t-out.json'] = output
		files['/tmp/t-err.txt'] = stderr
		return status or 0
	end
	env.readFile = function(p) return files[p] end
	env.deleteFile = function(p) env.deleted[#env.deleted + 1] = p end
	return env
end

T.suite('HeicTool wrapper', {
	{ 'builds quoted command with redirects', function()
		local HeicTool = require 'HeicTool'
		local env = fakeEnv('{"ok":true}')
		HeicTool.new(env):frames("/Bob's/IMG 1.MOV", '/out dir', { format = 'tiff16', quality = 0.9, every = 3, max = 10,
			still = '/s.HEIC', prefix = 'IMG 1', overwrite = true })
		T.eq(env.commands[1], "'/Plug ins/HEIC.lrplugin/bin/heictool' 'frames' '/Bob'\\''s/IMG 1.MOV' '--out' '/out dir'"
			.. " '--format' 'tiff16' '--quality' '0.90' '--prefix' 'IMG 1' '--overwrite' '--every' '3' '--max' '10'"
			.. " '--still' '/s.HEIC' > '/tmp/t-out.json' 2> '/tmp/t-err.txt'")
		T.eq(#env.deleted, 2)
	end },
	{ 'max 0 means unlimited and is omitted', function()
		local HeicTool = require 'HeicTool'
		local env = fakeEnv('{"ok":true}')
		HeicTool.new(env):frames('/v.MOV', '/o', { max = 0 })
		T.eq(env.commands[1]:find('--max', 1, true), nil)
	end },
	{ 'layers and info flags', function()
		local HeicTool = require 'HeicTool'
		local env = fakeEnv('{"ok":true}')
		local tool = HeicTool.new(env)
		tool:layers('/p.HEIC', '/o', { nativeSize = true })
		tool:info('/p.HEIC', { noScan = true })
		T.contains(env.commands[1], "'layers' '/p.HEIC' '--out' '/o' '--no-match-size'")
		T.contains(env.commands[2], "'info' '/p.HEIC' '--no-scan'")
	end },
	{ 'success returns decoded table', function()
		local HeicTool = require 'HeicTool'
		local r = HeicTool.new(fakeEnv('{"ok":true,"frames":[{"index":3}]}\n')):run({ 'x' })
		T.eq(r.frames[1].index, 3)
	end },
	{ 'tool-reported error', function()
		local HeicTool = require 'HeicTool'
		local r, err = HeicTool.new(fakeEnv('{"ok":false,"error":"file not found: /x"}', 256)):run({ 'x' })
		T.eq(r, nil)
		T.eq(err, 'file not found: /x')
	end },
	{ 'no output includes stderr and exec hint', function()
		local HeicTool = require 'HeicTool'
		local r, err = HeicTool.new(fakeEnv(nil, 32256, 'sh: heictool: Permission denied\n')):run({ 'x' })
		T.eq(r, nil)
		T.contains(err, 'no output (exit status 32256): sh: heictool: Permission denied')
		T.contains(err, 'executable')
	end },
	{ 'garbage output', function()
		local HeicTool = require 'HeicTool'
		local _, err = HeicTool.new(fakeEnv('Segmentation fault')):run({ 'x' })
		T.contains(err, 'could not parse heictool output')
	end },
})
