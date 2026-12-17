local config = require("codecompanion.config")
local log = require("codecompanion._extensions.history.log")
local utils = require("codecompanion._extensions.history.utils")

local PREVIEW_CACHE_MAX = 50

---@class CodeCompanion.History.UI
---@field storage CodeCompanion.History.Storage
---@field title_generator CodeCompanion.History.TitleGenerator
---@field default_buf_title string
---@field picker CodeCompanion.History.Pickers
---@field picker_keymaps table
---@field _preview_cache table<string, { mtime: table|nil, lines: string[] }>
---@field _preview_cache_order string[]
local UI = {}

---@param opts CodeCompanion.History.Opts
---@param storage CodeCompanion.History.Storage
---@param title_generator CodeCompanion.History.TitleGenerator
---@return CodeCompanion.History.UI
function UI.new(opts, storage, title_generator)
    local self = setmetatable({}, {
        __index = UI,
    })

    self.storage = storage
    self.title_generator = title_generator
    self.default_buf_title = opts.default_buf_title
    self.picker = opts.picker
    self.picker_keymaps = opts.picker_keymaps
    self._preview_cache = {}
    self._preview_cache_order = {}
    self._scope_project_only = false

    log:trace("Initialized UI with picker: %s", opts.picker)
    return self --[[@as CodeCompanion.History.UI]]
end

---Retrieve or compute preview lines with mtime-validated LRU caching (max 50 entries)
---@param cache_key string
---@param file_path string|nil
---@param loader_fn fun(): string[]
---@return string[]
function UI:_get_cached_preview(cache_key, file_path, loader_fn)
    local mtime = file_path and utils.file_mtime(file_path) or nil
    local entry = self._preview_cache[cache_key]
    if entry and mtime and vim.deep_equal(entry.mtime, mtime) then
        return entry.lines
    end

    local lines = loader_fn()
    if mtime then
        if not entry then
            table.insert(self._preview_cache_order, cache_key)
            if #self._preview_cache_order > PREVIEW_CACHE_MAX then
                local oldest = table.remove(self._preview_cache_order, 1)
                self._preview_cache[oldest] = nil
            end
        end
        self._preview_cache[cache_key] = { mtime = mtime, lines = lines }
    end
    return lines
end

---Invalidate cached preview lines for a given cache key
---@param cache_key string
function UI:_invalidate_preview(cache_key)
    self._preview_cache[cache_key] = nil
end

---Sync a real title with CodeCompanion v20's native chat:set_title() (H1 / winbar / metadata / registry)
---@param chat CodeCompanion.History.Chat
---@param title string
function UI:sync_native_title(chat, title)
    if not chat or not title or title == "" then
        return
    end
    if type(chat.set_title) == "function" and chat.bufnr and vim.api.nvim_buf_is_valid(chat.bufnr) then
        chat.opts = chat.opts or {}
        chat.opts._syncing_title = true
        pcall(chat.set_title, chat, title)
        chat.opts._syncing_title = nil
    end
end

---Update chat title with optional suffix
---@param chat CodeCompanion.History.Chat
---@param suffix? string Optional suffix to append to title
---@param force? boolean
function UI:update_chat_title(chat, suffix, force)
    if not chat or not chat.bufnr or not vim.api.nvim_buf_is_valid(chat.bufnr) then
        return
    end
    log:trace("Updating chat title for: %s", (chat.opts and chat.opts.save_id) or "N/A")

    local real_title = (chat.opts and chat.opts.title) or (chat.title and chat.title ~= "" and chat.title or nil)
    if real_title and not force then
        self:sync_native_title(chat, real_title)
    end

    local base_title = real_title or (self.default_buf_title .. tostring(chat.id))

    if suffix then
        local full_title = force and suffix or (base_title .. " " .. suffix)
        self:_set_buf_title(chat.bufnr, full_title)
    else
        self:_set_buf_title(chat.bufnr, base_title)
    end
end

---Check and update summary indicator for existing chat
---@param chat CodeCompanion.History.Chat
function UI:check_and_update_summary_indicator(chat)
    if not chat.opts.save_id then
        return
    end

    local summaries = self.storage:get_summaries()
    if summaries[chat.opts.save_id] then
        self:update_chat_title(chat, "(📝)")
    else
        self:update_chat_title(chat) -- just base title
    end
end

