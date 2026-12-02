-- KeyFrameSession (selector protocol) and JSON.encode, with a fake environment.
local T = _G.T

local function fakeEnv(opts)
	opts = opts or {}
	local env = { files = opts.files or {}, executed = {}, clock = 0, sleeps = 0, alive = opts.alive or {} }
	env.readFile = function(p) return env.files[p] end
	env.writeFile = function(p, t) env.files[p] = t; return true end
	env.deleteFile = function(p) env.files[p] = nil end
	env.mkdirs = function() end
	env.now = function() return env.clock end
	env.sleep = function(s) env.clock = env.clock + s; env.sleeps = env.sleeps + 1; if opts.onSleep then opts.onSleep(env) end end
	env.cancelled = function() return opts.cancelAt ~= nil and env.clock >= opts.cancelAt end
	env.execute = function(cmd)
		env.executed[#env.executed + 1] = cmd
		local pid = cmd:match('^kill %-0 (%d+)')
		if pid then return env.alive[tonumber(pid)] and 0 or 1 end
		if opts.onLaunch then return opts.onLaunch(env, cmd) end
		return 0
	end
	return env
end

local function line(t)
	return (require 'JSON').encode(t) .. '\n'
end

T.suite('JSON.encode', {
	{ 'round trip and determinism', function()
		local JSON = require 'JSON'
		local v = { b = 1, a = { 1, 2.5, 'x' }, c = { d = true, e = JSON.null }, s = 'q"\\\n\t☃', empty = {}, arr = JSON.array({}) }
		local s = JSON.encode(v)
		T.eq(s, '{"a":[1,2.5,"x"],"arr":[],"b":1,"c":{"d":true,"e":null},"empty":{},"s":"q\\"\\\\\\n\\t☃"}')
		local back = JSON.decode(s)
		T.eq(back.s, v.s)
		T.eq(back.a[2], 2.5)
		T.eq(JSON.encode(0.95), '0.95')
		T.eq(JSON.encode(-3), '-3')
		T.eq(JSON.encode('\1'), '"\\u0001"')
	end },
	{ 'rejects unencodable values', function()
		local JSON = require 'JSON'
		T.raises(function() JSON.encode({ [1] = 1, x = 2 }) end, 'keys must be strings')
		T.raises(function() JSON.encode(0 / 0) end, 'non%-finite')
		T.raises(function() JSON.encode(print) end, 'cannot encode')
	end },
})

T.suite('KeyFrameSession', {
	{ 'session id is deterministic and order independent', function()
		local K = require 'KeyFrameSession'
		local a = K.sessionId({ '/x/IMG_1.HEIC', '/x/IMG_2.HEIC' })
		T.eq(a, K.sessionId({ '/x/IMG_2.HEIC', '/x/IMG_1.HEIC' }))
		T.truthy(a:match('^%x+$') and #a == 16)
		T.truthy(a ~= K.sessionId({ '/x/IMG_1.HEIC' }))
		T.truthy(K.sessionId({ '/x/ab', '/x/c' }) ~= K.sessionId({ '/x/a', '/x/bc' }))
	end },
	{ 'build produces the documented session', function()
		local K, JSON = require 'KeyFrameSession', require 'JSON'
		local s = K.build({ { id = 7, path = "/p/Bob's IMG.HEIC" } }, { workflow = 'auto', format = 'heic', dynamicRange = 'hdr',
			sceneMode = 'group', minImprovement = 0.1 }, '/sessions/abc')
		local back = JSON.decode(JSON.encode(s))
		T.eq(back.protocolVersion, 1)
		T.eq(back.photos[1].id, '7')
		T.eq(back.photos[1].path, "/p/Bob's IMG.HEIC")
		T.eq(back.workflow, 'auto')
		T.eq(back.output.format, 'heic')
		T.eq(back.output.dynamicRange, 'hdr')
		T.eq(back.output.destination, '')
		T.eq(back.scoring.mode, 'group')
		T.eq(back.scoring.minImprovement, 0.1)
		T.eq(#back.scoring.disabled, 0)
		T.eq(back.eventsPath, '/sessions/abc/events.jsonl')
		T.eq(back.statePath, '/sessions/abc/state.json')
	end },
	{ 'launch command quotes paths', function()
		local K = require 'KeyFrameSession'
		T.eq(K.launchCommand("/Plug ins/x's.app", '/s/session.json'),
			"open -n -a '/Plug ins/x'\\''s.app' --args --session '/s/session.json'")
	end },
	{ 'readEvents keeps partial lines for the next poll', function()
		local K = require 'KeyFrameSession'
		local text = line({ seq = 1, type = 'ready' }) .. line({ seq = 2, type = 'skipped' }) .. '{"seq":3,"ty'
		local ev, off = K.readEvents(text, 0)
		T.eq(#ev, 2)
		T.eq(ev[2].type, 'skipped')
		local more = text .. 'pe":"finished"}\n'
		ev, off = K.readEvents(more, off)
		T.eq(#ev, 1)
		T.eq(ev[1].type, 'finished')
		T.eq(off, #more)
		ev = K.readEvents('garbage\n' .. line({ seq = 4, type = 'x' }), 0)
		T.eq(#ev, 1) -- malformed lines are ignored
	end },
	{ 'progress summary from state', function()
		local K = require 'KeyFrameSession'
		local p = K.progress('{"decisions":{"/a":{"status":"selected"},"/b":{"status":"needsReview"},"/c":{"status":"skipped"}}}', 5)
		T.eq(p.decided, 2)
		T.eq(K.progress(nil, 5), nil)
		T.eq(K.progress('not json', 5), nil)
	end },
	{ 'run: catch-up, launch, follow until finished', function()
		local K = require 'KeyFrameSession'
		local ev = '/s/events.jsonl'
		local env = fakeEnv({
			files = { [ev] = line({ seq = 1, type = 'ready', pid = 1 }) .. line({ seq = 2, type = 'selected', photoId = 'a' })
				.. line({ seq = 3, type = 'finished', reason = 'cancelled' }) },
			onLaunch = function(e)
				e.files[ev] = e.files[ev] .. line({ seq = 4, type = 'ready', pid = 42 })
				return 0
			end,
			onSleep = function(e)
				if e.sleeps == 2 then e.files[ev] = e.files[ev] .. line({ seq = 5, type = 'keptOriginal', photoId = 'b' }) end
				if e.sleeps == 3 then e.files[ev] = e.files[ev] .. line({ seq = 6, type = 'finished', reason = 'completed' }) end
			end,
			alive = { [42] = true },
		})
		local batches = {}
		local r = K.run(env, { eventsPath = ev }, '/s/session.json', '/app', 1, function(b) batches[#batches + 1] = b end)
		T.eq(r.reason, 'completed')
		T.eq(r.lastSeq, 6)
		T.eq(r.pid, 42)
		T.eq(#batches, 2)
		T.eq(batches[1][1].photoId, 'a')      -- catch-up of seq 2 (seq 1 already imported earlier)
		T.eq(batches[2][1].type, 'keptOriginal')
		T.truthy(env.files['/s/session.json'])  -- session written before launch
		T.contains(env.executed[1], "open -n -a '/app'")
	end },
	{ 'run: old finished event does not end a resumed session', function()
		local K = require 'KeyFrameSession'
		local ev = '/s/events.jsonl'
		local env = fakeEnv({
			files = { [ev] = line({ seq = 1, type = 'finished', reason = 'cancelled' }) },
			onLaunch = function(e) e.files[ev] = e.files[ev] .. line({ seq = 2, type = 'ready', pid = 5 }); return 0 end,
			onSleep = function(e) if e.sleeps == 1 then e.files[ev] = e.files[ev] .. line({ seq = 3, type = 'finished', reason = 'completed' }) end end,
			alive = { [5] = true },
		})
		local r = K.run(env, { eventsPath = ev }, '/s/session.json', '/app', 0, function() end)
		T.eq(r.reason, 'completed')
		T.eq(r.lastSeq, 3)
	end },
	{ 'run: attaches to a selector that is still open instead of launching another', function()
		local K = require 'KeyFrameSession'
		local ev = '/s/events.jsonl'
		local env = fakeEnv({
			files = { [ev] = line({ seq = 1, type = 'ready', pid = 314 }) .. line({ seq = 2, type = 'skipped', photoId = 'a' }) },
			alive = { [314] = true },
			onSleep = function(e) e.files[ev] = e.files[ev] .. line({ seq = 3, type = 'finished', reason = 'completed' }) end,
		})
		local r = K.run(env, { eventsPath = ev }, '/s/session.json', '/app', 0, function() end)
		T.eq(r.reason, 'completed')
		for _, c in ipairs(env.executed) do T.eq(c:find('open -n', 1, true), nil) end
	end },
	{ 'run: detects a crashed app', function()
		local K = require 'KeyFrameSession'
		local ev = '/s/events.jsonl'
		local env = fakeEnv({
			onLaunch = function(e) e.files[ev] = line({ seq = 1, type = 'ready', pid = 77 }) .. line({ seq = 2, type = 'skipped', photoId = 'z' }); return 0 end,
			alive = {},
		})
		local got = 0
		local r = K.run(env, { eventsPath = ev }, '/s/session.json', '/app', 0, function(b) got = got + #b end)
		T.eq(r.reason, 'the selector app exited unexpectedly')
		T.eq(got, 1)
	end },
	{ 'run: launch failure, start timeout, cancellation', function()
		local K = require 'KeyFrameSession'
		local r = K.run(fakeEnv({ onLaunch = function() return 256 end }), { eventsPath = '/e' }, '/s', '/app', 0, function() end)
		T.contains(r.reason, 'could not launch')
		r = K.run(fakeEnv(), { eventsPath = '/e' }, '/s', '/app', 0, function() end)
		T.eq(r.reason, 'the selector app did not start')
		local ev = '/e'
		r = K.run(fakeEnv({ cancelAt = 3, alive = { [9] = true },
			onLaunch = function(e) e.files[ev] = line({ seq = 1, type = 'ready', pid = 9 }); return 0 end }),
			{ eventsPath = ev }, '/s', '/app', 0, function() end)
		T.eq(r.reason, 'stopped following in Lightroom')
	end },
})
