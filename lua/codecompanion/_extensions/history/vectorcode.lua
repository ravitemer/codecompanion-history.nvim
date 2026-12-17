---@module "vectorcode"
---@module "codecompanion"

local log = require("codecompanion._extensions.history.log")
local utils = require("codecompanion._extensions.history.utils")

---@return string?
local function get_summary_dir()
    local history_dir = require("codecompanion._extensions.history").exports.get_location()
    if history_dir == nil then
        log:error("codecompanion-history not fully initialised.")
        return
    end
    return vim.fs.joinpath(history_dir, "summaries")
end

---@class CodeCompanion.History.VectorCode
---@field opts CodeCompanion.History.MemoryOpts|{}
local M = {
    opts = {
        auto_create_memories_on_summary_generation = true,
        vectorcode_exe = "vectorcode",
        tool_name = "chat_history",
        tool_opts = { default_num = 10 },
        notify = true,
    },
}

---@return boolean
function M.has_vectorcode()
    return vim.fn.executable(M.opts.vectorcode_exe) == 1
end

---@generic F: function
---@param f F
---@return F
local function check_vectorcode_wrap(f)
    return function(...)
        if not M.has_vectorcode() then
            local e =
                "VectorCode is not installed. See https://github.com/Davidyz/VectorCode/blob/main/docs/cli.md#installation"
            log:error(e)
            error(e)
        end
        return f(...)
    end
end

--- Vectorise the given file into the collection managed by VectorCode.
--- If `path` is empty, it'll attempt to index all existing summary markdown files.
---@param path string?
M.vectorise = check_vectorcode_wrap(function(path)
    local summary_dir = get_summary_dir()
    if summary_dir == nil then
        return
    end

    local targets
    if path then
        targets = { path }
    else
        targets = vim.fn.glob(vim.fs.joinpath(summary_dir, "*.md"), false, true)
        if not targets or #targets == 0 then
            log:trace("No summary markdown files to vectorise in %s", summary_dir)
            return
        end
    end

    if M.opts.notify then
        vim.notify("Indexing summary for the chat history tool.", vim.log.levels.INFO, {
            title = "CodeCompanion-History",
        })
    end

    local cmd = { M.opts.vectorcode_exe, "vectorise", "--project_root", summary_dir, "--pipe" }
    vim.list_extend(cmd, targets)

    vim.system(cmd, {}, function(out)
        vim.schedule(function()
            if M.opts.notify then
                vim.notify("Indexing finished!", vim.log.levels.INFO, { title = "CodeCompanion-History" })
            end
            local ok = pcall(vim.json.decode, out.stdout or "", { luanil = { object = true, array = true } })
            if not ok and out.stderr and out.stderr ~= "" then
                log:error("VectorCode indexing error: %s", out.stderr)
            end
        end)
    end)
end)

---Rebuild the VectorCode collection cleanly after summaries are deleted so stale vectors don't linger (Discussion #66)
M.reindex = check_vectorcode_wrap(function()
    local summary_dir = get_summary_dir()
    if summary_dir == nil then
        return
    end
    vim.system({ M.opts.vectorcode_exe, "drop", "--project_root", summary_dir }, {}, function(out)
        vim.schedule(function()
            if out.code ~= 0 then
                log:debug("VectorCode drop returned code %s: %s", tostring(out.code), tostring(out.stderr))
                return
            end
            M.vectorise()
        end)
    end)
end)

