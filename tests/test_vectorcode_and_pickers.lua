local h = require("tests.helpers")
local eq, new_set = MiniTest.expect.equality, MiniTest.new_set
local child = h.new_child_neovim()

local T = new_set({
    hooks = {
        pre_case = function()
            child.setup()
            child.lua([[
                local log = require("codecompanion._extensions.history.log")
                log.setup_logging(false)
            ]])
        end,
        post_once = child.stop,
    },
})

-- =============================================================================
-- VectorCode v20 Tool Contract, Security & Project Filtering
-- =============================================================================
T["VectorCode Tool"] = new_set()

T["VectorCode Tool"]["uses v20 cmds(opts.output_cb), -- flag guard, default_num, and v20 output.success/error"] = function()
    local res = child.lua([[
        local tmp = vim.fn.tempname()
        local Storage = require("codecompanion._extensions.history.storage")
        local st = Storage.new({ dir_to_save = tmp })
        st:save_summary({
            summary_id = "sum_proj_a",
            chat_id = "sum_proj_a",
            chat_title = "Proj A",
            generated_at = os.time(),
            content = "# Proj A summary",
            project_root = "/projects/a",
        })
        st:save_summary({
            summary_id = "sum_proj_b",
            chat_id = "sum_proj_b",
            chat_title = "Proj B",
            generated_at = os.time(),
            content = "# Proj B summary",
            project_root = "/projects/b",
        })

        -- Stub history module exports & vim.system
        package.loaded["codecompanion._extensions.history"] = {
            exports = {
                get_location = function() return tmp end,
                get_summaries = function() return st:get_summaries() end,
            },
        }
        local utils = require("codecompanion._extensions.history.utils")
        utils.find_project_root = function() return "/projects/a" end

        local vectorcode = require("codecompanion._extensions.history.vectorcode")
        vectorcode.has_vectorcode = function() return true end
        vectorcode.opts.vectorcode_exe = "vectorcode"

        local captured_cmd = nil
        local orig_system = vim.system
        vim.system = function(cmd, _, cb)
            captured_cmd = cmd
            cb({
                code = 0,
                stdout = vim.json.encode({
                    { path = tmp .. "/summaries/sum_proj_a.md", document = "Doc A" },
                    { path = tmp .. "/summaries/sum_proj_b.md", document = "Doc B" },
                }),
                stderr = "",
            })
        end

        local tool = vectorcode.make_memory_tool({ default_num = 7, project_only = true }, "chat_history")
        local cb_result = nil
        tool.cmds[1]({}, { keywords = { "--evil-flag", "neovim" } }, {
            output_cb = function(msg) cb_result = msg end,
        })
        vim.wait(500, function() return cb_result ~= nil end)

        -- Invoke v20 output.success(self, stdout, { cmd, tools })
        local outputs = {}
        local fake_chat = {
            add_tool_output = function(_, _, payload)
                table.insert(outputs, payload)
            end,
        }
        tool.output.success(tool, { cb_result.data }, { tools = { chat = fake_chat } })

        -- Invoke v20 output.error(self, stderr, { cmd, tools })
        local err_outputs = {}
        tool.output.error(tool, { "boom" }, {
            tools = { chat = { add_tool_output = function(_, _, payload) table.insert(err_outputs, payload) end } },
        })

        vim.system = orig_system
        vim.fn.delete(tmp, "rf")

        -- Find `--` index before `--evil-flag`
        local dash_idx, evil_idx
        for i, v in ipairs(captured_cmd or {}) do
            if v == "--" then dash_idx = i end
            if v == "--evil-flag" then evil_idx = i end
        end

        return {
            tool_name = tool.name,
            schema_name = tool.schema["function"].name,
            has_default_num = vim.tbl_contains(captured_cmd or {}, "7"),
            dash_before_evil = dash_idx ~= nil and evil_idx ~= nil and dash_idx < evil_idx,
            output_count = #outputs,
            has_doc_a = outputs[1] and outputs[1].content:find("Doc A", 1, true) ~= nil,
            has_doc_b = outputs[1] and outputs[1].content:find("Doc B", 1, true) ~= nil,
            err_has_boom = err_outputs[1] and err_outputs[1].content:find("boom", 1, true) ~= nil,
        }
    ]])
    eq("chat_history", res.tool_name)
    eq("chat_history", res.schema_name)
    eq(true, res.has_default_num)
    eq(true, res.dash_before_evil)
    eq(1, res.output_count)
    eq(true, res.has_doc_a)
    eq(false, res.has_doc_b)
    eq(true, res.err_has_boom)
