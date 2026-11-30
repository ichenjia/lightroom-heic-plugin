-- Glue between Lightroom (menus, dialogs, progress, catalog) and Actions.

local LrApplication = import 'LrApplication'
local LrDialogs = import 'LrDialogs'
local LrFileUtils = import 'LrFileUtils'
local LrFunctionContext = import 'LrFunctionContext'
local LrPathUtils = import 'LrPathUtils'
local LrProgressScope = import 'LrProgressScope'
local LrTasks = import 'LrTasks'

local HeicTool = require 'HeicTool'
local Util = require 'Util'

local Runner = {}

local counter = 0

function Runner.env()
	local toolPath = LrPathUtils.child(LrPathUtils.child(_PLUGIN.path, 'bin'), 'heictool')
	return {
		toolPath = toolPath,
		execute = LrTasks.execute,
		readFile = function(p)
			if LrFileUtils.exists(p) then return LrFileUtils.readFile(p) end
		end,
		tempFile = function(name)
			counter = counter + 1
			return LrPathUtils.child(LrPathUtils.getStandardFilePath('temp'),
				string.format('heiclive-%d-%d-%d-%s', os.time(), counter, math.random(1e6), name))
		end,
		deleteFile = function(p)
			if LrFileUtils.exists(p) then LrFileUtils.delete(p) end
		end,
	}
end

--- spec = { title, prepare = function(photos) -> params|nil, work = function(ctx, photos, params) -> summary }
function Runner.start(spec)
	LrTasks.startAsyncTask(function()
		LrFunctionContext.callWithContext(spec.title, function(context)
			LrDialogs.attachErrorDialogToFunctionContext(context)
			local catalog = LrApplication.activeCatalog()
			local photos = catalog:getTargetPhotos()
			if #photos == 0 then
				LrDialogs.message(spec.title, 'Select one or more photos first.', 'info')
				return
			end
			local params = {}
			if spec.prepare then
				params = spec.prepare(photos)
				if not params then return end
			end

			local env = Runner.env()
			-- Copying a plugin folder can drop the executable bit or add quarantine.
			LrTasks.execute('chmod +x ' .. Util.shellQuote(env.toolPath) ..
				' && xattr -d com.apple.quarantine ' .. Util.shellQuote(env.toolPath) .. ' 2>/dev/null')

			local progress = LrProgressScope { title = spec.title, functionContext = context }
			local ctx = {
				catalog = catalog,
				tool = HeicTool.new(env),
				plugin = _PLUGIN,
				progress = function(done, total, caption)
					progress:setPortionComplete(done, total)
					if caption then progress:setCaption(caption) end
					return progress:isCanceled()
				end,
			}
			local summary = spec.work(ctx, photos, params)
			progress:done()
			LrDialogs.message(spec.title, Util.formatSummary(summary), #summary.errors > 0 and 'warning' or 'info')
		end)
	end)
end

return Runner
