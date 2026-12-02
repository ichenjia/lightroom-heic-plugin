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

-- Live Key Photo selector -------------------------------------------------------

-- Crop is excluded when copying develop settings: the video frame's field of view
-- differs from the still's, so the original crop rectangle would not line up.
local NON_TRANSFERABLE = {
	CropTop = true, CropLeft = true, CropBottom = true, CropRight = true, CropAngle = true,
	CropConstrainAspectRatio = true, HasCrop = true,
}

--- Copies rating / label / keywords (and optionally develop settings) from the
--- original onto a newly imported frame. Must run inside write access.
function Actions.copyFromOriginal(src, dst, opts)
	if opts.copyMetadata then
		local rating = src:getRawMetadata('rating')
		if rating then dst:setRawMetadata('rating', rating) end
		local label = src:getFormattedMetadata('label')
		if label and label ~= '' then dst:setRawMetadata('label', label) end
		for _, kw in ipairs(src:getRawMetadata('keywords') or {}) do dst:addKeyword(kw) end
	end
	if opts.copyDevelop then
		local settings, copy = src:getDevelopSettings() or {}, {}
		for k, v in pairs(settings) do
			if not NON_TRANSFERABLE[k] then copy[k] = v end
		end
		dst:applyDevelopSettings(copy, 'HEIC Live: settings from original')
	end
end

local function recommendationText(e)
	local r = e.recommendation
	if type(r) ~= 'table' then return nil end
	local parts = {}
	if r.rank then parts[#parts + 1] = 'Recommendation #' .. tostring(r.rank) end
	if type(r.confidence) == 'string' and r.confidence ~= '' then parts[#parts + 1] = r.confidence .. ' confidence' end
	local text = table.concat(parts, ', ')
	if type(r.reasons) == 'table' and #r.reasons > 0 then
		text = text .. (text ~= '' and ': ' or '') .. table.concat(r.reasons, ' ')
	end
	return text ~= '' and text or nil
end

--- Applies a batch of selector events to the catalog in ONE write transaction.
--- photosById maps the session photo ids to LrPhoto objects (falls back to path).
function Actions.importSelectorEvents(ctx, events, opts, photosById, summary)
	local plan = {}
	for _, e in ipairs(events) do
		local original = photosById[tostring(e.photoId)] or (e.photoPath and ctx.catalog:findPhotoByPath(e.photoPath))
		local name = e.photoPath and Util.leafName(e.photoPath) or tostring(e.photoId)
		if e.type == 'error' then
			summary.errors[#summary.errors + 1] = name .. ': ' .. tostring(e.message)
			plan[#plan + 1] = { original = original, status = 'error: ' .. tostring(e.message) }
		elseif not original then
			summary.errors[#summary.errors + 1] = name .. ': original is no longer in the catalog'
		elseif e.type == 'selected' then
			plan[#plan + 1] = { original = original, event = e }
		elseif e.type == 'keptOriginal' then
			plan[#plan + 1] = { original = original, status = 'original kept' }
		elseif e.type == 'skipped' then
			plan[#plan + 1] = { original = original, status = 'skipped' }
			summary.skipped[#summary.skipped + 1] = name .. ': skipped'
		elseif e.type == 'needsReview' then
			plan[#plan + 1] = { original = original, status = 'needs review' }
			summary.skipped[#summary.skipped + 1] = name .. ': flagged for review — ' .. tostring(e.reason or '')
		end
	end
	if #plan == 0 then return end
	writeAccess(ctx, 'Live Key Photos', function()
		for _, p in ipairs(plan) do
			if p.event then
				local e = p.event
				local indices = {}
				for _, f in ipairs(e.frames or {}) do
					local photo, added = Actions.addOrFind(ctx, f.path, opts.stack and p.original or nil)
					if added then
						summary.added = summary.added + 1
						Actions.copyFromOriginal(p.original, photo, opts)
					end
					setFields(ctx, photo, {
						heicRole = 'selected frame',
						sourcePhoto = Util.leafName(p.original:getRawMetadata('path')),
						frameOffset = type(f.offset) == 'number' and string.format('%+.3f s', f.offset) or nil,
						inheritedExposure = type(f.inheritedExposure) == 'string'
							and (f.inheritedExposure .. ' (from the still photo, not measured for this frame)') or nil,
						selectionReason = recommendationText(e),
					}, Fields.DERIVED_IDS)
					indices[#indices + 1] = tostring(f.index)
				end
				p.original:setPropertyForPlugin(ctx.plugin, 'keyFrameStatus',
					'alternative selected (frame ' .. table.concat(indices, ', ') .. ')')
			elseif p.original then
				p.original:setPropertyForPlugin(ctx.plugin, 'keyFrameStatus', p.status)
			end
			summary.processed = summary.processed + 1
		end
	end)
end

--- The whole selector workflow. ctx.selector supplies the environment (see
--- KeyFrameSession) plus appPath, sessionsDir and prefs.
function Actions.selectKeyFrames(ctx, photos, opts)
	local KeyFrameSession = require 'KeyFrameSession'
	local summary = newSummary()
	local list, byId = {}, {}
	for i, photo in ipairs(photos) do
		local path = photo:getRawMetadata('path')
		if Util.isStill(path) then
			local id = tostring(photo.localIdentifier or i)
			list[#list + 1] = { id = id, path = path }
			byId[id] = photo
		else
			summary.skipped[#summary.skipped + 1] = Util.leafName(path) .. ': not a HEIC or JPEG still'
		end
	end
	if #list == 0 then return summary end

	local sel = ctx.selector
	local paths = {}
	for i, p in ipairs(list) do paths[i] = p.path end
	local id = KeyFrameSession.sessionId(paths)
	local dir = sel.sessionsDir .. '/' .. id
	if opts.startOver then
		sel.deleteFile(dir .. '/events.jsonl')
		sel.deleteFile(dir .. '/state.json')
		sel.prefs['selector_seq_' .. id] = nil
	end
	local session = KeyFrameSession.build(list, opts, dir)
	local result = KeyFrameSession.run(sel, session, dir .. '/session.json', sel.appPath,
		sel.prefs['selector_seq_' .. id] or 0,
		function(events)
			Actions.importSelectorEvents(ctx, events, opts, byId, summary)
			ctx.progress(summary.processed, #list, string.format('%d of %d decided', summary.processed, #list))
		end)
	sel.prefs['selector_seq_' .. id] = result.lastSeq
	summary.selectorResult = result.reason
	if result.reason == 'cancelled' then
		-- Normal: the photographer closed the selector with photos still undecided.
		summary.cancelled = true
		summary.note = 'Run Select Live Photo Key Frames again on the same photos to resume where you left off.'
	elseif result.reason ~= 'completed' then
		summary.errors[#summary.errors + 1] = 'Selector: ' .. result.reason
			.. '. Run the command again on the same photos to resume.'
	end
	return summary
end

return Actions
