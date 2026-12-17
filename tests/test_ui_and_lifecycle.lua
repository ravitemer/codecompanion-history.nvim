local h = require("tests.helpers")
local eq, new_set = MiniTest.expect.equality, MiniTest.new_set
local child = h.new_child_neovim()

local T = new_set({
    hooks = {
        pre_case = function()
            child.setup()
        end,
        post_once = child.stop,
    },
})

-- =============================================================================
-- UI Preview, Cache, Adapter Selection, and Restore
-- =============================================================================
T["UI & Restore"] = new_set()

T["UI & Restore"]["_get_preview_lines does not mutate messages and renders v20 sync icons and tools"] = function()
    local res = child.lua([[
        local log = require("codecompanion._extensions.history.log")
        log.setup_logging(false)
        local UI = require("codecompanion._extensions.history.ui")
        local ui = UI.new({ default_buf_title = "CC", picker = "default", picker_keymaps = {} }, nil, nil)

        local chat_data = {
            adapter = "gemini",
            model = "gemini-4-neon",
            settings = { model = "gemini-4-neon" },
            context_items = {
                { id = "<buf>a.lua</buf>", opts = { sync_all = true, visible = true } },
                { id = "<buf>hidden.lua</buf>", opts = { visible = false } },
            },
            messages = {
                { role = "user", content = "Hello", opts = { visible = true } },
                {
                    role = "llm",
                    content = "Checking",
                    tools = { calls = { { ["function"] = { name = "grep_search" } } } },
                    opts = { visible = true },
                },
            },
        }

        local lines = ui:_get_preview_lines(chat_data)
        local joined = table.concat(lines, "\n")

        -- Also test context_items with ONLY hidden items -> no orphan `> Context:` header
        local lines_hidden = ui:_get_preview_lines({
            adapter = "gemini",
            settings = {},
            context_items = { { id = "<buf>h.lua</buf>", opts = { visible = false } } },
            messages = { { role = "user", content = "Hi", opts = { visible = true } } },
        })
        local hidden_joined = table.concat(lines_hidden, "\n")

        return {
            msg_count_after = #chat_data.messages,
            has_model = joined:find("gemini-4-neon", 1, true) ~= nil,
            has_buf_ctx = joined:find("<buf>a.lua</buf>", 1, true) ~= nil,
            has_hidden_ctx = joined:find("hidden.lua", 1, true) ~= nil,
            has_tool_summary = joined:find("grep_search", 1, true) ~= nil,
            orphan_header = hidden_joined:find("> Context:", 1, true) ~= nil,
        }
    ]])
    eq(2, res.msg_count_after)
    eq(true, res.has_model)
    eq(true, res.has_buf_ctx)
    eq(false, res.has_hidden_ctx)
    eq(true, res.has_tool_summary)
    eq(false, res.orphan_header)
end

T["UI & Restore"]["preview LRU cache hits on unchanged mtime and invalidates on demand"] = function()
    local res = child.lua([[
        local log = require("codecompanion._extensions.history.log")
        log.setup_logging(false)
        local utils = require("codecompanion._extensions.history.utils")
        local UI = require("codecompanion._extensions.history.ui")
        local ui = UI.new({ default_buf_title = "CC", picker = "default", picker_keymaps = {} }, nil, nil)

        local f = vim.fn.tempname()
        utils.write_file(f, "v1")
        local calls = 0
        local a = ui:_get_cached_preview("k", f, function() calls = calls + 1; return { "one" } end)
        local b = ui:_get_cached_preview("k", f, function() calls = calls + 1; return { "two" } end)
        ui:_invalidate_preview("k")
        local c = ui:_get_cached_preview("k", f, function() calls = calls + 1; return { "three" } end)
        vim.fn.delete(f)

        return { calls = calls, a = a[1], b = b[1], c = c[1] }
    ]])
    eq(2, res.calls)
    eq("one", res.a)
    eq("one", res.b)
    eq("three", res.c)
end

