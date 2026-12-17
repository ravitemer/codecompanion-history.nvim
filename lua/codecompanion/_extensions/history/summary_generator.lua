local config = require("codecompanion.config")
local log = require("codecompanion._extensions.history.log")
local utils = require("codecompanion._extensions.history.utils")

local CONSTANTS = {
    STATUS_ERROR = "error",
    STATUS_SUCCESS = "success",
    DEFAULT_CONTEXT_SIZE = 90000, -- tokens
    MIN_MESSAGES_FOR_SUMMARY = 3,
}

---@class CodeCompanion.History.SummaryGenerator
---@field opts CodeCompanion.History.Opts
---@field generation_opts CodeCompanion.History.SummaryGenerationOpts
local SummaryGenerator = {}

---@param opts CodeCompanion.History.Opts
---@return CodeCompanion.History.SummaryGenerator
function SummaryGenerator.new(opts)
    local self = setmetatable({}, {
        __index = SummaryGenerator,
    })
    self.opts = opts
    self.generation_opts = vim.tbl_deep_extend("force", {
        context_size = CONSTANTS.DEFAULT_CONTEXT_SIZE,
        include_references = true,
        include_tool_outputs = true,
    }, (opts.summary and opts.summary.generation_opts) or {})

    return self --[[@as CodeCompanion.History.SummaryGenerator]]
end

---Generate summary for chat
---@param chat CodeCompanion.History.Chat The chat object containing messages and ID
---@param callback fun(summary: CodeCompanion.History.SummaryData|nil, error: string|nil) Callback function to receive the generated summary
function SummaryGenerator:generate(chat, callback)
    -- Validate chat has enough content
    if not chat.messages or #chat.messages < CONSTANTS.MIN_MESSAGES_FOR_SUMMARY then
        return callback(
            nil,
            "Not enough content for summary (minimum " .. CONSTANTS.MIN_MESSAGES_FOR_SUMMARY .. " messages)"
        )
    end

    log:trace("Starting summary generation for chat: %s", (chat.opts and chat.opts.save_id) or "N/A")

    -- Extract and prepare conversation content inline
    local formatted_messages = {}
    local project_root = self:_detect_project_root(chat)

    -- Filter and process messages
    for _, msg in ipairs(chat.messages) do
        local formatted = self:_format_message_for_summary(msg)
        if formatted then
            table.insert(formatted_messages, formatted)
        end
    end

    if #formatted_messages == 0 then
        return callback(nil, "No meaningful content found for summarization")
    end

    -- Start recursive summarization process
    self:_make_summary_request(chat, formatted_messages, nil, function(final_summary, error)
        if error then
            return callback(nil, error)
        end

        if not final_summary or final_summary == "" then
            return callback(nil, "Empty summary generated")
        end

        if type(self.generation_opts.format_summary) == "function" then
            final_summary = self.generation_opts.format_summary(final_summary)
            if not final_summary or final_summary == "" then
                return callback(nil, "Formatted summary is empty")
            end
        end
        -- Create complete summary object
        local summary = self:_create_summary_object(chat, project_root, final_summary)
        callback(summary, nil)
    end)
end

---Resolve message tag across both CodeCompanion v20 (`_meta.tag`) and legacy (`opts.tag`)
---@param msg table
---@return string|nil
local function get_message_tag(msg)
    return (msg._meta and msg._meta.tag) or (msg.opts and msg.opts.tag) or nil
end

---Resolve context ID across both CodeCompanion v20 (`context.id`) and legacy (`opts.context_id`/`opts.reference`)
---@param msg table
---@return string|nil
local function get_context_id(msg)
    return (msg.context and msg.context.id) or (msg.opts and (msg.opts.context_id or msg.opts.reference)) or nil
end

