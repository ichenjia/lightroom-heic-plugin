local Actions = require 'Actions'
local Runner = require 'Runner'

Runner.start { title = 'Read iPhone HEIC Metadata', work = Actions.readMetadata }
