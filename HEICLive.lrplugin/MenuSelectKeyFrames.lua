-- Library > Plug-in Extras > Select Live Photo Key Frames…
-- Opens the native LiveKeySelector app for the selected photos and imports each
-- chosen frame (stacked with its original) as the photographer works.

local LrBinding = import 'LrBinding'
local LrDialogs = import 'LrDialogs'
local LrFunctionContext = import 'LrFunctionContext'
local LrPrefs = import 'LrPrefs'
local LrView = import 'LrView'

local Actions = require 'Actions'
local Runner = require 'Runner'

local TITLE = 'Select Live Photo Key Frames'

local DEFAULTS = {
	workflow = 'assisted', sceneMode = 'auto', format = 'tiff16', dynamicRange = 'sdr', quality = 0.95,
	useFolder = false, destination = '', stack = true, copyMetadata = true, copyDevelop = false,
	minImprovement = 0.08, startOver = false,
}

local function prepare(photos)
	local prefs = LrPrefs.prefsForPlugin()
	return LrFunctionContext.callWithContext('HEICLiveSelectorDialog', function(context)
		local props = LrBinding.makePropertyTable(context)
		for k, v in pairs(DEFAULTS) do
			local saved = prefs['selector_' .. k]
			if saved == nil then props[k] = v else props[k] = saved end
		end
		props.startOver = false
		local f = LrView.osFactory()
		local bind, share = LrView.bind, LrView.share
		local function label(t) return f:static_text { title = t, alignment = 'right', width = share 'label' } end
		local contents = f:column {
			bind_to_object = props,
			spacing = f:control_spacing(),
			f:static_text {
				title = string.format('%d photo(s) selected. A review window opens with every Live Photo frame, a\n'
					.. 'filmstrip, 100%% zoom and on-device recommendations. Only the frames you choose are\n'
					.. 'written and imported — originals are never modified.', #photos),
			},
			f:row {
				label('Workflow:'),
				f:popup_menu {
					value = bind 'workflow',
					items = {
						{ title = 'Assisted — best frame preselected, you confirm', value = 'assisted' },
						{ title = 'Manual — start at the original key photo', value = 'manual' },
						{ title = 'Automatic — analyse all, review a summary, then commit', value = 'auto' },
					},
				},
			},
			f:row {
				label('Scene:'),
				f:popup_menu {
					value = bind 'sceneMode',
					items = {
						{ title = 'Automatic', value = 'auto' }, { title = 'Portrait', value = 'portrait' },
						{ title = 'Group photo', value = 'group' }, { title = 'Action', value = 'action' },
						{ title = 'Landscape', value = 'landscape' }, { title = 'Technical quality', value = 'technical' },
					},
				},
			},
			f:row {
				label('Format:'),
				f:popup_menu {
					value = bind 'format',
					items = {
						{ title = 'TIFF 16-bit (recommended for editing)', value = 'tiff16' },
						{ title = 'TIFF 8-bit', value = 'tiff' },
						{ title = 'HEIC', value = 'heic' },
						{ title = 'JPEG', value = 'jpeg' },
						{ title = 'TIFF 32-bit float', value = 'tiff32' },
					},
				},
				f:popup_menu {
					value = bind 'dynamicRange',
					items = {
						{ title = 'SDR (tone-mapped, compatible)', value = 'sdr' },
						{ title = 'HDR (keep highlights; HEIC / TIFF 16 / TIFF 32 only)', value = 'hdr' },
					},
				},
			},
			f:row {
				label('Quality:'),
				f:slider { value = bind 'quality', min = 0.6, max = 1, integral = false, width = 160 },
				f:edit_field { value = bind 'quality', min = 0.6, max = 1, precision = 2, width_in_digits = 4 },
				f:static_text { title = '(JPEG / HEIC only)' },
			},
			f:row {
				label('Save to:'),
				f:radio_button { title = 'Next to each original', value = bind 'useFolder', checked_value = false },
				f:radio_button { title = 'Folder:', value = bind 'useFolder', checked_value = true },
				f:edit_field { value = bind 'destination', width_in_chars = 26, enabled = bind 'useFolder' },
				f:push_button {
					title = 'Choose…', enabled = bind 'useFolder',
					action = function()
						local r = LrDialogs.runOpenPanel { title = 'Folder for selected frames', canChooseFiles = false,
							canChooseDirectories = true, canCreateDirectories = true, allowsMultipleSelection = false }
						if r and r[1] then props.destination = r[1] end
					end,
				},
			},
			f:row {
				label('Automatic:'),
				f:static_text { title = 'propose an alternative only if it scores at least' },
				f:edit_field { value = bind 'minImprovement', min = 0, max = 1, precision = 2, width_in_digits = 4 },
				f:static_text { title = 'higher than the original moment' },
			},
			f:checkbox { title = 'Stack selected frames with the original photo', value = bind 'stack' },
			f:checkbox { title = 'Copy rating, colour label and keywords from the original', value = bind 'copyMetadata' },
			f:checkbox { title = 'Copy develop settings from the original (crop excluded)', value = bind 'copyDevelop' },
			f:checkbox { title = 'Start over (forget earlier decisions for these photos)', value = bind 'startOver' },
		}
		local result = LrDialogs.presentModalDialog { title = TITLE, contents = contents, actionVerb = 'Open Selector' }
		if result ~= 'ok' then return nil end
		local opts = {}
		for k in pairs(DEFAULTS) do
			opts[k] = props[k]
			if k ~= 'startOver' then prefs['selector_' .. k] = props[k] end
		end
		if not opts.useFolder then opts.destination = '' end
		if opts.dynamicRange == 'hdr' and (opts.format == 'jpeg' or opts.format == 'tiff') then
			LrDialogs.message(TITLE, 'HDR output needs HEIC, TIFF 16-bit or TIFF 32-bit. Using SDR instead.', 'info')
			opts.dynamicRange = 'sdr'
		end
		return opts
	end)
end

Runner.start { title = TITLE, prepare = prepare, work = Actions.selectKeyFrames, selector = true }
