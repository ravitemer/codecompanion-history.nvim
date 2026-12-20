local M = {}

local EMPTY_DICT_MT = getmetatable(vim.empty_dict())
local save_id_seq = 0
local save_id_last_sec = 0

---CodeCompanion can pass an HTTP response as stderr. Avoid dumping its headers.
---@param err any
---@return string
function M.request_error_message(err)
    if type(err) ~= "table" then
        return tostring(err or "Unknown error")
    end
    local response = err.stderr
    if type(response) == "string" and response ~= "" then
        return response
    end
    if type(response) == "table" then
        local body = response.body
        if type(body) == "string" then
            local ok, decoded = pcall(vim.json.decode, body)
            body = ok and decoded or nil
        end
        if type(body) == "table" then
            local detail = type(body.error) == "table" and body.error.message or body.error
            if type(detail) == "string" then
                return detail
            end
            if type(body.message) == "string" then
                return body.message
            end
        end
    end
    return type(err.message) == "string" and err.message or "Unknown error"
end

---Extract plain text safely from a message's `content` field.
---Handles strings, nil, Anthropic-style `{ content = "..." }` tables, and content-block arrays.
---@param content any
---@return string
function M.extract_text_content(content)
    if type(content) == "string" then
        return content
    end
    if type(content) ~= "table" then
        return ""
    end
    if type(content.content) == "string" then
        return content.content
    end
    if type(content.text) == "string" then
        return content.text
    end
    local parts = {}
    for _, block in ipairs(content) do
        if type(block) == "string" then
            table.insert(parts, block)
        elseif type(block) == "table" then
            if type(block.text) == "string" then
                table.insert(parts, block.text)
            elseif type(block.content) == "string" then
                table.insert(parts, block.content)
            end
        end
    end
    return table.concat(parts, "\n")
end

---Truncate a UTF-8 string safely by character count (never splitting multi-byte sequences).
---@param str string
---@param max_chars number
---@param suffix? string
---@return string
function M.truncate_utf8(str, max_chars, suffix)
    if type(str) ~= "string" then
        return ""
    end
    if vim.fn.strchars(str) <= max_chars then
        return str
    end
    return vim.fn.strcharpart(str, 0, max_chars) .. (suffix or "")
end

---Validate a chat/summary ID to prevent path traversal or invalid filesystem names.
---@param id any
---@return boolean
function M.is_valid_id(id)
    if type(id) ~= "string" or id == "" then
        return false
    end
    if id == "." or id == ".." then
        return false
    end
    if id:find("[/\\]") or id:find("%z") or id:find("%.%.") or id:find("[%c]") then
        return false
    end
    return true
end

---Generate a collision-resistant save_id unique both within the same second and across concurrent Neovim instances.
---@return string
function M.generate_save_id()
    local now = os.time()
    if now == save_id_last_sec then
        save_id_seq = save_id_seq + 1
    else
        save_id_last_sec = now
        save_id_seq = 1
    end
    return string.format("%d_%d_%d", now, vim.uv.os_getpid(), save_id_seq)
end

---Ensure an empty Lua table encodes as JSON `{}` (not `[]`) when used as a key-value map.
---@param tbl table
---@return table
function M.as_json_object(tbl)
    if type(tbl) == "table" and vim.tbl_isempty(tbl) then
        return vim.empty_dict()
    end
    return tbl
end

-- Format timestamp to human readable relative time
---@param timestamp number Unix timestamp
---@return string Relative time string (e.g. "5m", "2h")
function M.format_relative_time(timestamp)
    local now = os.time()
    local diff = math.max(0, now - (timestamp or now))

    if diff < 60 then
        return diff .. "s"
    elseif diff < 3600 then
        return math.floor(diff / 60) .. "m"
    elseif diff < 86400 then
        return math.floor(diff / 3600) .. "h"
    else
        return math.floor(diff / 86400) .. "d"
    end
end

