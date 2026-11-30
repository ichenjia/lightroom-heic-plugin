local T = _G.T

T.suite('JSON', {
	{ 'scalars', function()
		local JSON = require 'JSON'
		T.eq(JSON.decode('42'), 42)
		T.eq(JSON.decode('-1.5e3'), -1500)
		T.eq(JSON.decode('0.012299999594688416'), 0.012299999594688416)
		T.eq(JSON.decode('true'), true)
		T.eq(JSON.decode('false'), false)
		T.eq(JSON.decode('null'), JSON.null)
		T.eq(JSON.decode('  "hi"  '), 'hi')
	end },
	{ 'nested structures', function()
		local JSON = require 'JSON'
		local d = JSON.decode('{"a":[1,2,{"b":null}],"c":{"d":"e"},"empty":[],"o":{}}')
		T.eq(#d.a, 3)
		T.eq(d.a[3].b, JSON.null)
		T.eq(d.c.d, 'e')
		T.eq(#d.empty, 0)
		T.eq(next(d.o), nil)
	end },
	{ 'null keeps array length', function()
		local JSON = require 'JSON'
		local a = JSON.decode('[1,null,3]')
		T.eq(#a, 3)
		T.eq(a[3], 3)
	end },
	{ 'string escapes and unicode', function()
		local JSON = require 'JSON'
		T.eq(JSON.decode([["a\"b\\c\/d\n\t"]]), 'a"b\\c/d\n\t')
		T.eq(JSON.decode([["é"]]), 'é')
		T.eq(JSON.decode([["–"]]), '–')
		T.eq(JSON.decode([["📷"]]), '📷')
		T.eq(JSON.decode('"Bob’s trip/IMG_1.HEIC"'), 'Bob’s trip/IMG_1.HEIC')
	end },
	{ 'errors', function()
		local JSON = require 'JSON'
		T.raises(function() JSON.decode('') end, 'unexpected end')
		T.raises(function() JSON.decode('{"a":1') end)
		T.raises(function() JSON.decode('[1,]') end)
		T.raises(function() JSON.decode('"abc') end, 'unterminated')
		T.raises(function() JSON.decode('{"a":1} x') end, 'trailing')
		T.raises(function() JSON.decode('nul') end)
		T.raises(function() JSON.decode(nil) end, 'expects a string')
	end },
})
