-- Static checks on the plugin bundle that Lightroom would otherwise only report at load time.
local T = _G.T
local PLUGIN = '../../HEICLive.lrplugin'
local mock = require 'lr_mock'

local function load(name)
	local chunk = assert(loadfile(PLUGIN .. '/' .. name))
	return chunk()
end

T.suite('Plugin structure', {
	{ 'every plugin file compiles as Lua 5.1', function()
		local p = io.popen('ls ' .. PLUGIN .. '/*.lua')
		local n = 0
		for f in p:lines() do
			assert(loadfile(f))
			n = n + 1
		end
		p:close()
		T.truthy(n >= 12, 'found ' .. n .. ' files')
	end },
	{ 'Info.lua references existing files', function()
		local info = load('Info.lua')
		T.eq(info.LrToolkitIdentifier, 'com.softmaxdata.lightroom.heiclive')
		T.truthy(info.LrSdkVersion >= info.LrSdkMinimumVersion)
		for _, list in ipairs({ info.LrLibraryMenuItems, info.LrExportMenuItems }) do
			T.eq(#list, 4)
			for _, item in ipairs(list) do
				T.truthy(mock.exists(PLUGIN .. '/' .. item.file), item.file)
				T.truthy(type(item.title) == 'string' and not item.title:find('&', 1, true), 'menu title ' .. item.title)
			end
		end
		T.truthy(mock.exists(PLUGIN .. '/' .. info.LrMetadataProvider))
		T.truthy(mock.exists(PLUGIN .. '/' .. info.LrMetadataTagsetFactory))
	end },
	{ 'metadata definition matches Fields', function()
		local def = load('MetadataDefinition.lua')
		T.truthy(type(def.schemaVersion) == 'number')
		local seen = {}
		for _, f in ipairs(def.metadataFieldsForPhotos) do
			T.truthy(f.id:match('^[%a][%w]*$'), 'bad id ' .. f.id)
			T.eq(seen[f.id], nil, 'duplicate ' .. f.id)
			T.eq(f.dataType, 'string')
			T.truthy(f.title)
			seen[f.id] = true
		end
		local Fields = require 'Fields'
		local used = {}
		for _, ids in ipairs({ Fields.INFO_IDS, Fields.DERIVED_IDS, Fields.SELECTOR_IDS }) do
			for _, id in ipairs(ids) do
				T.truthy(seen[id], 'Fields uses undeclared field ' .. id)
				used[id] = true
			end
		end
		for id in pairs(seen) do T.truthy(used[id], 'declared field never written: ' .. id) end
	end },
	{ 'tagset points at this plugin', function()
		local tagset = load('MetadataTagset.lua')
		local found = false
		for _, item in ipairs(tagset.items) do
			if item == 'com.softmaxdata.lightroom.heiclive.*' then found = true end
		end
		T.truthy(found)
	end },
	{ 'bundled selector app is a signed universal macOS 13+ bundle', function()
		local app = PLUGIN .. '/bin/LiveKeySelector.app'
		T.eq(mock.execute('test -x ' .. app .. '/Contents/MacOS/LiveKeySelector'), 0)
		T.eq(mock.execute('codesign --verify ' .. app .. ' 2>/dev/null'), 0)
		local p = io.popen('lipo -archs ' .. app .. '/Contents/MacOS/LiveKeySelector')
		local archs = p:read('*a')
		p:close()
		T.contains(archs, 'arm64')
		T.contains(archs, 'x86_64')
		local plist = mock.readFile(app .. '/Contents/Info.plist')
		T.contains(plist, '<string>13.0</string>')
		T.contains(plist, 'com.softmaxdata.heiclive.selector')
	end },
	{ 'bundled heictool is an executable universal binary', function()
		local bin = PLUGIN .. '/bin/heictool'
		T.eq(mock.execute('test -x ' .. bin), 0)
		local p = io.popen('lipo -archs ' .. bin)
		local archs = p:read('*a')
		p:close()
		T.contains(archs, 'arm64')
		T.contains(archs, 'x86_64')
	end },
})
