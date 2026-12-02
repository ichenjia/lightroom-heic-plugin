-- Test runner: `luajit run.lua` from tests/lua (Makefile sets HEICTOOL, FIXTURES).

local PLUGIN = '../../HEICLive.lrplugin'
package.path = PLUGIN .. '/?.lua;./?.lua;' .. package.path

local T = { passed = 0, failed = 0, failures = {} }
_G.T = T

function T.eq(actual, expected, msg)
	if actual ~= expected then
		error(string.format('%sexpected %s, got %s', msg and (msg .. ': ') or '', tostring(expected), tostring(actual)), 2)
	end
end

function T.near(actual, expected, tol, msg)
	if type(actual) ~= 'number' or math.abs(actual - expected) > tol then
		error(string.format('%sexpected %s ± %s, got %s', msg and (msg .. ': ') or '', expected, tol, tostring(actual)), 2)
	end
end

function T.truthy(v, msg)
	if not v then error(msg or 'expected truthy value', 2) end
end

function T.raises(fn, pattern)
	local ok, err = pcall(fn)
	if ok then error('expected an error', 2) end
	if pattern and not tostring(err):find(pattern) then
		error('error "' .. tostring(err) .. '" does not match "' .. pattern .. '"', 2)
	end
end

function T.contains(s, sub, msg)
	if type(s) ~= 'string' or not s:find(sub, 1, true) then
		error(string.format('%sexpected %q to contain %q', msg and (msg .. ': ') or '', tostring(s), sub), 2)
	end
end

-- Fresh copies of plugin modules for each test file (menus re-run on require).
function T.resetModules()
	for name in pairs(package.loaded) do
		if name:match('^[A-Z]') and name ~= 'T' then package.loaded[name] = nil end
	end
end

function T.suite(name, tests)
	print('\n' .. name)
	for _, t in ipairs(tests) do
		T.resetModules()
		local ok, err = xpcall(t[2], debug.traceback)
		if ok then
			T.passed = T.passed + 1
			print('  ok    ' .. t[1])
		else
			T.failed = T.failed + 1
			T.failures[#T.failures + 1] = name .. ' › ' .. t[1] .. '\n' .. err
			print('  FAIL  ' .. t[1])
		end
	end
end

for _, file in ipairs({ 'test_json', 'test_units', 'test_heictool_wrapper', 'test_plugin_structure', 'test_end_to_end',
	'test_keyframe_session', 'test_selector_e2e' }) do
	dofile(file .. '.lua')
end

for _, f in ipairs(T.failures) do print('\n' .. f) end
print(string.format('\n%d passed, %d failed', T.passed, T.failed))
os.exit(T.failed == 0 and 0 or 1)
