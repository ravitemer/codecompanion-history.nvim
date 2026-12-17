---@class CodeCompanion.History
---@field opts CodeCompanion.History.Opts
---@field storage CodeCompanion.History.Storage
---@field title_generator CodeCompanion.History.TitleGenerator
---@field ui CodeCompanion.History.UI
---@field should_load_last_chat boolean
---@field _title_requests table<number, { token: number, handle?: table }>
---@field _summary_in_progress table<number, boolean>
---@field new fun(opts: CodeCompanion.History.Opts): CodeCompanion.History
local History = {}
local log = require("codecompanion._extensions.history.log")
local pickers = require("codecompanion._extensions.history.pickers")
local utils = require("codecompanion._extensions.history.utils")

---Monkey patch to save some extra fields in the Chat instance
---@class CodeCompanion.History.ChatArgs : CodeCompanion.ChatArgs
---@field save_id string?
---@field title string?
---@field title_refresh_count integer? Number of times the title has been refreshed
---@field cwd string? Current working directory when chat was saved
---@field _syncing_title boolean? Internal guard against recursive CodeCompanionChatTitle events
---@field _title_gen_failed string|boolean|nil Suppresses repeated auto-title error warnings for the same failing adapter
---@field _auto_title_fallback boolean? True when title was derived from the first user message (pure-ACP fallback)

---@class CodeCompanion.History.Chat : CodeCompanion.Chat
---@field opts CodeCompanion.History.ChatArgs

---@type CodeCompanion.History|nil
local history_instance

---@type CodeCompanion.History.Opts
local default_opts = {
    ---A name for the chat buffer that tells that this is a auto saving chat
    default_buf_title = "[CodeCompanion] " .. " ",

    ---Keymap to open history from chat buffer (default: gh)
    keymap = "gh",
    ---Description for the history keymap (for which-key integration)
    keymap_description = "Browse saved chats",
    ---Keymap to save the current chat manually (when auto_save is disabled)
    save_chat_keymap = "sc",
    ---Description for the save chat keymap (for which-key integration)
    save_chat_keymap_description = "Save current chat",
    ---Save all chats by default (disable to save only manually using 'sc')
    auto_save = true,
    ---Optional predicate `fun(chat): boolean` to skip auto-saving specific chats
    auto_save_filter = nil,
    ---Number of days after which chats are automatically deleted (0 to disable)
    expiration_days = 0,
    ---Maximum number of chats to keep in history (0 for unlimited)
    max_chats = 0,
    ---Valid Picker interface ("telescope", "snacks", "fzf-lua", or "default")
    ---@type CodeCompanion.History.Pickers
    picker = pickers.history,
    picker_keymaps = {
        rename = {
            n = "r",
            i = "<M-r>",
        },
        delete = {
            n = "d",
            i = "<M-d>",
        },
        duplicate = {
            n = "<C-y>",
            i = "<C-y>",
        },
        toggle_scope = {
            n = "p",
            i = "<M-p>",
        },
    },
    ---Automatically generate titles for new chats
    auto_generate_title = true,
    title_generation_opts = {
        ---Adapter for generating titles (defaults to current chat adapter)
        adapter = nil,
        ---Model for generating titles (defaults to current chat model)
        model = nil,
        ---Number of user prompts after which to refresh the title (0 to disable)
        refresh_every_n_prompts = 0,
        ---Maximum number of times to refresh the title (default: 3)
        max_refreshes = 3,
        format_title = nil,
        ---Optional language for generated titles (e.g. "Japanese", "Spanish")
        language = nil,
        ---Maximum number of words in generated titles (default: 5)
        max_words = 5,
        ---Optional custom prompt string or function(ctx) -> string
        prompt = nil,
    },
    ---Summary-related options
    summary = {
        ---Keymap to generate summary for current chat
        create_summary_keymap = "gcs",
        ---Keymap to browse saved summaries
        browse_summaries_keymap = "gbs",
        ---Summary generation options
        generation_opts = {
            adapter = nil, -- defaults to current chat adapter
            model = nil, -- defaults to current chat model
            context_size = 90000,
            include_references = true,
            include_tool_outputs = true,
            system_prompt = nil, -- uses default system prompt
            format_summary = nil, -- e.g to remove thinking tags from summary
        },
    },
    ---On exiting and entering neovim, loads the last chat on opening chat
    continue_last_chat = false,
    ---When chat is cleared with `gx` delete the chat from history
    delete_on_clearing_chat = false,
    ---Directory path to save the chats
    dir_to_save = vim.fn.stdpath("data") .. "/codecompanion-history",
    ---Enable detailed logging for history extension
    enable_logging = false,
    memory = {
        auto_create_memories_on_summary_generation = true,
        vectorcode_exe = "vectorcode",
        tool_name = "chat_history",
        tool_opts = { default_num = 10, project_only = false },
        mount_to_native_memory = false,
        notify = true,
        index_on_startup = false,
    },
    ---Filter function for browsing chats (defaults to show all chats)
    chat_filter = nil,
}

