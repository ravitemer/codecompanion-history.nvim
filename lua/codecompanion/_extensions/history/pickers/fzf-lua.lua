---@class CodeCompanion.History.FzfluaPicker : CodeCompanion.History.DefaultPicker
local FzfluaPicker = setmetatable({}, {
    __index = require("codecompanion._extensions.history.pickers.default"),
})

-- Convert Neovim key notation (e.g. "<M-r>", "<C-y>") to fzf-lua action key ("alt-r", "ctrl-y")
local function conv(key)
    if type(key) ~= "string" or key == "" then
        return nil
    end
    local normalized = key:lower():gsub("[<>]", "")
    local modifiers = {
        { "^m%-", "alt-" },
        { "^a%-", "alt-" },
        { "^c%-", "ctrl-" },
        { "^s%-", "shift-" },
    }
    for _, rule in ipairs(modifiers) do
        normalized = normalized:gsub(rule[1], rule[2])
    end
    return normalized
end

FzfluaPicker.__index = FzfluaPicker

function FzfluaPicker:browse()
    local cache = {}
    local nbsp = require("fzf-lua.utils").nbsp

    local format = function(item)
        local item_id = self:get_item_id(item)
        cache[item_id] = item
        return item_id .. nbsp .. self:format_entry(item)
    end

    -- Non-greedy match so titles containing a non-breaking space still decode to the leading item_id
    local decode = function(entry_str)
        if type(entry_str) ~= "string" then
            return nil
        end
        local item_id = entry_str:match("^(.-)" .. nbsp)
        return item_id and cache[item_id] or nil
    end

    local keymaps = self.config.keymaps or {}
    local actions = {
        enter = function(selections)
            if #selections == 0 then
                return
            end
            for _, sel in ipairs(selections) do
                local item = decode(sel)
                if item then
                    self.config.handlers.on_select(item)
                end
            end
        end,
    }

    local rename_key = conv(keymaps.rename and keymaps.rename.i)
    if rename_key then
        actions[rename_key] = function(selections)
            if #selections == 0 then
                return
            end
            if #selections > 1 then
                return vim.notify(
                    "Can rename only one " .. self:get_item_name_singular() .. " at a time",
                    vim.log.levels.WARN
                )
            end
            local selection = decode(selections[1])
            if selection then
                self.config.handlers.on_rename(selection)
            end
        end
    end

    local delete_key = conv(keymaps.delete and keymaps.delete.i)
    if delete_key then
        actions[delete_key] = function(selections)
            if #selections == 0 then
                return
            end
            local items_to_delete = {}
            for _, sel in ipairs(selections) do
                local item = decode(sel)
                if item then
                    table.insert(items_to_delete, item)
                end
            end
            if #items_to_delete > 0 then
                self.config.handlers.on_delete(items_to_delete)
            end
        end
    end

    local duplicate_key = conv(keymaps.duplicate and keymaps.duplicate.i)
    if duplicate_key then
        actions[duplicate_key] = function(selections)
            if #selections == 0 then
                return
            end
            if #selections > 1 then
                return vim.notify(
                    "Can duplicate only one " .. self:get_item_name_singular() .. " at a time",
                    vim.log.levels.WARN
                )
            end
            local selection = decode(selections[1])
            if selection then
                self.config.handlers.on_duplicate(selection)
            end
        end
    end

    if self.config.handlers.on_toggle_scope then
        local toggle_key = conv(keymaps.toggle_scope and keymaps.toggle_scope.i)
        if toggle_key then
            actions[toggle_key] = function()
                self.config.handlers.on_toggle_scope()
            end
        end
    end

    require("fzf-lua").fzf_exec(function(fzf_cb)
        vim.iter(self.config.items):map(format):each(fzf_cb)
        fzf_cb(nil)
    end, {
        fzf_opts = { ["--with-nth"] = "2..", ["--delimiter"] = string.format("[%s]", nbsp) },
        winopts = { title = self.config.title },
        actions = actions,
        previewer = {
            _ctor = function()
                local previewer = require("fzf-lua.previewer.builtin").base:extend()
                previewer.populate_preview_buf = function(previewer_self, entry_str)
                    local item = decode(entry_str)
                    if not item then
                        return
                    end
                    local lines = self.config.handlers.on_preview(item)
                    if not lines then
                        return
                    end
                    local buf_id = previewer_self:get_tmp_buffer()
                    vim.bo[buf_id].filetype = "markdown"
                    vim.api.nvim_buf_set_lines(buf_id, 0, -1, false, lines)
                    previewer_self:set_preview_buf(buf_id)
                end
                return previewer
            end,
        },
    })
end

return FzfluaPicker
