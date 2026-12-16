-- Run by `headless.rs` in every Lua state of a unit test, before any game script.
--
-- `libphx.lib` is `ffi.C`, which finds the engine's functions among the symbols its binary exports. A
-- test binary exports none, so here `ffi.C` looks them up in `symbol(name)` (an address, or nil) and
-- casts them to the type their `ffi.cdef` declared. Everything else (the C library) is the real `ffi.C`.
local symbol = ...
local ffi = require('ffi')
local C, cdef = ffi.C, ffi.cdef
local types = {}

-- Notes the C type of every function and constant a `cdef` block declares.
local function note(source)
    source = source:gsub('//[^\n]*', ''):gsub('/%*.-%*/', '')
    for statement in source:gmatch('[^;{}]+') do
        statement = statement:gsub('%s+', ' '):gsub('^ ', ''):gsub(' $', '')
        local result, name, params = statement:match('^([%w_ %*]-) ?([%w_]+) ?(%b())$')
        if name then
            types[name] = { pointer = result .. ' (*)' .. params, isFunction = true }
        elseif not statement:find('^typedef') then
            local ctype, constant = statement:match('^([%w_ %*]+[ %*])([%w_]+)$')
            if constant then types[constant] = { pointer = ctype .. ' *', isFunction = false } end
        end
    end
end

ffi.cdef = function(source, ...)
    cdef(source, ...)
    note(source)
end

local function cast(name, address)
    local declared = types[name] or error("'" .. name .. "' is used before its ffi.cdef", 3)
    local value = ffi.cast(declared.pointer, address)
    return declared.isFunction and value or value[0]
end

ffi.C = setmetatable({
    -- Screenshots are blank here: those a state drops in the working folder aren't saved.
    Tex2D_Save = function(tex, renderer, path)
        if path:find('^%./?[^/]+$') or not path:find('/') then return end
        cast('Tex2D_Save', symbol('Tex2D_Save'))(tex, renderer, path)
    end,
}, {
    __index = function(self, name)
        local address = symbol(name)
        if address == nil then return C[name] end
        local value = cast(name, address)
        rawset(self, name, value)
        return value
    end,
})
