---@class CodeCompanion.History.TelescopePicker : CodeCompanion.History.DefaultPicker
local TelescopePicker = setmetatable({}, {
    __index = require("codecompanion._extensions.history.pickers.default"),
})
TelescopePicker.__index = TelescopePicker

function TelescopePicker:browse()
    require("telescope.pickers")
        .new({}, {
            prompt_title = self.config.title,
            finder = require("telescope.finders").new_table({
                results = self.config.items,
                entry_maker = function(entry)
                    local display_title = self:format_entry(entry)

                    -- Create telescope entry with generic fields
                    return vim.tbl_extend("keep", {
                        value = entry,
                        display = display_title,
                        ordinal = self:get_item_title(entry),
                        name = self:get_item_title(entry),
                        item_id = self:get_item_id(entry),
                    }, entry)
                end,
            }),
            sorter = require("telescope.config").values.generic_sorter({}),
            previewer = require("telescope.previewers").new_buffer_previewer({
                title = self:get_item_name_singular():gsub("^%l", string.upper) .. " Preview",
                define_preview = function(preview_state, entry)
                    local item = entry and entry.value or entry
                    local lines = self.config.handlers.on_preview(item)
                    if not lines then
                        return
                    end
                    vim.bo[preview_state.state.bufnr].filetype = "markdown"
                    vim.api.nvim_buf_set_lines(preview_state.state.bufnr, 0, -1, false, lines)
                end,
            }),
            attach_mappings = function(prompt_bufnr)
                local actions = require("telescope.actions")
                local action_state = require("telescope.actions.state")

                local delete_selections = function()
                    local picker = action_state.get_current_picker(prompt_bufnr)
                    local selections = picker:get_multi_selection()

                    if #selections == 0 then
                        local selection = action_state.get_selected_entry()
                        if selection then
                            selections = { selection }
                        end
                    end

                    actions.close(prompt_bufnr)

                    local items_to_delete = {}
                    for _, selection in ipairs(selections) do
                        table.insert(items_to_delete, selection.value)
                    end

                    self.config.handlers.on_delete(items_to_delete)
                end

                local rename_selection = function()
                    local selection = action_state.get_selected_entry()
                    if not selection then
                        return
                    end
                    actions.close(prompt_bufnr)
                    self.config.handlers.on_rename(selection.value)
                end

                local duplicate_selection = function()
                    local selection = action_state.get_selected_entry()
                    if not selection then
                        return
                    end
                    actions.close(prompt_bufnr)
                    self.config.handlers.on_duplicate(selection.value)
                end

                local toggle_scope = function()
                    if not self.config.handlers.on_toggle_scope then
                        return
                    end
                    actions.close(prompt_bufnr)
                    vim.schedule(function()
                        self.config.handlers.on_toggle_scope()
                    end)
                end

                actions.select_default:replace(function()
                    local selection = action_state.get_selected_entry()
                    if not selection then
                        return
                    end
                    actions.close(prompt_bufnr)
                    self.config.handlers.on_select(selection.value)
                end)

                local keymaps = self.config.keymaps or {}
                local function bind_action(km, fn)
                    if type(km) ~= "table" then
                        return
                    end
                    if type(km.n) == "string" and km.n ~= "" then
                        vim.keymap.set("n", km.n, fn, { buffer = prompt_bufnr, silent = true, nowait = true })
                    end
                    if type(km.i) == "string" and km.i ~= "" then
                        vim.keymap.set("i", km.i, fn, { buffer = prompt_bufnr, silent = true, nowait = true })
                    end
                end

                bind_action(keymaps.delete, delete_selections)
                bind_action(keymaps.rename, rename_selection)
                bind_action(keymaps.duplicate, duplicate_selection)
                if self.config.handlers.on_toggle_scope then
                    bind_action(keymaps.toggle_scope, toggle_scope)
                end

                return true
            end,
        })
        :find()
end

return TelescopePicker
