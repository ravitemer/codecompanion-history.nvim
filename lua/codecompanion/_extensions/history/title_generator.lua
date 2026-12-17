local config = require("codecompanion.config")
local log = require("codecompanion._extensions.history.log")
local utils = require("codecompanion._extensions.history.utils")

local CONSTANTS = {
    STATUS_ERROR = "error",
    STATUS_SUCCESS = "success",
}

---@class CodeCompanion.History.TitleGenerator
---@field opts CodeCompanion.History.Opts
local TitleGenerator = {}

---@param opts CodeCompanion.History.Opts
---@return CodeCompanion.History.TitleGenerator
function TitleGenerator.new(opts)
    local self = setmetatable({}, {
        __index = TitleGenerator,
    })
    self.opts = opts
    return self --[[@as CodeCompanion.History.TitleGenerator]]
end

---Check whether a message is an actual conversation message (excluding rules, context, hidden, and tagged messages)
---@param msg table
---@param user_only? boolean
---@return boolean
local function is_relevant_message(msg, user_only)
    if type(msg) ~= "table" then
        return false
    end
    local is_relevant_role
    if user_only then
        is_relevant_role = msg.role == config.constants.USER_ROLE
    else
        is_relevant_role = msg.role == config.constants.USER_ROLE or msg.role == config.constants.LLM_ROLE
    end
    if not is_relevant_role then
        return false
    end

    if msg.opts and msg.opts.visible == false then
        return false
    end
    if msg.opts and (msg.opts.tag or msg.opts.reference or msg.opts.context_id) then
        return false
    end
    if msg._meta and msg._meta.tag then
        return false
    end
    if msg.context and msg.context.id then
        return false
    end

    local text = utils.extract_text_content(msg.content)
    return vim.trim(text) ~= ""
end

---Resolve existing non-empty title from either history opts or native CodeCompanion chat.title
---@param chat CodeCompanion.History.Chat
---@return string|nil
local function get_existing_title(chat)
    if chat.opts and chat.opts.title and chat.opts.title ~= "" then
        return chat.opts.title
    end
    if chat.title and chat.title ~= "" then
        return chat.title
    end
    return nil
end

---Count user messages in chat (excluding tagged/reference/context/hidden messages)
---@param chat CodeCompanion.History.Chat
---@return number
function TitleGenerator:_count_user_messages(chat)
    if not chat.messages or #chat.messages == 0 then
        return 0
    end

    local count = 0
    for _, msg in ipairs(chat.messages) do
        if is_relevant_message(msg, true) then
            count = count + 1
        end
    end
    return count
end

---Derive a clean, single-line fallback title from the first user message when no HTTP adapter is available
---@param raw string
---@param max_chars? number
---@return string|nil
local function make_fallback_title(raw, max_chars)
    max_chars = max_chars or 50
    local text = vim.trim((raw or ""):gsub("[\r\n\t]+", " "):gsub("%s+", " "))
    -- Strip common leading markdown heading/list/quote markers
    text = vim.trim(text:gsub("^[#>*-]+%s*", ""))
    if text == "" then
        return nil
    end
    if vim.fn.strchars(text) <= max_chars then
        return text
    end
    local truncated = vim.fn.strcharpart(text, 0, max_chars)
    local boundary = truncated:match("^(.*)%s+%S*$")
    if boundary and vim.fn.strchars(boundary) >= math.floor(max_chars / 2) then
        truncated = boundary
    end
    return vim.trim(truncated) .. "…"
end

---Check if title should be generated or refreshed
---@param chat CodeCompanion.History.Chat
---@return boolean should_generate, boolean is_refresh
function TitleGenerator:should_generate(chat)
    if not self.opts.auto_generate_title then
        return false, false
    end

    if not get_existing_title(chat) then
        -- Do not repeatedly retry and spam warnings on every prompt after a failure for the same adapter
        local failed_for = chat.opts and chat.opts._title_gen_failed
        if failed_for ~= nil then
            local current_adapter = (chat.adapter and chat.adapter.name) or true
            if failed_for == current_adapter then
                return false, false
            end
        end
        return true, false
    end

    -- Pure-ACP chats using a local fallback title should not run periodic LLM refreshes
    if chat.opts and chat.opts._auto_title_fallback then
        return false, false
    end

    local refresh_opts = self.opts.title_generation_opts or {}
    if refresh_opts.refresh_every_n_prompts and refresh_opts.refresh_every_n_prompts > 0 then
        local user_message_count = self:_count_user_messages(chat)
        local refresh_count = (chat.opts and chat.opts.title_refresh_count) or 0
        local max_refreshes = refresh_opts.max_refreshes or 3

        if
            user_message_count > 0
            and user_message_count % refresh_opts.refresh_every_n_prompts == 0
            and refresh_count < max_refreshes
        then
            return true, true
        end
    end

    return false, false
end

