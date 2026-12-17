local M = {}

local noop = function() end
local active_logger = nil

---Wrap codecompanion log with prefix that respects enable_logging
---@param enable_logging boolean
function M.setup_logging(enable_logging)
    local codecompanion_log = require("codecompanion.utils.log")
    active_logger = setmetatable({}, {
        __index = function(_, method)
            return function(_, msg, ...)
                if enable_logging then
                    codecompanion_log[method](codecompanion_log, "[History] " .. tostring(msg), ...)
                end
            end
        end,
    })
    M.log = active_logger
end

return setmetatable(M, {
    __index = function(tbl, key)
        if key == "setup_logging" then
            return M.setup_logging
        end
        local logger = active_logger or rawget(tbl, "log")
        if logger then
            return logger[key]
        end
        return noop
    end,
})