end

-- =============================================================================
-- Pickers (Default, Mini, Telescope, Snacks, fzf-lua)
-- =============================================================================
T["Pickers"] = new_set()

T["Pickers"]["DefaultPicker:new isolates instances and formats UTF-8/basename project roots"] = function()
    local res = child.lua([[
        local DefaultPicker = require("codecompanion._extensions.history.pickers.default")
        local p1 = DefaultPicker:new({ title = "Chats", item_type = "chat", items = {} })
        local p2 = DefaultPicker:new({ title = "Summaries", item_type = "summary", items = {} })
        local formatted = p2:format_entry({
            summary_id = "s1",
            chat_title = "Title",
            project_root = "/Users/dev/日本語のとても長いプロジェクト名前テスト文字列追加",
            generated_at = os.time(),
        })
        local json_ok = pcall(vim.json.encode, { f = formatted })
        return {
            p1_title = p1.config.title,
            p2_title = p2.config.title,
            class_unmutated = DefaultPicker.config == nil,
            formatted_ok = formatted:find("...", 1, true) ~= nil and json_ok == true,
        }
    ]])
    eq("Chats", res.p1_title)
    eq("Summaries", res.p2_title)
    eq(true, res.class_unmutated)
    eq(true, res.formatted_ok)
end

T["Pickers"]["MiniPicker invokes mini.pick.start with choose, preview, and guarded mappings"] = function()
    local res = child.lua([[
        local started_opts = nil
        package.loaded["mini.pick"] = {
            start = function(opts) started_opts = opts end,
            get_picker_matches = function() return nil end,
            default_show = function() end,
        }
        local MiniPicker = require("codecompanion._extensions.history.pickers.mini")
        local preview_received = nil
        local picker = MiniPicker:new({
            title = "Saved Chats",
            item_type = "chat",
            items = { { save_id = "c1", title = "Chat 1", updated_at = os.time() } },
            keymaps = { delete = { n = "d", i = "<M-d>" }, rename = nil, duplicate = { n = false } },
            handlers = {
                on_select = function() end,
                on_preview = function(item) preview_received = item.save_id; return { "# Preview" } end,
                on_delete = function() end,
                on_rename = function() end,
                on_duplicate = function() end,
                on_toggle_scope = function() end,
            },
        })
        picker:browse()

        local buf = vim.api.nvim_create_buf(false, true)
        started_opts.source.preview(buf, started_opts.source.items[1])
        local preview_lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
        return {
            title = started_opts.source.name,
            item_count = #started_opts.source.items,
            has_delete_map = started_opts.mappings.delete_item ~= nil,
            no_rename_map = started_opts.mappings.rename_item == nil,
            preview_received = preview_received,
            preview_line = preview_lines[1],
            preview_ft = vim.bo[buf].filetype,
        }
    ]])
    eq("Saved Chats", res.title)
    eq(1, res.item_count)
    eq(true, res.has_delete_map)
    eq(true, res.no_rename_map)
    eq("c1", res.preview_received)
    eq("# Preview", res.preview_line)
    eq("markdown", res.preview_ft)
end