---@class CodeCompanion.History
---@param opts CodeCompanion.History.Opts
---@return CodeCompanion.History
function History.new(opts)
    local history = setmetatable({}, {
        __index = History,
    })
    history.opts = opts
    history.storage = require("codecompanion._extensions.history.storage").new(opts)
    history.title_generator = require("codecompanion._extensions.history.title_generator").new(opts)
    history.ui = require("codecompanion._extensions.history.ui").new(opts, history.storage, history.title_generator)
    history.should_load_last_chat = opts.continue_last_chat
    history._title_requests = {}
    history._summary_in_progress = {}

    -- Setup commands
    history:_create_commands()
    history:_setup_autocommands()
    history:_setup_keymaps()
    return history --[[@as CodeCompanion.History]]
end

function History:_create_commands()
    vim.api.nvim_create_user_command("CodeCompanionHistory", function()
        self.ui:open_saved_chats(self.opts.chat_filter)
    end, {
        desc = "Open saved chats",
    })

    vim.api.nvim_create_user_command("CodeCompanionSummaries", function()
        self.ui:open_summaries()
    end, {
        desc = "Open saved summaries",
    })

    vim.api.nvim_create_user_command("CodeCompanionHistoryRefreshTitle", function()
        self:refresh_title()
    end, {
        desc = "Regenerate title for the current chat",
    })
end

---Check whether a chat is eligible for automatic saving (respects `auto_save` and `auto_save_filter`)
---@param chat CodeCompanion.History.Chat
---@return boolean
function History:_should_auto_save(chat)
    if not self.opts.auto_save then
        return false
    end
    if type(self.opts.auto_save_filter) == "function" then
        local ok, keep = pcall(self.opts.auto_save_filter, chat)
        if not ok then
            log:warn("auto_save_filter errored: %s", tostring(keep))
            return true
        end
        return keep == true
    end
    return true
end

---Cancel any in-flight title request for a chat buffer
---@param bufnr number
function History:_cancel_title_request(bufnr)
    local active = self._title_requests[bufnr]
    if active then
        if active.handle and type(active.handle.cancel) == "function" then
            pcall(active.handle.cancel, active.handle)
        end
        self._title_requests[bufnr] = nil
    end
end

---Check whether a chat has at least one non-system conversation message worth persisting
---@param chat CodeCompanion.History.Chat
---@return boolean
local function has_conversation_messages(chat)
    local cc_config = require("codecompanion.config")
    local system_role = cc_config.constants.SYSTEM_ROLE
    for _, msg in ipairs(chat.messages or {}) do
        if msg.role ~= system_role and not (msg.opts and msg.opts.visible == false) then
            if vim.trim(utils.extract_text_content(msg.content)) ~= "" then
                return true
            end
        end
    end
    return false
end

