--[[ Apple MakerNote decoding.

ImageIO exposes the iPhone MakerNote as {MakerApple} with decimal tag numbers
as keys. Apple does not document these tags; names and value tables follow the
community reverse-engineering in ExifTool's Apple.pm, so treat them as
best-effort. Unknown tags are ignored.
]]

local AppleMakerNote = {}

AppleMakerNote.TAGS = {
	['8'] = 'accelerationVector',     -- 0x0008 gravity vector in g (x, y, z)
	['10'] = 'hdrImageType',          -- 0x000a
	['11'] = 'burstUUID',             -- 0x000b
	['12'] = 'focusDistanceRange',    -- 0x000c metres (near, far)
	['17'] = 'contentIdentifier',     -- 0x0011 pairs still with Live Photo video
	['20'] = 'imageCaptureType',      -- 0x0014
	['23'] = 'livePhotoVideoIndex',   -- 0x0017
	['29'] = 'luminanceNoiseAmplitude', -- 0x001d
	['33'] = 'hdrHeadroom',           -- 0x0021
	['39'] = 'signalToNoiseRatio',    -- 0x0027
	['45'] = 'colorTemperature',      -- 0x002d Kelvin
	['46'] = 'cameraType',            -- 0x002e
	['47'] = 'focusPosition',         -- 0x002f
	['48'] = 'hdrGain',               -- 0x0030
	['56'] = 'afMeasuredDepth',       -- 0x0038
	['61'] = 'afConfidence',          -- 0x003d
	['64'] = 'semanticStyle',         -- 0x0040
}

AppleMakerNote.CAPTURE_TYPES = { [1] = 'ProRAW', [2] = 'Portrait', [10] = 'Photo', [11] = 'Manual Focus', [12] = 'Scene' }
AppleMakerNote.HDR_IMAGE_TYPES = { [3] = 'HDR', [4] = 'Original (non-HDR)' }
AppleMakerNote.CAMERA_TYPES = { [0] = 'Back wide', [1] = 'Back normal', [6] = 'Front' }

local atan2 = math.atan2 or math.atan

--- Returns a table keyed by tag name. Accepts nil (no MakerNote).
function AppleMakerNote.decode(raw)
	local out = {}
	if type(raw) ~= 'table' then return out end
	for key, value in pairs(raw) do
		local name = AppleMakerNote.TAGS[tostring(key)]
		if name then out[name] = value end
	end
	return out
end

--- How far (degrees, 0–45) the camera was rotated away from level when the shot
--- was taken, from the gravity vector — a hint for the Straighten slider. Only the
--- magnitude is returned: the axis conventions aren't documented well enough to
--- trust the sign.
function AppleMakerNote.levelDeviation(vec)
	if type(vec) ~= 'table' then return nil end
	local x, y = tonumber(vec[1]), tonumber(vec[2])
	if not x or not y or (x == 0 and y == 0) then return nil end
	local roll = math.deg(atan2(x, -y))
	local dev = roll - 90 * math.floor(roll / 90 + 0.5)
	return math.abs(dev)
end

return AppleMakerNote