T["Pickers"]["SnacksPicker handles nil/false keymaps without crashing and does not mutate items"] = function()
    local res = child.lua([[
        local pick_opts = nil
        package.loaded["snacks.picker"] = {
            pick = function(opts) pick_opts = opts end,
        }
        local SnacksPicker = require("codecompanion._extensions.history.pickers.snacks")
        local orig_item = { save_id = "c1", title = "Chat 1", updated_at = os.time() }
        local toggle_called = false
        local closed = false
        local picker = SnacksPicker:new({
            title = "Saved Chats",
            item_type = "chat",
            items = { orig_item },
            keymaps = {
                delete = { n = "d", i = false },
                rename = nil,
                duplicate = { n = false, i = "<C-y>" },
                toggle_scope = { n = "p", i = "<M-p>" },
            },
            handlers = {
                on_select = function() end,
                on_preview = function() return {} end,
                on_delete = function() end,
                on_rename = function() end,
                on_duplicate = function() end,
                on_toggle_scope = function() toggle_called = true end,
            },
        })
        picker:browse()
        -- Verify toggle_scope closes picker first and schedules reopening
        pick_opts.actions.toggle_scope({ close = function() closed = true end })
        local sync_toggled = toggle_called
        vim.wait(100, function() return toggle_called end)

        -- Also verify identical n/i keymaps (e.g. duplicate = { n = "<C-y>", i = "<C-y>" }) preserve both modes
        local same_key_opts = nil
        package.loaded["snacks.picker"] = {
            pick = function(opts) same_key_opts = opts end,
        }
        SnacksPicker:new({
            title = "Saved Chats",
            item_type = "chat",
            items = { orig_item },
            keymaps = { duplicate = { n = "<C-y>", i = "<C-y>" } },
            handlers = {
                on_select = function() end,
                on_preview = function() return {} end,
                on_delete = function() end,
                on_rename = function() end,
                on_duplicate = function() end,
            },
        }):browse()

        return {
            orig_unmutated = orig_item.file == nil,
            has_n_delete = pick_opts.win.input.keys["d"] ~= nil and pick_opts.win.list.keys["d"] ~= nil,
            no_i_on_list = pick_opts.win.list.keys["<C-y>"] == nil,
            has_toggle = pick_opts.win.input.keys["p"] ~= nil and pick_opts.win.input.keys["<M-p>"] ~= nil,
            toggle_mp_modes = pick_opts.win.input.keys["<M-p>"].mode,
            toggle_mp_on_list = pick_opts.win.list.keys["<M-p>"] ~= nil,
            closed_before_reopen = closed == true and sync_toggled == false and toggle_called == true,
            same_key_modes = same_key_opts.win.input.keys["<C-y>"].mode,
            same_key_on_list = same_key_opts.win.list.keys["<C-y>"] ~= nil,
        }
    ]])
    eq(true, res.orig_unmutated)
    eq(true, res.has_n_delete)
    eq(true, res.no_i_on_list)
    eq(true, res.has_toggle)
    eq({ "i", "n" }, res.toggle_mp_modes)
    eq(true, res.toggle_mp_on_list)
    eq(true, res.closed_before_reopen)
    eq({ "n", "i" }, res.same_key_modes)
    eq(true, res.same_key_on_list)
end

T["Pickers"]["FzfluaPicker decodes titles containing nbsp and handles disabled keymaps safely"] = function()
    local res = child.lua([[
        local nbsp = "\u{00A0}"
        local captured_lines = {}
        local captured_opts = nil
        package.loaded["fzf-lua.utils"] = { nbsp = nbsp }
        package.loaded["fzf-lua"] = {
            fzf_exec = function(fn, opts)
                captured_opts = opts
                fn(function(line)
                    if line then table.insert(captured_lines, line) end
                end)
            end,
        }
        local FzfluaPicker = require("codecompanion._extensions.history.pickers.fzf-lua")
        local selected_id = nil
        local picker = FzfluaPicker:new({
            title = "Saved Chats",
            item_type = "chat",
            items = { { save_id = "id_42", title = "Title" .. nbsp .. "With" .. nbsp .. "Nbsp", updated_at = os.time() } },
            keymaps = { delete = { i = "<M-d>" }, rename = { i = false }, duplicate = nil },
            handlers = {
                on_select = function(item) selected_id = item.save_id end,
                on_preview = function() return {} end,
                on_delete = function() end,
                on_rename = function() end,
                on_duplicate = function() end,
            },
        })
        picker:browse()
        captured_opts.actions.enter({ captured_lines[1] })
        return {
            selected_id = selected_id,
            has_alt_d = captured_opts.actions["alt-d"] ~= nil,
        }
    ]])
    eq("id_42", res.selected_id)
    eq(true, res.has_alt_d)
end

return T