---Generate title for chat
---@param chat CodeCompanion.History.Chat The chat object containing messages and ID
---@param callback fun(title: string|nil, error_msg?: string|nil) Callback function to receive the generated title
---@param is_refresh? boolean Whether this is a title refresh (default: false)
---@param generate_opts? { force?: boolean } Optional overrides (e.g., force=true for manual refresh)
---@return table|nil request_handle Optional request handle with `:cancel()` when using Background API
function TitleGenerator:generate(chat, callback, is_refresh, generate_opts)
    local force = generate_opts and generate_opts.force == true
    if not force and not self.opts.auto_generate_title then
        return nil
    end

    is_refresh = is_refresh or false

    -- Early return when a title already exists, unless this is an explicit refresh or forced
    local existing_title = get_existing_title(chat)
    if not is_refresh and not force and existing_title then
        log:trace("Using existing chat title: %s", existing_title)
        callback(existing_title)
        return nil
    end

    -- Return early if no messages or messages is nil
    if not chat.messages or #chat.messages == 0 then
        log:trace("No messages found in chat, skipping title generation")
        callback(nil)
        return nil
    end

    -- Filter relevant messages (both user and assistant, excluding tagged/context/rules/hidden messages)
    local relevant_messages = vim.tbl_filter(function(msg)
        return is_relevant_message(msg, false)
    end, chat.messages)

    if #relevant_messages == 0 then
        log:trace("No relevant messages found in chat, skipping title generation")
        callback(nil)
        return nil
    end

    -- Extract conversation content BEFORE emitting UI feedback so empty/invalid chats don't flash "Deciding title..."
    local conversation_context = ""
    local first_user_text = nil

    if is_refresh then
        -- For refreshes, use recent conversation (last 6 messages or all if fewer)
        local recent_count = math.min(6, #relevant_messages)
        local start_index = math.max(1, #relevant_messages - recent_count + 1)
        local recent_messages = {}

        for i = start_index, #relevant_messages do
            local msg = relevant_messages[i]
            local role_prefix = msg.role == config.constants.USER_ROLE and "User" or "Assistant"
            local content = vim.trim(utils.extract_text_content(msg.content))
            content = utils.truncate_utf8(content, 1000, " [truncated]")
            table.insert(recent_messages, role_prefix .. ": " .. content)
        end

        conversation_context = table.concat(recent_messages, "\n")
    else
        -- For initial generation, use the first user message
        local first_user_msg = nil
        for _, msg in ipairs(relevant_messages) do
            if msg.role == config.constants.USER_ROLE then
                first_user_msg = msg
                break
            end
        end

        if not first_user_msg then
            log:trace("No user message found in chat, skipping title generation")
            callback(nil)
            return nil
        end

        local content = vim.trim(utils.extract_text_content(first_user_msg.content))
        first_user_text = content
        content = utils.truncate_utf8(content, 1000, " [truncated]")
        conversation_context = "User: " .. content
    end

    conversation_context = utils.truncate_utf8(conversation_context, 10000, "\n[conversation truncated]")

    local gen_opts = self.opts.title_generation_opts or {}

    -- For ACP chats, pre-resolve an HTTP fallback adapter BEFORE emitting UI feedback.
    -- If none exists during automatic generation, silently fall back to a clean first-message title
    -- instead of flashing "Deciding title..." and spamming warnings on every prompt.
    local pre_resolved = nil
    if chat.adapter and chat.adapter.type == "acp" then
        local resolved_adapter, resolved_settings, resolve_err, resolve_code =
            utils.resolve_http_adapter(chat, gen_opts, "title generation")
        if resolved_adapter then
            log:debug(
                "Chat uses ACP adapter '%s'; using HTTP adapter '%s' for title generation",
                tostring(chat.adapter.name),
                tostring(resolved_adapter.name)
            )
            pre_resolved = { adapter = resolved_adapter, settings = resolved_settings }
        elseif not force and resolve_code == "acp_no_http_fallback" then
            log:debug("Skipping LLM title generation for ACP chat (no configured HTTP fallback adapter)")
            if is_refresh then
                callback(nil)
            else
                chat.opts = chat.opts or {}
                chat.opts._auto_title_fallback = true
                callback(make_fallback_title(first_user_text or ""))
            end
            return nil
        else
            callback(nil, resolve_err)
            return nil
        end
    end

    -- Show appropriate feedback only after all validations succeed
    if is_refresh then
        callback("Refreshing title...")
    else
        callback("Deciding title...")
    end

    log:trace(
        "Generating title for chat with save_id: %s (refresh: %s)",
        (chat.opts and chat.opts.save_id) or "N/A",
        tostring(is_refresh)
    )

    -- Create prompt for title generation (supports custom prompt, language, and max_words — Issue #70)
    local max_words = tonumber(gen_opts.max_words) or 5
    local language = type(gen_opts.language) == "string" and vim.trim(gen_opts.language) ~= "" and gen_opts.language
        or nil
    local language_instruction = language and string.format(" Write the title in %s.", language) or ""

    local prompt
    if type(gen_opts.prompt) == "function" then
        prompt = gen_opts.prompt({
            conversation = conversation_context,
            is_refresh = is_refresh,
            original_title = existing_title,
            max_words = max_words,
            language = language,
        })
    elseif type(gen_opts.prompt) == "string" and gen_opts.prompt ~= "" then
        prompt = gen_opts.prompt .. "\n\nConversation:\n" .. conversation_context
    elseif is_refresh then
        local original_title = existing_title or "Unknown"
        prompt = string.format(
            [[The conversation has evolved since the original title was generated. Based on the recent conversation below, generate a new concise title (max %d words) that better reflects the current topic.%s

Original title: "%s"

Recent conversation:
%s

Generate a new title that captures the main topic of the recent conversation. Do not include any special characters or quotes. Your response should contain only the new title.

New Title:]],
            max_words,
            language_instruction,
            original_title,
            conversation_context
        )
    else
        prompt = string.format(
            [[Generate a very short and concise title (max %d words) for this chat based on the following conversation:%s
Do not include any special characters or quotes. Your response shouldn't contain any other text, just the title.

===
Examples:
1. User: What is the capital of France?
   Title: Capital of France
2. User: How do I create a new file in Vim?
   Title: Vim File Creation
===

Conversation:
%s
Title:]],
            max_words,
            language_instruction,
            conversation_context
        )
    end

    return self:_make_adapter_request(chat, prompt, callback, pre_resolved)
end

---Clean up a generated title string
---@param raw string
---@return string
local function clean_generated_title(raw)
    local title = vim.trim(raw or "")
    -- Strip wrapping quotes if the model added them
    title = title:match("^[\"']?(.-)[\"']?$") or title
    -- Collapse newlines into spaces
    title = title:gsub("[\r\n]+", " ")
    return vim.trim(title)
end

---@param chat CodeCompanion.History.Chat
---@param prompt string
---@param callback fun(title: string|nil, error_msg?: string|nil)
---@param pre_resolved? { adapter: CodeCompanion.HTTPAdapter, settings: table|nil }
---@return table|nil request_handle
function TitleGenerator:_make_adapter_request(chat, prompt, callback, pre_resolved)
    log:trace("Making adapter request for title generation")
    local opts = self.opts.title_generation_opts or {}

    local adapter, target_settings, resolve_err
    if pre_resolved and pre_resolved.adapter then
        adapter, target_settings = pre_resolved.adapter, pre_resolved.settings
    else
        adapter, target_settings, resolve_err = utils.resolve_http_adapter(chat, opts, "title generation")
    end
    if not adapter then
        return callback(nil, resolve_err)
    end

    local messages = {
        { role = config.constants.USER_ROLE, content = prompt },
    }

    local function handle_parsed_result(result)
        if not result then
            return callback(nil, "Empty response while generating title")
        end
        if result.status == CONSTANTS.STATUS_SUCCESS then
            local content = result.output and result.output.content or ""
            local title = clean_generated_title(utils.extract_text_content(content))
            if title == "" then
                return callback(nil, "Empty title returned by adapter")
            end
            log:trace("Successfully generated title: %s", title)
            return callback(title)
        elseif result.status == CONSTANTS.STATUS_ERROR then
            local err_msg = tostring(result.output or "Unknown adapter error")
            log:error("Title generation error: %s", err_msg)
            return callback(nil, err_msg)
        end
        return callback(nil, "Unexpected response while generating title")
    end

    -- Prefer CodeCompanion v20's native Background runner (handles stream=false, schema mapping, and v20 parse_chat)
    local ok_bg, Background = pcall(require, "codecompanion.interactions.background")
    if ok_bg and Background and Background.new then
        local bg = Background.new({
            adapter = adapter,
            settings = target_settings,
        })
        if not bg then
            return callback(nil, "Failed to initialize CodeCompanion background runner for title generation")
        end
        return bg:ask(messages, {
            method = "async",
            silent = true,
            on_done = function(result)
                handle_parsed_result(result)
            end,
            on_error = function(err)
                local err_msg = type(err) == "table" and (err.stderr or err.message or vim.inspect(err))
                    or tostring(err or "Unknown error")
                log:error("Title generation error: %s", err_msg)
                callback(nil, err_msg)
            end,
        })
    end

    -- Fallback for older CodeCompanion versions without interactions.background
    local client = require("codecompanion.http")
    local schema = require("codecompanion.schema")
    local adapters = require("codecompanion.adapters")
    local resolved_settings = schema.get_default(adapter, target_settings)
    local mapped = vim.deepcopy(adapter:map_schema_to_params(resolved_settings))
    if mapped.opts then
        mapped.opts.stream = false
    end
    local payload = {
        messages = adapter:map_roles(messages),
    }
    client.new({ adapter = mapped }):request(payload, {
        callback = function(err, data, _adapter)
            if err and err.stderr ~= "{}" then
                local err_msg = tostring(err.stderr or err.message or "Unknown HTTP error")
                log:error("Title generation error: %s", err_msg)
                return callback(nil, err_msg)
            end
            if not data then
                return callback(nil, "No data received while generating title")
            end
            local result
            if adapters.call_handler then
                result = adapters.call_handler(_adapter, "parse_chat", { data = data })
            elseif _adapter.handlers and _adapter.handlers.chat_output then
                result = _adapter.handlers.chat_output(_adapter, data)
            end
            handle_parsed_result(result)
        end,
    }, {
        silent = true,
    })
    return nil
end

return TitleGenerator
