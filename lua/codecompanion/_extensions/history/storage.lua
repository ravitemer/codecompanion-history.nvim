---@class CodeCompanion.History.Storage
---@field _dir_to_save string|fun(): string Base directory path or resolver function
---@field base_path string Resolved base directory path
---@field index_path string Path to chat index file
---@field chats_dir string Path to chats directory
---@field summaries_dir string Path to summaries directory
---@field summaries_index_path string Path to summaries index file
---@field expiration_days number Number of days after which chats are deleted (0 = disabled)
---@field max_chats number Maximum number of chats to retain (0 = unlimited)
---@field summaries_cache table|nil Cached summaries index table
---@field _summaries_cache_meta { path: string, mtime: { sec: number, nsec: number }|nil }|nil
local Storage = {}

local log = require("codecompanion._extensions.history.log")
local utils = require("codecompanion._extensions.history.utils")

---@param dir_spec string|fun(): string
---@return string
local function resolve_base_path(dir_spec)
    local raw = type(dir_spec) == "function" and dir_spec() or dir_spec
    if type(raw) ~= "string" or raw == "" then
        raw = vim.fs.joinpath(vim.fn.stdpath("data"), "codecompanion-history")
    end
    return (raw:gsub("[/\\]+$", ""))
end

---Synchronize derived paths with `self._dir_to_save` (supports dynamic per-project functions, Issue #58)
function Storage:_sync_paths()
    local resolved = resolve_base_path(self._dir_to_save)
    if resolved == self.base_path then
        return
    end
    self.base_path = resolved
    self.index_path = vim.fs.joinpath(resolved, "index.json")
    self.chats_dir = vim.fs.joinpath(resolved, "chats")
    self.summaries_dir = vim.fs.joinpath(resolved, "summaries")
    self.summaries_index_path = vim.fs.joinpath(resolved, "summaries_index.json")
    self:_invalidate_summaries_cache()
    self:_ensure_storage_dirs()
end

function Storage.new(opts)
    local self = setmetatable({}, {
        __index = Storage,
    })

    self._dir_to_save = opts.dir_to_save
    self.expiration_days = opts.expiration_days or 0
    self.max_chats = opts.max_chats or 0
    self:_sync_paths()
    log:trace(
        "Initializing storage with base path: %s, expiration: %d days, max_chats: %d",
        self.base_path,
        self.expiration_days,
        self.max_chats
    )
    -- Clean expired & excess chats on startup
    self:clean_expired_chats()
    self:enforce_max_chats()

    return self --[[@as CodeCompanion.History.Storage]]
end

---Resolve the full on-disk path for a chat ID after validating against path traversal.
---@param id string
---@return string|nil
function Storage:get_chat_path(id)
    if not utils.is_valid_id(id) then
        return nil
    end
    self:_sync_paths()
    return vim.fs.joinpath(self.chats_dir, id .. ".json")
end

---Resolve the full on-disk path for a summary ID after validating against path traversal.
---@param summary_id string
---@return string|nil
function Storage:get_summary_path(summary_id)
    if not utils.is_valid_id(summary_id) then
        return nil
    end
    self:_sync_paths()
    return vim.fs.joinpath(self.summaries_dir, summary_id .. ".md")
end

---Clean expired chats based on expiration_days setting (single batched index write)
function Storage:clean_expired_chats()
    if self.expiration_days <= 0 then
        log:trace("Chat expiration disabled, skipping cleanup")
        return
    end

    log:trace("Checking for expired chats (older than %d days)", self.expiration_days)
    local index = self:get_chats()
    local expiration_threshold = os.time() - (self.expiration_days * 24 * 60 * 60)

    local expired_ids = {}
    for id, chat_meta in pairs(index) do
        if chat_meta.updated_at and chat_meta.updated_at < expiration_threshold then
            log:trace(
                "Marking expired chat for deletion: %s (last updated: %s)",
                id,
                os.date("%Y-%m-%d", chat_meta.updated_at)
            )
            table.insert(expired_ids, id)
        end
    end

    if #expired_ids > 0 then
        local deleted_count = self:delete_chats(expired_ids)
        if deleted_count > 0 then
            log:debug("Cleaned up %d expired chats", deleted_count)
        end
    end
end

---Enforce max_chats retention limit by pruning oldest chats in a single batched index write (Issue #54)
function Storage:enforce_max_chats()
    if not self.max_chats or self.max_chats <= 0 then
        return
    end

    local index = self:get_chats()
    local entries = {}
    for id, chat_meta in pairs(index) do
        table.insert(entries, {
            id = id,
            updated_at = chat_meta.updated_at or 0,
        })
    end

    if #entries <= self.max_chats then
        return
    end

    -- Sort oldest first
    table.sort(entries, function(a, b)
        if a.updated_at == b.updated_at then
            return a.id < b.id
        end
        return a.updated_at < b.updated_at
    end)

    local overflow = #entries - self.max_chats
    local prune_ids = {}
    for i = 1, overflow do
        table.insert(prune_ids, entries[i].id)
    end

    local deleted_count = self:delete_chats(prune_ids)
    if deleted_count > 0 then
        log:debug("Pruned %d oldest chats to enforce max_chats=%d", deleted_count, self.max_chats)
    end
end

---Get the base path of the storage
---@return string
function Storage:get_location()
    self:_sync_paths()
    return self.base_path
end

function Storage:_ensure_storage_dirs()
    for _, dir in ipairs({ self.base_path, self.chats_dir, self.summaries_dir }) do
        local ok, err = utils.ensure_dir(dir)
        if not ok then
            log:error("Failed to create directory %s: %s", dir, err)
        end
    end

    -- Initialize chat index file with empty JSON object `{}` if missing
    if not utils.path_exists(self.index_path) then
        log:trace("Initializing empty index file: %s", self.index_path)
        local result = utils.write_json(self.index_path, vim.empty_dict())
        if not result.ok then
            log:error("Failed to initialize index file: %s", result.error)
        end
    end

    -- Initialize summaries index file with empty JSON object `{}` if missing
    if not utils.path_exists(self.summaries_index_path) then
        log:trace("Initializing empty summaries index file: %s", self.summaries_index_path)
        local result = utils.write_json(self.summaries_index_path, vim.empty_dict())
        if not result.ok then
            log:error("Failed to initialize summaries index file: %s", result.error)
        end
    end
end

---@param chat_data CodeCompanion.History.ChatData
---@return {ok: boolean, error: string|nil}
function Storage:_save_chat_to_file(chat_data)
    local chat_path = self:get_chat_path(chat_data.save_id)
    if not chat_path then
        return { ok = false, error = "Invalid save_id: " .. tostring(chat_data.save_id) }
    end
    log:trace("Saving chat to file: %s", chat_path)
    return utils.write_json(chat_path, chat_data)
end

---@param chat_data CodeCompanion.History.ChatData
---@return {ok: boolean, error: string|nil}
function Storage:_update_index_entry(chat_data)
    self:_sync_paths()
    log:trace("Updating index entry for chat: %s", chat_data.save_id)

    -- Read current index from disk (minimizing multi-instance lost updates)
    local index_result = utils.read_json(self.index_path)
    if not index_result.ok then
        if index_result.error and index_result.error:match("does not exist") then
            self:_ensure_storage_dirs()
            index_result = { ok = true, data = {} }
        else
            return { ok = false, error = "Failed to read index: " .. tostring(index_result.error) }
        end
    end

    local index = type(index_result.data) == "table" and index_result.data or {}

    -- Calculate message count and token estimate (safe for table/multimodal msg.content)
    local message_count = #(chat_data.messages or {})
    local total_chars = 0
    for _, msg in ipairs(chat_data.messages or {}) do
        total_chars = total_chars + #utils.extract_text_content(msg.content)
    end
    local token_estimate = math.floor(total_chars / 4)

    -- Update index with enhanced metadata
    index[chat_data.save_id] = {
        save_id = chat_data.save_id,
        title = chat_data.title,
        updated_at = chat_data.updated_at,
        model = chat_data.model or (chat_data.settings and chat_data.settings.model) or "unknown",
        adapter = chat_data.adapter or "unknown",
        message_count = message_count,
        token_estimate = token_estimate,
        cwd = chat_data.cwd,
        project_root = chat_data.project_root,
    }

    return utils.write_json(self.index_path, utils.as_json_object(utils.remove_functions(index)))
end

---Load all chats from storage (index only) with optional filtering
---@param filter_fn? fun(chat_data: CodeCompanion.History.ChatIndexData): boolean Optional filter function
---@return table<string, CodeCompanion.History.ChatIndexData>
function Storage:get_chats(filter_fn)
    self:_sync_paths()
    log:trace("Loading chat index")
    local result = utils.read_json(self.index_path)
    if not result.ok then
        if result.error and result.error:match("does not exist") then
            log:trace("Index file does not exist, initializing storage")
            self:_ensure_storage_dirs()
            return {}
        else
            log:error("Failed to read chat index: %s", result.error)
            return {}
        end
    end

    local all_chats = type(result.data) == "table" and result.data or {}

    if not filter_fn then
        return all_chats
    end

    local filtered_chats = {}
    for id, chat_data in pairs(all_chats) do
        if filter_fn(chat_data) then
            filtered_chats[id] = chat_data
        end
    end

    return filtered_chats
end

---Load a specific chat by ID
---@param id string
---@return CodeCompanion.History.ChatData|nil
function Storage:load_chat(id)
    local chat_path = self:get_chat_path(id)
    if not chat_path then
        log:error("Cannot load chat: invalid id '%s'", tostring(id))
        return nil
    end

    log:trace("Loading chat from: %s", chat_path)
    local result = utils.read_json(chat_path)

    if not result.ok then
        if not (result.error and result.error:match("does not exist")) then
            log:error("Failed to load chat: %s", result.error)
        end
        return nil
    end

    return result.data --[[@as CodeCompanion.History.ChatData]]
end

---Validate chat object for required fields and structure
---@param chat table
---@return boolean, string?
local function validate_chat_object(chat)
    if not chat then
        return false, "chat object is nil"
    end
    if type(chat) ~= "table" then
        return false, "chat must be a table"
    end
    if type(chat.opts) ~= "table" then
        return false, "chat.opts must be a table"
    end
    if type(chat.opts.save_id) ~= "string" then
        return false, "chat.opts.save_id must be a string"
    end
    if not utils.is_valid_id(chat.opts.save_id) then
        return false, "invalid characters in save_id"
    end
    if chat.messages ~= nil then
        if type(chat.messages) ~= "table" then
            return false, "messages must be a table"
        end
        for i, msg in ipairs(chat.messages) do
            if type(msg) ~= "table" then
                return false, string.format("message %d must be a table", i)
            end
            if msg.role ~= nil and type(msg.role) ~= "string" then
                return false, string.format("message %d role must be a string", i)
            end
        end
    end
    return true
end

---Resolve the active model name across HTTP and ACP adapters (supports v20 ACP config_options + legacy _models)
---@param chat CodeCompanion.History.Chat
---@return string|nil
local function get_chat_model(chat)
    if chat.settings and type(chat.settings.model) == "string" and chat.settings.model ~= "" then
        return chat.settings.model
    end
    if chat.acp_connection then
        -- CodeCompanion v20 ACP config options (`category == "model"`)
        if type(chat.acp_connection.get_config_options) == "function" then
            local ok_opts, config_opts = pcall(chat.acp_connection.get_config_options, chat.acp_connection)
            if ok_opts and type(config_opts) == "table" then
                for _, opt in ipairs(config_opts) do
                    if opt.category == "model" and type(opt.currentValue) == "string" and opt.currentValue ~= "" then
                        return opt.currentValue
                    end
                end
            end
        end
        -- Legacy ACP `_models.currentModelId`
        if chat.acp_connection._models and type(chat.acp_connection._models.currentModelId) == "string" then
            return chat.acp_connection._models.currentModelId
        end
    end
    if chat.adapter then
        local ok_au, adapter_utils = pcall(require, "codecompanion.adapters.utils")
        if ok_au and adapter_utils and type(adapter_utils.model) == "function" then
            local ok_m, m = pcall(adapter_utils.model, chat.adapter)
            if ok_m and type(m) == "string" and m ~= "" then
                return m
            end
        end
    end
    return nil
end

---Capture rendered UI lines (supporting both buffer and v20 split-input layouts)
---@param chat CodeCompanion.History.Chat
---@return string[]|nil
local function capture_ui_lines(chat)
    if not chat.bufnr or not vim.api.nvim_buf_is_valid(chat.bufnr) then
        return nil
    end
    if not chat.prompt or type(chat.prompt.get_session_lines) ~= "function" then
        return nil
    end
    if chat.builder and type(chat.builder.flush) == "function" then
        pcall(chat.builder.flush, chat.builder)
    end
    local ok, lines = pcall(chat.prompt.get_session_lines, chat.prompt)
    if not ok or type(lines) ~= "table" then
        return nil
    end
    local ok_title, title_ui = pcall(require, "codecompanion.interactions.chat.ui.title")
    if ok_title and title_ui and type(title_ui.remove_title_line) == "function" and chat.ui then
        lines = title_ui.remove_title_line(chat.ui, { lines = lines })
    end
    return lines
end

---Serialize tool registry cleanly (matching CodeCompanion v20 sessions/serializer.lua)
---@param registry table|nil
---@return { groups: table<string, string[]>, items: string[] }
local function encode_tools(registry)
    local items = vim.tbl_keys((registry and registry.in_use) or {})
    table.sort(items)
    return {
        groups = vim.deepcopy((registry and registry.groups) or {}),
        items = items,
    }
end

---Save a chat to storage falling back to the last chat if none is provided
---@param chat? CodeCompanion.History.Chat
function Storage:save_chat(chat)
    if not chat then
        chat = require("codecompanion").last_chat() --[[@as CodeCompanion.History.Chat]]
        if not chat then
            return
        end
    end

    local valid, err = validate_chat_object(chat)
    if not valid then
        log:error("Cannot save chat: %s", err)
        return
    end

    self:_sync_paths()
    log:trace("Saving chat: %s", chat.opts.save_id)
    local winid = chat.bufnr and vim.fn.bufwinid(chat.bufnr) or -1
    local cwd = chat.opts.cwd or (winid ~= -1 and vim.fn.getcwd(winid)) or vim.fn.getcwd()
    local title = (chat.opts and chat.opts.title) or (chat.title and chat.title ~= "" and chat.title or nil)
    local model = get_chat_model(chat)

    ---@type CodeCompanion.History.ChatData
    local chat_data = {
        save_id = chat.opts.save_id,
        title = title,
        messages = chat.messages or {},
        settings = chat.settings or {},
        adapter = chat.adapter and chat.adapter.name or "unknown",
        model = model,
        updated_at = os.time(),
        context_items = chat.context_items or {},
        tools = encode_tools(chat.tool_registry),
        schemas = (chat.tool_registry and chat.tool_registry.schemas) or {},
        in_use = (chat.tool_registry and chat.tool_registry.in_use) or {},
        cycle = chat.cycle or 1,
        tokens = chat.tokens,
        title_refresh_count = chat.opts.title_refresh_count or 0,
        cwd = cwd,
        project_root = utils.find_project_root(cwd),
        ui_lines = capture_ui_lines(chat),
        acp_session_id = (chat.acp_connection and chat.acp_connection.session_id) or chat.acp_session_id or nil,
    }

    local save_result = self:_save_chat_to_file(utils.remove_functions(chat_data))
    if not save_result.ok then
        log:error("Failed to save chat: %s", save_result.error)
        return
    end

    local index_result = self:_update_index_entry(chat_data)
    if not index_result.ok then
        log:error("Failed to update index: %s", index_result.error)
        return
    end

    self:enforce_max_chats()
end

---Delete multiple chats in a single atomic index update
---@param ids string[]
---@return number deleted_count
function Storage:delete_chats(ids)
    if type(ids) ~= "table" or #ids == 0 then
        return 0
    end

    self:_sync_paths()
    local valid_ids = {}
    for _, id in ipairs(ids) do
        if utils.is_valid_id(id) then
            table.insert(valid_ids, id)
        else
            log:error("Skipping invalid chat id in delete_chats: '%s'", tostring(id))
        end
    end
    if #valid_ids == 0 then
        return 0
    end

    for _, id in ipairs(valid_ids) do
        local chat_path = self:get_chat_path(id)
        if chat_path then
            local delete_result = utils.delete_file(chat_path)
            if not delete_result.ok then
                log:error("Failed to delete chat file %s: %s", chat_path, delete_result.error)
            end
        end
    end

    local index_result = utils.read_json(self.index_path)
    if not index_result.ok then
        log:error("Failed to read index for deletion: %s", index_result.error)
        return 0
    end

    local index = type(index_result.data) == "table" and index_result.data or {}
    for _, id in ipairs(valid_ids) do
        index[id] = nil
    end

    local write_result = utils.write_json(self.index_path, utils.as_json_object(index))
    if not write_result.ok then
        log:error("Failed to update index after deletion: %s", write_result.error)
        return 0
    end

    return #valid_ids
end

---Delete a chat from storage
---@param id string
---@return boolean
function Storage:delete_chat(id)
    if not utils.is_valid_id(id) then
        log:error("Cannot delete chat: invalid or missing id")
        return false
    end

    log:debug("Deleting chat: %s", id)
    return self:delete_chats({ id }) > 0
end

---Get the most recently updated chat from storage with optional filtering
---@param filter_fn? fun(chat_data: CodeCompanion.History.ChatIndexData): boolean Optional filter function
---@return CodeCompanion.History.ChatData|nil
function Storage:get_last_chat(filter_fn)
    log:debug("Getting most recent chat")
    local index = self:get_chats(filter_fn)
    if vim.tbl_isempty(index) then
        return nil
    end

    local most_recent = nil
    local most_recent_time = -1

    for id, chat_meta in pairs(index) do
        if chat_meta.updated_at and chat_meta.updated_at > most_recent_time then
            most_recent = id
            most_recent_time = chat_meta.updated_at
        end
    end

    if most_recent then
        log:trace("Found most recent chat: %s", most_recent)
        return self:load_chat(most_recent)
    end

    return nil
end

---Rename a chat in storage (and keep associated summary title in sync)
---@param save_id string The chat ID to rename
---@param new_title string The new title for the chat
---@return boolean success
function Storage:rename_chat(save_id, new_title)
    if not utils.is_valid_id(save_id) then
        log:error("Cannot rename chat: invalid save_id '%s'", tostring(save_id))
        return false
    end

    self:_sync_paths()
    log:trace("Renaming chat %s to: %s", save_id, new_title)
    local index = self:get_chats()
    if not index[save_id] then
        log:error("Chat %s not found in index", save_id)
        return false
    end

    local now = os.time()
    index[save_id].title = new_title
    index[save_id].updated_at = now
    local result = utils.write_json(self.index_path, utils.as_json_object(index))
    if not result.ok then
        log:error("Failed to update index with new title: %s", result.error)
        return false
    end

    local chat_path = self:get_chat_path(save_id)
    if chat_path then
        local chat_result = utils.read_json(chat_path)
        if chat_result.ok and type(chat_result.data) == "table" then
            chat_result.data.title = new_title
            chat_result.data.updated_at = now
            result = utils.write_json(chat_path, chat_result.data)
            if not result.ok then
                log:error("Failed to update chat file with new title: %s", result.error)
                return false
            end
        end
    end

    -- Keep summary title in sync if a summary exists for this chat
    local sum_result = utils.read_json(self.summaries_index_path)
    if sum_result.ok and type(sum_result.data) == "table" and sum_result.data[save_id] then
        sum_result.data[save_id].chat_title = new_title
        local sum_write = utils.write_json(self.summaries_index_path, utils.as_json_object(sum_result.data))
        if sum_write.ok then
            self:_invalidate_summaries_cache()
        end
    end

    log:debug("Successfully renamed chat %s to: %s", save_id, new_title)
    return true
end

---Save a summary to storage
---@param summary_data CodeCompanion.History.SummaryData
---@return boolean success
function Storage:save_summary(summary_data)
    if type(summary_data) ~= "table" or not utils.is_valid_id(summary_data.summary_id) then
        log:error("Cannot save summary: invalid summary_id")
        return false
    end

    local summary_path = self:get_summary_path(summary_data.summary_id)
    if not summary_path then
        return false
    end

    local content_result = utils.write_file(summary_path, summary_data.content)
    if not content_result.ok then
        log:error("Failed to save summary content: %s", content_result.error)
        return false
    end

    local index_result = self:_update_summaries_index(summary_data)
    self:_invalidate_summaries_cache()

    if index_result.ok then
        summary_data.path = summary_path
    else
        log:error("Failed to update summaries index: %s", index_result.error)
    end
    return index_result.ok
end

---Invalidate summaries cache
function Storage:_invalidate_summaries_cache()
    self.summaries_cache = nil
    self._summaries_cache_meta = nil
end

---Update summaries index with summary data (never silently wipes existing entries on read/parse error)
---@param summary_data CodeCompanion.History.SummaryData
---@return {ok: boolean, error: string|nil}
function Storage:_update_summaries_index(summary_data)
    self:_sync_paths()

    local index_result = utils.read_json(self.summaries_index_path)
    local index
    if index_result.ok then
        index = type(index_result.data) == "table" and index_result.data or {}
    elseif index_result.error and index_result.error:match("does not exist") then
        index = {}
    else
        return { ok = false, error = "Failed to read summaries index: " .. tostring(index_result.error) }
    end

    index[summary_data.summary_id] = {
        summary_id = summary_data.summary_id,
        chat_id = summary_data.chat_id,
        chat_title = summary_data.chat_title,
        generated_at = summary_data.generated_at,
        project_root = summary_data.project_root,
    }

    return utils.write_json(self.summaries_index_path, utils.as_json_object(index))
end

---Get all summaries from storage (index only, cross-instance mtime-aware cache)
---@return table<string, CodeCompanion.History.SummaryIndexData>
function Storage:get_summaries()
    self:_sync_paths()

    local mtime = utils.file_mtime(self.summaries_index_path)
    if
        self.summaries_cache
        and self._summaries_cache_meta
        and self._summaries_cache_meta.path == self.summaries_index_path
        and vim.deep_equal(self._summaries_cache_meta.mtime, mtime)
    then
        return self.summaries_cache
    end

    local result = utils.read_json(self.summaries_index_path)
    if result.ok and type(result.data) == "table" then
        self.summaries_cache = result.data
        self._summaries_cache_meta = { path = self.summaries_index_path, mtime = mtime }
        return self.summaries_cache
    end

    if result.error and not result.error:match("does not exist") then
        log:error("Failed to read summaries index: %s", result.error)
    end
    return {}
end

---Load a specific summary by ID
---@param summary_id string
---@return string|nil summary content
function Storage:load_summary(summary_id)
    local summary_path = self:get_summary_path(summary_id)
    if not summary_path then
        log:error("Cannot load summary: invalid summary_id '%s'", tostring(summary_id))
        return nil
    end

    local result = utils.read_file(summary_path)
    return result.ok and result.data or nil
end

---Delete multiple summaries in a single atomic index update
---@param summary_ids string[]
---@return number deleted_count
function Storage:delete_summaries(summary_ids)
    if type(summary_ids) ~= "table" or #summary_ids == 0 then
        return 0
    end

    self:_sync_paths()
    local valid_ids = {}
    for _, id in ipairs(summary_ids) do
        if utils.is_valid_id(id) then
            table.insert(valid_ids, id)
        else
            log:error("Skipping invalid summary_id in delete_summaries: '%s'", tostring(id))
        end
    end
    if #valid_ids == 0 then
        return 0
    end

    local deleted_paths = {}
    for _, id in ipairs(valid_ids) do
        local summary_path = self:get_summary_path(id)
        if summary_path then
            local delete_result = utils.delete_file(summary_path)
            if not delete_result.ok then
                log:error("Failed to delete summary file %s: %s", summary_path, delete_result.error)
            else
                table.insert(deleted_paths, summary_path)
            end
        end
    end

    local index_result = utils.read_json(self.summaries_index_path)
    if not index_result.ok then
        log:error("Failed to read summaries index for deletion: %s", index_result.error)
        return 0
    end

    local index = type(index_result.data) == "table" and index_result.data or {}
    for _, id in ipairs(valid_ids) do
        index[id] = nil
    end

    local write_result = utils.write_json(self.summaries_index_path, utils.as_json_object(index))
    if not write_result.ok then
        log:error("Failed to update summaries index after deletion: %s", write_result.error)
        return 0
    end

    self:_invalidate_summaries_cache()
    utils.fire("SummaryDeleted", {
        summary_ids = valid_ids,
        paths = deleted_paths,
    })
    return #valid_ids
end

---Delete a summary from storage
---@param summary_id string
---@return boolean success
function Storage:delete_summary(summary_id)
    if not utils.is_valid_id(summary_id) then
        log:error("Cannot delete summary: invalid or missing id")
        return false
    end

    log:debug("Deleting summary: %s", summary_id)
    local ok = self:delete_summaries({ summary_id }) > 0
    if ok then
        log:debug("Successfully deleted summary: %s", summary_id)
    end
    return ok
end

---Duplicate a chat in storage with a new title
---@param original_id string The original chat ID to duplicate
---@param new_title? string Optional new title (defaults to "Title (1)")
---@return string|nil new_save_id The new chat's save_id if successful
function Storage:duplicate_chat(original_id, new_title)
    if not utils.is_valid_id(original_id) then
        log:error("Cannot duplicate: invalid original_id '%s'", tostring(original_id))
        return nil
    end

    log:trace("Duplicating chat: %s", original_id)

    local original_chat = self:load_chat(original_id)
    if not original_chat then
        log:error("Cannot duplicate: original chat not found: %s", original_id)
        return nil
    end

    local new_save_id = utils.generate_save_id()
    if new_save_id == original_id then
        new_save_id = utils.generate_save_id()
    end

    if not new_title then
        local original_title = original_chat.title or "Untitled"
        new_title = original_title .. " (1)"
    end

    local duplicated_chat = vim.deepcopy(original_chat)
    duplicated_chat.save_id = new_save_id
    duplicated_chat.title = new_title
    duplicated_chat.updated_at = os.time()
    duplicated_chat.title_refresh_count = 0
    -- Clear server-side ACP session_id so the duplicated chat doesn't collide with the original agent session
    duplicated_chat.acp_session_id = nil

    local save_result = self:_save_chat_to_file(duplicated_chat)
    if not save_result.ok then
        log:error("Failed to save duplicated chat: %s", save_result.error)
        return nil
    end

    local index_result = self:_update_index_entry(duplicated_chat)
    if not index_result.ok then
        log:error("Failed to update index for duplicated chat: %s", index_result.error)
        return nil
    end

    self:enforce_max_chats()

    log:debug("Successfully duplicated chat %s -> %s", original_id, new_save_id)
    return new_save_id
end

return Storage
