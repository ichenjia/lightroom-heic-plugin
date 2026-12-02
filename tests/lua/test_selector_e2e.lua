--[[ Select Live Photo Key Frames, end to end: the real menu script under the mock
SDK launches the real LiveKeySelector binary (headless, scripted decisions) with
the real heictool core; events are imported into the fake catalog. ]]

local T = _G.T
local mock = require 'lr_mock'
local JSON = require 'JSON'
local PLUGIN = '../../HEICLive.lrplugin'
local FIXTURES = assert(os.getenv('FIXTURES'), 'FIXTURES not set')
local PLUGIN_ID = 'com.softmaxdata.lightroom.heiclive'
local fieldDefs = assert(loadfile(PLUGIN .. '/MetadataDefinition.lua'))().metadataFieldsForPhotos

local function capture(cmd)
	local h = io.popen(cmd)
	local r = h:read('*a')
	h:close()
	return (r:gsub('%s+$', ''))
end

local function setup(targets, opts)
	opts = opts or {}
	local root = capture('mktemp -d')
	local lib = root .. "/Zoë's iPhone 写真"
	assert(mock.execute('mkdir -p ' .. mock.sh(lib) .. ' ' .. mock.sh(root .. '/tmp') .. ' && cp '
		.. mock.sh(FIXTURES) .. '/*.HEIC ' .. mock.sh(FIXTURES) .. '/*.MOV ' .. mock.sh(lib)) == 0)
	local catalog = mock.newCatalog(PLUGIN_ID, fieldDefs)
	for _, name in ipairs(targets) do
		catalog.targets[#catalog.targets + 1] = catalog:addExisting(lib .. '/' .. name)
	end
	local script = root .. '/script.json'
	local f = io.open(script, 'w')
	f:write(JSON.encode(opts.script or { default = 'auto' }))
	f:close()
	local env = { root = root, lib = lib, catalog = catalog, script = script }
	env.state = mock.install {
		catalog = catalog, pluginId = PLUGIN_ID, pluginPath = capture('cd ' .. PLUGIN .. ' && pwd'),
		tempDir = root .. '/tmp', appDataDir = root .. '/appData', selectorScript = script,
		dialogResult = opts.dialogResult, prefsTable = opts.prefs, onLaunch = opts.onLaunch,
		-- Simulates the user editing dialog controls: changes the bound property table.
		onDialog = function(t) if env.onDialog then env.onDialog(t.contents.bind_to_object) end end,
	}
	return env
end

local function setScript(env, script)
	local f = io.open(env.script, 'w')
	f:write(JSON.encode(script))
	f:close()
end

local function run() dofile(PLUGIN .. '/MenuSelectKeyFrames.lua') end

local function names(photo)
	local out = {}
	for i, c in ipairs(photo.stackChildren) do out[i] = c.path:match('([^/]+)$') end
	return table.concat(out, ',')
end

local function sha(path) return capture('shasum -a 256 ' .. mock.sh(path) .. ' | cut -c1-64') end

local function test(name, targets, opts, body)
	return { name, function()
		local env = setup(targets, opts)
		local ok, err = xpcall(function() body(env) end, debug.traceback)
		mock.execute('rm -rf ' .. mock.sh(env.root))
		if not ok then error(err, 0) end
	end }
end

T.suite('Select Live Photo Key Frames (mock Lightroom + real selector app)', {
	test('assisted batch: recommendations, explicit frames, review, errors', {
		'analysis.HEIC', 'live.HEIC', 'vfr.HEIC', 'plain.HEIC', 'corrupt.HEIC', 'live.MOV' },
		{ script = { default = 'auto', photos = { ['live.HEIC'] = { action = 'frames', frames = { 3, 21, 30 } } } } },
		function(env)
			local t = env.catalog.targets
			t[1].raw.rating = 4
			t[1].raw.label = 'Red'
			t[1].keywords = { 'kw:family' }
			t[1].develop = { Exposure2012 = 0.5, CropTop = 0.1 }
			local hashes = { sha(env.lib .. '/analysis.HEIC'), sha(env.lib .. '/analysis.MOV') }
			run()
			-- exact command built by the plugin
			T.eq(#env.state.launches, 1)
			T.contains(env.state.launches[1].app, '/bin/LiveKeySelector.app')
			-- analysis: best recommendation extracted, stacked, described
			T.eq(names(t[1]), 'analysis_LIVE_F0039.tif')
			local frame = t[1].stackChildren[1]
			T.eq(frame.props.heicRole, 'selected frame')
			T.eq(frame.props.sourcePhoto, 'analysis.HEIC')
			T.contains(frame.props.selectionReason, 'Recommendation #1')
			T.contains(frame.props.selectionReason, 'Less blur than the original key frame')
			T.contains(frame.props.inheritedExposure, 'not measured for this frame')
			T.eq(frame.props.frameOffset, '+1.133 s')
			T.eq(t[1].props.keyFrameStatus, 'alternative selected (frame 39)')
			-- rating / label / keywords copied; develop settings NOT copied by default
			T.eq(frame.raw.rating, 4)
			T.eq(frame.raw.label, 'Red')
			T.eq(frame.keywords[1], 'kw:family')
			T.eq(next(frame.develop), nil)
			-- live: key-photo frame 21 is not duplicated, the other two are imported
			T.eq(names(t[2]), 'live_LIVE_F0003.tif,live_LIVE_F0030.tif')
			T.eq(t[2].props.keyFrameStatus, 'alternative selected (frame 3, 30)')
			-- vfr: flagged, nothing imported
			T.eq(t[3].props.keyFrameStatus, 'needs review')
			T.eq(#t[3].stackChildren, 0)
			local msg = env.state.messages[1].message
			T.contains(msg, 'Processed 5 photo(s). Added 3 file(s)')
			T.contains(msg, 'live.MOV: not a HEIC or JPEG still')
			T.contains(msg, 'vfr.HEIC: flagged for review')
			T.contains(msg, 'plain.HEIC: no Live Photo video found')
			T.contains(msg, 'corrupt.HEIC: Live Photo video corrupt.MOV is damaged')
			T.eq(t[4].props.keyFrameStatus, 'error: no Live Photo video found for plain.HEIC')
			-- originals untouched, one write transaction per event batch
			T.eq(sha(env.lib .. '/analysis.HEIC'), hashes[1])
			T.eq(sha(env.lib .. '/analysis.MOV'), hashes[2])
			for _, w in ipairs(env.catalog.writes) do T.eq(w, 'Live Key Photos') end
		end),

	test('choosing the original key photo writes nothing', { 'live.HEIC', 'analysis.HEIC' },
		{ script = { default = 'original' } }, function(env)
			run()
			for _, p in ipairs(env.catalog.targets) do
				T.eq(#p.stackChildren, 0)
				T.eq(p.props.keyFrameStatus, 'original kept')
			end
			T.eq(capture('ls ' .. mock.sh(env.lib) .. ' | grep -c _LIVE_ || true'), '0')
		end),

	test('cancel and resume without duplicates', { 'analysis.HEIC', 'live.HEIC', 'renamed.HEIC' },
		{ script = { default = 'best', stopAfter = 1 } }, function(env)
			run()
			local t = env.catalog.targets
			T.eq(#t[1].stackChildren, 1)
			T.eq(t[2].props.keyFrameStatus, nil)
			T.contains(env.state.messages[1].message, 'Cancelled before finishing.')
			T.contains(env.state.messages[1].message, 'resume')
			-- second run on the same photos resumes the same session
			setScript(env, { default = 'best' })
			T.resetModules()
			run()
			T.eq(#t[1].stackChildren, 1)                  -- not re-imported
			T.truthy(t[2].props.keyFrameStatus ~= nil)
			T.truthy(t[3].props.keyFrameStatus ~= nil)
			T.contains(env.state.messages[2].message, 'Processed 2 photo(s)')
			T.eq(env.state.launches[1].session, env.state.launches[2].session)
			-- start over: decisions forgotten, existing files reused, still no duplicates
			T.resetModules()
			local before = #env.catalog.photos
			env.onDialog = function(props) props.startOver = true end
			run()
			env.onDialog = nil
			T.eq(#env.catalog.photos, before)
			T.contains(env.state.messages[3].message, 'Processed 3 photo(s)')
		end),

	test('custom destination folder and develop copy without crop', { 'analysis.HEIC' },
		{ script = { default = 'best' },
		  prefs = { selector_useFolder = true, selector_copyDevelop = true, selector_format = 'jpeg' } },
		function(env)
			local dest = env.root .. '/Selected Frames'
			env.state.prefs.selector_destination = dest
			env.catalog.targets[1].develop = { Exposure2012 = 0.5, CropTop = 0.1, CropAngle = 2 }
			run()
			local frame = env.catalog.targets[1].stackChildren[1]
			T.eq(frame.path, dest .. '/analysis_LIVE_F0039.jpg')
			T.eq(frame.develop.Exposure2012, 0.5)
			T.eq(frame.develop.CropTop, nil)
			T.eq(frame.develop.CropAngle, nil)
		end),

	test('selector crash is reported and resumable', { 'live.HEIC' },
		{ onLaunch = function(_, session)
			local s = JSON.decode(mock.readFile(session))
			local f = io.open(s.eventsPath, 'a')
			f:write(JSON.encode({ seq = 1, type = 'ready', pid = 999999 }) .. '\n')
			f:close()
			return 0
		end }, function(env)
			run()
			local msg = env.state.messages[1]
			T.eq(msg.style, 'warning')
			T.contains(msg.message, 'exited unexpectedly')
			T.contains(msg.message, 'resume')
		end),

	test('cancelled dialog launches nothing', { 'live.HEIC' }, { dialogResult = 'cancel' }, function(env)
		run()
		T.eq(#env.state.launches, 0)
	end),
})
