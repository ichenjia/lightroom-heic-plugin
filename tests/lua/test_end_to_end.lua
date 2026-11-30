--[[ Runs the real menu scripts under the mock SDK, with the real heictool binary,
on fixtures copied into a folder whose name contains spaces and an apostrophe. ]]

local T = _G.T
local mock = require 'lr_mock'
local PLUGIN = '../../HEICLive.lrplugin'
local FIXTURES = assert(os.getenv('FIXTURES'), 'FIXTURES not set')
local PLUGIN_ID = 'com.softmaxdata.lightroom.heiclive'

local function absPath(p)
	local h = io.popen('cd ' .. mock.sh(p) .. ' && pwd')
	local r = h:read('*l')
	h:close()
	return r
end

local fieldDefs = assert(loadfile(PLUGIN .. '/MetadataDefinition.lua'))().metadataFieldsForPhotos

-- Builds a scratch library and catalog; `targets` are fixture names to select.
local function setup(targets, opts)
	opts = opts or {}
	local h = io.popen('mktemp -d')
	local root = h:read('*l')
	h:close()
	local lib = root .. "/Bob's iPhone trip"
	assert(mock.execute('mkdir -p ' .. mock.sh(lib) .. ' ' .. mock.sh(root .. '/tmp') .. ' && cp '
		.. mock.sh(FIXTURES) .. '/*.HEIC ' .. mock.sh(FIXTURES) .. '/*.MOV ' .. mock.sh(FIXTURES) .. '/*.JPG '
		.. mock.sh(lib)) == 0)
	local catalog = mock.newCatalog(PLUGIN_ID, fieldDefs)
	for _, name in ipairs(targets) do
		catalog.targets[#catalog.targets + 1] = catalog:addExisting(lib .. '/' .. name)
	end
	local state = mock.install {
		catalog = catalog, pluginId = PLUGIN_ID, pluginPath = absPath(PLUGIN), tempDir = root .. '/tmp',
		dialogResult = opts.dialogResult, onDialog = opts.onDialog, cancelAfter = opts.cancelAfter,
	}
	for k, v in pairs(opts.prefs or {}) do state.prefs[k] = v end
	return { root = root, lib = lib, catalog = catalog, state = state }
end

local function teardown(env)
	mock.execute('rm -rf ' .. mock.sh(env.root))
end

local function runMenu(file)
	dofile(PLUGIN .. '/' .. file)
end

local function children(photo)
	local names = {}
	for i, c in ipairs(photo.stackChildren) do names[i] = c.path:match('([^/]+)$') end
	return names
end

local function test(name, targets, opts, body)
	return { name, function()
		local env = setup(targets, opts)
		local ok, err = xpcall(function() body(env) end, debug.traceback)
		teardown(env)
		if not ok then error(err, 0) end
	end }
end

T.suite('End to end (mock Lightroom + real heictool)', {
	test('Read iPhone HEIC Metadata', { 'live.HEIC', 'plain.HEIC', 'live.MOV', 'compat.JPG' }, {}, function(env)
		runMenu('MenuReadMetadata.lua')
		local live, plain = env.catalog.targets[1], env.catalog.targets[2]
		T.eq(live.props.livePhoto, 'yes')
		T.eq(live.props.liveVideo, env.lib .. '/live.MOV')
		T.eq(live.props.livePairing, 'basename+contentIdentifier')
		T.eq(live.props.liveDuration, '1.50 s')
		T.eq(live.props.liveFrames, '45 @ 30 fps')
		T.eq(live.props.keyPhotoTime, '0.70 s')
		T.eq(live.props.contentIdentifier, '7D2E9C1A-4B3F-4E6A-9D10-1F2A3B4C5D6E')
		T.eq(live.props.pixelFormat, '8-bit Display P3')
		T.eq(live.props.auxLayers, 'disparity, portraitMatte, skinMatte, skyMatte')
		T.eq(live.props.gainMap, 'Apple')
		T.eq(live.props.hdrHeadroom, '1.250')
		T.eq(live.props.hdrImageType, 'HDR')
		T.eq(live.props.captureType, 'Photo')
		T.eq(live.props.colorTemperature, '5150 K')
		T.eq(live.props.levelDeviation, '0.7°')
		T.eq(plain.props.livePhoto, 'no')
		T.eq(plain.props.hdrHeadroom, nil)
		T.eq(env.catalog.targets[4].props.livePairing, 'basename')
		local msg = env.state.messages[1]
		T.eq(msg.style, 'info')
		T.contains(msg.message, 'Processed 3 photo(s)')
		T.contains(msg.message, 'live.MOV: not a HEIC or JPEG still')
		T.eq(#env.catalog.writes, 1)
		T.eq(env.state.progress.isDone, true)
	end),

	test('Extract Live Photo Frames with defaults (every 3rd frame, stacked)', { 'live.HEIC' }, {}, function(env)
		runMenu('MenuExtractFrames.lua')
		local live = env.catalog.targets[1]
		local names = children(live)
		-- 45 frames, every 3rd = 15 frames; key photo (21) is on the stride
		T.eq(#names, 15)
		T.eq(names[1], 'live_f000.jpg')
		T.eq(names[8], 'live_f021.jpg')
		local key = live.stackChildren[8]
		T.eq(key.props.heicRole, 'key photo')
		T.eq(key.props.frameOffset, '+0.000 s')
		T.eq(key.props.sourcePhoto, 'live.HEIC')
		T.eq(live.stackChildren[1].props.heicRole, 'live frame')
		T.eq(live.stackChildren[1].props.frameOffset, '-0.700 s')
		T.truthy(mock.exists(env.lib .. '/live_live/live_f042.jpg'))
		T.eq(live.props.livePhoto, 'yes')
		T.contains(env.state.messages[1].message, 'Added 15 file(s)')
		-- dialog choices were saved for next time
		T.eq(env.state.prefs.frames_every, 3)
		T.eq(env.state.prefs.frames_format, 'jpeg')
	end),

	test('Extract frames honours saved prefs; re-running does not duplicate', { 'live.HEIC' },
		{ prefs = { frames_every = 10, frames_format = 'tiff16', frames_stack = false } }, function(env)
		runMenu('MenuExtractFrames.lua')
		local live = env.catalog.targets[1]
		T.eq(#live.stackChildren, 0)
		-- 0, 10, 20, 21(key), 30, 40
		T.eq(#env.catalog.photos, 1 + 6)
		T.truthy(env.catalog:findPhotoByPath(env.lib .. '/live_live/live_f021.tif'))
		T.eq(env.state.dialogs[1].title, 'Extract Live Photo Frames')
		T.resetModules()
		runMenu('MenuExtractFrames.lua')
		T.eq(#env.catalog.photos, 1 + 6)
		T.contains(env.state.messages[2].message, 'Processed 1 photo(s).')
		T.eq(env.state.messages[2].message:find('Added'), nil)
	end),

	test('Frames: renamed pair, burst HEIC, missing video, mismatched pair', {
		'renamed.HEIC', 'burst.HEIC', 'plain.HEIC', 'mismatch.HEIC' }, { prefs = { frames_every = 15 } }, function(env)
		runMenu('MenuExtractFrames.lua')
		local t = env.catalog.targets
		T.eq(table.concat(children(t[1]), ','), 'renamed_f000.jpg,renamed_f015.jpg,renamed_f021.jpg,renamed_f030.jpg')
		T.eq(t[1].props.livePairing, 'contentIdentifier')
		T.eq(table.concat(children(t[2]), ','), 'burst_i000.jpg,burst_i001.jpg,burst_i002.jpg')
		T.eq(t[2].stackChildren[2].props.heicRole, 'burst image')
		T.eq(#t[3].stackChildren, 0)
		T.eq(#t[4].stackChildren, 0)
		local msg = env.state.messages[1].message
		T.contains(msg, 'Processed 2 photo(s). Added 7 file(s)')
		T.contains(msg, 'plain.HEIC: no Live Photo video (.MOV) found next to it')
		T.contains(msg, 'mismatch.HEIC: no Live Photo video')
	end),

	test('Cancelling the dialog does nothing', { 'live.HEIC' }, { dialogResult = 'cancel' }, function(env)
		runMenu('MenuExtractFrames.lua')
		T.eq(#env.catalog.photos, 1)
		T.eq(#env.state.messages, 0)
		T.eq(#env.catalog.writes, 0)
	end),

	test('Progress cancel stops early', { 'live.HEIC', 'renamed.HEIC' }, { cancelAfter = 1 }, function(env)
		runMenu('MenuReadMetadata.lua')
		T.eq(env.catalog.targets[1].props.livePhoto, 'yes')
		T.eq(env.catalog.targets[2].props.livePhoto, nil)
		T.contains(env.state.messages[1].message, 'Cancelled')
	end),

	test('Extract Depth, Mattes and Gain Map', { 'live.HEIC', 'plain.HEIC' }, {}, function(env)
		runMenu('MenuExtractLayers.lua')
		local live = env.catalog.targets[1]
		T.eq(table.concat(children(live), ','),
			'live_disparity.tif,live_portraitMatte.tif,live_skinMatte.tif,live_skyMatte.tif,live_hdrGainMap.tif')
		T.eq(live.stackChildren[1].props.heicRole, 'disparity')
		T.eq(live.stackChildren[1].props.layerRange, '0.200 – 1.800')
		T.truthy(mock.exists(env.lib .. '/live_layers/live_skyMatte.tif'))
		T.contains(env.state.messages[1].message, 'plain.HEIC: no depth, matte or gain map data')
	end),

	test('Tool errors surface as warnings, not crashes', { 'live.HEIC' }, {}, function(env)
		-- break the file after it was added to the catalog
		local f = io.open(env.lib .. '/live.HEIC', 'wb')
		f:write('not an image')
		f:close()
		runMenu('MenuReadMetadata.lua')
		local msg = env.state.messages[1]
		T.eq(msg.style, 'warning')
		T.contains(msg.message, 'live.HEIC: cannot read image')
		T.eq(#env.catalog.writes, 0)
	end),

	test('No selection shows a hint', {}, {}, function(env)
		runMenu('MenuExtractFrames.lua')
		T.contains(env.state.messages[1].message, 'Select one or more photos')
	end),

	test('Runner repairs the executable bit before running', { 'plain.HEIC' }, {}, function(env)
		runMenu('MenuReadMetadata.lua')
		T.contains(env.state.executed[1], 'chmod +x ')
		T.contains(env.state.executed[1], '/bin/heictool')
	end),
})
