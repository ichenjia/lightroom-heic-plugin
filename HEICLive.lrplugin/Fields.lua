-- Maps heictool JSON to the plugin's custom metadata fields (all string-typed).
-- Field ids must match MetadataDefinition.lua (a test enforces this).

local Maker = require 'AppleMakerNote'
local Util = require 'Util'

local Fields = {}

-- Fields describing an original capture (rewritten every time metadata is read).
Fields.INFO_IDS = {
	'livePhoto', 'liveVideo', 'livePairing', 'liveDuration', 'liveFrames', 'keyPhotoTime',
	'contentIdentifier', 'imageCount', 'pixelFormat', 'auxLayers', 'gainMap',
	'hdrHeadroom', 'hdrGain', 'hdrImageType', 'captureType', 'cameraType',
	'colorTemperature', 'signalToNoise', 'noiseAmplitude', 'levelDeviation', 'focusDistanceRange',
}

-- Fields describing a file this plugin generated from an original.
Fields.DERIVED_IDS = { 'heicRole', 'sourcePhoto', 'frameOffset', 'layerRange', 'inheritedExposure', 'selectionReason' }

-- Set on originals by the Live Key Photo selector.
Fields.SELECTOR_IDS = { 'keyFrameStatus' }

local function fmt(pattern, v)
	if type(v) == 'number' then return string.format(pattern, v) end
	return nil
end

local function int(v)
	if type(v) == 'number' then return tostring(math.floor(v + 0.5)) end
	return nil
end

local function named(tbl, v)
	if type(v) ~= 'number' then return nil end
	return tbl[v] or ('Unknown (' .. int(v) .. ')')
end

function Fields.fromInfo(info)
	local f = {}
	local video = info.liveVideo
	f.livePhoto = video and 'yes' or 'no'
	if video then
		f.liveVideo = video.path
		f.livePairing = info.livePairing
		f.liveDuration = fmt('%.2f s', video.duration)
		if type(video.estimatedFrameCount) == 'number' and type(video.frameRate) == 'number' then
			f.liveFrames = string.format('%s @ %s fps', int(video.estimatedFrameCount), tostring(Util.round(video.frameRate, 2)))
		end
		f.keyPhotoTime = fmt('%.2f s', video.stillImageTime) or 'not recorded (midpoint used)'
	end

	if type(info.contentIdentifier) == 'string' then f.contentIdentifier = info.contentIdentifier end
	f.imageCount = int(info.imageCount)
	if type(info.bitDepth) == 'number' then
		f.pixelFormat = int(info.bitDepth) .. '-bit' ..
			(type(info.colorProfile) == 'string' and (' ' .. info.colorProfile) or '')
	end

	local layers, gain = {}, {}
	for _, aux in ipairs(type(info.auxiliary) == 'table' and info.auxiliary or {}) do
		if aux.type == 'hdrGainMap' then
			gain[#gain + 1] = 'Apple'
		elseif aux.type == 'isoGainMap' then
			gain[#gain + 1] = 'ISO 21496-1'
		else
			layers[#layers + 1] = aux.type
		end
	end
	f.auxLayers = #layers > 0 and table.concat(layers, ', ') or 'none'
	f.gainMap = #gain > 0 and table.concat(gain, ' + ') or 'none'

	local m = Maker.decode(info.makerApple)
	f.hdrHeadroom = fmt('%.3f', m.hdrHeadroom)
	f.hdrGain = fmt('%.4f', m.hdrGain)
	f.hdrImageType = named(Maker.HDR_IMAGE_TYPES, m.hdrImageType)
	f.captureType = named(Maker.CAPTURE_TYPES, m.imageCaptureType)
	f.cameraType = named(Maker.CAMERA_TYPES, m.cameraType)
	f.colorTemperature = type(m.colorTemperature) == 'number' and (int(m.colorTemperature) .. ' K') or nil
	f.signalToNoise = fmt('%.1f', m.signalToNoiseRatio)
	f.noiseAmplitude = fmt('%.4f', m.luminanceNoiseAmplitude)
	f.levelDeviation = fmt('%.1f°', Maker.levelDeviation(m.accelerationVector))
	local fd = m.focusDistanceRange
	if type(fd) == 'table' and type(fd[1]) == 'number' and type(fd[2]) == 'number' then
		f.focusDistanceRange = string.format('%.2f – %.2f m', fd[1], fd[2])
	end
	return f
end

--- kind: 'live' (frames from the .MOV) or 'burst' (images inside a multi-image HEIC)
function Fields.forFrame(item, kind, sourcePath)
	local role
	if item.isKey then
		role = 'key photo'
	else
		role = kind == 'burst' and 'burst image' or 'live frame'
	end
	return {
		heicRole = role,
		sourcePhoto = Util.leafName(sourcePath),
		frameOffset = kind == 'live' and fmt('%+.3f s', item.offset) or nil,
	}
end

function Fields.forLayer(layer, sourcePath)
	local range
	if type(layer.min) == 'number' and type(layer.max) == 'number' then
		range = string.format('%.3f – %.3f', layer.min, layer.max)
	end
	return { heicRole = layer.type, sourcePhoto = Util.leafName(sourcePath), layerRange = range }
end

return Fields
