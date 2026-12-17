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
-- Utils & Security
-- =============================================================================
T["Utils & Security"] = new_set()

T["Utils & Security"]["extract_text_content handles string, nil, anthropic table, and content blocks"] = function()
    local res = child.lua([[
        local utils = require("codecompanion._extensions.history.utils")
        return {
            str = utils.extract_text_content("hello"),
            nil_val = utils.extract_text_content(nil),
            anthropic = utils.extract_text_content({ content = "tool result text" }),
            text_obj = utils.extract_text_content({ text = "block text" }),
            blocks = utils.extract_text_content({
                { type = "text", text = "line 1" },
                { type = "image", source = { data = "base64..." } },
                { type = "text", text = "line 2" },
            }),
        }
    ]])
    eq("hello", res.str)
    eq("", res.nil_val)
    eq("tool result text", res.anthropic)
    eq("block text", res.text_obj)
    eq("line 1\nline 2", res.blocks)
end

T["Utils & Security"]["truncate_utf8 never splits multibyte characters"] = function()
    local res = child.lua([[
        local utils = require("codecompanion._extensions.history.utils")
        local jp = "日本語テスト文字列"
        local truncated = utils.truncate_utf8(jp, 4, "...")
        local ok = pcall(vim.json.encode, { text = truncated })
        return { truncated = truncated, json_ok = ok }
    ]])
    eq("日本語テ...", res.truncated)
    eq(true, res.json_ok)
end

T["Utils & Security"]["is_valid_id rejects path traversal, null bytes, and control chars"] = function()
    local res = child.lua([[
        local utils = require("codecompanion._extensions.history.utils")
        local bad = { "", ".", "..", "../etc/passwd", "a/b", "a\\b", "x\0y", "a\nb", 123, nil }
        local bad_accepted = 0
        for _, id in ipairs(bad) do
            if utils.is_valid_id(id) then bad_accepted = bad_accepted + 1 end
        end
        return {
            bad_accepted = bad_accepted,
            good_1 = utils.is_valid_id("1746450515_1234_1"),
            good_2 = utils.is_valid_id("chat-abc.1"),
        }
    ]])
    eq(0, res.bad_accepted)
    eq(true, res.good_1)
    eq(true, res.good_2)
end

T["Utils & Security"]["remove_functions handles cycles, userdata, and empty_dict"] = function()
    local res = child.lua([[
        local utils = require("codecompanion._extensions.history.utils")
        local cyc = { ok = "yes", fn = function() end, dict = vim.empty_dict() }
        cyc.loop = cyc
        local clean = utils.remove_functions(cyc)
        local encoded = vim.json.encode(clean)
        return {
            ok_val = clean.ok,
            fn_nil = clean.fn == nil,
            loop_nil = clean.loop == nil,
            dict_is_object = encoded:find('"dict":{}', 1, true) ~= nil,
        }
    ]])
    eq("yes", res.ok_val)
    eq(true, res.fn_nil)
    eq(true, res.loop_nil)
    eq(true, res.dict_is_object)
end

T["Utils & Security"]["generate_save_id produces unique IDs within the same second"] = function()
    local res = child.lua([[
        local utils = require("codecompanion._extensions.history.utils")
        local a, b, c = utils.generate_save_id(), utils.generate_save_id(), utils.generate_save_id()
        return {
            all_unique = (a ~= b) and (b ~= c) and (a ~= c),
            all_valid = utils.is_valid_id(a) and utils.is_valid_id(b) and utils.is_valid_id(c),
        }
    ]])
    eq(true, res.all_unique)
    eq(true, res.all_valid)
end

-- =============================================================================
-- Hardened Storage (Atomic I/O, Zero Plenary, Retention, Dynamic Dir, ACP)
-- =============================================================================
T["Hardened Storage"] = new_set()

T["Hardened Storage"]["operates with zero plenary.path dependency and writes 0600 files atomically"] = function()
    local res = child.lua([[
        package.loaded["plenary.path"] = nil
        package.preload["plenary.path"] = function()
            error("plenary.path should not be required")
        end

        local utils = require("codecompanion._extensions.history.utils")
        local Storage = require("codecompanion._extensions.history.storage")
        local tmp = vim.fn.tempname()
        local s = Storage.new({ dir_to_save = tmp })

        s:save_chat({
            opts = { save_id = "atomic_1", title = "Atomic Chat" },
            messages = { { role = "user", content = { content = "table msg" } } },
            settings = { model = "gemini-4-neon" },
            adapter = { name = "gemini", type = "http" },
        })

        local st = vim.uv.fs_stat(s:get_chat_path("atomic_1"))
        local perms = bit.band(st.mode, tonumber("777", 8))
        local tmp_leftovers = vim.fn.glob(s.chats_dir .. "/*.tmp", false, true)
        local loaded = s:load_chat("atomic_1")

        vim.fn.delete(tmp, "rf")
        return {
            loaded_title = loaded and loaded.title,
            perms_0600 = perms == tonumber("600", 8),
            no_leftovers = #tmp_leftovers == 0,
        }
    ]])
    eq("Atomic Chat", res.loaded_title)
    eq(true, res.perms_0600)
    eq(true, res.no_leftovers)
