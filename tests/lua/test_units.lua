local T = _G.T

T.suite('Util', {
	{ 'paths', function()
		local Util = require 'Util'
		T.eq(Util.extension('/a/IMG_1.HEIC'), 'heic')
		T.eq(Util.extension('/a.b/noext'), '')
		T.eq(Util.leafName('/a/b/IMG_1.HEIC'), 'IMG_1.HEIC')
		T.eq(Util.dirName('/a/b/IMG_1.HEIC'), '/a/b')
		T.eq(Util.stem('/a/b/IMG.1.HEIC'), 'IMG.1')
		T.eq(Util.stem('/a/b/.hidden'), '.hidden')
		T.eq(Util.outputDir('/x y/IMG_1234.HEIC', '_live'), '/x y/IMG_1234_live')
		-- never write inside packages
		T.eq(Util.outputDir('/d/IMG_9001.pvt/IMG_9001.HEIC', '_live'), '/d/IMG_9001_live')
		T.eq(Util.safeDir('/u/Pictures/Photos Library.photoslibrary/originals/A/x.heic'), '/u/Pictures')
		T.eq(Util.safeDir('/a/b/c.HEIC'), '/a/b')
	end },
	{ 'still detection', function()
		local Util = require 'Util'
		T.truthy(Util.isStill('/a/IMG_1.HEIC'))
		T.truthy(Util.isStill('/a/IMG_1.heif'))
		T.truthy(Util.isStill('/a/IMG_1.JPG'))
		T.eq(Util.isStill('/a/IMG_1.MOV'), false)
		T.eq(Util.isStill('/a/IMG_1.DNG'), false)
	end },
	{ 'shell quoting', function()
		local Util = require 'Util'
		T.eq(Util.shellQuote("/a b/c"), "'/a b/c'")
		T.eq(Util.shellQuote("Bob's $HOME `x`"), "'Bob'\\''s $HOME `x`'")
		-- round-trip through a real shell
		local p = io.popen('printf %s ' .. Util.shellQuote("it's \"$x\" `y` \\ z"))
		T.eq(p:read('*a'), "it's \"$x\" `y` \\ z")
		p:close()
	end },
	{ 'summary text', function()
		local Util = require 'Util'
		local s = Util.formatSummary { processed = 2, added = 30, skipped = { 'a.MOV: not a still' }, errors = {} }
		T.contains(s, 'Processed 2 photo(s). Added 30 file(s)')
		T.contains(s, 'Skipped (1):')
		T.eq(s:find('Errors'), nil)
		local many = {}
		for i = 1, 20 do many[i] = 'e' .. i end
		T.contains(Util.formatSummary { processed = 0, skipped = {}, errors = many }, '… and 8 more')
	end },
})

T.suite('AppleMakerNote', {
	{ 'decodes known tags and ignores unknown', function()
		local M = require 'AppleMakerNote'
		local d = M.decode { ['17'] = 'CID', ['33'] = 1.25, ['999'] = 'x', ['20'] = 2 }
		T.eq(d.contentIdentifier, 'CID')
		T.eq(d.hdrHeadroom, 1.25)
		T.eq(d.imageCaptureType, 2)
		T.eq(next(M.decode(nil)), nil)
	end },
	{ 'level deviation from gravity vector', function()
		local M = require 'AppleMakerNote'
		T.near(M.levelDeviation { 0, -1, 0 }, 0, 1e-9)          -- portrait, level
		T.near(M.levelDeviation { 1, 0, 0 }, 0, 1e-9)           -- landscape, level
		T.near(M.levelDeviation { -1, 0, 0.2 }, 0, 1e-9)        -- other landscape
		T.near(M.levelDeviation { 0.0123, -0.9981, 0.0456 }, 0.706, 0.01)
		T.near(M.levelDeviation { math.sin(math.rad(5)), -math.cos(math.rad(5)), 0 }, 5, 1e-6)
		T.near(M.levelDeviation { -math.sin(math.rad(5)), -math.cos(math.rad(5)), 0 }, 5, 1e-6)
		T.near(M.levelDeviation { math.cos(math.rad(10)), math.sin(math.rad(10)), 0 }, 10, 1e-6)
		T.eq(M.levelDeviation { 0, 0, -1 }, nil)                -- pointing straight down
		T.eq(M.levelDeviation(nil), nil)
	end },
})