function History:_setup_autocommands()
    local group = vim.api.nvim_create_augroup("CodeCompanionHistory", { clear = true })
    self._augroup = group

    vim.api.nvim_create_autocmd("User", {
        pattern = "CodeCompanionChatCreated",
        group = group,
        callback = vim.schedule_wrap(function(opts)
            log:trace("Chat created event received")
            local chat_module = require("codecompanion.interactions.chat")
            local bufnr = opts.data and opts.data.bufnr
            if not bufnr then
                return
            end
            local chat = chat_module.buf_get_chat(bufnr) --[[@as CodeCompanion.History.Chat?]]
            if not chat then
                return
            end

            chat.opts = chat.opts or {}

            -- Don't replace chats created from prompt library or restored from history
            if
                self.should_load_last_chat
                and not (opts.data and opts.data.from_prompt_library)
                and not chat.opts.save_id
            then
                log:trace("Attempting to load last chat")
                self.should_load_last_chat = false
                local last_saved_chat = self.storage:get_last_chat(self.opts.chat_filter)
                if last_saved_chat then
                    log:trace("Restoring last saved chat")
                    -- Disconnect any newly booting ACP connection before closing so we don't spawn two ACP servers (#78)
                    if chat.acp_connection and type(chat.acp_connection.disconnect) == "function" then
                        pcall(chat.acp_connection.disconnect, chat.acp_connection)
                    end
                    chat:close()
                    self.ui:create_chat(last_saved_chat)
                    return
                end
            end

            -- Sync native chat.title if present
            if (not chat.opts.title or chat.opts.title == "") and chat.title and chat.title ~= "" then
                chat.opts.title = chat.title
            end

            -- Check if custom save_id exists, else generate collision-resistant ID
            if not chat.opts.save_id then
                chat.opts.save_id = utils.generate_save_id()
                log:trace("Generated new save_id: %s", chat.opts.save_id)
            end

            -- Update title and summary indicator
            self.ui:check_and_update_summary_indicator(chat)
        end),
    })

    -- Save once per completed turn (`CodeCompanionChatDone` fires after all tool loops finish)
    -- and on close if the chat has conversation content.
    vim.api.nvim_create_autocmd("User", {
        pattern = { "CodeCompanionChatDone", "CodeCompanionChatClosed", "CodeCompanionChatModel" },
        group = group,
        callback = vim.schedule_wrap(function(opts)
            local bufnr = opts.data and opts.data.bufnr
            if opts.match == "CodeCompanionChatClosed" and bufnr then
                self:_cancel_title_request(bufnr)
                self._summary_in_progress[bufnr] = nil
            end

            if not bufnr then
                return
            end

            log:trace("Chat %s event received", opts.match)
            local chat_module = require("codecompanion.interactions.chat")
            local chat = chat_module.buf_get_chat(bufnr) --[[@as CodeCompanion.History.Chat?]]
            if not chat or not self:_should_auto_save(chat) then
                return
            end

            if
                (opts.match == "CodeCompanionChatClosed" or opts.match == "CodeCompanionChatModel")
                and not has_conversation_messages(chat)
            then
                return
            end

            self.storage:save_chat(chat)
        end),
    })

    -- Keep history title in sync whenever CodeCompanion sets a title natively (chat_make_title, /rename, ACP)
    vim.api.nvim_create_autocmd("User", {
        pattern = "CodeCompanionChatTitle",
        group = group,
        callback = vim.schedule_wrap(function(opts)
            local bufnr = opts.data and opts.data.bufnr
            local new_title = opts.data and opts.data.title
            if not bufnr or not new_title or new_title == "" then
                return
            end
            local chat_module = require("codecompanion.interactions.chat")
            local chat = chat_module.buf_get_chat(bufnr) --[[@as CodeCompanion.History.Chat?]]
            if not chat then
                return
            end
            chat.opts = chat.opts or {}
            if chat.opts._syncing_title or chat.opts.title == new_title then
                return
            end
            chat.opts.title = new_title
            chat.opts._auto_title_fallback = nil
            chat.opts._title_gen_failed = nil
            if self:_should_auto_save(chat) and has_conversation_messages(chat) then
                self.storage:save_chat(chat)
            end
        end),
    })

    vim.api.nvim_create_autocmd("User", {
        pattern = "CodeCompanionChatSubmitted",
        group = group,
        callback = vim.schedule_wrap(function(opts)
            log:trace("Chat submitted event received")
            local chat_module = require("codecompanion.interactions.chat")
            local bufnr = opts.data and opts.data.bufnr
            if not bufnr then
                return
            end
            local chat = chat_module.buf_get_chat(bufnr) --[[@as CodeCompanion.History.Chat?]]
            if not chat then
                return
            end
            chat.opts = chat.opts or {}

            -- Handle title generation/refresh (skip if a title request is already in flight for this buffer)
            local should_generate, is_refresh = self.title_generator:should_generate(chat)
            if should_generate and not self._title_requests[bufnr] then
                local token = vim.uv.hrtime()
                local save_id_at_start = chat.opts.save_id
                self._title_requests[bufnr] = { token = token }

                local handle = self.title_generator:generate(chat, function(generated_title, err)
                    -- Ignore stale callbacks if chat was cleared, closed, or superseded
                    local active = self._title_requests[bufnr]
                    if not active or active.token ~= token then
                        return
                    end
                    if not vim.api.nvim_buf_is_valid(bufnr) or chat.opts.save_id ~= save_id_at_start then
                        self._title_requests[bufnr] = nil
                        return
                    end

                    local is_feedback = generated_title == "Deciding title..."
                        or generated_title == "Refreshing title..."

                    if is_feedback then
                        self.ui:_set_buf_title(chat.bufnr, generated_title)
                        return
                    end

                    -- Final response received (success, error, or nil)
                    self._title_requests[bufnr] = nil

                    if err then
                        chat.opts._title_gen_failed = (chat.adapter and chat.adapter.name) or true
                        self.ui:check_and_update_summary_indicator(chat)
                        vim.notify("Failed to generate title: " .. tostring(err), vim.log.levels.WARN)
                        return
                    end

                    if generated_title and generated_title ~= "" then
                        local formatter = self.opts.title_generation_opts
                            and self.opts.title_generation_opts.format_title
                        if type(formatter) == "function" then
                            local ok_fmt, formatted = pcall(formatter, generated_title)
                            if ok_fmt and type(formatted) == "string" and formatted ~= "" then
                                generated_title = formatted
                            end
                        end

                        if is_refresh then
                            chat.opts.title_refresh_count = (chat.opts.title_refresh_count or 0) + 1
                        end

                        chat.opts.title = generated_title
                        chat.opts._title_gen_failed = nil
                        self.ui:sync_native_title(chat, generated_title)
                        self.ui:check_and_update_summary_indicator(chat)

                        if self:_should_auto_save(chat) then
                            self.storage:save_chat(chat)
                        end
                    else
                        self.ui:check_and_update_summary_indicator(chat)
                    end
                end, is_refresh)

                if self._title_requests[bufnr] and self._title_requests[bufnr].token == token then
                    self._title_requests[bufnr].handle = handle
                end
            end

            if self:_should_auto_save(chat) then
                self.storage:save_chat(chat)
            end
        end),
    })

    vim.api.nvim_create_autocmd("User", {
        pattern = "CodeCompanionChatCleared",
        group = group,
        callback = vim.schedule_wrap(function(opts)
            log:trace("Chat cleared event received")

            local chat_module = require("codecompanion.interactions.chat")
            local bufnr = opts.data and opts.data.bufnr
            if not bufnr then
                return
            end
            self:_cancel_title_request(bufnr)
            self._summary_in_progress[bufnr] = nil

            local chat = chat_module.buf_get_chat(bufnr) --[[@as CodeCompanion.History.Chat?]]
            if not chat then
                return
            end
            chat.opts = chat.opts or {}

            if self.opts.delete_on_clearing_chat then
                log:trace("Deleting cleared chat from storage: %s", chat.opts.save_id)
                self.storage:delete_chat(chat.opts.save_id)
            end

            -- Reset chat state
            chat.opts.title = nil
            chat.opts.title_refresh_count = 0
            chat.opts._title_gen_failed = nil
            chat.opts._auto_title_fallback = nil
            chat.opts.save_id = utils.generate_save_id()
            log:trace("Generated new save_id after clear: %s", chat.opts.save_id)

            -- Update title (no summary indicator for new chat)
            self.ui:update_chat_title(chat)
        end),
    })
