--[[ Lightroom side of the LiveKeySelector protocol (docs/selector-protocol.md).

Pure logic with an injected environment so it runs inside Lightroom and in tests:
  env.readFile(path) -> string|nil      env.writeFile(path, text) -> ok
  env.execute(cmd) -> status            env.sleep(seconds)
  env.now() -> seconds                  env.mkdirs(path)
  env.cancelled() -> bool               env.deleteFile(path)
]]

local JSON = require 'JSON'
local Util = require 'Util'

local KeyFrameSession = {}

KeyFrameSession.PROTOCOL = 1
KeyFrameSession.POLL_SECONDS = 0.5
KeyFrameSession.START_TIMEOUT = 45

--- Deterministic id for a set of photos (same selection ⇒ same session ⇒ resume).
function KeyFrameSession.sessionId(paths)
	local sorted = {}
	for i, p in ipairs(paths) do sorted[i] = p end
	table.sort(sorted)
	local h1, h2 = 5381, 52711
	for _, p in ipairs(sorted) do
		for i = 1, #p + 1 do
			local b = i <= #p and p:byte(i) or 0
			h1 = (h1 * 33 + b) % 4294967296
			h2 = (h2 * 31 + b * 7 + 1) % 4294967296
		end
	end
	return string.format('%08x%08x', h1, h2)
end

--- photos: { {id=, path=}, ... }; opts from the dialog.
function KeyFrameSession.build(photos, opts, dir)
	local paths, list = {}, {}
	for i, p in ipairs(photos) do
		paths[i] = p.path
		list[i] = { id = tostring(p.id), path = p.path }
	end
	return {
		protocolVersion = KeyFrameSession.PROTOCOL,
		sessionId = KeyFrameSession.sessionId(paths),
		photos = JSON.array(list),
		workflow = opts.workflow or 'assisted',
		output = {
			format = opts.format or 'tiff16',
			quality = opts.quality or 0.95,
			dynamicRange = opts.dynamicRange or 'sdr',
			destination = opts.destination or '',
			exposure = opts.exposure or 'strip',
		},
		scoring = {
			mode = opts.sceneMode or 'auto',
			weights = {},
			disabled = JSON.array({}),
			minImprovement = opts.minImprovement or 0.08,
			minConfidence = opts.minConfidence or 'medium',
		},
		eventsPath = dir .. '/events.jsonl',
		statePath = dir .. '/state.json',
	}
end

function KeyFrameSession.launchCommand(appPath, sessionPath)
	return 'open -n -a ' .. Util.shellQuote(appPath) .. ' --args --session ' .. Util.shellQuote(sessionPath)
end

--- Parses complete lines after byte `offset`. Returns events, new offset.
--- A partially written last line is left for the next poll.
function KeyFrameSession.readEvents(text, offset)
	local events = {}
	if not text or #text <= offset then return events, offset end
	local pos = offset + 1
	while true do
		local nl = text:find('\n', pos, true)
		if not nl then break end
		local line = text:sub(pos, nl - 1)
		if line:match('%S') then
			local ok, ev = pcall(JSON.decode, line)
			if ok and type(ev) == 'table' and type(ev.type) == 'string' then events[#events + 1] = ev end
		end
		pos = nl + 1
	end
	return events, pos - 1
end

--- Summarises a previous session's state.json for the resume prompt.
function KeyFrameSession.progress(stateText, total)
	if not stateText then return nil end
	local ok, state = pcall(JSON.decode, stateText)
	if not ok or type(state) ~= 'table' or type(state.decisions) ~= 'table' then return nil end
	local n = 0
	for _, d in pairs(state.decisions) do
		if type(d) == 'table' and d.status ~= 'needsReview' then n = n + 1 end
	end
	return { decided = n, total = total }
end

--- Imports events left over from an earlier run (e.g. Lightroom quit while the
--- selector was still open), then launches the selector and follows its event
--- log until it finishes, exits, or the user cancels in Lightroom.
--- onEvents(events) performs the catalog import for each batch.
--- Returns { reason=, lastSeq=, pid= }.
function KeyFrameSession.run(env, session, sessionPath, appPath, lastSeq, onEvents)
	lastSeq = lastSeq or 0
	local function fresh(events)
		local out = {}
		for _, e in ipairs(events) do
			local seq = tonumber(e.seq) or 0
			if seq > lastSeq then
				lastSeq = seq
				if e.type ~= 'ready' and e.type ~= 'progress' and e.type ~= 'finished' then out[#out + 1] = e end
			end
		end
		return out
	end

	-- 1. Catch up on a previous run; everything before this offset is history.
	local events, offset = KeyFrameSession.readEvents(env.readFile(session.eventsPath), 0)
	local runningPid
	for _, e in ipairs(events) do
		if e.type == 'ready' then runningPid = tonumber(e.pid) elseif e.type == 'finished' then runningPid = nil end
	end
	local old = fresh(events)
	if #old > 0 then onEvents(old) end

	-- 2. Launch — unless a selector for this same session is still open, in which
	--    case attach to it instead of starting a second writer on the same log.
	local pid
	if runningPid and env.execute('kill -0 ' .. runningPid .. ' 2>/dev/null') == 0 then
		pid = runningPid
	else
		env.mkdirs(Util.dirName(sessionPath))
		if not env.writeFile(sessionPath, JSON.encode(session)) then
			return { reason = 'could not write session file ' .. sessionPath, lastSeq = lastSeq }
		end
		local status = env.execute(KeyFrameSession.launchCommand(appPath, sessionPath))
		if status ~= 0 then
			return { reason = 'could not launch the selector app (exit status ' .. tostring(status) .. ')', lastSeq = lastSeq }
		end
	end

	-- 3. Follow.
	local started = env.now()
	local lastAliveCheck = env.now()
	while true do
		local batch
		batch, offset = KeyFrameSession.readEvents(env.readFile(session.eventsPath), offset)
		local finished
		for _, e in ipairs(batch) do
			if e.type == 'ready' then pid = tonumber(e.pid) end
			if e.type == 'finished' then finished = e end
		end
		local new = fresh(batch)
		if #new > 0 then onEvents(new) end
		if finished then return { reason = finished.reason or 'completed', lastSeq = lastSeq, pid = pid } end
		if env.cancelled() then return { reason = 'stopped following in Lightroom', lastSeq = lastSeq, pid = pid } end
		if not pid and env.now() - started > KeyFrameSession.START_TIMEOUT then
			return { reason = 'the selector app did not start', lastSeq = lastSeq }
		end
		if pid and env.now() - lastAliveCheck >= 2 then
			lastAliveCheck = env.now()
			if env.execute('kill -0 ' .. pid .. ' 2>/dev/null') ~= 0 then
				-- Read once more: the app may have written its last events just before exiting.
				batch, offset = KeyFrameSession.readEvents(env.readFile(session.eventsPath), offset)
				new = fresh(batch)
				if #new > 0 then onEvents(new) end
				return { reason = 'the selector app exited unexpectedly', lastSeq = lastSeq, pid = pid }
			end
		end
		env.sleep(KeyFrameSession.POLL_SECONDS)
	end
end

return KeyFrameSession
