-- Custom metadata fields, shown in the Metadata panel under the "iPhone HEIC" tagset.
-- Self-contained on purpose (Lightroom loads this file in its own environment).
-- Bump schemaVersion whenever a field is added or changed.

local function field(id, title, browsable)
	return { id = id, title = title, dataType = 'string', readOnly = true, searchable = true, browsable = browsable or false }
end

return {
	schemaVersion = 2,
	metadataFieldsForPhotos = {
		field('livePhoto', 'Live Photo', true),
		field('liveVideo', 'Live Video File'),
		field('livePairing', 'Paired By'),
		field('liveDuration', 'Live Duration'),
		field('liveFrames', 'Live Frames'),
		field('keyPhotoTime', 'Key Photo At'),
		field('contentIdentifier', 'Content Identifier'),
		field('imageCount', 'Images in File'),
		field('pixelFormat', 'Pixel Format'),
		field('auxLayers', 'Depth / Mattes'),
		field('gainMap', 'HDR Gain Map', true),
		field('hdrHeadroom', 'HDR Headroom'),
		field('hdrGain', 'HDR Gain'),
		field('hdrImageType', 'HDR Image Type', true),
		field('captureType', 'Capture Type', true),
		field('cameraType', 'Camera'),
		field('colorTemperature', 'Scene Color Temp'),
		field('signalToNoise', 'Signal/Noise Ratio'),
		field('noiseAmplitude', 'Luminance Noise'),
		field('levelDeviation', 'Off Level By'),
		field('focusDistanceRange', 'Focus Distance'),
		field('heicRole', 'HEIC Role', true),
		field('sourcePhoto', 'Extracted From'),
		field('frameOffset', 'Time From Key Photo'),
		field('layerRange', 'Layer Value Range'),
		field('inheritedExposure', 'Exposure (Inherited)'),
		field('selectionReason', 'Why Selected'),
		field('keyFrameStatus', 'Key Photo Review', true),
	},
}