end

T["Hardened Storage"]["enforces max_chats, preserves {} on empty index, and protects corrupt summaries_index"] = function()
    local res = child.lua([[
        local utils = require("codecompanion._extensions.history.utils")
        local Storage = require("codecompanion._extensions.history.storage")
        local tmp = vim.fn.tempname()
        local s = Storage.new({ dir_to_save = tmp, max_chats = 2 })
        local now = os.time()

        for i, ts in ipairs({ now - 300, now - 200, now - 100 }) do
            local d = { save_id = "c" .. i, title = "C" .. i, updated_at = ts, messages = {} }
            s:_save_chat_to_file(d)
            s:_update_index_entry(d)
        end
        s:enforce_max_chats()
        local after_prune = s:get_chats()

        -- Delete remaining chats in one batch -> index must remain `{}`
        local del_count = s:delete_chats({ "c2", "c3" })
        local empty_raw = utils.read_file(s.index_path).data

        -- Save summary + rename chat -> summary title synced
        s:_save_chat_to_file({ save_id = "s1", title = "Old", updated_at = now, messages = {} })
        s:_update_index_entry({ save_id = "s1", title = "Old", updated_at = now, messages = {} })
        s:save_summary({ summary_id = "s1", chat_id = "s1", chat_title = "Old", generated_at = now, content = "# S1" })
        s:rename_chat("s1", "New Title")
        local synced_sum_title = s:get_summaries().s1.chat_title

        -- Corrupt summaries_index.json -> _update_summaries_index must NOT overwrite
        utils.write_file(s.summaries_index_path, "{broken")
        local bad_upd = s:_update_summaries_index({
            summary_id = "s2",
            chat_id = "s2",
            chat_title = "T2",
            generated_at = now,
        })
        local still_intact = utils.read_file(s.summaries_index_path).data == "{broken"

        vim.fn.delete(tmp, "rf")
        return {
            kept_count = vim.tbl_count(after_prune),
            oldest_pruned = after_prune.c1 == nil,
            del_count = del_count,
            empty_raw = empty_raw,
            synced_sum_title = synced_sum_title,
            bad_upd_ok = bad_upd.ok,
            still_intact = still_intact,
        }
    ]])
    eq(2, res.kept_count)
    eq(true, res.oldest_pruned)
    eq(2, res.del_count)
    eq("{}", res.empty_raw)
    eq("New Title", res.synced_sum_title)
    eq(false, res.bad_upd_ok)
    eq(true, res.still_intact)
end

T["Hardened Storage"]["supports dynamic dir_to_save function, ACP session/model, and duplicate clearing acp_session_id"] = function()
    local res = child.lua([[
        local Storage = require("codecompanion._extensions.history.storage")
        local tmp = vim.fn.tempname()
        local active = tmp .. "/p1"
        local s = Storage.new({
            dir_to_save = function() return active end,
        })

        s:save_chat({
            opts = { save_id = "acp1", title = "ACP Chat" },
            adapter = { name = "codex", type = "acp" },
            acp_connection = {
                session_id = "sess_xyz",
                get_config_options = function()
                    return { { id = "m", category = "model", type = "select", currentValue = "gpt-5.4-codex" } }
                end,
            },
            messages = { { role = "user", content = "hi" } },
        })
        local loaded = s:load_chat("acp1")
        local dup_id = s:duplicate_chat("acp1", "ACP Copy")
        local dup = s:load_chat(dup_id)

        -- Switch project dir dynamically
        active = tmp .. "/p2"
        local loc2 = s:get_location()
        local p2_empty = vim.tbl_isempty(s:get_chats())

        vim.fn.delete(tmp, "rf")
        return {
            session_id = loaded and loaded.acp_session_id,
            model = loaded and loaded.model,
            dup_cleared_session = dup ~= nil and dup.acp_session_id == nil,
            loc2_matches = loc2 == (tmp .. "/p2"),
            p2_empty = p2_empty,
        }
    ]])
    eq("sess_xyz", res.session_id)
    eq("gpt-5.4-codex", res.model)
    eq(true, res.dup_cleared_session)
    eq(true, res.loc2_matches)
    eq(true, res.p2_empty)
end

-- =============================================================================
-- Title & Summary Generators (v20 Background API, Filtering, Custom Prompts)
-- =============================================================================
T["Title & Summary v20"] = new_set()

