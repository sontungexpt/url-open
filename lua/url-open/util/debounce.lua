
--- Debounces a function, ensuring it is only called after a specified delay.
--- @generic Fn
--- @param func Fn The function to debounce.
--- @param delay integer The delay in milliseconds.
--- @return Fn The debounced function.
return function(func, delay)
    local id, args
    local unpack = unpack

    return function(...)
        args = { ... }
        local token = (id or 0) + 1
        id = token

        vim.defer_fn(function()
            if id ~= token then return end
            id = nil
            func(unpack(args))
        end, delay)
    end
end
