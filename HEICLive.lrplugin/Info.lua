--[[ HEIC Live Photo Tools for Lightroom Classic (macOS).

Library > Plug-in Extras (and File > Plug-in Extras):
  * Select Live Photo Key Frames…   keyboard-driven selector app with on-device recommendations
  * Extract Live Photo Frames…      every frame of the paired .MOV → stacked stills
  * Extract Depth, Mattes and Gain Map…  auxiliary HEIC images → stacked 16-bit TIFFs
  * Read iPhone HEIC Metadata       MakerNote / Live Photo / HDR info → custom metadata
]]

local menuItems = {
	{ title = 'Select Live Photo Key Frames…', file = 'MenuSelectKeyFrames.lua', enabledWhen = 'photosSelected' },
	{ title = 'Extract Live Photo Frames…', file = 'MenuExtractFrames.lua', enabledWhen = 'photosSelected' },
	{ title = 'Extract Depth, Mattes and Gain Map…', file = 'MenuExtractLayers.lua', enabledWhen = 'photosSelected' },
	{ title = 'Read iPhone HEIC Metadata', file = 'MenuReadMetadata.lua', enabledWhen = 'photosSelected' },
}

return {
	LrSdkVersion = 13.0,
	LrSdkMinimumVersion = 10.0,
	LrToolkitIdentifier = 'com.softmaxdata.lightroom.heiclive',
	LrPluginName = 'HEIC Live Photo Tools',
	LrPluginInfoUrl = 'https://github.com/ichenjia/lightroom-heic-plugin',
	LrLibraryMenuItems = menuItems,
	LrExportMenuItems = menuItems,
	LrMetadataProvider = 'MetadataDefinition.lua',
	LrMetadataTagsetFactory = 'MetadataTagset.lua',
	VERSION = { major = 2, minor = 0, revision = 0, build = 1 },
}
