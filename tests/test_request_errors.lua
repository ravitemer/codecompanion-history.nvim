local h = require("tests.helpers")
local child = h.new_child_neovim()
local T = MiniTest.new_set({
    hooks = {
        pre_case = function()
            child.setup()
            child.lua([[
                require("codecompanion._extensions.history.log").setup_logging(false)
                require("codecompanion._extensions.history.utils").resolve_http_adapter = function()
                    return {}, {}
                end
                package.loaded["codecompanion.interactions.background"] = {
                    new = function()
                        return { ask = function(_, _, opts)
                            opts.on_error({ message = "429 error: ", stderr = {
                                status = 429, body = '{"error":{"message":"Rate limited"}}'
                            } })
                        end }
                    end,
                }
                function capture(_, err)
                    result = err
                end
            ]])
        end,
        post_case = function()
            child.stop()
        end,
    },
})

T["title returns the provider error as text"] = function()
    child.lua([[
        local title = require("codecompanion._extensions.history.title_generator")
        title._make_adapter_request({ opts = {} }, {}, "prompt", capture)
    ]])
    MiniTest.expect.equality("Rate limited", child.lua_get("result"))
end

T["summary reports the provider error without concatenating a table"] = function()
    child.lua([[
        local summary = require("codecompanion._extensions.history.summary_generator")
        summary._make_adapter_request({ generation_opts = {} }, {}, "system", "prompt", capture)
    ]])
    MiniTest.expect.equality("Error while generating summary: Rate limited", child.lua_get("result"))
end

T["preserves transport errors and falls back without printing HTTP headers"] = function()
    child.lua([[
        local message = require("codecompanion._extensions.history.utils").request_error_message
        assert(message({ stderr = "timeout" }) == "timeout")
        assert(message({ message = "502 error", stderr = { body = "<html>", headers = { "private" } } }) == "502 error")
    ]])
end

return T