T.suite('Fields', {
	{ 'iPhone live photo info', function()
		local Fields = require 'Fields'
		local f = Fields.fromInfo {
			imageCount = 1, bitDepth = 10, colorProfile = 'Display P3', contentIdentifier = 'CID',
			auxiliary = { { type = 'depth' }, { type = 'skyMatte' }, { type = 'hdrGainMap' }, { type = 'isoGainMap' } },
			makerApple = { ['8'] = { 0, -1, 0 }, ['10'] = 3, ['12'] = { 0.5, 2.25 }, ['20'] = 2, ['33'] = 1.5, ['39'] = 42.47,
				['45'] = 5150.4, ['46'] = 6, ['48'] = 0.0123, ['29'] = 0.0021 },
			livePairing = 'basename',
			liveVideo = { path = '/p/IMG.MOV', duration = 2.8666, frameRate = 29.97, estimatedFrameCount = 86, stillImageTime = 1.5 },
		}
		T.eq(f.livePhoto, 'yes')
		T.eq(f.liveVideo, '/p/IMG.MOV')
		T.eq(f.liveDuration, '2.87 s')
		T.eq(f.liveFrames, '86 @ 29.97 fps')
		T.eq(f.keyPhotoTime, '1.50 s')
		T.eq(f.pixelFormat, '10-bit Display P3')
		T.eq(f.auxLayers, 'depth, skyMatte')
		T.eq(f.gainMap, 'Apple + ISO 21496-1')
		T.eq(f.hdrHeadroom, '1.500')
		T.eq(f.hdrGain, '0.0123')
		T.eq(f.hdrImageType, 'HDR')
		T.eq(f.captureType, 'Portrait')
		T.eq(f.cameraType, 'Front')
		T.eq(f.colorTemperature, '5150 K')
		T.eq(f.signalToNoise, '42.5')
		T.eq(f.noiseAmplitude, '0.0021')
		T.eq(f.levelDeviation, '0.0°')
		T.eq(f.focusDistanceRange, '0.50 – 2.25 m')
	end },
	{ 'plain file leaves maker fields empty', function()
		local Fields = require 'Fields'
		local f = Fields.fromInfo { imageCount = 1, auxiliary = {} }
		T.eq(f.livePhoto, 'no')
		T.eq(f.auxLayers, 'none')
		T.eq(f.gainMap, 'none')
		T.eq(f.hdrHeadroom, nil)
		T.eq(f.liveVideo, nil)
		T.eq(f.captureType, nil)
	end },
	{ 'unknown enum values are labelled, missing still time explained', function()
		local Fields = require 'Fields'
		local f = Fields.fromInfo { makerApple = { ['20'] = 77 }, liveVideo = { path = 'x' } }
		T.eq(f.captureType, 'Unknown (77)')
		T.eq(f.keyPhotoTime, 'not recorded (midpoint used)')
	end },
	{ 'derived files', function()
		local Fields = require 'Fields'
		local a = Fields.forFrame({ isKey = false, offset = -0.0333 }, 'live', '/p/IMG_1.HEIC')
		T.eq(a.heicRole, 'live frame')
		T.eq(a.sourcePhoto, 'IMG_1.HEIC')
		T.eq(a.frameOffset, '-0.033 s')
		T.eq(Fields.forFrame({ isKey = true, offset = 0 }, 'live', '/p/x.HEIC').frameOffset, '+0.000 s')
		T.eq(Fields.forFrame({ isKey = true }, 'burst', '/p/x.HEIC').heicRole, 'key photo')
		T.eq(Fields.forFrame({ isKey = false }, 'burst', '/p/x.HEIC').heicRole, 'burst image')
		local l = Fields.forLayer({ type = 'disparity', min = 0.2, max = 1.8 }, '/p/x.HEIC')
		T.eq(l.heicRole, 'disparity')
		T.eq(l.layerRange, '0.200 – 1.800')
		T.eq(Fields.forLayer({ type = 'skyMatte' }, '/p/x.HEIC').layerRange, nil)
	end },
})