---@param opts? CodeCompanion.History.MemoryTool.Opts
---@param tool_name? string
---@return CodeCompanion.Tools.Tool|{}
M.make_memory_tool = check_vectorcode_wrap(function(opts, tool_name)
    opts = vim.tbl_deep_extend("force", { default_num = 10, project_only = false }, opts or {})
    tool_name = tool_name or M.opts.tool_name or "chat_history"

    ---@type CodeCompanion.Tools.Tool|{}
    return {
        name = tool_name,
        kind = "search",
        schema = {
            type = "function",
            ["function"] = {
                name = tool_name,
                description = [[This tool gives you access to summaries of previous conversations saved in codecompanion-history. Use this tool when the user mentions a previous conversation or when past chat context would help.]],
                parameters = {
                    type = "object",
                    properties = {
                        keywords = {
                            type = "array",
                            items = { type = "string" },
                            description = "A non-empty list of keywords used to search for relevant past conversation summaries. Include words with similar meanings to improve the search.",
                        },
                        count = {
                            type = "integer",
                            description = string.format(
                                "Number of past conversation summaries to fetch. If the user did not specify, use %d",
                                opts.default_num
                            ),
                        },
                    },
                    required = { "keywords" },
                    additionalProperties = false,
                },
            },
        },
        cmds = {
            ---@param _ CodeCompanion.Tools
            ---@param action CodeCompanion.History.MemoryTool.Args
            ---@param cmd_opts { input?: any, output_cb?: fun(msg: table) }|any
            ---@param legacy_cb? fun(msg: table)
            function(_, action, cmd_opts, legacy_cb)
                local cb = (type(cmd_opts) == "table" and cmd_opts.output_cb) or legacy_cb
                local function reply(msg)
                    if type(cb) == "function" then
                        return cb(msg)
                    end
                    return msg
                end

                local summary_dir = get_summary_dir()
                if summary_dir == nil then
                    return reply({ status = "error", data = "Failed to find the path to the summaries." })
                end

                action = action or {}
                if not vim.islist(action.keywords or {}) or #(action.keywords or {}) == 0 then
                    return reply({
                        status = "error",
                        data = "You must provide a non-empty list of keywords to search for past conversations.",
                    })
                end

                local count = tonumber(action.count) or opts.default_num
                local args = {
                    M.opts.vectorcode_exe,
                    "query",
                    "--project_root",
                    summary_dir,
                    "--pipe",
                    "-n",
                    tostring(count),
                    "--",
                }
                for _, kw in ipairs(action.keywords) do
                    if type(kw) == "string" and kw ~= "" then
                        table.insert(args, kw)
                    end
                end

                local scheduled_reply = vim.schedule_wrap(reply)
                vim.system(args, {}, function(out)
                    local ok, result = pcall(vim.json.decode, out.stdout or "", {
                        luanil = { object = true, array = true },
                    })
                    if ok and type(result) == "table" then
                        scheduled_reply({ status = "success", data = result })
                    else
                        scheduled_reply({
                            status = "error",
                            data = (out.stderr and out.stderr ~= "" and out.stderr)
                                or "Failed to decode VectorCode output",
                        })
                    end
                end)
            end,
        },
        output = {
            ---@param self CodeCompanion.Tools.Tool
            ---@param stderr table|string|nil
            ---@param meta { tools: CodeCompanion.Tools, cmd: table }
            error = function(self, stderr, meta)
                local chat = meta and meta.tools and meta.tools.chat
                if not chat then
                    return
                end
                local errors = type(stderr) == "table" and vim.iter(stderr):flatten():join("\n")
                    or tostring(stderr or "Unknown error")
                log:debug("[Chat History Tool] Error output: %s", errors)

                local error_output = string.format(
                    [[**%s**: Ran with an error:

````txt
%s
````]],
                    tool_name,
                    errors
                )
                chat:add_tool_output(self, { content = error_output })
            end,
            ---@param self CodeCompanion.Tools.Tool
            ---@param stdout table|nil
            ---@param meta { tools: CodeCompanion.Tools, cmd: table }
            success = function(self, stdout, meta)
                local chat = meta and meta.tools and meta.tools.chat
                if not chat then
                    return
                end

                ---@type VectorCode.Result[]
                local results = type(stdout) == "table" and stdout[1] or nil
                if type(results) ~= "table" or #results == 0 then
                    chat:add_tool_output(self, { content = "No matching past conversation summaries were found." })
                    return
                end

                -- Optional per-project filtering (Issue #51)
                local current_project = opts.project_only and utils.find_project_root() or nil
                local summaries_index = nil
                if current_project then
                    local ok_h, hist_mod = pcall(require, "codecompanion._extensions.history")
                    if ok_h and hist_mod and hist_mod.exports and hist_mod.exports.get_summaries then
                        summaries_index = hist_mod.exports.get_summaries()
                    end
                end

                local blocks = {}
                for _, result in ipairs(results) do
                    if type(result) == "table" and type(result.document) == "string" then
                        local keep = true
                        if current_project and summaries_index and type(result.path) == "string" then
                            local stem = vim.fn.fnamemodify(result.path, ":t:r")
                            local meta = summaries_index[stem]
                            if meta and meta.project_root and meta.project_root ~= current_project then
                                keep = false
                            end
                        end
                        if keep then
                            table.insert(blocks, string.format("<memory>\n%s\n</memory>", result.document))
                        end
                    end
                end

                if #blocks == 0 then
                    chat:add_tool_output(self, { content = "No matching past conversation summaries were found." })
                    return
                end

                chat:add_tool_output(self, {
                    content = table.concat(blocks, "\n\n"),
                })
            end,
        },
    }
end)

return M
