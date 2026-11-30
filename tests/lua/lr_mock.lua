--[[ A small stand-in for the Lightroom Classic SDK, enough to run the plugin's
menu scripts end-to-end in plain LuaJIT. It enforces the SDK contracts the
plugin relies on (write access, addPhoto rules, field types) so violations fail
tests instead of only failing inside Lightroom. ]]

local M = {}

local function exists(p)
	local f = io.open(p, 'rb')
	if f then f:close() return true end
	return false
end

local function readFile(p)
	local f = io.open(p, 'rb')
	if not f then return nil end
	local s = f:read('*a')
	f:close()
	return s
end

local function sh(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end

-- Lua 5.1 os.execute returns a number; 5.2+ returns true/false, 'exit', code.
local function execute(cmd)
	local a, _, c = os.execute(cmd)
	if type(a) == 'number' then return a end
	return c or (a and 0 or 1)
end
M.execute = execute

--------------------------------------------------------------------------------
-- Fake catalog

function M.newCatalog(pluginId, fieldDefs)
	local cat = { photos = {}, byPath = {}, writes = {}, targets = {}, inWrite = false }
	local fieldsById = {}
	for _, f in ipairs(fieldDefs) do fieldsById[f.id] = f end

	local Photo = {}
	Photo.__index = Photo
	function Photo:getRawMetadata(key)
		if key == 'path' then return self.path end
		if key == 'isInStackInFolder' then return self.stackParent ~= nil or #self.stackChildren > 0 end
		error('mock getRawMetadata: unsupported key ' .. tostring(key))
	end
	function Photo:getFormattedMetadata(key) return self:getRawMetadata(key) end
	function Photo:setPropertyForPlugin(plugin, id, value)
		assert(cat.inWrite, 'setPropertyForPlugin called outside withWriteAccessDo')
		assert(plugin and plugin.id == pluginId, 'wrong plugin object')
		local def = fieldsById[id]
		assert(def, 'undeclared metadata field: ' .. tostring(id))
		assert(value == nil or (def.dataType == 'string' and type(value) == 'string'),
			string.format('field %s expects %s, got %s', id, def.dataType, type(value)))
		self.props[id] = value
	end
	function Photo:getPropertyForPlugin(_, id) return self.props[id] end

	function cat:_add(path, stackWith, position)
		assert(not self.byPath[path], 'photo already in catalog: ' .. path)
		assert(exists(path), 'addPhoto: file does not exist: ' .. path)
		local p = setmetatable({ path = path, props = {}, stackChildren = {} }, Photo)
		if stackWith then
			assert(self.byPath[stackWith.path] == stackWith, 'stackWith is not a catalog photo')
			assert(position == 'above' or position == 'below', 'bad stack position ' .. tostring(position))
			assert(stackWith.stackParent == nil, 'cannot stack onto a photo that is itself stacked under another')
			p.stackParent = stackWith
			table.insert(stackWith.stackChildren, p)
		end
		self.photos[#self.photos + 1] = p
		self.byPath[path] = p
		return p
	end

	function cat:addExisting(path) return self:_add(path) end
	function cat:addPhoto(path, stackWith, position)
		assert(self.inWrite, 'addPhoto called outside withWriteAccessDo')
		return self:_add(path, stackWith, position)
	end
	function cat:findPhotoByPath(path) return self.byPath[path] end
	function cat:getTargetPhotos() return self.targets end
	function cat:withWriteAccessDo(name, fn, timeout)
		assert(type(name) == 'string', 'withWriteAccessDo needs an action name')
		assert(not self.inWrite, 'nested withWriteAccessDo')
		assert(timeout == nil or type(timeout) == 'table', 'timeout params must be a table')
		self.writes[#self.writes + 1] = name
		self.inWrite = true
		local ok, err = pcall(fn)
		self.inWrite = false
		if not ok then error(err, 0) end
	end
	return cat
end

--------------------------------------------------------------------------------
-- SDK namespaces

function M.install(opts)
	local state = { messages = {}, dialogs = {}, dialogResult = opts.dialogResult or 'ok', prefs = {}, executed = {} }
	M.state = state

	local LrPathUtils = {
		child = function(a, b) return (a:gsub('/+$', '')) .. '/' .. b end,
		parent = function(p) return p:match('^(.*)/[^/]*$') end,
		leafName = function(p) return p:match('([^/]+)$') end,
		getStandardFilePath = function(kind)
			assert(kind == 'temp', 'mock only supports temp')
			return opts.tempDir
		end,
	}
	local LrFileUtils = {
		exists = function(p) return exists(p) and 'file' or false end,
		readFile = readFile,
		delete = function(p) return os.remove(p) end,
	}
	local LrTasks = {
		execute = function(cmd)
			state.executed[#state.executed + 1] = cmd
			return execute(cmd)
		end,
		startAsyncTask = function(fn) fn() end,
	}
	local ctxObj = { addFailureHandler = function() end, addCleanupHandler = function() end }
	local LrFunctionContext = {
		callWithContext = function(_, fn, ...) return fn(ctxObj, ...) end,
	}
	local LrDialogs = {
		message = function(title, msg, style)
			state.messages[#state.messages + 1] = { title = title, message = msg, style = style }
		end,
		presentModalDialog = function(t)
			assert(t.title and t.contents, 'dialog needs title and contents')
			state.dialogs[#state.dialogs + 1] = t
			if opts.onDialog then opts.onDialog(t) end
			return state.dialogResult
		end,
		attachErrorDialogToFunctionContext = function() end,
	}
	local function node(kind)
		return function(_, t) t = t or {}; t._kind = kind; return t end
	end
	local factory = setmetatable({ control_spacing = function() return 8 end }, {
		__index = function(_, k) return node(k) end,
	})
	local LrView = {
		osFactory = function() return factory end,
		bind = function(k) return { bind = k } end,
		share = function(k) return { share = k } end,
	}
	local LrBinding = { makePropertyTable = function() return M.propertyTable() end }
	local LrPrefs = { prefsForPlugin = function() return state.prefs end }
	local LrProgressScope = setmetatable({}, {
		__call = function(_, t)
			assert(t.title, 'progress scope needs a title')
			local p = { portions = {} }
			function p:setPortionComplete(a, b) self.portions[#self.portions + 1] = { a, b } end
			function p:setCaption(c) self.caption = c end
			function p:isCanceled() return opts.cancelAfter ~= nil and #self.portions > opts.cancelAfter end
			function p:done() self.isDone = true end
			state.progress = p
			return p
		end,
	})

	local modules = {
		LrApplication = { activeCatalog = function() return opts.catalog end },
		LrBinding = LrBinding, LrDialogs = LrDialogs, LrFileUtils = LrFileUtils,
		LrFunctionContext = LrFunctionContext, LrPathUtils = LrPathUtils, LrPrefs = LrPrefs,
		LrProgressScope = LrProgressScope, LrTasks = LrTasks, LrView = LrView,
	}
	_G.import = function(name)
		return assert(modules[name], 'mock SDK has no module ' .. name)
	end
	_G._PLUGIN = { id = opts.pluginId, path = opts.pluginPath }
	return state
end

-- Property tables just store values; menu code reads back what the dialog "set".
function M.propertyTable() return {} end

M.exists = exists
M.readFile = readFile
M.sh = sh

return M