T["UI & Restore"]["_change_adapter enumerates nested config.adapters.http and config.adapters.acp"] = function()
    local res = child.lua([[
        local cc_h = require("tests.cc_helpers")
        local tmp = vim.fn.tempname()
        cc_h.setup_plugin({
            extensions = { history = { enabled = true, opts = { picker = "default", dir_to_save = tmp } } },
        })
        local UI = require("codecompanion._extensions.history.ui")
        local ui = UI.new({ default_buf_title = "CC", picker = "default", picker_keymaps = {} }, nil, nil)

        local offered = nil
        local orig_select = vim.ui.select
        vim.ui.select = function(items) offered = items end
        ui:_change_adapter(function() end)
        vim.ui.select = orig_select
        vim.fn.delete(tmp, "rf")

        return {
            has_http_adapter = vim.tbl_contains(offered or {}, "test_adapter"),
            has_acp_adapter = vim.tbl_contains(offered or {}, "test_acp"),
            has_http_group_bug = vim.tbl_contains(offered or {}, "http"),
            has_acp_group_bug = vim.tbl_contains(offered or {}, "acp"),
            has_opts_bug = vim.tbl_contains(offered or {}, "opts"),
        }
    ]])
    eq(true, res.has_http_adapter)
    eq(true, res.has_acp_adapter)
    eq(false, res.has_http_group_bug)
    eq(false, res.has_acp_group_bug)
    eq(false, res.has_opts_bug)
end

