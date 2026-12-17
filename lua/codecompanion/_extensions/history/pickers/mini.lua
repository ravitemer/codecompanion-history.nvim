---@class CodeCompanion.History.MiniPicker : CodeCompanion.History.DefaultPicker
local MiniPicker = setmetatable({}, {
    __index = require("codecompanion._extensions.history.pickers.default"),
})
MiniPicker.__index = MiniPicker

function MiniPicker:browse()
    local MiniPick = require("mini.pick")

    local picker_items = {}
    for _, item in ipairs(self.config.items) do
        table.insert(picker_items, {
            text = self:format_entry(item),
            value = item,
        })
    end

    local function get_selected_items()
        local matches = MiniPick.get_picker_matches()
        if not matches then
            return {}
        end
        if matches.marked and #matches.marked > 0 then
            local selected = {}
            for _, entry in ipairs(matches.marked) do
                table.insert(selected, entry.value)
            end
            return selected
        end
        if matches.current and matches.current.value then
            return { matches.current.value }
        end
        return {}
    end

    local keymaps = self.config.keymaps or {}
    local mappings = {}

    local function add_mapping(name, km, fn)
        if not km then
            return
        end
        local key = km.i or km.n
        if type(key) == "string" and key ~= "" then
            mappings[name] = { char = key, func = fn }
        end
    end

    add_mapping("delete_item", keymaps.delete, function()
        local selected = get_selected_items()
        if #selected == 0 then
            return false
        end
        vim.schedule(function()
            self.config.handlers.on_delete(selected)
        end)
        return true
    end)

    add_mapping("rename_item", keymaps.rename, function()
        local selected = get_selected_items()
        if #selected ~= 1 then
            vim.notify("Can rename only one " .. self:get_item_name_singular() .. " at a time", vim.log.levels.WARN)
            return false
        end
        vim.schedule(function()
            self.config.handlers.on_rename(selected[1])
        end)
        return true
    end)

    add_mapping("duplicate_item", keymaps.duplicate, function()
        local selected = get_selected_items()
        if #selected ~= 1 then
            vim.notify("Can duplicate only one " .. self:get_item_name_singular() .. " at a time", vim.log.levels.WARN)
            return false
        end
        vim.schedule(function()
            self.config.handlers.on_duplicate(selected[1])
        end)
        return true
    end)

    if self.config.handlers.on_toggle_scope then
        add_mapping("toggle_scope", keymaps.toggle_scope, function()
            vim.schedule(function()
                self.config.handlers.on_toggle_scope()
            end)
            return true
        end)
    end

    MiniPick.start({
        source = {
            name = self.config.title,
            items = picker_items,
            choose = function(chosen)
                if chosen and chosen.value then
                    vim.schedule(function()
                        self.config.handlers.on_select(chosen.value)
                    end)
                end
                return false
            end,
            preview = function(buf_id, item)
                if not item or not item.value then
                    return
                end
                local lines = self.config.handlers.on_preview(item.value)
                if not lines then
                    return
                end
                vim.bo[buf_id].filetype = "markdown"
                vim.api.nvim_buf_set_lines(buf_id, 0, -1, false, lines)
            end,
            show = function(buf_id, items_to_show, query)
                MiniPick.default_show(buf_id, items_to_show, query)
            end,
        },
        mappings = mappings,
    })
end

return MiniPicker