---Method for setting buffer title with retry
---@param bufnr number
---@param title string|string[]
---@param attempt? number
function UI:_set_buf_title(bufnr, title, attempt)
    if not bufnr or not vim.api.nvim_buf_is_valid(bufnr) then
        return
    end
    attempt = attempt or 0
    log:trace("Setting buffer title (attempt %d) for buffer %d", attempt, bufnr)

    vim.schedule(function()
        if not vim.api.nvim_buf_is_valid(bufnr) then
            return
        end
        ---Takes a array of strings and justifies them to fit the available width
        ---@param str_array string[]
        ---@return string
        local function justify_strings(str_array)
            -- Validate input
            if #str_array == 0 then
                return ""
            end
            if #str_array == 1 then
                return str_array[1]
            end

            -- Get the window ID for this buffer
            local win_id = vim.fn.bufwinid(bufnr)
            if win_id == -1 then
                log:trace("No window found for buffer %d, falling back to simple concat", bufnr)
                return table.concat(str_array, " ")
            end

            -- Get available width (subtract 10 for the sparkle and some padding, any file icons in winbar)
            local width = vim.api.nvim_win_get_width(win_id) - 10

            -- Calculate total string length
            local total_len = 0
            for _, str in ipairs(str_array) do
                if type(str) ~= "string" then
                    log:warn("Non-string value in title array, falling back to simple concat")
                    return table.concat(str_array, " ")
                end
                total_len = total_len + vim.api.nvim_strwidth(str)
            end

            -- Calculate remaining space and gaps
            local remaining_space = math.max(0, width - total_len)
            local num_gaps = #str_array - 1
            if num_gaps <= 0 or remaining_space <= 0 then
                return table.concat(str_array, " ")
            end

            -- Calculate even gap size and extra spaces to distribute
            local gap_size = math.floor(remaining_space / num_gaps)
            local extra_spaces = remaining_space % num_gaps

            -- Construct the justified string
            local result = {}
            for i, str in ipairs(str_array) do
                table.insert(result, str)
                if i < #str_array then
                    -- Add gap and distribute extra spaces
                    table.insert(result, string.rep(" ", gap_size + (i <= extra_spaces and 1 or 0)))
                end
            end

            -- Combine and truncate if necessary
            local final_result = table.concat(result)
            if vim.api.nvim_strwidth(final_result) > width then
                final_result = vim.fn.strcharpart(final_result, 0, width - 1) .. "…"
            end

            return final_result
        end

        -- Process title based on type
        local final_title
        if type(title) == "table" then
            final_title = justify_strings(title)
        else
            final_title = tostring(title)
        end

        local icon = "✨ "
        -- throws error if buffer with same name already exists so we add a counter to the title
        local success, err = pcall(function()
            local _title = final_title .. (attempt > 0 and " (" .. tostring(attempt) .. ")" or "")
            vim.api.nvim_buf_set_name(bufnr, icon .. _title)
            utils.fire("TitleSet", {
                bufnr = bufnr,
                title = _title,
            })
        end)

        if not success then
            if attempt > 10 then
                log:trace("Failed to set buffer title after 10 attempts: %s", err)
                vim.notify("Failed to set buffer title: " .. err, vim.log.levels.ERROR)
                return
            end
            log:trace("Title collision, retrying with attempt %d", attempt + 1)
            self:_set_buf_title(bufnr, final_title, attempt + 1)
        else
            log:trace("Successfully set buffer title for buffer %d, %s", bufnr, final_title)
        end
    end)
end

---Format items for display based on type
---@param items_data table<string,CodeCompanion.History.ChatIndexData> | table<string,CodeCompanion.History.SummaryIndexData> Raw items from storage
---@param item_type "chat" | "summary"
---@param storage CodeCompanion.History.Storage Storage instance for getting summaries
---@return CodeCompanion.History.EntryItem[] Formatted items
local function format_items(items_data, item_type, storage)
    local items = {}

    if item_type == "chat" then
        -- Get summaries to check which chats have summaries
        local summaries = storage:get_summaries()

        for _, chat_item in pairs(items_data) do
            local save_id = chat_item.save_id
            table.insert(
                items,
                vim.tbl_extend("keep", {
                    save_id = save_id,
                    name = chat_item.title or save_id,
                    title = chat_item.title or save_id,
                    updated_at = chat_item.updated_at or 0,
                    has_summary = summaries[save_id] ~= nil, -- Add summary flag
                }, chat_item)
            )
        end
        -- Sort items by updated_at in descending order
        table.sort(items, function(a, b)
            return a.updated_at > b.updated_at
        end)
    elseif item_type == "summary" then
        for _, summary_item in pairs(items_data) do
            table.insert(items, summary_item)
        end
        -- Sort items by generated_at in descending order
        table.sort(items, function(a, b)
            return a.generated_at > b.generated_at
        end)
    end

    return items
end

