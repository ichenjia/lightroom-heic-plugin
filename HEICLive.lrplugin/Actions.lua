--[[ The three plugin operations, independent of Lightroom UI.

ctx = {
  catalog  = LrCatalog,
  tool     = HeicTool instance,
  plugin   = _PLUGIN,
  progress = function(done, total, caption) -> true if cancelled,
}
All slow work (heictool) runs first; catalog writes happen afterwards in a single
write-access block, as the SDK requires.
]]

local Util = require 'Util'
local Fields = require 'Fields'

local Actions = {}

local function newSummary()
	return { processed = 0, added = 0, skipped = {}, errors = {} }
end

local function setFields(ctx, photo, fields, ids)
	for _, id in ipairs(ids) do
		photo:setPropertyForPlugin(ctx.plugin, id, fields[id])
	end
end

local function writeAccess(ctx, name, fn)
	ctx.catalog:withWriteAccessDo(name, fn, { timeout = 60 })
end

--- Adds a generated file to the catalog (stacked under `stackWith` if given), or
--- returns the existing catalog photo when it was imported on an earlier run.
function Actions.addOrFind(ctx, path, stackWith)
	local existing = ctx.catalog:findPhotoByPath(path)
	if existing then return existing, false end
	if stackWith then
		return ctx.catalog:addPhoto(path, stackWith, 'below'), true
	end
	return ctx.catalog:addPhoto(path), true
end

--- Walks the selection, calling inspect(photo, path) for each HEIC/JPEG still.
--- inspect returns a job table, or nil + skip reason, or false + error message.
local function collect(ctx, photos, summary, inspect)
	local jobs = {}
	for i, photo in ipairs(photos) do
		local path = photo:getRawMetadata('path')
		local name = Util.leafName(path)
		if ctx.progress(i - 1, #photos, name) then
			summary.cancelled = true
			break
		end
		if not Util.isStill(path) then
			summary.skipped[#summary.skipped + 1] = name .. ': not a HEIC or JPEG still'
		else
			local job, msg = inspect(photo, path)
			if job then
				job.photo, job.path = photo, path
				jobs[#jobs + 1] = job
			elseif job == false then
				summary.errors[#summary.errors + 1] = name .. ': ' .. tostring(msg)
			else
				summary.skipped[#summary.skipped + 1] = name .. ': ' .. tostring(msg)
			end
		end
	end
	ctx.progress(#photos, #photos)
	return jobs
end

function Actions.readMetadata(ctx, photos)
	local summary = newSummary()
	local jobs = collect(ctx, photos, summary, function(_, path)
		local info, err = ctx.tool:info(path)
		if not info then return false, err end
		return { fields = Fields.fromInfo(info) }
	end)
	if #jobs > 0 then
		writeAccess(ctx, 'Read iPhone HEIC Metadata', function()
			for _, job in ipairs(jobs) do
				setFields(ctx, job.photo, job.fields, Fields.INFO_IDS)
				summary.processed = summary.processed + 1
			end
		end)
	end
	return summary
end

--- opts: format, quality, every, max, stack, overwrite, folderSuffix
function Actions.extractFrames(ctx, photos, opts)
	local summary = newSummary()
	local jobs = collect(ctx, photos, summary, function(_, path)
		local info, err = ctx.tool:info(path)
		if not info then return false, err end
		local outDir = Util.outputDir(path, opts.folderSuffix or '_live')
		local common = { format = opts.format, quality = opts.quality, prefix = Util.stem(path), overwrite = opts.overwrite }
		if info.liveVideo then
			common.every, common.max, common.still = opts.every, opts.max, path
			local r, e = ctx.tool:frames(info.liveVideo.path, outDir, common)
			if not r then return false, e end
			return { info = info, kind = 'live', items = r.frames }
		elseif (tonumber(info.imageCount) or 1) > 1 then
			local r, e = ctx.tool:images(path, outDir, common)
			if not r then return false, e end
			return { info = info, kind = 'burst', items = r.images }
		end
		return nil, 'no Live Photo video (.MOV) found next to it'
	end)
	if #jobs > 0 then
		writeAccess(ctx, 'Extract Live Photo Frames', function()
			for _, job in ipairs(jobs) do
				setFields(ctx, job.photo, Fields.fromInfo(job.info), Fields.INFO_IDS)
				for _, item in ipairs(job.items) do
					local photo, added = Actions.addOrFind(ctx, item.path, opts.stack and job.photo or nil)
					if added then summary.added = summary.added + 1 end
					setFields(ctx, photo, Fields.forFrame(item, job.kind, job.path), Fields.DERIVED_IDS)
				end
				summary.processed = summary.processed + 1
			end
		end)
	end
	return summary
end

--- opts: stack, nativeSize, overwrite, folderSuffix
function Actions.extractLayers(ctx, photos, opts)
	local summary = newSummary()
	local jobs = collect(ctx, photos, summary, function(_, path)
		local r, e = ctx.tool:layers(path, Util.outputDir(path, opts.folderSuffix or '_layers'),
			{ prefix = Util.stem(path), nativeSize = opts.nativeSize, overwrite = opts.overwrite })
		if not r then return false, e end
		if #r.layers == 0 then return nil, 'no depth, matte or gain map data in this file' end
		return { layers = r.layers }
	end)
	if #jobs > 0 then
		writeAccess(ctx, 'Extract HEIC Layers', function()
			for _, job in ipairs(jobs) do
				for _, layer in ipairs(job.layers) do
					local photo, added = Actions.addOrFind(ctx, layer.path, opts.stack and job.photo or nil)
					if added then summary.added = summary.added + 1 end
					setFields(ctx, photo, Fields.forLayer(layer, job.path), Fields.DERIVED_IDS)
				end
				summary.processed = summary.processed + 1
			end
		end)
	end
	return summary
end

return Actions