--This function is pasted from ravitemer/mcphub.nvim plugin
---@return CodeCompanion.History.EditorInfo Information about current editor state
function M.get_editor_info()
    local buffers = vim.fn.getbufinfo({ buflisted = 1 })
    local valid_buffers = {}
    local last_active = nil
    local max_lastused = 0

    for _, buf in ipairs(buffers) do
        -- Only include valid files (non-empty name and empty buftype)
        local buftype = vim.bo[buf.bufnr].buftype
        if buf.name ~= "" and buftype == "" then
            ---@type CodeCompanion.History.BufferInfo
            local buffer_info = {
                bufnr = buf.bufnr,
                name = buf.name,
                filename = buf.name,
                is_visible = #buf.windows > 0,
                is_modified = buf.changed == 1,
                is_loaded = buf.loaded == 1,
                lastused = buf.lastused,
                windows = buf.windows,
                winnr = buf.windows[1], -- Primary window showing this buffer
                filetype = vim.bo[buf.bufnr].filetype,
                line_count = vim.api.nvim_buf_line_count(buf.bufnr),
            }

            -- Add cursor info for currently visible buffers
            if buffer_info.is_visible then
                local win = buffer_info.winnr
                local cursor = vim.api.nvim_win_get_cursor(win)
                buffer_info.cursor_pos = cursor
            end

            table.insert(valid_buffers, buffer_info)

            -- Track the most recently used buffer
            if buf.lastused > max_lastused then
                max_lastused = buf.lastused
                last_active = buffer_info
            end
        end
    end

    -- If no valid buffers found, provide default last_active
    if not last_active and #valid_buffers > 0 then
        last_active = valid_buffers[1]
    end

    return {
        last_active = last_active,
        buffers = valid_buffers,
    }
end

---Recursively strip non-JSON-serializable values (`function`, `userdata`, `thread`) and guard against cycles.
---@param obj any The object to process
---@param seen? table<table, boolean> Active recursion stack for cycle detection
---@return any The sanitized object
function M.remove_functions(obj, seen)
    local t = type(obj)
    if t == "function" or t == "userdata" or t == "thread" then
        return nil
    end
    if t ~= "table" then
        return obj
    end

    seen = seen or {}
    if seen[obj] then
        return nil
    end
    seen[obj] = true

    -- Preserve vim.empty_dict() metatable without relying on private internal globals
    local is_empty_dict = getmetatable(obj) == EMPTY_DICT_MT

    local new_obj = {}
    for k, v in pairs(obj) do
        local vt = type(v)
        if vt ~= "function" and vt ~= "userdata" and vt ~= "thread" then
            local sanitized = M.remove_functions(v, seen)
            if sanitized ~= nil then
                new_obj[k] = sanitized
            end
        end
    end

    seen[obj] = nil

    if is_empty_dict and vim.tbl_isempty(new_obj) then
        return vim.empty_dict()
    end

    return new_obj
end

---Fire an event
---@param event string
---@param opts? table
function M.fire(event, opts)
    opts = opts or {}
    vim.api.nvim_exec_autocmds("User", { pattern = "CodeCompanionHistory" .. event, data = opts })
end

---Return file mtime `{ sec, nsec }` or nil if path does not exist.
---@param file_path string
---@return { sec: number, nsec: number }|nil
function M.file_mtime(file_path)
    local stat = vim.uv.fs_stat(file_path)
    return stat and stat.mtime or nil
end

---Check if a file or directory exists on disk.
---@param path string
---@return boolean
function M.path_exists(path)
    return vim.uv.fs_stat(path) ~= nil
end

---Ensure a directory exists (creates parent directories recursively).
---@param dir_path string
---@return boolean ok
---@return string|nil error
function M.ensure_dir(dir_path)
    if vim.fn.isdirectory(dir_path) == 1 then
        return true, nil
    end
    local ok, err = pcall(vim.fn.mkdir, dir_path, "p")
    if not ok then
        return false, tostring(err)
    end
    if vim.fn.isdirectory(dir_path) ~= 1 then
        return false, "Failed to create directory: " .. dir_path
    end
    return true, nil
end

-- File I/O utility functions (pure vim.uv / vim.fs — no plenary.nvim required)

---Read and decode a JSON file
---@param file_path string Path to the file
---@return {ok: boolean, data: table|nil, error: string|nil} Result
function M.read_json(file_path)
    local file_result = M.read_file(file_path)
    if not file_result.ok then
        return { ok = false, data = nil, error = file_result.error }
    end

    local success, data = pcall(vim.json.decode, file_result.data, { luanil = { object = true, array = true } })
    if not success then
        return { ok = false, data = nil, error = "Failed to parse JSON: " .. tostring(data) }
    end

    return { ok = true, data = data, error = nil }
end

---Read content from a file safely via vim.uv
---@param file_path string Path to the file
---@return {ok: boolean, data: string|nil, error: string|nil} Result
function M.read_file(file_path)
    local fd, open_err, open_code = vim.uv.fs_open(file_path, "r", 438)
    if not fd then
        if open_code == "ENOENT" then
            return { ok = false, data = nil, error = "File does not exist: " .. file_path }
        end
        return { ok = false, data = nil, error = "Failed to open file: " .. tostring(open_err) }
    end

    local stat, stat_err = vim.uv.fs_fstat(fd)
    if not stat then
        vim.uv.fs_close(fd)
        return { ok = false, data = nil, error = "Failed to stat file: " .. tostring(stat_err) }
    end

    if stat.size == 0 then
        vim.uv.fs_close(fd)
        return { ok = true, data = "", error = nil }
    end

    local content, read_err = vim.uv.fs_read(fd, stat.size, 0)
    vim.uv.fs_close(fd)
    if not content then
        return { ok = false, data = nil, error = "Failed to read file: " .. tostring(read_err) }
    end

    return { ok = true, data = content, error = nil }