end

---Manually trigger ad-hoc title regeneration for a chat (Issue #64)
---@param chat? CodeCompanion.History.Chat
function History:refresh_title(chat)
    if not chat then
        chat = require("codecompanion").last_chat() --[[@as CodeCompanion.History.Chat?]]
    end
    if not chat or not chat.bufnr or not vim.api.nvim_buf_is_valid(chat.bufnr) then
        vim.notify("No active chat to refresh title for", vim.log.levels.WARN)
        return
    end
    chat.opts = chat.opts or {}
    chat.opts._title_gen_failed = nil
    chat.opts._auto_title_fallback = nil
    local bufnr = chat.bufnr
    self:_cancel_title_request(bufnr)

    local token = vim.uv.hrtime()
    local save_id_at_start = chat.opts.save_id
    self._title_requests[bufnr] = { token = token }

    local has_existing = (chat.opts.title and chat.opts.title ~= "") or (chat.title and chat.title ~= "")
    local handle = self.title_generator:generate(chat, function(generated_title, err)
        local active = self._title_requests[bufnr]
        if not active or active.token ~= token then
            return
        end
        if not vim.api.nvim_buf_is_valid(bufnr) or chat.opts.save_id ~= save_id_at_start then
            self._title_requests[bufnr] = nil
            return
        end

        if generated_title == "Deciding title..." or generated_title == "Refreshing title..." then
            self.ui:_set_buf_title(bufnr, generated_title)
            return
        end

        self._title_requests[bufnr] = nil

        if err then
            self.ui:check_and_update_summary_indicator(chat)
            vim.notify("Failed to refresh title: " .. tostring(err), vim.log.levels.WARN)
            return
        end

        if generated_title and generated_title ~= "" then
            local formatter = self.opts.title_generation_opts and self.opts.title_generation_opts.format_title
            if type(formatter) == "function" then
                local ok_fmt, formatted = pcall(formatter, generated_title)
                if ok_fmt and type(formatted) == "string" and formatted ~= "" then
                    generated_title = formatted
                end
            end

            chat.opts.title = generated_title
            self.ui:sync_native_title(chat, generated_title)
            self.ui:check_and_update_summary_indicator(chat)

            if self:_should_auto_save(chat) then
                self.storage:save_chat(chat)
            end
        else
            self.ui:check_and_update_summary_indicator(chat)
        end
    end, has_existing, { force = true })

    if self._title_requests[bufnr] and self._title_requests[bufnr].token == token then
        self._title_requests[bufnr].handle = handle
    end
end

---@param chat? CodeCompanion.History.Chat
function History:generate_summary(chat)
    if not chat then
        chat = require("codecompanion").last_chat() --[[@as CodeCompanion.History.Chat?]]
    end
    if not chat then
        vim.notify("No chat provided for summary generation", vim.log.levels.WARN)
        return
    end
    if chat.bufnr and self._summary_in_progress[chat.bufnr] then
        vim.notify("Summary generation is already in progress for this chat", vim.log.levels.INFO)
        return
    end
    if not self.summary_generator then
        self.summary_generator = require("codecompanion._extensions.history.summary_generator").new(self.opts)
    end

    if chat.bufnr then
        self._summary_in_progress[chat.bufnr] = true
    end

    vim.notify("Generating summary...", vim.log.levels.INFO)
    self.ui:update_chat_title(chat, "(🔄 Generating summary...)")

    self.summary_generator:generate(chat, function(summary, error)
        if chat.bufnr then
            self._summary_in_progress[chat.bufnr] = nil
        end

        if error then
            self.ui:check_and_update_summary_indicator(chat)
            vim.notify("Failed to generate summary: " .. error, vim.log.levels.ERROR)
            return
        end

        if summary then
            local success = self.storage:save_summary(summary)
            if success then
                vim.notify("Summary generated successfully", vim.log.levels.INFO)
                utils.fire("SummarySaved", {
                    summary = summary,
                    path = summary.path,
                })
                self.ui:update_chat_title(chat, "(📝)")
            else
                self.ui:check_and_update_summary_indicator(chat)
                vim.notify("Failed to save summary", vim.log.levels.ERROR)
            end
        end
    end)
end

function History:_setup_keymaps()
    local function form_modes(v)
        if v == false or v == nil then
            return nil
        end
        if type(v) == "string" then
            if v == "" then
                return nil
            end
            return { n = v }
        end
        if type(v) == "table" then
            return v
        end
        return nil
    end

    -- Resolve summary keymaps without clobbering explicit `false`
    local summary_opts = self.opts.summary or {}
    local create_summary_key = summary_opts.create_summary_keymap
    if create_summary_key == nil then
        create_summary_key = "gcs"
    end
    local browse_summaries_key = summary_opts.browse_summaries_keymap
    if browse_summaries_key == nil then
        browse_summaries_key = "gbs"
    end

    -- Register string-addressable callbacks on CodeCompanion's chat keymaps module so they
    -- execute cleanly from BOTH buffer keymaps AND v20's Chat Command Palette (:CodeCompanionActions).
    local ok_km, chat_keymaps_mod = pcall(require, "codecompanion.interactions.chat.keymaps")
    local function make_callback(name, fn)
        if ok_km and type(chat_keymaps_mod) == "table" then
            chat_keymaps_mod[name] = { callback = fn }
            return "keymaps." .. name
        end
        return fn
    end

    local keymaps = {
        ["Saved Chats"] = {
            modes = form_modes(self.opts.keymap),
            description = self.opts.keymap_description,
            callback = make_callback("history_browse", function(_)
                self.ui:open_saved_chats(self.opts.chat_filter)
            end),
        },
        ["Save Current Chat"] = {
            modes = form_modes(self.opts.save_chat_keymap),
            description = self.opts.save_chat_keymap_description,
            callback = make_callback("history_save", function(chat)
                if not chat then
                    return
                end
                self.storage:save_chat(chat)
                log:debug("Saved current chat")
            end),
        },
        ["Generate Summary"] = {
            modes = form_modes(create_summary_key),
            ---@diagnostic disable-next-line: undefined-field
            description = self.opts.generate_summary_keymap_description or "Generate Summary for Current Chat",
            callback = make_callback("history_generate_summary", function(chat)
                if not chat then
                    return
                end
                self:generate_summary(chat)
            end),
        },
        ["Browse Summaries"] = {
            modes = form_modes(browse_summaries_key),
            ---@diagnostic disable-next-line: undefined-field
            description = self.opts.browse_summaries_keymap_description or "Browse Summaries",
            callback = make_callback("history_browse_summaries", function(_)
                self.ui:open_summaries()
            end),
        },
    }

    local cc_config = require("codecompanion.config")
    for name, keymap in pairs(keymaps) do
        if keymap.modes then
            cc_config.interactions.chat.keymaps[name] = keymap
        else
            cc_config.interactions.chat.keymaps[name] = nil
        end
    end

    -- Disable `nowait` on any chat keymap whose LHS is a strict prefix of another chat keymap
    -- in the same mode (e.g. built-in `gc` codeblock vs default `gcs` summary, or custom layered
    -- keymaps like `gg` + `ggf` — Issue #72). CodeCompanion's Keymaps:set defaults to `nowait = true`.
    local all_maps = cc_config.interactions.chat.keymaps or {}
    local mode_lhs = {} ---@type table<string, string[]>
    local function iter_lhs(val)
        if type(val) == "string" and val ~= "" then
            return { val }
        elseif type(val) == "table" then
            local out = {}
            for _, v in ipairs(val) do
                if type(v) == "string" and v ~= "" then
                    table.insert(out, v)
                end
            end
            return out
        end
        return {}
    end

    for _, map in pairs(all_maps) do
        if type(map) == "table" and type(map.modes) == "table" then
            for mode, val in pairs(map.modes) do
                if mode ~= "" then
                    mode_lhs[mode] = mode_lhs[mode] or {}
                    for _, lhs in ipairs(iter_lhs(val)) do
                        table.insert(mode_lhs[mode], lhs)
                    end
                end
            end
        end
    end

    for _, map in pairs(all_maps) do
        if type(map) == "table" and type(map.modes) == "table" then
            local is_prefix = false
            for mode, val in pairs(map.modes) do
                local candidates = mode_lhs[mode]
                if candidates then
                    for _, lhs in ipairs(iter_lhs(val)) do
                        for _, other in ipairs(candidates) do
                            if #other > #lhs and vim.startswith(other, lhs) then
                                is_prefix = true
                                break
                            end
                        end
                        if is_prefix then
                            break
                        end
                    end
                end
                if is_prefix then
                    break
                end
            end
            if is_prefix then
                map.opts = vim.tbl_deep_extend("keep", map.opts or {}, { nowait = false })
            end
        end
    end
end

---@type CodeCompanion.Extension
return {
    ---@param opts CodeCompanion.History.Opts
    setup = function(opts)
        if not history_instance then
            -- Initialize logging first
            opts = vim.tbl_deep_extend("force", default_opts, opts or {})
            log.setup_logging(opts.enable_logging)
            history_instance = History.new(opts)
            log:debug("History extension setup successfully")

            -- Optional: mount summaries directory into CodeCompanion's native `@{memory}` tool whitelist (zero extra deps)
            if opts.memory and opts.memory.mount_to_native_memory then
                local cc_config = require("codecompanion.config").config
                local native_mem = cc_config
                    and cc_config.interactions
                    and cc_config.interactions.chat
                    and cc_config.interactions.chat.tools
                    and cc_config.interactions.chat.tools.memory
                if type(native_mem) == "table" then
                    native_mem.opts = native_mem.opts or {}
                    native_mem.opts.whitelist = native_mem.opts.whitelist or {}
                    local summaries_path = vim.fs.joinpath(history_instance.storage:get_location(), "summaries")
                    local already_mounted = false
                    for _, entry in ipairs(native_mem.opts.whitelist) do
                        if entry.path == summaries_path or entry.as == "/chat_summaries" then
                            already_mounted = true
                            break
                        end
                    end
                    if not already_mounted then
                        table.insert(native_mem.opts.whitelist, {
                            path = summaries_path,
                            as = "/chat_summaries",
                        })
                        log:debug("Mounted summaries directory into native @{memory} whitelist: %s", summaries_path)
                    end
                end
            end

            local vectorcode = require("codecompanion._extensions.history.vectorcode")
            -- Merge opts.memory BEFORE checking has_vectorcode() so custom vectorcode_exe works
            vectorcode.opts = vim.tbl_deep_extend("force", vectorcode.opts, opts.memory or {})
            if vectorcode.has_vectorcode() then
                if vectorcode.opts.auto_create_memories_on_summary_generation then
                    vim.api.nvim_create_autocmd("User", {
                        pattern = "CodeCompanionHistorySummarySaved",
                        group = history_instance._augroup,
                        callback = function(args)
                            if args.data and args.data.path then
                                vectorcode.vectorise(args.data.path)
                            end
                        end,
                    })
                    vim.api.nvim_create_autocmd("User", {
                        pattern = "CodeCompanionHistorySummaryDeleted",
                        group = history_instance._augroup,
                        callback = function()
                            vectorcode.reindex()
                        end,
                    })
                end
                if vectorcode.opts.index_on_startup then
                    vectorcode.vectorise()
                end
                local cc_config = require("codecompanion.config").config
                local tool_name = vectorcode.opts.tool_name or "chat_history"
                cc_config.interactions.chat.tools[tool_name] = {
                    description = "Search summaries of previous conversations saved in codecompanion-history.",
                    callback = function()
                        return vectorcode.make_memory_tool(vectorcode.opts.tool_opts, tool_name)
                    end,
                }
            end
        end
    end,
    exports = {
        ---Get the base path of the storage
        ---@return string?
        get_location = function()
            if not history_instance then
                return
            end
            return history_instance.storage:get_location()
        end,
        ---Save a chat to storage falling back to the last chat if none is provided
        ---@param chat? CodeCompanion.History.Chat
        save_chat = function(chat)
            if not history_instance then
                return
            end
            history_instance.storage:save_chat(chat)
        end,

        ---Browse chats with custom filter function
        ---@param filter_fn? fun(chat_data: CodeCompanion.History.ChatIndexData): boolean Optional filter function
        browse_chats = function(filter_fn)
            if not history_instance then
                return
            end
            history_instance.ui:open_saved_chats(filter_fn)
        end,

        --- Loads chats metadata from the index with optional filtering
        ---@param filter_fn? fun(chat_data: CodeCompanion.History.ChatIndexData): boolean Optional filter function
        ---@return table<string, CodeCompanion.History.ChatIndexData>
        get_chats = function(filter_fn)
            if not history_instance then
                return {}
            end
            return history_instance.storage:get_chats(filter_fn)
        end,

        --- Load a specific chat
        ---@param save_id string ID from chat.opts.save_id to retreive the chat
        ---@return CodeCompanion.History.ChatData?
        load_chat = function(save_id)
            if not history_instance then
                return
            end
            return history_instance.storage:load_chat(save_id)
        end,

        ---Delete a chat
        ---@param save_id string ID from chat.opts.save_id to retreive the chat
        ---@return boolean
        delete_chat = function(save_id)
            if not history_instance then
                return false
            end
            return history_instance.storage:delete_chat(save_id)
        end,

        ---Manually regenerate title for a chat (falling back to last chat)
        ---@param chat? CodeCompanion.History.Chat
        refresh_title = function(chat)
            if not history_instance then
                return
            end
            history_instance:refresh_title(chat)
        end,
        ---Generate summary for a chat
        ---@param chat? CodeCompanion.History.Chat
        generate_summary = function(chat)
            if not history_instance then
                return
            end
            history_instance:generate_summary(chat)
        end,

        ---Get all summaries
        ---@return table<string, CodeCompanion.History.SummaryIndexData>
        get_summaries = function()
            if not history_instance then
                return {}
            end
            return history_instance.storage:get_summaries()
        end,

        ---Load a specific summary
        ---@param summary_id string
        ---@return string?
        load_summary = function(summary_id)
            if not history_instance then
                return nil
            end
            return history_instance.storage:load_summary(summary_id)
        end,

        ---Delete a summary
        ---@param summary_id string
        ---@return boolean
        delete_summary = function(summary_id)
            if not history_instance then
                return false
            end
            return history_instance.storage:delete_summary(summary_id)
        end,
        ---Duplicate a chat
        ---@param save_id string ID from chat.opts.save_id to duplicate
        ---@param new_title? string Optional new title (defaults to "Title (1)")
        ---@return string|nil new_save_id The new chat's save_id if successful
        duplicate_chat = function(save_id, new_title)
            if not history_instance then
                return nil
            end
            return history_instance.storage:duplicate_chat(save_id, new_title)
        end,
    },
    -- Internal helper for lazy `:CodeCompanionSummaries` command shim
    _open_summaries = function()
        if history_instance then
            history_instance.ui:open_summaries()
        end
    end,
    --for testing
    History = History,
}