T["UI & Restore"]["create_chat strips dangling tool_calls, preserves cwd/messages/tools, and syncs native title"] = function()
    local res = child.lua([[
        local cc_h = require("tests.cc_helpers")
        local tmp = vim.fn.tempname()
        cc_h.setup_plugin({
            extensions = { history = { enabled = true, opts = { picker = "default", dir_to_save = tmp } } },
        })

        local captured_new_args = nil
        local set_title_called_with = nil
        local restored_ui_lines = nil

        -- Stub interactions.chat.new so we test UI:create_chat orchestration deterministically
        local fake_chat = {
            id = 42,
            bufnr = vim.api.nvim_create_buf(false, true),
            opts = {},
            messages = {},
            context_items = {},
            context = { add = function(self, item) table.insert(fake_chat.context_items, item) end },
            tool_registry = { schemas = {}, in_use = {}, groups = {} },
            tools = { resolve = function() return nil end },
            prompt = { restore_lines = function(_, o) restored_ui_lines = o.lines end },
            ui = { cursor = { moved_by_user = true }, follow = function() end },
            set_title = function(self, t)
                self.title = t
                set_title_called_with = t
            end,
        }
        package.loaded["codecompanion.interactions.chat"] = {
            new = function(args)
                captured_new_args = args
                -- Simulate UI:render popping the last message from args.messages
                table.remove(args.messages)
                return fake_chat
            end,
            buf_get_chat = function() return {} end,
        }

        local Storage = require("codecompanion._extensions.history.storage")
        local UI = require("codecompanion._extensions.history.ui")
        local ui = UI.new({ default_buf_title = "CC", picker = "default", picker_keymaps = {} }, Storage.new({ dir_to_save = tmp }), nil)

        local chat = ui:create_chat({
            save_id = "restore_1",
            title = "Restored Chat",
            cwd = "/projects/alpha",
            adapter = "test_adapter",
            model = "gpt-3.5-turbo",
            settings = { model = "gpt-3.5-turbo" },
            cycle = 4,
            tokens = 1234,
            ui_lines = { "## User", "Hi" },
            messages = {
                { role = "user", content = "Hi", opts = { visible = true } },
                -- Matched tool call + result
                {
                    role = "llm",
                    content = "Calling ok_tool",
                    tools = { calls = { { id = "call_ok", ["function"] = { name = "ok_tool" } } } },
                },
                { role = "tool", content = "ok", tools = { call_id = "call_ok", name = "ok_tool" } },
                -- Dangling unmatched tool call (Issue #43) -> must be stripped!
                {
                    role = "llm",
                    content = "",
                    tools = { calls = { { id = "call_orphan", ["function"] = { name = "orphan_tool" } } } },
                },
            },
        })

        vim.fn.delete(tmp, "rf")
        return {
            cwd = chat.opts.cwd,
            cycle = chat.cycle,
            tokens = chat.tokens,
            msg_count = #chat.messages,
            set_title_called_with = set_title_called_with,
            stop_context_insertion = captured_new_args.stop_context_insertion,
            ui_lines_restored = restored_ui_lines ~= nil and #restored_ui_lines >= 2,
        }
    ]])
    eq("/projects/alpha", res.cwd)
    eq(4, res.cycle)
    eq(1234, res.tokens)
    eq(3, res.msg_count)
    eq("Restored Chat", res.set_title_called_with)
    eq(true, res.stop_context_insertion)
    eq(true, res.ui_lines_restored)
end

-- =============================================================================
-- Extension Lifecycle, Keymaps, Native Memory Mount & Plugin Shim
-- =============================================================================
T["Lifecycle & Wiring"] = new_set()

T["Lifecycle & Wiring"]["registers Action Palette string callbacks, honors false keymaps, and protects built-in memory"] = function()
    local res = child.lua([[
        local cc_h = require("tests.cc_helpers")
        local tmp = vim.fn.tempname()
        cc_h.setup_plugin({
            extensions = {
                history = {
                    enabled = true,
                    opts = {
                        picker = "default",
                        dir_to_save = tmp,
                        keymap = "gh",
                        save_chat_keymap = false,
                        summary = {
                            create_summary_keymap = false,
                            browse_summaries_keymap = "gbs",
                        },
                        memory = {
                            mount_to_native_memory = true,
                        },
                    },
                },
            },
        })

        local cc_cfg = require("codecompanion.config").config
        local km = cc_cfg.interactions.chat.keymaps
        local chat_km = require("codecompanion.interactions.chat.keymaps")
        local wl = cc_cfg.interactions.chat.tools.memory.opts.whitelist

        vim.fn.delete(tmp, "rf")
        return {
            saved_chats_cb = km["Saved Chats"] and km["Saved Chats"].callback,
            has_chat_km_fn = type(chat_km.history_browse and chat_km.history_browse.callback) == "function",
            save_disabled = km["Save Current Chat"] == nil,
            create_sum_disabled = km["Generate Summary"] == nil,
            browse_sum_key = km["Browse Summaries"] and km["Browse Summaries"].modes.n,
            builtin_memory_intact = cc_cfg.interactions.chat.tools.memory.path == "interactions.chat.tools.builtin.memory",
            whitelist_mounted = #wl == 1 and wl[1].as == "/chat_summaries",
            refresh_cmd = vim.fn.exists(":CodeCompanionHistoryRefreshTitle") == 2,
        }
    ]])
    eq("keymaps.history_browse", res.saved_chats_cb)
    eq(true, res.has_chat_km_fn)
    eq(true, res.save_disabled)
    eq(true, res.create_sum_disabled)
    eq("gbs", res.browse_sum_key)
    eq(true, res.builtin_memory_intact)
    eq(true, res.whitelist_mounted)
    eq(true, res.refresh_cmd)
end

T["Lifecycle & Wiring"]["format_title is never invoked on Deciding/Refreshing feedback or nil"] = function()
    local res = child.lua([[
        local cc_h = require("tests.cc_helpers")
        local tmp = vim.fn.tempname()
        local formatter_inputs = {}
        local History = require("codecompanion._extensions.history").History
        local log = require("codecompanion._extensions.history.log")
        log.setup_logging(false)

        local hist = History.new({
            default_buf_title = "[CC] ",
            keymap = false,
            save_chat_keymap = false,
            picker = "default",
            dir_to_save = tmp,
            auto_save = false,
            auto_generate_title = true,
            title_generation_opts = {
                format_title = function(t)
                    table.insert(formatter_inputs, t)
                    return "[FMT] " .. t
                end,
            },
            summary = { create_summary_keymap = false, browse_summaries_keymap = false },
        })

        local bufnr = vim.api.nvim_create_buf(false, true)
        local fake_chat = {
            id = 9,
            bufnr = bufnr,
            opts = { save_id = "fmt_test" },
            messages = { { role = "user", content = "How does Lua GC work?" } },
            set_title = function(self, t) self.title = t end,
        }
        hist.title_generator._make_adapter_request = function(_, _, _, cb)
            cb("Lua Garbage Collection")
        end

        hist:refresh_title(fake_chat)
        vim.fn.delete(tmp, "rf")
        return {
            formatter_inputs = formatter_inputs,
            final_title = fake_chat.opts.title,
        }
    ]])
    eq({ "Lua Garbage Collection" }, res.formatter_inputs)
    eq("[FMT] Lua Garbage Collection", res.final_title)
end

T["Lifecycle & Wiring"]["plugin/codecompanion-history.lua registers lazy command shims cleanly"] = function()
    local res = child.lua([[
        dofile("plugin/codecompanion-history.lua")
        return {
            history_cmd = vim.fn.exists(":CodeCompanionHistory") == 2,
            summaries_cmd = vim.fn.exists(":CodeCompanionSummaries") == 2,
            refresh_cmd = vim.fn.exists(":CodeCompanionHistoryRefreshTitle") == 2,
        }
    ]])
    eq(true, res.history_cmd)
    eq(true, res.summaries_cmd)
    eq(true, res.refresh_cmd)
end

T["Lifecycle & Wiring"]["disables nowait on prefix-conflicting chat keymaps (gc vs gcs, gg vs ggf — Issue #72)"] = function()
    local res = child.lua([[
        local tmp = vim.fn.tempname()
        local History = require("codecompanion._extensions.history").History
        local cc_cfg = require("codecompanion.config").config
        -- Ensure codeblock `gc` starts without explicit opts
        cc_cfg.interactions.chat.keymaps.codeblock.opts = nil

        History.new({
            default_buf_title = "[CC] ",
            keymap = "gg",
            save_chat_keymap = "sc",
            picker = "default",
            dir_to_save = tmp,
            auto_save = false,
            auto_generate_title = false,
            summary = { create_summary_keymap = "gcs", browse_summaries_keymap = "ggf" },
        })

        local km = cc_cfg.interactions.chat.keymaps
        vim.fn.delete(tmp, "rf")
        return {
            gc_nowait = km.codeblock.opts and km.codeblock.opts.nowait,
            gcs_nowait = km["Generate Summary"].opts and km["Generate Summary"].opts.nowait,
            gg_nowait = km["Saved Chats"].opts and km["Saved Chats"].opts.nowait,
            ggf_nowait = km["Browse Summaries"].opts and km["Browse Summaries"].opts.nowait,
            sc_nowait = km["Save Current Chat"].opts and km["Save Current Chat"].opts.nowait,
        }
    ]])
    eq(false, res.gc_nowait)
    eq(nil, res.gcs_nowait)
    eq(false, res.gg_nowait)
    eq(nil, res.ggf_nowait)
    eq(nil, res.sc_nowait)
end

T["Lifecycle & Wiring"]["create_chat normalizes table message content for rendering while keeping lossless chat.messages (Issue #53)"] = function()
    local res = child.lua([[
        local Storage = require("codecompanion._extensions.history.storage")
        local UI = require("codecompanion._extensions.history.ui")
        local tmp = vim.fn.tempname()
        local storage = Storage.new({ dir_to_save = tmp })
        local ui = UI.new({ default_buf_title = "[CC] ", picker = "default", picker_keymaps = {} }, storage, {})

        local rendered_messages
        local chat_mod = require("codecompanion.interactions.chat")
        local orig_new = chat_mod.new
        chat_mod.new = function(args)
            rendered_messages = args.messages
            return {
                id = 53,
                bufnr = vim.api.nvim_create_buf(false, true),
                opts = {},
                messages = {},
                context_items = {},
                context = { add = function() end },
                tool_registry = { schemas = {}, in_use = {} },
            }
        end

        local chat = ui:create_chat({
            save_id = "issue_53",
            title = "Table Content Chat",
            messages = {
                { role = "user", content = { { type = "text", text = "Hello from blocks" } }, opts = { visible = true } },
                { role = "llm", content = { content = "Anthropic reply" }, opts = { visible = true } },
            },
        })

        chat_mod.new = orig_new
        vim.fn.delete(tmp, "rf")
        return {
            render_0_type = type(rendered_messages[1].content),
            render_0_val = rendered_messages[1].content,
            render_1_type = type(rendered_messages[2].content),
            render_1_val = rendered_messages[2].content,
            lossless_0_type = type(chat.messages[1].content),
            lossless_1_type = type(chat.messages[2].content),
        }
    ]])
    eq("string", res.render_0_type)
    eq("Hello from blocks", res.render_0_val)
    eq("string", res.render_1_type)
    eq("Anthropic reply", res.render_1_val)
    eq("table", res.lossless_0_type)
    eq("table", res.lossless_1_type)
end

return T