---Format a single message for inclusion in summary context
---@param msg table The message object
---@return string|nil Formatted message or nil if should be excluded
function SummaryGenerator:_format_message_for_summary(msg)
    if type(msg) ~= "table" then
        return nil
    end

    local tag = get_message_tag(msg)
    local system_role = config.constants.SYSTEM_ROLE
    local user_role = config.constants.USER_ROLE
    local llm_role = config.constants.LLM_ROLE

    -- Skip system messages from config and tool system prompts
    if msg.role == system_role or msg.role == "system" then
        if tag == "from_config" or tag == "tool" or tag == "tool_system_prompt" then
            return nil
        end
        return nil
    end

    -- Skip raw base64 images / PDF documents so they never bloat summarization prompts
    if tag == "image" then
        return self.generation_opts.include_references and "Context: [Image content omitted]" or nil
    end
    if tag == "document" or (msg._meta and msg._meta.filetype == "pdf") then
        return self.generation_opts.include_references and "Context: [Document content omitted]" or nil
    end

    -- Handle user messages
    if msg.role == user_role or msg.role == "user" then
        -- Include regular visible user messages (skip empty/whitespace-only placeholders)
        if msg.opts and msg.opts.visible == true then
            local content = utils.extract_text_content(msg.content)
            if vim.trim(content) == "" then
                return nil
            end
            return "User: " .. content
        end

        -- Include context items if enabled (supports both v20 msg.context.id and legacy opts.context_id/reference)
        local context_id = get_context_id(msg)
        if self.generation_opts.include_references and context_id then
            return "Context: " .. context_id .. "\n" .. utils.extract_text_content(msg.content)
        end

        return nil
    end

    -- Handle LLM responses
    if msg.role == llm_role or msg.role == "llm" or msg.role == "assistant" then
        if msg.opts and msg.opts.visible == true then
            -- Support both v20 `msg.tools.calls` and legacy `msg.tool_calls`
            local tool_calls = (msg.tools and msg.tools.calls) or msg.tool_calls
            local content = utils.extract_text_content(msg.content)
            if type(tool_calls) == "table" and #tool_calls > 0 then
                local tool_names = {}
                for _, tool_call in ipairs(tool_calls) do
                    if tool_call["function"] and tool_call["function"].name then
                        table.insert(tool_names, tool_call["function"].name)
                    end
                end
                local tools_text = #tool_names > 0 and (" [Called tools: " .. table.concat(tool_names, ", ") .. "]")
                    or ""
                return "Assistant: " .. content .. tools_text
            elseif vim.trim(content) ~= "" then
                return "Assistant: " .. content
            end
        end
        return nil
    end

    -- Handle tool outputs (v20 sets msg.tools.call_id or _meta.tag == "tool_output"; legacy sets opts.tag == "tool_output")
    if msg.role == "tool" and (tag == "tool_output" or (msg.tools and msg.tools.call_id)) then
        if self.generation_opts.include_tool_outputs then
            local content = utils.truncate_utf8(utils.extract_text_content(msg.content), 500, "... [truncated]")
            return "Tool Result: " .. content
        end
        return nil
    end

    return nil
end

---Recursive method to handle summarization with context limits
---@param chat CodeCompanion.History.Chat The chat object containing messages and ID
---@param remaining_messages string[] Messages still to be processed
---@param previous_summary string|nil Summary from previous chunks
---@param callback fun(summary: string|nil, error: string|nil)
function SummaryGenerator:_make_summary_request(chat, remaining_messages, previous_summary, callback)
    if #remaining_messages == 0 then
        return callback(previous_summary, nil)
    end

    -- Prepare system prompt and compute available token budget accounting for overhead
    local system_prompt = self:_get_system_prompt()
    local raw_budget = math.max(1, math.floor(self.generation_opts.context_size * 0.7))
    local overhead_tokens = self:_estimate_tokens(system_prompt)
        + (previous_summary and self:_estimate_tokens(previous_summary) or 0)
    local max_tokens = raw_budget > overhead_tokens and (raw_budget - overhead_tokens) or raw_budget

    -- Calculate how many messages we can include in this request
    local messages_for_this_request = {}
    local current_tokens = 0

    for _, message in ipairs(remaining_messages) do
        local message_tokens = self:_estimate_tokens(message)
        if current_tokens + message_tokens > max_tokens and #messages_for_this_request > 0 then
            break
        end
        -- If a single message exceeds the entire budget, truncate it safely instead of overflowing the context window
        if message_tokens > max_tokens and #messages_for_this_request == 0 then
            message = utils.truncate_utf8(message, max_tokens * 4, "\n... [truncated]")
            message_tokens = max_tokens
        end
        table.insert(messages_for_this_request, message)
        current_tokens = current_tokens + message_tokens
    end

    local user_prompt = self:_create_user_prompt(messages_for_this_request, chat, previous_summary)

    -- Make the request
    self:_make_adapter_request(chat, system_prompt, user_prompt, function(chunk_summary, error)
        if error then
            return callback(nil, error)
        end

        -- Calculate remaining messages for next iteration
        local messages_processed = #messages_for_this_request
        local remaining = {}
        for i = messages_processed + 1, #remaining_messages do
            table.insert(remaining, remaining_messages[i])
        end

        -- Continue with remaining messages
        self:_make_summary_request(chat, remaining, chunk_summary, callback)
    end)