end

---Atomically write content to a file (write unique temp file in same directory + fsync + fs_rename).
---Uses 0600 permissions for private chat history files and cleans up temp files on error.
---@param file_path string Path to the file
---@param content string Content to write
---@return {ok: boolean, error: string|nil} Result
function M.write_file(file_path, content)
    if type(content) ~= "string" then
        return { ok = false, error = "Cannot write non-string content" }
    end

    local parent = vim.fs.dirname(file_path)
    if parent and parent ~= "" then
        local dir_ok, dir_err = M.ensure_dir(parent)
        if not dir_ok then
            return { ok = false, error = "Failed to create directory: " .. tostring(dir_err) }
        end
    end

    local tmp_path = string.format("%s.%d.%d.tmp", file_path, vim.uv.os_getpid(), vim.uv.hrtime())
    local fd, open_err = vim.uv.fs_open(tmp_path, "w", 384) -- 0600 (owner read/write)
    if not fd then
        return { ok = false, error = "Failed to write file: " .. tostring(open_err) }
    end

    local write_ok, write_err = vim.uv.fs_write(fd, content, 0)
    if not write_ok then
        vim.uv.fs_close(fd)
        pcall(vim.uv.fs_unlink, tmp_path)
        return { ok = false, error = "Failed to write file: " .. tostring(write_err) }
    end

    pcall(vim.uv.fs_fsync, fd)
    local close_ok, close_err = vim.uv.fs_close(fd)
    if not close_ok then
        pcall(vim.uv.fs_unlink, tmp_path)
        return { ok = false, error = "Failed to close file: " .. tostring(close_err) }
    end

    local rename_ok, rename_err = vim.uv.fs_rename(tmp_path, file_path)
    if not rename_ok then
        pcall(vim.uv.fs_unlink, tmp_path)
        return { ok = false, error = "Failed to rename temp file: " .. tostring(rename_err) }
    end

    return { ok = true, error = nil }
end

---Write data to a JSON file atomically (pcall-guarded JSON encoding)
---@param file_path string Path to the file
---@param data table Data to write
---@return {ok: boolean, error: string|nil} Result
function M.write_json(file_path, data)
    if type(data) ~= "table" then
        return { ok = false, error = "Cannot encode non-table data" }
    end

    local ok, encoded = pcall(vim.json.encode, data)
    if not ok or type(encoded) ~= "string" then
        return { ok = false, error = "Failed to encode JSON: " .. tostring(encoded) }
    end

    return M.write_file(file_path, encoded)
end

---Delete a file via vim.uv (no error if file does not exist)
---@param file_path string Path to the file
---@return {ok: boolean, error: string|nil} Result
function M.delete_file(file_path)
    local ok, err, code = vim.uv.fs_unlink(file_path)
    if not ok and code ~= "ENOENT" then
        return { ok = false, error = "Failed to delete file: " .. tostring(err) }
    end

    return { ok = true, error = nil }
end

---Find project root by looking for VCS first, then common project manifest markers
---@param start_path? string Starting path (defaults to cwd)
---@return string project_root
function M.find_project_root(start_path)
    start_path = start_path or vim.fn.getcwd()

    -- Prefer VCS root so monorepo subdirectories with nested package.json/README.md still resolve to repo root
    local vcs_root = vim.fs.root(start_path, { ".git", ".hg" })
    if vcs_root then
        return vcs_root
    end

    local markers = {
        "package.json",
        "Cargo.toml",
        "pyproject.toml",
        "go.mod",
        "pom.xml",
        "flake.nix",
    }

    local root = vim.fs.root(start_path, markers)
    return root or start_path -- fallback to start_path if no root found
end

