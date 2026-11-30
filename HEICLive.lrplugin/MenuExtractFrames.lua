local LrBinding = import 'LrBinding'
local LrDialogs = import 'LrDialogs'
local LrFunctionContext = import 'LrFunctionContext'
local LrPrefs = import 'LrPrefs'
local LrView = import 'LrView'

local Actions = require 'Actions'
local Runner = require 'Runner'

local TITLE = 'Extract Live Photo Frames'

local DEFAULTS = { format = 'jpeg', quality = 0.95, every = 3, max = 0, stack = true, overwrite = false }

local function prepare(photos)
	local prefs = LrPrefs.prefsForPlugin()
	return LrFunctionContext.callWithContext('HEICLiveFramesDialog', function(context)
		local props = LrBinding.makePropertyTable(context)
		for k, v in pairs(DEFAULTS) do
			local saved = prefs['frames_' .. k]
			if saved == nil then props[k] = v else props[k] = saved end
		end
		local f = LrView.osFactory()
		local bind, share = LrView.bind, LrView.share
		local contents = f:column {
			bind_to_object = props,
			spacing = f:control_spacing(),
			f:static_text {
				title = string.format('%d photo(s) selected. Frames are read from each photo\'s paired Live Photo\n'
					.. 'video (IMG_1234.HEIC + IMG_1234.MOV) and saved to a folder next to it.', #photos),
			},
			f:row {
				f:static_text { title = 'Format:', alignment = 'right', width = share 'label' },
				f:popup_menu {
					value = bind 'format',
					items = {
						{ title = 'JPEG', value = 'jpeg' },
						{ title = 'HEIC', value = 'heic' },
						{ title = 'TIFF (8-bit)', value = 'tiff' },
						{ title = 'TIFF (16-bit, keeps 10-bit HDR video precision)', value = 'tiff16' },
					},
				},
			},
			f:row {
				f:static_text { title = 'Quality:', alignment = 'right', width = share 'label' },
				f:slider { value = bind 'quality', min = 0.5, max = 1, integral = false, width = 200 },
				f:edit_field { value = bind 'quality', min = 0.5, max = 1, precision = 2, width_in_digits = 4 },
			},
			f:row {
				f:static_text { title = 'Keep:', alignment = 'right', width = share 'label' },
				f:popup_menu {
					value = bind 'every',
					items = {
						{ title = 'Every frame (≈30 fps)', value = 1 },
						{ title = 'Every 2nd frame (≈15 fps)', value = 2 },
						{ title = 'Every 3rd frame (≈10 fps)', value = 3 },
						{ title = 'Every 5th frame (≈6 fps)', value = 5 },
						{ title = 'Every 10th frame (≈3 fps)', value = 10 },
					},
				},
			},
			f:row {
				f:static_text { title = 'At most:', alignment = 'right', width = share 'label' },
				f:edit_field { value = bind 'max', min = 0, max = 999, precision = 0, width_in_digits = 4 },
				f:static_text { title = 'frames per photo (0 = no limit). The key photo is always kept.' },
			},
			f:checkbox { title = 'Stack frames with the original photo', value = bind 'stack' },
			f:checkbox { title = 'Re-extract frames that already exist on disk', value = bind 'overwrite' },
		}
		local result = LrDialogs.presentModalDialog { title = TITLE, contents = contents, actionVerb = 'Extract' }
		if result ~= 'ok' then return nil end
		local opts = {}
		for k in pairs(DEFAULTS) do
			opts[k] = props[k]
			prefs['frames_' .. k] = props[k]
		end
		return opts
	end)
end

Runner.start { title = TITLE, prepare = prepare, work = Actions.extractFrames }
