local M = {}

local EMPTY_DICT_MT = getmetatable(vim.empty_dict())
local save_id_seq = 0
local save_id_last_sec = 0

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

return M