end

---Create the system prompt for summarization
---@return string
function SummaryGenerator:_get_system_prompt()
    local system_prompt = self.generation_opts.system_prompt

    if type(system_prompt) == "function" then
        return system_prompt()
    elseif type(system_prompt) == "string" then
        return system_prompt
    else
        return [[You are an expert coding assistant and conversation summarizer. Your goal is to create comprehensive, structured summaries of technical conversations that will be used for future reference and semantic search.

Your summaries should:
1. Capture key technical concepts, decisions, and solutions
2. Include specific library names, function names, and technical terms
3. Focus on reusable knowledge and patterns
4. Maintain consistent structure for searchability
5. Be concise but informative

SUMMARY FORMAT:
For new conversations, generate a structured summary in this EXACT format:

# [Descriptive Title]

## Overview
[2-3 sentence high-level description of what was accomplished or discussed]

## Key Achievements
- [Specific accomplishments, features implemented, bugs fixed]
- [Focus on actionable outcomes]

## Technical Patterns
- [Code patterns, architectural decisions, methodologies used]
- [Libraries, frameworks, tools effectively utilized]

## Important Decisions
- [Key technical decisions made and why]
- [Trade-offs considered]
- [Alternative approaches discussed]

## Code Context
**Files Modified**: [list of files worked on]
**Dependencies**: [new packages/libraries added]
**Commands Used**: [important terminal commands or scripts]

GUIDELINES:
- Focus on technical knowledge useful for future similar conversations
- Include specific names of libraries, functions, and technical terms
- Capture the "why" behind decisions, not just the "what"
- Keep sections concise but informative
- Use bullet points for readability

For conversations that are continuations of previous summaries, update and extend the previous summary while maintaining the same structure and incorporating new information, decisions, and technical details.]]
    end
end

---Create the user prompt for summarization
---@param messages string[] Messages to summarize
---@param chat CodeCompanion.History.Chat The chat object containing messages and ID
---@param previous_summary string|nil For chunked summarization
---@return string
function SummaryGenerator:_create_user_prompt(messages, chat, previous_summary)
    local prompt_parts = {}

    -- Add previous summary if this is chunked summarization
    if previous_summary then
        table.insert(prompt_parts, "PREVIOUS SUMMARY:")
        table.insert(prompt_parts, previous_summary)
        table.insert(prompt_parts, "")
        table.insert(prompt_parts, "ADDITIONAL CONVERSATION:")
    else
        table.insert(prompt_parts, "CONVERSATION:")
    end

    -- Add the messages
    table.insert(prompt_parts, table.concat(messages, "\n\n"))

    -- Add simple instruction
    if previous_summary then
        table.insert(prompt_parts, "")
        table.insert(
            prompt_parts,
            "Please update and extend the previous summary with the additional conversation content above."
        )
    else
        table.insert(prompt_parts, "")
        table.insert(prompt_parts, "Please generate a structured summary of this technical conversation.")
    end

    return table.concat(prompt_parts, "\n")
