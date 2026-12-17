---@class CodeCompanion.History.SnacksPicker : CodeCompanion.History.DefaultPicker
local SnacksPicker = setmetatable({}, {
    __index = require("codecompanion._extensions.history.pickers.default"),
})
SnacksPicker.__index = SnacksPicker

function SnacksPicker:browse()
    local keymaps = self.config.keymaps or {}
    local input_keys = {}
    local list_keys = {}

    local function bind_action(km, action_name)
        if type(km) ~= "table" then
            return
        end
        local has_n = type(km.n) == "string" and km.n ~= ""
        local has_i = type(km.i) == "string" and km.i ~= ""
        if has_n and has_i and km.n == km.i then
            input_keys[km.n] = { action_name, mode = { "n", "i" } }
            list_keys[km.n] = { action_name, mode = "n" }
            return
        end
        if has_n then
            input_keys[km.n] = { action_name, mode = "n" }
            list_keys[km.n] = { action_name, mode = "n" }
        end
        if has_i then
            -- Also bind km.i in normal/list modes unless normal mode was explicitly disabled (`n = false`),
            -- so Snacks' default `<a-p>` (toggle_preview) / `<a-d>` (inspect) don't hijack it outside insert mode.
            if km.n == false then
                input_keys[km.i] = { action_name, mode = "i" }
            else
                input_keys[km.i] = { action_name, mode = { "i", "n" } }
                list_keys[km.i] = { action_name, mode = "n" }
            end
        end
    end

    bind_action(keymaps.delete, "delete_item")
    bind_action(keymaps.rename, "rename_item")
    bind_action(keymaps.duplicate, "duplicate_item")
    if self.config.handlers.on_toggle_scope then
        bind_action(keymaps.toggle_scope, "toggle_scope")
    end

    -- Shallow-copy items so Snacks' internal transform fields don't mutate caller data
    local picker_items = {}
    for _, entry in ipairs(self.config.items) do
        local copy = vim.tbl_extend("force", {}, entry)
        copy.file = self:get_item_id(entry)
        copy.text = self:get_item_title(entry)
        table.insert(picker_items, copy)
    end

    require("snacks.picker").pick({
        title = self.config.title,
        items = picker_items,
        main = { file = false, float = true },
        format = function(item)
            return { { self:format_entry(item) } }
        end,
        preview = function(ctx)
            local item = ctx.item
            local lines = self.config.handlers.on_preview(item)
            if not lines then
                return
            end

            local buf_id = ctx.preview:scratch()
            vim.bo[buf_id].filetype = "markdown"
            vim.api.nvim_buf_set_lines(buf_id, 0, -1, false, lines)
        end,
        confirm = function(picker, _)
            local items = picker:selected({ fallback = true })
            if items then
                picker:close()
                vim.iter(items):each(function(item)
                    self.config.handlers.on_select(item)
                end)
            end
        end,
        actions = {
            rename_item = function(picker)
                local selections = picker:selected({ fallback = true })
                if #selections ~= 1 then
                    return vim.notify(
                        "Can rename only one " .. self:get_item_name_singular() .. " at a time",
                        vim.log.levels.WARN
                    )
                end
                local selection = selections[1]
                picker:close()
                self.config.handlers.on_rename(selection)
            end,
            delete_item = function(picker)
                local selections = picker:selected({ fallback = true })
                if #selections == 0 then
                    return
                end
                picker:close()
                self.config.handlers.on_delete(selections)
            end,
            duplicate_item = function(picker)
                local selections = picker:selected({ fallback = true })
                if #selections ~= 1 then
                    return vim.notify(
                        "Can duplicate only one " .. self:get_item_name_singular() .. " at a time",
                        vim.log.levels.WARN
                    )
                end
                local selection = selections[1]
                picker:close()
                self.config.handlers.on_duplicate(selection)
            end,
            toggle_scope = function(picker)
                if not self.config.handlers.on_toggle_scope then
                    return
                end
                picker:close()
                vim.schedule(function()
                    self.config.handlers.on_toggle_scope()
                end)
            end,
        },
        win = {
            input = {
                keys = input_keys,
            },
            list = {
                keys = list_keys,
            },
        },
    })
end

return SnacksPicker