---Generic method to open items (chats or summaries)
---@param item_type "chat" | "summary"
---@param items_data table<string,CodeCompanion.History.ChatIndexData> | table<string,CodeCompanion.History.SummaryIndexData> Raw items from storage
---@param handlers CodeCompanion.History.UIHandlers Handlers for item actions
---@param current_item_id? string Current item ID for highlighting
---@param title_override? string Optional custom picker title
function UI:_open_items(item_type, items_data, handlers, current_item_id, title_override)
    local item_name = item_type == "chat" and "chats" or "summaries"
    local item_name_title = title_override or (item_type == "chat" and "Saved Chats" or "Saved Summaries")

    log:trace("Opening %s browser", item_name)

    if vim.tbl_isempty(items_data) then
        log:trace("No %s found", item_name)
        vim.notify("No " .. item_name .. " found", vim.log.levels.INFO)
        return
    end

    -- Format the items for display
    local items = format_items(items_data, item_type, self.storage)
    log:trace("Loaded %d %s", #items, item_name)

    -- Load the configured picker module
    log:trace("Using picker: %s", self.picker)

    local resolved_picker
    local is_picker_available, picker_module =
        pcall(require, "codecompanion._extensions.history.pickers." .. self.picker)
    if not is_picker_available then
        log:warn("Failed to load picker module '%s', falling back to default", self.picker)
        resolved_picker = require("codecompanion._extensions.history.pickers.default")
    else
        resolved_picker = picker_module
    end

    resolved_picker
        :new({
            item_type = item_type,
            items = items,
            handlers = handlers,
            keymaps = self.picker_keymaps,
            current_item_id = current_item_id,
            title = item_name_title,
        })
        :browse()
end

---@param filter_fn? fun(chat_data: CodeCompanion.History.ChatIndexData): boolean Optional filter function
function UI:open_saved_chats(filter_fn)
    local codecompanion = require("codecompanion")
    local last_chat = codecompanion.last_chat() --[[@as CodeCompanion.History.Chat?]]

    local current_project_root = utils.find_project_root()
    local effective_filter = filter_fn
    local picker_title = "Saved Chats"

    if self._scope_project_only then
        local project_name = vim.fs.basename(current_project_root) or current_project_root
        picker_title = string.format("Saved Chats [Project: %s]", project_name)
        effective_filter = function(chat_data)
            if filter_fn and not filter_fn(chat_data) then
                return false
            end
            return chat_data.project_root == current_project_root
        end
    end

    local chats = self.storage:get_chats(effective_filter)
    if self._scope_project_only and vim.tbl_isempty(chats) then
        local all_chats = self.storage:get_chats(filter_fn)
        if not vim.tbl_isempty(all_chats) then
            vim.notify("No chats in current project — showing all chats", vim.log.levels.INFO)
            self._scope_project_only = false
            picker_title = "Saved Chats"
            chats = all_chats
        end
    end

    self:_open_items("chat", chats, {
        on_open = function()
            log:trace("Opening saved chats picker")
            self:open_saved_chats(filter_fn)
        end,
        on_toggle_scope = function()
            self._scope_project_only = not self._scope_project_only
            self:open_saved_chats(filter_fn)
        end,
        ---@param chat_data CodeCompanion.History.ChatData
        ---@return string[] lines
        on_preview = function(chat_data)
            local save_id = chat_data.save_id
            local chat_path = self.storage:get_chat_path(save_id)
            return self:_get_cached_preview("chat:" .. tostring(save_id), chat_path, function()
                local full_chat = self.storage:load_chat(save_id)
                if full_chat then
                    return self:_get_preview_lines(full_chat)
                else
                    log:warn("Failed to load chat data for preview: %s", save_id)
                    return { "Chat data not available" }
                end
            end)
        end,
        ---@param chat_data CodeCompanion.History.ChatData
        on_select = function(chat_data)
            self:_handle_on_select(chat_data.save_id)
        end,
        ---@param chat_data CodeCompanion.History.ChatData|CodeCompanion.History.ChatData[]
        on_delete = function(chat_data)
            -- Handle both single chat and array of chats
            local chats_to_delete = {}
            if type(chat_data) == "table" and chat_data.save_id then
                -- Single chat
                chats_to_delete = { chat_data }
            elseif type(chat_data) == "table" and #chat_data > 0 then
                -- Array of chats
                chats_to_delete = chat_data
            else
                vim.notify("Invalid chat data for deletion", vim.log.levels.ERROR)
                return
            end

            log:trace("Deleting %d chat(s)", #chats_to_delete)

            -- Always ask for confirmation
            local chat_count = #chats_to_delete
            local confirmation_message
            if chat_count == 1 then
                confirmation_message = string.format('Delete chat "%s"?', chats_to_delete[1].title or "Untitled")
            else
                confirmation_message = string.format("Delete %d chats?", chat_count)
            end

            local choice = vim.fn.confirm(confirmation_message, "&Yes\n&No", 2)
            if choice ~= 1 then
                return -- User cancelled
            end

            -- Delete all selected chats in a single batched index write
            local ids = {}
            for _, chat in ipairs(chats_to_delete) do
                table.insert(ids, chat.save_id)
                self:_invalidate_preview("chat:" .. tostring(chat.save_id))
            end
            local deleted_count = self.storage:delete_chats(ids)

            if deleted_count > 0 then
                local message = deleted_count == 1 and "Chat deleted successfully"
                    or string.format("%d chats deleted successfully", deleted_count)
                vim.notify(message, vim.log.levels.INFO)
                self:open_saved_chats(filter_fn)
            else
                vim.notify("Failed to delete chats", vim.log.levels.ERROR)
            end
        end,
        ---@param chat_data CodeCompanion.History.ChatData
        on_rename = function(chat_data)
            log:trace("Renaming chat: %s", chat_data.save_id)

            -- Prompt for new title with current title as default
            vim.ui.input({
                prompt = "Rename to: ",
                default = chat_data.title or "",
            }, function(new_title)
                if not new_title or vim.trim(new_title) == "" then
                    return -- User cancelled or entered empty title
                end

                local success = self.storage:rename_chat(chat_data.save_id, new_title)
                if success then
                    self:_invalidate_preview("chat:" .. tostring(chat_data.save_id))
                    -- Update any open chat buffers with this save_id (using interactions.chat.buf_get_chat)
                    local found_bufnr = nil
                    local chat_module = require("codecompanion.interactions.chat")
                    for _, entry in ipairs(chat_module.buf_get_chat() or {}) do
                        local chat = entry.chat --[[@as CodeCompanion.History.Chat?]]
                        if chat and chat.opts and chat.opts.save_id == chat_data.save_id then
                            found_bufnr = chat.bufnr
                            chat.opts.title = new_title
                            self:sync_native_title(chat, new_title)
                            self:check_and_update_summary_indicator(chat)
                            break
                        end
                    end
                    utils.fire("TitleRenamed", {
                        bufnr = found_bufnr,
                        title = new_title,
                    })
                    vim.notify("Chat renamed successfully", vim.log.levels.INFO)
                    self:open_saved_chats(filter_fn)
                else
                    vim.notify("Failed to rename chat", vim.log.levels.ERROR)
                end
            end)
        end,
        ---@param chat_data CodeCompanion.History.ChatData
        on_duplicate = function(chat_data)
            log:trace("Duplicating chat: %s", chat_data.save_id)

            -- Prompt for new title with current title as default
            vim.ui.input({
                prompt = "Duplicate as: ",
                default = chat_data.title or "",
            }, function(new_title)
                -- Pressing <Esc> cancels vim.ui.input with nil
                if new_title == nil then
                    return
                end
                if vim.trim(new_title) == "" then
                    local original_title = chat_data.title or "Untitled"
                    new_title = original_title .. " (1)"
                end

                local new_save_id = self.storage:duplicate_chat(chat_data.save_id, new_title)
                if new_save_id then
                    vim.notify("Chat duplicated successfully", vim.log.levels.INFO)
                    self:open_saved_chats(filter_fn)
                else
                    vim.notify("Failed to duplicate chat", vim.log.levels.ERROR)
                end
            end)
        end,
    }, last_chat and last_chat.opts.save_id, picker_title)
end

---Handle summary selection from the picker
---@param summary_data CodeCompanion.History.SummaryIndexData
function UI:_handle_summary_select(summary_data)
    local codecompanion = require("codecompanion")
    local active_chat = codecompanion.last_chat()
    local current_chat = active_chat or codecompanion.chat()
    local save_id = summary_data.summary_id
    local chat_title = summary_data.chat_title or "Untitled"
    if current_chat then
        local summary_content = self.storage:load_summary(save_id)
        if not summary_content then
            return vim.notify("Summary not found: " .. save_id, vim.log.levels.ERROR)
        end
        local ref_id = "<summary>" .. chat_title .. "</summary>"
        local content = string.format(
            [[<summary>
Chat Title: %s
Summary:

%s
</summary>]],
            chat_title,
            summary_content
        )
        if type(current_chat.add_context) == "function" then
            current_chat:add_context({
                role = config.constants.USER_ROLE,
                content = content,
            }, {
                id = ref_id,
                source = "summary",
                tag = "summary",
                visible = false,
            })
        else
            current_chat:add_message({
                role = config.constants.USER_ROLE,
                content = content,
            }, {
                context_id = ref_id,
                visible = false,
            })
            current_chat.context:add({
                id = ref_id,
                source = "summary",
            })
        end
        vim.notify("Summary added to chat")
    else
        vim.notify("No active chat to attach summary to", vim.log.levels.ERROR)
    end
end

---@param save_id string
function UI:_handle_on_select(save_id)
    local codecompanion = require("codecompanion")
    log:trace("Selected chat: %s", save_id)
    local chat_module = require("codecompanion.interactions.chat")
    local opened_chats = chat_module.buf_get_chat()
    local active_chat = codecompanion.last_chat()

    for _, data in ipairs(opened_chats) do
        if data.chat.opts.save_id == save_id then
            if (active_chat and not active_chat.ui:is_active()) or active_chat ~= data.chat then
                if active_chat and active_chat.ui:is_active() then
                    active_chat.ui:hide()
                end
                data.chat.ui:open()
            else
                log:trace("Chat already open: %s", save_id)
                vim.notify("Chat already open", vim.log.levels.INFO)
            end
            return
        end
    end

    -- Load full chat data when selecting
    local full_chat = self.storage:load_chat(save_id)
    if full_chat then
        self:create_chat(full_chat)
    else
        log:error("Failed to load chat: %s", save_id)
        vim.notify("Failed to load chat", vim.log.levels.ERROR)
    end
end

function UI:open_summaries()
    self:_open_items("summary", self.storage:get_summaries(), {
        on_open = function()
            log:trace("Opening summaries picker")
            self:open_summaries()
        end,
        ---@param summary_data CodeCompanion.History.SummaryIndexData
        ---@return string[] lines
        on_preview = function(summary_data)
            local summary_id = summary_data.summary_id
            local summary_path = self.storage:get_summary_path(summary_id)
            return self:_get_cached_preview("summary:" .. tostring(summary_id), summary_path, function()
                local summary_content = self.storage:load_summary(summary_id)
                if summary_content then
                    return vim.split(summary_content, "\n", { plain = true })
                else
                    log:warn("Failed to load summary for preview: %s", summary_id)
                    return { "Summary content not available" }
                end
            end)
        end,
        ---@param summary_data CodeCompanion.History.SummaryIndexData|CodeCompanion.History.SummaryIndexData[]
        on_delete = function(summary_data)
            -- Handle both single summary and array of summaries
            local summaries_to_delete = {}
            if type(summary_data) == "table" and summary_data.summary_id then
                -- Single summary
                summaries_to_delete = { summary_data }
            elseif type(summary_data) == "table" and #summary_data > 0 then
                -- Array of summaries
                summaries_to_delete = summary_data
            else
                vim.notify("Invalid summary data for deletion", vim.log.levels.ERROR)
                return
            end

            log:trace("Deleting %d summary(s)", #summaries_to_delete)

            -- Always ask for confirmation
            local summary_count = #summaries_to_delete
            local confirmation_message
            if summary_count == 1 then
                confirmation_message =
                    string.format('Delete summary for "%s"?', summaries_to_delete[1].chat_title or "Untitled")
            else
                confirmation_message = string.format("Delete %d summaries?", summary_count)
            end

            local choice = vim.fn.confirm(confirmation_message, "&Yes\n&No", 2)
            if choice ~= 1 then
                return -- User cancelled
            end

            -- Delete all selected summaries in a single batched index write
            local ids = {}
            for _, summary in ipairs(summaries_to_delete) do
                table.insert(ids, summary.summary_id)
                self:_invalidate_preview("summary:" .. tostring(summary.summary_id))
            end
            local deleted_count = self.storage:delete_summaries(ids)

            if deleted_count > 0 then
                local message = deleted_count == 1 and "Summary deleted successfully"
                    or string.format("%d summaries deleted successfully", deleted_count)
                vim.notify(message, vim.log.levels.INFO)
                self:open_summaries()
            else
                vim.notify("Failed to delete summaries", vim.log.levels.ERROR)
            end
        end,
        ---@param summary_data CodeCompanion.History.SummaryIndexData
        on_rename = function(summary_data)
            -- Renaming summaries is not supported
            vim.notify("Renaming summaries is not supported", vim.log.levels.INFO)
        end,
        ---@param summary_data CodeCompanion.History.SummaryIndexData
        on_duplicate = function(summary_data)
            -- Duplicating summaries is not supported
            vim.notify("Duplicating summaries is not supported", vim.log.levels.INFO)
        end,
        ---@param summary_data CodeCompanion.History.SummaryIndexData
        on_select = function(summary_data)
            log:trace("Selected summary: %s", summary_data.summary_id)
            self:_handle_summary_select(summary_data)
        end,
    })
end

---Remove dangling tool_calls that have no matching tool result (prevents HTTP 400 on resume, Issue #43)
---@param messages table[]
---@return table[]
local function sanitize_dangling_tool_calls(messages)
    local result_ids = {}
    for _, msg in ipairs(messages) do
        if msg.role == "tool" then
            local call_id = (msg.tools and msg.tools.call_id) or msg.tool_call_id
            if call_id then
                result_ids[call_id] = true
            end
        end
    end

    local cleaned = {}
    for _, msg in ipairs(messages) do
        local copy = vim.deepcopy(msg)
        local calls = (copy.tools and copy.tools.calls) or copy.tool_calls
        local keep = true
        if type(calls) == "table" and #calls > 0 then
            local matched = {}
            for _, call in ipairs(calls) do
                local id = call.call_id or call.id
                if id and result_ids[id] then
                    table.insert(matched, call)
                end
            end
            if #matched == 0 then
                if copy.tools then
                    copy.tools.calls = nil
                    if vim.tbl_isempty(copy.tools) then
                        copy.tools = nil
                    end
                end
                copy.tool_calls = nil
                -- Drop completely empty assistant shell messages left behind by stripped orphaned calls
                if vim.trim(utils.extract_text_content(copy.content)) == "" and not copy.reasoning then
                    keep = false
                end
            else
                if copy.tools and copy.tools.calls then
                    copy.tools.calls = matched
                elseif copy.tool_calls then
                    copy.tool_calls = matched
                end
            end
        end
        if keep then
            table.insert(cleaned, copy)
        end
    end
    return cleaned
end

---Restore saved tools cleanly against CodeCompanion v20's live tool_registry
---@param chat CodeCompanion.History.Chat
---@param chat_data CodeCompanion.History.ChatData
local function restore_chat_tools(chat, chat_data)
    if not chat.tool_registry then
        return
    end

    local tools_spec = chat_data.tools
    if not tools_spec and type(chat_data.in_use) == "table" and not vim.tbl_isempty(chat_data.in_use) then
        local items = vim.tbl_keys(chat_data.in_use)
        table.sort(items)
        tools_spec = { groups = {}, items = items }
    end

    if tools_spec then
        local ok_ser, serializer = pcall(require, "codecompanion.interactions.chat.sessions.serializer")
        if ok_ser and serializer and type(serializer.restore_tools) == "function" then
            serializer.restore_tools(chat, tools_spec)
            return
        end
    end

    -- Legacy fallback if sessions.serializer isn't present
    if chat_data.schemas and not vim.tbl_isempty(chat_data.schemas) then
        chat.tool_registry.schemas = vim.tbl_extend("keep", chat.tool_registry.schemas or {}, chat_data.schemas)
    end
    if chat_data.in_use and not vim.tbl_isempty(chat_data.in_use) then
        chat.tool_registry.in_use = vim.tbl_extend("keep", chat.tool_registry.in_use or {}, chat_data.in_use)
    end
end

---Apply a saved model to an active ACP connection (supports v20 config_options and legacy set_model)
---@param conn table CodeCompanion.ACP.Connection
---@param saved_model string
local function apply_acp_model(conn, saved_model)
    if not conn or not saved_model or saved_model == "" or saved_model == "unknown" then
        return
    end
    -- CodeCompanion v20 ACP config_options API (see interactions/chat/acp/defaults.lua)
    if type(conn.get_config_options) == "function" and type(conn.set_config_option) == "function" then
        local ok_opts, config_opts = pcall(conn.get_config_options, conn)
        if ok_opts and type(config_opts) == "table" then
            for _, opt in ipairs(config_opts) do
                if opt.category == "model" and opt.type == "select" then
                    if opt.currentValue ~= saved_model then
                        pcall(conn.set_config_option, conn, opt.id, saved_model)
                    end
                    return
                end
            end
        end
    end
    -- Legacy ACP set_model fallback
    if type(conn.set_model) == "function" then
        pcall(conn.set_model, conn, saved_model)
    end
end

---Clear `_meta.sent` on restored ACP messages so agents without `session/load` still receive prior context (#63)
---@param messages table[]
local function reset_acp_sent_flags(messages)
    for _, msg in ipairs(messages or {}) do
        if type(msg) == "table" and type(msg._meta) == "table" and msg._meta.sent then
            msg._meta.sent = nil
        end
    end
end

---Resume an ACP chat's server-side session (`session/load`) and saved model once connected (#63, #73, #74, #75)
---@param chat CodeCompanion.History.Chat
---@param chat_data CodeCompanion.History.ChatData
---@param saved_model? string
local function attach_acp_restore(chat, chat_data, saved_model)
    if not chat.adapter or chat.adapter.type ~= "acp" then
        return
    end

    local session_id = chat_data.acp_session_id
    local has_model = type(saved_model) == "string" and saved_model ~= "" and saved_model ~= "unknown"
    if not session_id and not has_model then
        -- No server-side session to load: clear `_meta.sent` so prior messages are passed to the new ACP session
        reset_acp_sent_flags(chat.messages)
        return
    end

    local function run_acp_restore()
        if not chat.bufnr or not vim.api.nvim_buf_is_valid(chat.bufnr) then
            return
        end
        local conn = chat.acp_connection
        if not conn or (type(conn.is_ready) == "function" and not conn:is_ready()) then
            return
        end

        local ok_async, async = pcall(require, "codecompanion.utils.async")
        local function do_restore()
            local session_loaded = false
            if session_id and type(conn.can_load_session) == "function" and conn:can_load_session() then
                log:trace("Loading ACP session via session/load: %s", session_id)
                local ok_load, loaded = pcall(conn.load_session, conn, session_id, {
                    on_session_update = function() end,
                })
                if ok_load and loaded then
                    session_loaded = true
                    local ok_cmd, acp_commands = pcall(require, "codecompanion.interactions.chat.acp.commands")
                    if ok_cmd and acp_commands and type(acp_commands.link_buffer_to_session) == "function" then
                        pcall(acp_commands.link_buffer_to_session, chat.bufnr, conn.session_id)
                    end
                    log:debug("Resumed ACP session %s for chat %s", session_id, chat.opts.save_id or "N/A")
                else
                    log:warn("ACP session/load failed for %s; falling back to message replay", session_id)
                end
            end

            -- If agent doesn't support session/load or load failed, clear `_meta.sent` so context isn't dropped
            if not session_loaded then
                reset_acp_sent_flags(chat.messages)
            end

            if has_model then
                apply_acp_model(conn, saved_model)
            end
            if type(chat.update_metadata) == "function" then
                pcall(chat.update_metadata, chat)
            end
        end

        if ok_async and async and type(async.sync) == "function" then
            async.sync(do_restore)()
        else
            do_restore()
        end
    end

    -- If already connected, run immediately; otherwise trigger once on CodeCompanionACPConnected for this buffer
    if chat.acp_connection and type(chat.acp_connection.is_ready) == "function" and chat.acp_connection:is_ready() then
        vim.schedule(run_acp_restore)
        return
    end

    -- Pre-clear `_meta.sent` if there is no saved session_id (model-only restore)
    if not session_id then
        reset_acp_sent_flags(chat.messages)
    end

    vim.api.nvim_create_autocmd("User", {
        pattern = "CodeCompanionACPConnected",
        callback = function(ev)
            if ev.data and ev.data.bufnr == chat.bufnr then
                vim.schedule(run_acp_restore)
                return true -- one-shot autocmd
            end
        end,
    })
end

---Creates a new chat from the given chat data restoring what it can along with the adapter, settings. If adapter is not found, ask user to select another adapter. If adapter is found but model is not available, uses the adapter's default model.
---@param chat_data? CodeCompanion.History.ChatData
---@return CodeCompanion.History.Chat?
function UI:create_chat(chat_data)
    log:trace("Creating new chat from saved data")
    chat_data = chat_data or {}
    local raw_messages = sanitize_dangling_tool_calls(chat_data.messages or {})
    local save_id = chat_data.save_id
    local title = chat_data.title
    local has_ui_lines = type(chat_data.ui_lines) == "table" and #chat_data.ui_lines > 0
    local is_split_input = config.display
        and config.display.chat
        and config.display.chat.input
        and config.display.chat.input.layout == "split"

    -- Normalize non-string `content` tables for buffer rendering (CodeCompanion's `add_messages_to_buf`
    -- calls `vim.split(msg.content, "\n")` which errors on table content — Issue #53).
    -- Lossless `raw_messages` are restored onto `chat.messages` right after `Chat.new()`.
    local render_messages = vim.deepcopy(raw_messages)
    for _, msg in ipairs(render_messages) do
        if type(msg) == "table" and msg.content ~= nil and type(msg.content) ~= "string" then
            msg.content = utils.extract_text_content(msg.content)
        end
    end
    local last_msg = render_messages[#render_messages]
    if
        not has_ui_lines
        and not is_split_input
        and last_msg
        and (last_msg.role ~= "user" or (last_msg.role == "user" and (last_msg.opts or {}).visible == false))
    then
        log:trace("Adding empty user message to ensure header visibility")
        table.insert(render_messages, {
            role = "user",
            content = "",
            opts = { visible = true },
        })
    end

    local context_utils = require("codecompanion.utils.context")
    local last_active_buffer = require("codecompanion._extensions.history.utils").get_editor_info().last_active
    local context = context_utils.get(last_active_buffer and last_active_buffer.bufnr or nil)

    ---@param adapter string|table
    ---@param settings table?
    local function _create_chat(adapter, settings)
        -- Chat.new's renderer pops the last message from `messages` expecting a submit re-parse, so pass a deepcopy
        local chat = require("codecompanion.interactions.chat").new({
            save_id = save_id,
            cwd = chat_data.cwd,
            messages = vim.deepcopy(render_messages),
            buffer_context = context,
            settings = settings,
            adapter = adapter --[[@as CodeCompanion.Adapter]],
            title = title,
            acp_session_id = chat_data.acp_session_id,
            stop_context_insertion = true,
        }) --[[@as CodeCompanion.History.Chat]]
        if not chat then
            return nil
        end

        -- Restore lossless messages table (preserving trailing message popped by UI:render)
        chat.messages = vim.deepcopy(raw_messages)
        chat.cycle = chat_data.cycle or 1
        if chat_data.tokens ~= nil then
            chat.tokens = chat_data.tokens
        end

        -- Handle both old (refs) and new (context_items) storage formats without duplicating entries (#48)
        local stored_context_items = chat_data.context_items or chat_data.refs or {}
        local chat_context_items = chat.context_items or {}
        for _, item in ipairs(stored_context_items) do
            local is_duplicate = vim.tbl_contains(chat_context_items, function(chat_item)
                return chat_item.id == item.id
            end, { predicate = true })
            if not is_duplicate then
                if has_ui_lines then
                    -- Avoid re-inserting duplicate `> Context:` lines into the buffer when ui_lines will be restored
                    table.insert(chat.context_items, vim.deepcopy(item))
                else
                    chat.context:add(item)
                end
            end
        end

        restore_chat_tools(chat, chat_data)

        chat.opts = chat.opts or {}
        chat.opts.save_id = save_id
        chat.opts.cwd = chat_data.cwd
        chat.opts.title = title
        chat.opts.title_refresh_count = chat_data.title_refresh_count or 0

        if title and title ~= "" then
            self:sync_native_title(chat, title)
        end

        -- Resume ACP server-side session (`session/load`) + saved model when restoring ACP chats
        attach_acp_restore(chat, chat_data, chat_data.model or (settings and settings.model))

        -- Restore exact UI buffer lines (supports both buffer and v20 split-input layouts)
        if has_ui_lines and chat.prompt and type(chat.prompt.restore_lines) == "function" then
            local lines = vim.deepcopy(chat_data.ui_lines)
            local ok_title, title_ui = pcall(require, "codecompanion.interactions.chat.ui.title")
            local title_row
            if ok_title and title_ui and type(title_ui.add_title_line) == "function" and chat.ui then
                local ok_add, row = pcall(title_ui.add_title_line, chat.ui, { lines = lines })
                if ok_add then
                    title_row = row
                end
            end
            chat.prompt:restore_lines({ lines = lines })
            if title_row and ok_title and title_ui and type(title_ui.mark) == "function" then
                pcall(title_ui.mark, chat.ui, { row = title_row })
            end
            if chat.ui and chat.ui.cursor and type(chat.ui.follow) == "function" then
                chat.ui.cursor.moved_by_user = false
                chat.ui:follow()
            end
        end

        log:trace("Successfully created chat with save_id: %s", save_id or "N/A")
        return chat
    end

    local adapter_name = chat_data.adapter
    local settings = chat_data.settings and vim.deepcopy(chat_data.settings) or {}
    local saved_model = chat_data.model or settings.model
    local adapters_mod = require("codecompanion.adapters")

    if adapter_name then
        local resolve_opts = saved_model and { model = saved_model } or nil
        local found, resolved_adapter = pcall(adapters_mod.resolve, adapter_name, resolve_opts)
        if not found or not resolved_adapter then
            vim.notify(
                string.format("Adapter '%s' not available, please select another adapter", adapter_name),
                vim.log.levels.WARN
            )
            return self:_change_adapter(_create_chat)
        end

        if resolved_adapter.type ~= "acp" and saved_model then
            local available_models = resolved_adapter.schema
                and resolved_adapter.schema.model
                and resolved_adapter.schema.model.choices
            if type(available_models) == "table" then
                local model_names = vim.iter(available_models)
                    :map(function(model, value)
                        if type(model) == "string" then
                            return model
                        else
                            return value
                        end
                    end)
                    :totable()
                if not vim.tbl_contains(model_names, saved_model) then
                    vim.notify(
                        string.format(
                            "Model '%s' is not available in '%s' adapter, using default model.",
                            saved_model,
                            adapter_name
                        ),
                        vim.log.levels.WARN
                    )
                    settings.model = nil
                    local ok_default, default_adapter = pcall(adapters_mod.resolve, adapter_name)
                    return _create_chat(ok_default and default_adapter or adapter_name, settings)
                end
            end
        end

        return _create_chat(resolved_adapter, settings)
    end
    return _create_chat(adapter_name, settings)
end

---[[Most of the code is copied from codecompanion/interactions/chat/ui.lua]]
---Retrieve the lines to be displayed in the preview window
---@param chat_data CodeCompanion.History.ChatData
function UI:_get_preview_lines(chat_data)
    local lines = {}
    local function spacer()
        table.insert(lines, "")
    end
    local function set_header(tbl, role)
        local header = "## " .. role
        table.insert(tbl, header)
        table.insert(tbl, "")
    end
    local system_role = config.constants.SYSTEM_ROLE
    local user_role = config.constants.USER_ROLE
    local assistant_role = config.constants.LLM_ROLE
    local last_role
    local last_set_role
    local function render_context_items(context_items)
        if vim.tbl_isempty(context_items) then
            return
        end
        local header_idx = #lines + 1
        table.insert(lines, "> Context:")
        local icons_path = (config.display and config.display.chat and config.display.chat.icons) or {}
        local icons = {
            sync_all = icons_path.sync_all
                or icons_path.buffer_sync_all
                or icons_path.pinned_buffer
                or icons_path.buffer_pin
                or "",
            sync_diff = icons_path.sync_diff
                or icons_path.buffer_sync_diff
                or icons_path.watched_buffer
                or icons_path.buffer_watch
                or "",
        }
        local added = 0
        for _, item in pairs(context_items) do
            if item and not (item.opts and item.opts.visible == false) then
                if item.opts and (item.opts.sync_all or item.opts.pinned) then
                    table.insert(lines, string.format("> - %s%s", icons.sync_all, item.id))
                elseif item.opts and (item.opts.sync_diff or item.opts.watched) then
                    table.insert(lines, string.format("> - %s%s", icons.sync_diff, item.id))
                else
                    table.insert(lines, string.format("> - %s", item.id))
                end
                added = added + 1
            end
        end
        if added == 0 then
            table.remove(lines, header_idx)
            return
        end
        table.insert(lines, "")
    end
    local function add_messages_to_buf(msgs)
        for i, msg in ipairs(msgs) do
            if (msg.role ~= system_role) and not (msg.opts and msg.opts.visible == false) then
                -- For workflow prompts: Ensure main user role doesn't get spaced
                if i > 1 and last_role ~= msg.role and msg.role ~= user_role then
                    spacer()
                end

                if msg.role == user_role and last_set_role ~= user_role then
                    if last_set_role ~= nil then
                        spacer()
                    end
                    set_header(lines, "  User")
                end
                if msg.role == assistant_role and last_set_role ~= assistant_role then
                    set_header(lines, "  Assistant")
                end

                local msg_tag = (msg._meta and msg._meta.tag) or (msg.opts and msg.opts.tag)
                if msg_tag == "tool_output" or msg.role == "tool" then
                    table.insert(lines, "### Tool Output")
                    table.insert(lines, "")
                end

                local trimempty = not (msg.role == "user" and msg.content == "")
                local display_content = utils.extract_text_content(msg.content)
                if display_content == "" and type(msg.content) == "table" then
                    display_content = "[Message Cannot Be Displayed]"
                end
                for _, text in ipairs(vim.split(display_content, "\n", { plain = true, trimempty = trimempty })) do
                    table.insert(lines, text)
                end

                -- Show tool calls summary in preview (supports both v20 msg.tools.calls and legacy msg.tool_calls)
                local tool_calls = (msg.tools and msg.tools.calls) or msg.tool_calls
                if type(tool_calls) == "table" and #tool_calls > 0 then
                    local names = {}
                    for _, tc in ipairs(tool_calls) do
                        if tc["function"] and tc["function"].name then
                            table.insert(names, tc["function"].name)
                        end
                    end
                    if #names > 0 then
                        table.insert(lines, string.format("_Called tools: %s_", table.concat(names, ", ")))
                    end
                end

                last_set_role = msg.role
                last_role = msg.role
            end
        end
    end

    if chat_data.settings or chat_data.adapter then
        lines = { "---" }
        table.insert(lines, string.format("adapter: %s", vim.inspect(chat_data.adapter)))
        local preview_model = chat_data.model or (chat_data.settings and chat_data.settings.model)
        table.insert(lines, string.format("model: %s", vim.inspect(preview_model)))
        -- Sort keys alphabetically
        local sorted_keys = {}
        for key in pairs(chat_data.settings or {}) do
            table.insert(sorted_keys, key)
        end
        table.sort(sorted_keys)
        for _, key in ipairs(sorted_keys) do
            if key ~= "model" then
                table.insert(lines, string.format("%s: %s", key, vim.inspect(chat_data.settings[key])))
            end
        end
        table.insert(lines, "---")
        spacer()
    end
    -- Handle both old (refs) and new (context_items) storage formats for preview
    local stored_context_items = chat_data.context_items or chat_data.refs or {}
    render_context_items(stored_context_items)
    if vim.tbl_isempty(chat_data.messages) then
        set_header(lines, user_role)
        spacer()
    else
        add_messages_to_buf(chat_data.messages)
    end
    return lines
end

local function select_opts(prompt, conditional)
    return {
        prompt = prompt,
        kind = "codecompanion.nvim",
        format_item = function(item)
            if conditional == item then
                return "* " .. item
            end
            return "  " .. item
        end,
    }
end

---@param on_select fun(adapter: string, settings: table?):nil
function UI:_change_adapter(on_select)
    local adapters_list = {}
    local seen = {}

    -- CodeCompanion v17.17+/v20 nests adapters under config.adapters.http and config.adapters.acp
    local groups = {}
    if type(config.adapters.http) == "table" then
        table.insert(groups, config.adapters.http)
    end
    if type(config.adapters.acp) == "table" then
        table.insert(groups, config.adapters.acp)
    end
    if #groups == 0 and type(config.adapters) == "table" then
        table.insert(groups, config.adapters)
    end

    for _, group in ipairs(groups) do
        for name, _ in pairs(group) do
            if name ~= "opts" and name ~= "non_llms" and not seen[name] then
                seen[name] = true
                table.insert(adapters_list, name)
            end
        end
    end
    table.sort(adapters_list)

    vim.ui.select(adapters_list, select_opts("Select Adapter"), function(selected)
        if not selected then
            return
        end
        local found, adapter = pcall(require("codecompanion.adapters").resolve, selected)
        if found and adapter then
            -- Clear old adapter's settings so incompatible parameters are not reused
            on_select(selected, nil)
        end
    end)
end

return UI