end

---Make adapter request for summary generation
---@param chat CodeCompanion.History.Chat
---@param system_prompt string
---@param user_prompt string
---@param callback fun(content: string|nil, error: string|nil)
---@return table|nil request_handle
function SummaryGenerator:_make_adapter_request(chat, system_prompt, user_prompt, callback)
    log:trace("Making adapter request for summary generation")

    local opts = self.generation_opts
    local adapters = require("codecompanion.adapters")
    local adapter
    local target_settings

    if opts.adapter then
        local ok, resolved = pcall(adapters.resolve, opts.adapter)
        if not ok or not resolved then
            return callback(
                nil,
                string.format("Failed to resolve adapter '%s': %s", tostring(opts.adapter), tostring(resolved))
            )
        end
        adapter = vim.deepcopy(resolved)
        target_settings = opts.model and { model = opts.model } or nil
    else
        if not chat.adapter then
            return callback(nil, "No adapter available on chat for summary generation")
        end
        adapter = vim.deepcopy(chat.adapter)
        target_settings = opts.model and { model = opts.model } or vim.deepcopy(chat.settings)
    end

    if adapter.type == "acp" then
        return callback(
            nil,
            "ACP adapters are not supported for summary generation. Configure `summary.generation_opts.adapter` to use an HTTP-based adapter."
        )
    end

    local messages = {
        { role = config.constants.SYSTEM_ROLE, content = system_prompt },
        { role = config.constants.USER_ROLE, content = user_prompt },
    }

    local function handle_parsed_result(result)
        if not result then
            return callback(nil, "Empty response during summary generation")
        end
        if result.status == CONSTANTS.STATUS_SUCCESS then
            local content = vim.trim(utils.extract_text_content(result.output and result.output.content or ""))
            log:trace("Successfully generated summary")
            return callback(content, nil)
        elseif result.status == CONSTANTS.STATUS_ERROR then
            local err_msg = tostring(result.output or "Unknown error")
            log:error("Summary generation error: %s", err_msg)
            return callback(nil, "Error while generating summary: " .. err_msg)
        end
        return callback(nil, "Unknown error during summary generation")
    end

    -- Prefer CodeCompanion v20's native Background runner
    local ok_bg, Background = pcall(require, "codecompanion.interactions.background")
    if ok_bg and Background and Background.new then
        local bg = Background.new({
            adapter = adapter,
            settings = target_settings,
        })
        if not bg then
            return callback(nil, "Failed to initialize CodeCompanion background runner for summary generation")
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
                log:error("Summary generation error: %s", err_msg)
                callback(nil, "Error while generating summary: " .. err_msg)
            end,
        })
    end

    -- Fallback for older CodeCompanion versions
    local client = require("codecompanion.http")
    local schema = require("codecompanion.schema")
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
                log:error("Summary generation error: %s", err_msg)
                return callback(nil, "Error while generating summary: " .. err_msg)
            end
            if not data then
                return callback(nil, "No data received during summary generation")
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

---Create complete summary object with metadata
---@param chat CodeCompanion.History.Chat
---@param project_root string
---@param summary_content string
---@return CodeCompanion.History.SummaryData
function SummaryGenerator:_create_summary_object(chat, project_root, summary_content)
    return {
        summary_id = chat.opts.save_id,
        chat_id = chat.opts.save_id,
        chat_title = (chat.opts and chat.opts.title) or chat.title,
        generated_at = os.time(),
        content = summary_content,
        project_root = project_root,
    } --[[@as CodeCompanion.History.SummaryData]]
end

-- Helper methods
function SummaryGenerator:_detect_project_root(chat)
    local cwd = (chat and chat.opts and chat.opts.cwd) or vim.fn.getcwd()
    return utils.find_project_root(cwd)
end

function SummaryGenerator:_estimate_tokens(text)
    -- Simple estimation: ~4 characters per token
    return math.ceil(#text / 4)
end

return SummaryGenerator
