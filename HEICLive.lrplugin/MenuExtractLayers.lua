local LrBinding = import 'LrBinding'
local LrDialogs = import 'LrDialogs'
local LrFunctionContext = import 'LrFunctionContext'
local LrPrefs = import 'LrPrefs'
local LrView = import 'LrView'

local Actions = require 'Actions'
local Runner = require 'Runner'

local TITLE = 'Extract Depth, Mattes and Gain Map'

local DEFAULTS = { stack = true, nativeSize = false, overwrite = false }

local function prepare(photos)
	local prefs = LrPrefs.prefsForPlugin()
	return LrFunctionContext.callWithContext('HEICLiveLayersDialog', function(context)
		local props = LrBinding.makePropertyTable(context)
		for k, v in pairs(DEFAULTS) do
			local saved = prefs['layers_' .. k]
			if saved == nil then props[k] = v else props[k] = saved end
		end
		local f = LrView.osFactory()
		local bind = LrView.bind
		local contents = f:column {
			bind_to_object = props,
			spacing = f:control_spacing(),
			f:static_text {
				title = string.format('%d photo(s) selected. Each auxiliary image (depth/disparity, portrait matte,\n'
					.. 'skin/hair/teeth/glasses/sky mattes, HDR gain map) is saved as a 16-bit grayscale TIFF.\n'
					.. 'Lightroom cannot use these as masks directly; use them in Photoshop or other tools.', #photos),
			},
			f:checkbox { title = 'Stack layers with the original photo', value = bind 'stack' },
			f:checkbox { title = 'Keep native (smaller) resolution instead of matching the photo', value = bind 'nativeSize' },
			f:checkbox { title = 'Re-extract layers that already exist on disk', value = bind 'overwrite' },
		}
		local result = LrDialogs.presentModalDialog { title = TITLE, contents = contents, actionVerb = 'Extract' }
		if result ~= 'ok' then return nil end
		local opts = {}
		for k in pairs(DEFAULTS) do
			opts[k] = props[k]
			prefs['layers_' .. k] = props[k]
		end
		return opts
	end)
end

Runner.start { title = TITLE, prepare = prepare, work = Actions.extractLayers }