---Check whether a candidate adapter spec from CodeCompanion's config is a usable HTTP adapter
---@param candidate string|table|function|nil
---@param allow_default_copilot boolean
---@return boolean
local function is_usable_http_candidate(candidate, allow_default_copilot)
    if not candidate then
        return false
    end

    local cc_config = require("codecompanion.config")
    local adapters_cfg = cc_config.adapters or {}
    local http_cfg = adapters_cfg.http or {}
    local acp_cfg = adapters_cfg.acp or {}

    if type(candidate) == "function" then
        return true
    end

    if type(candidate) == "table" then
        if candidate.type == "acp" then
            return false
        end
        if candidate.type == "http" then
            return true
        end
        local name = candidate.name
        if type(name) ~= "string" or name == "" then
            return false
        end
        if acp_cfg[name] and not http_cfg[name] then
            return false
        end
        return http_cfg[name] ~= nil
    end

    if type(candidate) ~= "string" or candidate == "" then
        return false
    end

    -- Reject known ACP adapters
    if acp_cfg[candidate] and not http_cfg[candidate] then
        return false
    end

    local entry = http_cfg[candidate]
    if entry == nil then
        return false
    end

    -- Built-in `"copilot"` is CodeCompanion's default for every interaction slot; only use it when explicitly
    -- customized, or when presets are enabled and the slot itself signals active usage (chat.adapter / enabled bg).
    if candidate == "copilot" then
        local has_extend = type(http_cfg.extend) == "table" and http_cfg.extend.copilot ~= nil
        local is_explicit_custom = type(entry) == "function" or type(entry) == "table" or has_extend
        if is_explicit_custom then
            return true
        end
        local show_presets = not (http_cfg.opts and http_cfg.opts.show_presets == false)
        return show_presets and allow_default_copilot
    end

    return true
end

---Resolve an HTTP adapter and settings for background history tasks (title or summary generation).
---When the active chat uses an ACP adapter and no explicit override is set, automatically falls back to
---a configured HTTP interaction adapter (background -> chat -> inline -> cmd).
---@param chat CodeCompanion.History.Chat
---@param opts? { adapter?: string|table|function, model?: string }
---@param purpose string Human-readable task name (e.g. "title generation", "summary generation")
---@return CodeCompanion.HTTPAdapter|nil adapter
---@return table|nil target_settings
---@return string|nil error_msg
---@return string|nil error_code
function M.resolve_http_adapter(chat, opts, purpose)
    opts = opts or {}
    local adapters = require("codecompanion.adapters")

    -- 1. Explicit adapter override in extension opts
    if opts.adapter then
        local ok, resolved = pcall(adapters.resolve, opts.adapter)
        if not ok or not resolved then
            return nil,
                nil,
                string.format("Failed to resolve adapter '%s': %s", tostring(opts.adapter), tostring(resolved)),
                "resolve_failed"
        end
        if resolved.type == "acp" then
            return nil,
                nil,
                string.format(
                    "ACP adapters are not supported for %s. Configure an HTTP-based adapter in opts.",
                    purpose
                ),
                "acp_explicit_override"
        end
        return vim.deepcopy(resolved), (opts.model and { model = opts.model } or nil), nil, nil
    end

    -- 2. Active chat already uses an HTTP adapter
    if chat and chat.adapter and chat.adapter.type ~= "acp" then
        local target_settings = opts.model and { model = opts.model }
            or (chat.settings and vim.deepcopy(chat.settings) or nil)
        return vim.deepcopy(chat.adapter), target_settings, nil, nil
    end

    -- 3. Chat uses an ACP adapter (or has no adapter): fall back to a configured HTTP interaction adapter
    local cc_config = require("codecompanion.config")
    local interactions = cc_config.interactions or {}
    local bg = interactions.background or {}
    local bg_enabled = type(bg.chat) == "table" and type(bg.chat.opts) == "table" and bg.chat.opts.enabled == true

    local candidates = {
        { spec = bg.adapter, allow_default_copilot = bg_enabled },
        { spec = interactions.chat and interactions.chat.adapter, allow_default_copilot = true },
        { spec = interactions.inline and interactions.inline.adapter, allow_default_copilot = false },
        { spec = interactions.cmd and interactions.cmd.adapter, allow_default_copilot = false },
    }

    for _, cand in ipairs(candidates) do
        if is_usable_http_candidate(cand.spec, cand.allow_default_copilot) then
            local ok, resolved = pcall(adapters.resolve, cand.spec)
            if ok and type(resolved) == "table" and resolved.type ~= "acp" then
                local target_settings = opts.model and { model = opts.model } or nil
                return vim.deepcopy(resolved), target_settings, nil, nil
            end
        end
    end

    if not chat or not chat.adapter then
        return nil, nil, "No adapter available on chat for " .. purpose, "no_adapter"
    end

    return nil,
        nil,
        string.format(
            "ACP adapters are not supported for %s and no configured HTTP adapter was found. Configure an HTTP-based adapter in opts.",
            purpose
        ),
        "acp_no_http_fallback"
end

return M