T["Title & Summary v20"]["title generator filters _meta.tag, context.id, invisible, and table content"] = function()
    local res = child.lua([[
        local TG = require("codecompanion._extensions.history.title_generator")
        local tg = TG.new({
            auto_generate_title = true,
            title_generation_opts = { language = "Spanish", max_words = 4 },
        })
        local captured
        tg._make_adapter_request = function(_, _, prompt, cb)
            captured = prompt
            cb("Configuracion de Neovim")
        end

        local chat = {
            opts = {},
            messages = {
                { role = "user", content = "CLAUDE.md rules content", _meta = { tag = "rules" } },
                { role = "user", content = "Attached file content", context = { id = "<file>foo.lua</file>" } },
                { role = "user", content = "Hidden context", opts = { visible = false } },
                { role = "user", content = { { type = "text", text = "How to configure Neovim LSP?" } } },
            },
        }

        local final_title
        tg:generate(chat, function(t)
            if t ~= "Deciding title..." then final_title = t end
        end)

        return {
            final_title = final_title,
            has_rules = captured:find("CLAUDE.md", 1, true) ~= nil,
            has_attached = captured:find("Attached file", 1, true) ~= nil,
            has_hidden = captured:find("Hidden context", 1, true) ~= nil,
            has_real = captured:find("configure Neovim LSP", 1, true) ~= nil,
            has_lang = captured:find("Write the title in Spanish", 1, true) ~= nil,
            has_words = captured:find("max 4 words", 1, true) ~= nil,
        }
    ]])
    eq("Configuracion de Neovim", res.final_title)
    eq(false, res.has_rules)
    eq(false, res.has_attached)
    eq(false, res.has_hidden)
    eq(true, res.has_real)
    eq(true, res.has_lang)
    eq(true, res.has_words)
end

T["Title & Summary v20"]["title generator reuses native chat.title and supports force=true refresh"] = function()
    local res = child.lua([[
        local TG = require("codecompanion._extensions.history.title_generator")
        local tg = TG.new({ auto_generate_title = true, title_generation_opts = {} })
        local called = 0
        tg._make_adapter_request = function(_, _, _, cb)
            called = called + 1
            cb("Refreshed Native Title")
        end

        local chat = {
            title = "Native CC Title",
            opts = {},
            messages = { { role = "user", content = "Hello" } },
        }
        local should_auto = tg:should_generate(chat)

        local tg_disabled = TG.new({ auto_generate_title = false, title_generation_opts = {} })
        tg_disabled._make_adapter_request = tg._make_adapter_request
        local forced_title
        tg_disabled:generate(chat, function(t)
            if t ~= "Deciding title..." and t ~= "Refreshing title..." then forced_title = t end
        end, true, { force = true })

        return { should_auto = should_auto, called = called, forced_title = forced_title }
    ]])
    eq(false, res.should_auto)
    eq(1, res.called)
    eq("Refreshed Native Title", res.forced_title)
end

T["Title & Summary v20"]["title generator uses CodeCompanion v20 Background API cleanly"] = function()
    local res = child.lua([[
        local bg_calls = {}
        package.loaded["codecompanion.interactions.background"] = {
            new = function(args)
                bg_calls.init = args
                return {
                    ask = function(_, messages, opts)
                        bg_calls.messages = messages
                        opts.on_done({ status = "success", output = { content = '"Clean V20 Title"' } })
                        return { cancel = function() bg_calls.cancelled = true end }
                    end,
                }
            end,
        }

        local TG = require("codecompanion._extensions.history.title_generator")
        local tg = TG.new({ auto_generate_title = true, title_generation_opts = {} })
        local chat = {
            opts = {},
            adapter = { name = "gemini", type = "http" },
            settings = { model = "gemini-4-neon" },
            messages = { { role = "user", content = "Explain async await" } },
        }
        local got
        local handle = tg:generate(chat, function(t)
            if t ~= "Deciding title..." then got = t end
        end)
        handle:cancel()

        return {
            title = got,
            adapter_name = bg_calls.init and bg_calls.init.adapter.name,
            cancelled = bg_calls.cancelled == true,
        }
    ]])
    eq("Clean V20 Title", res.title)
    eq("gemini", res.adapter_name)
    eq(true, res.cancelled)
end

T["Title & Summary v20"]["summary generator formats v20 tools/context and omits raw base64 images"] = function()
    local res = child.lua([[
        local SG = require("codecompanion._extensions.history.summary_generator")
        local sg = SG.new({
            summary = { generation_opts = { include_references = true, include_tool_outputs = true } },
        })
        local img = sg:_format_message_for_summary({
            role = "user",
            content = "iVBORw0KGgoAAAANSUhEUgAAAAUA",
            _meta = { tag = "image" },
            opts = { visible = false },
        })
        local ctx = sg:_format_message_for_summary({
            role = "user",
            content = "local x = 1",
            context = { id = "<file>a.lua</file>" },
            opts = { visible = false },
        })
        local llm_tools = sg:_format_message_for_summary({
            role = "llm",
            content = "Reading file",
            tools = { calls = { { ["function"] = { name = "read_file" } } } },
            opts = { visible = true },
        })
        local tool_out = sg:_format_message_for_summary({
            role = "tool",
            content = { content = "file contents here" },
            tools = { call_id = "call_1", name = "read_file" },
        })
        return { img = img, ctx = ctx, llm_tools = llm_tools, tool_out = tool_out }
    ]])
    eq("Context: [Image content omitted]", res.img)
    eq("Context: <file>a.lua</file>\nlocal x = 1", res.ctx)
    eq("Assistant: Reading file [Called tools: read_file]", res.llm_tools)
    eq("Tool Result: file contents here", res.tool_out)
end

return T
