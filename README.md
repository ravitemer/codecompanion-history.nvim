# CodeCompanion History Extension

<!-- panvimdoc-ignore-start -->
[![Neovim](https://img.shields.io/badge/Neovim-0.12%2B-57A143?style=flat-square&logo=neovim&logoColor=white)](https://neovim.io)
[![Lua](https://img.shields.io/badge/Lua-2C2D72?style=flat-square&logo=lua&logoColor=white)](https://www.lua.org)
[![Tests](https://github.com/ravitemer/codecompanion-history.nvim/actions/workflows/ci.yml/badge.svg)](https://github.com/ravitemer/codecompanion-history.nvim/actions)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](https://opensource.org/licenses/MIT)
[![PRs Welcome](https://img.shields.io/badge/PRs-welcome-brightgreen.svg)](./CONTRIBUTING.md)
<!-- panvimdoc-ignore-end -->

A full-featured history, session management, and long-term memory extension for [codecompanion.nvim](https://codecompanion.olimorris.dev/) (`v20+`).

<!-- panvimdoc-ignore-start -->
<p>
    <video controls muted src="https://github.com/user-attachments/assets/04a6ad1f-8351-4381-ae60-00c352a1670c"></video>
</p>
<!-- panvimdoc-ignore-end -->

> [!IMPORTANT]
> **v2.0.0 targets `codecompanion.nvim` v20+ (Neovim >= 0.12.0).**
> It uses CodeCompanion v20's `interactions.background` runner, native `chat:set_title()`, split-input `chat.prompt` restoration, live `tool_registry` re-resolution, ACP `session/load`, and pure `vim.uv` atomic file I/O (zero `plenary.nvim` dependency).
> See [CHANGELOG.md](./CHANGELOG.md) for breaking changes when upgrading from v1.

## Why Use `codecompanion-history.nvim` Alongside CodeCompanion's Built-in Sessions?

CodeCompanion v19.24+ includes basic `/save` and `/resume` commands with `vim.ui.select`. `codecompanion-history.nvim` provides the complete power-user workflow on top of CodeCompanion v20:

- **5 Rich Pickers with Cached Markdown Previews:** `telescope`, `snacks`, `fzf-lua`, `mini.pick`, and `default` (`vim.ui.select`), with mtime-validated LRU preview caching.
- **Full Management in the Picker:** Bulk delete, inline rename (syncing open chat buffers and summaries), duplicate, and a **live Project / All Chats scope toggle** (`p` / `<M-p>`).
- **Lossless v20 Persistence:** Atomic `0600` temp+rename writes via `vim.uv`, preserving messages (including PDFs, reasoning blocks, compaction state, and tool outputs), split-input UI lines, live tools/groups, exact adapter + model, tokens, `cwd`, `project_root`, and **ACP `session_id`** (resumed via `session/load` with automatic fallback).
- **Smart Title Generation & Sync:** Powered by CodeCompanion's `interactions.background` runner (works with Gemini Interactions, OpenAI Responses, Anthropic, Copilot, Ollama, etc.), synced with native `chat:set_title()`, customizable language/word-limit/prompt, periodic refresh, and ad-hoc `:CodeCompanionHistoryRefreshTitle`.
- **Retention & Filtering:** `expiration_days`, `max_chats`, `auto_save_filter`, custom `chat_filter`, and dynamic per-project `dir_to_save` functions.
- **Cross-Chat Summaries & Long-Term Memory:** Chunked markdown summarization, optional **VectorCode** semantic search via `@{chat_history}` (renamed from `@memory` to avoid colliding with CodeCompanion's built-in `@{memory}` tool), and optional zero-dependency mounting into CodeCompanion's native `@{memory}` tool via `mount_to_native_memory = true`.

## Requirements

- **Neovim >= 0.12.0**
- **[codecompanion.nvim](https://codecompanion.olimorris.dev/) >= 20.0.0**
- Optional pickers (auto-detected in order): [telescope.nvim](https://github.com/nvim-telescope/telescope.nvim), [fzf-lua](https://github.com/ibhagwan/fzf-lua), [snacks.nvim](https://github.com/folke/snacks.nvim), [mini.pick](https://github.com/echasnovski/mini.pick)
- Optional semantic memory search: [VectorCode CLI](https://github.com/Davidyz/VectorCode)

*(No `plenary.nvim` required.)*

## Installation

Using [lazy.nvim](https://github.com/folke/lazy.nvim):

```lua
{
    "olimorris/codecompanion.nvim",
    dependencies = {
        "ravitemer/codecompanion-history.nvim",
    },
    opts = {
        extensions = {
            history = {
                enabled = true,
                opts = {
                    -- Buffer title prefix for unnamed auto-saving chats
                    default_buf_title = "[CodeCompanion]  ",
                    -- Keymaps in chat buffer (set to `false` to disable any keymap)
                    keymap = "gh",
                    keymap_description = "Browse saved chats",
                    save_chat_keymap = "sc",
                    save_chat_keymap_description = "Save current chat",
                    -- Auto-save completed turns (CodeCompanionChatDone / Closed / Model)
                    auto_save = true,
                    -- Optional predicate `fun(chat): boolean` to skip auto-saving specific chats
                    auto_save_filter = nil,
                    -- Retention limits (0 to disable)
                    expiration_days = 0,
                    max_chats = 0,
                    -- Picker interface: "telescope" | "snacks" | "fzf-lua" | "mini" | "default" (auto-detected if omitted)
                    picker = "telescope",
                    picker_keymaps = {
                        rename = { n = "r", i = "<M-r>" },
                        delete = { n = "d", i = "<M-d>" },
                        duplicate = { n = "<C-y>", i = "<C-y>" },
                        toggle_scope = { n = "p", i = "<M-p>" },
                    },
                    -- Optional filter function `fun(chat_data): boolean`
                    chat_filter = nil,
                    -- Automatic title generation (reuses native chat.title if already set)
                    auto_generate_title = true,
                    title_generation_opts = {
                        adapter = nil, -- e.g. "gemini" or "openai" (defaults to current chat adapter)
                        model = nil, -- e.g. "gemini-3.8-flash" (defaults to adapter default/current model)
                        refresh_every_n_prompts = 0, -- e.g. 3 to refresh every 3rd prompt
                        max_refreshes = 3,
                        format_title = nil, -- fun(title: string): string
                        language = nil, -- e.g. "Japanese", "Spanish"
                        max_words = 5,
                        prompt = nil, -- string | fun(ctx): string
                    },
                    -- Continue last saved chat when opening CodeCompanionChat
                    continue_last_chat = false,
                    -- Delete saved chat from history when cleared with `gx`
                    delete_on_clearing_chat = false,
                    -- Storage directory (string OR `fun(): string` for per-project directories)
                    dir_to_save = vim.fn.stdpath("data") .. "/codecompanion-history",
                    enable_logging = false,
                    -- Summary options
                    summary = {
                        -- Note: CodeCompanion maps `gc` with nowait=true; rebind if you want a chat keymap
                        create_summary_keymap = "gcs",
                        browse_summaries_keymap = "gbs",
                        generation_opts = {
                            adapter = nil,
                            model = nil,
                            context_size = 90000,
                            include_references = true,
                            include_tool_outputs = true,
                            system_prompt = nil, -- string | fun(): string
                            format_summary = nil, -- fun(summary: string): string
                        },
                    },
                    -- Long-term memory & VectorCode options
                    memory = {
                        auto_create_memories_on_summary_generation = true,
                        vectorcode_exe = "vectorcode",
                        -- Renamed from "memory" in v2.0.0 to avoid colliding with CodeCompanion's built-in @{memory} tool
                        tool_name = "chat_history",
                        tool_opts = {
                            default_num = 10,
                            project_only = false, -- restrict retrieved summaries to current project_root
                        },
                        -- Mount summaries dir into CodeCompanion's built-in @{memory} tool as `/chat_summaries` (no VectorCode needed)
                        mount_to_native_memory = false,
                        notify = true,
                        index_on_startup = false,
                    },
                },
            },
        },
    },
}
```

## Commands & Keymaps

### Commands
All commands include lazy-loading shims in `plugin/codecompanion-history.lua`, so they work even if `codecompanion.nvim` is lazy-loaded:

| Command | Description |
|---|---|
| `:CodeCompanionHistory` | Open the saved chats picker |
| `:CodeCompanionSummaries` | Open the saved summaries picker |
| `:CodeCompanionHistoryRefreshTitle` | Regenerate the title for the current/last chat ad-hoc |

### Chat Buffer Keymaps
All enabled chat keymaps are also registered with CodeCompanion's Chat Command Palette (`:CodeCompanionActions`):

| Default Key | Option | Action |
|---|---|---|
| `gh` | `keymap` | Browse saved chats |
| `sc` | `save_chat_keymap` | Save current chat manually |
| `gcs` | `summary.create_summary_keymap` | Generate summary for current chat |
| `gbs` | `summary.browse_summaries_keymap` | Browse saved summaries |

Set any keymap option to `false` to disable it.

> [!TIP]
> CodeCompanion maps `gc` (`codeblock`) with `nowait = true` in the chat buffer, which can shadow `gcs`. You can rebind `summary.create_summary_keymap` (e.g. `"gC"` or `"<leader>cs"`) or trigger **Generate Summary for Current Chat** from `:CodeCompanionActions`.

### Picker Keymaps
Supported in `telescope`, `snacks`, `fzf-lua`, and `mini.pick` (the `default` `vim.ui.select` picker only supports selecting a chat):

| Default Key (Normal / Insert) | Action |
|---|---|
| `<CR>` | Open / restore selected chat (or attach summary to current chat) |
| `r` / `<M-r>` | Rename selected chat |
| `d` / `<M-d>` | Delete selected chat(s) / summary(ies) (supports multi-select) |
| `<C-y>` / `<C-y>` | Duplicate selected chat |
| `p` / `<M-p>` | Toggle picker scope between **Current Project** and **All Chats** |

## Project-Bound History & Filtering

### Dynamic Per-Project Storage Directory
Pass a function to `dir_to_save` to store histories inside each project:

```lua
dir_to_save = function()
    local root = vim.fs.root(vim.fn.getcwd(), { ".git" }) or vim.fn.getcwd()
    return vim.fs.joinpath(root, ".cc-history")
end
```

### Custom `chat_filter`
Each index entry provides `save_id`, `title`, `updated_at`, `model`, `adapter`, `message_count`, `token_estimate`, `cwd`, and `project_root`:

```lua
chat_filter = function(chat_data)
    return chat_data.cwd == vim.fn.getcwd()
end
```

## ACP Adapters (Codex, Gemini CLI, Claude Code, etc.)

- **Resuming Sessions:** `codecompanion-history.nvim` persists each ACP chat's `acp_session_id` and active ACP model (`config_options` / `_models`). When restored, it automatically calls `session/load` once connected and restores the saved model. If an agent does not support `session/load`, `_meta.sent` flags are cleared so prior messages are passed as context.
- **Title & Summary Generation:** ACP adapters do not support background HTTP requests directly. When `title_generation_opts.adapter` / `summary.generation_opts.adapter` is unset, `codecompanion-history.nvim` automatically falls back to a configured HTTP interaction adapter (`interactions.background` → `chat` → `inline` → `cmd`). In pure-ACP setups with no HTTP adapter configured, automatic title generation silently derives a clean title from the opening user message (and upgrades automatically if the ACP agent sends a native `session_info_update` title).

## Lua API

Access exports via `require("codecompanion").extensions.history`:

```lua
local history = require("codecompanion").extensions.history

history.get_location()                      -- string?: current storage base path
history.save_chat(chat?)                    -- save chat (defaults to last_chat())
history.browse_chats(filter_fn?)            -- open saved chats picker
history.get_chats(filter_fn?)               -- table<string, ChatIndexData>
history.load_chat(save_id)                  -- ChatData?
history.delete_chat(save_id)                -- boolean
history.duplicate_chat(save_id, new_title?) -- string?: new save_id
history.refresh_title(chat?)                -- regenerate title ad-hoc (defaults to last_chat())
history.generate_summary(chat?)             -- generate summary (defaults to last_chat())
history.get_summaries()                     -- table<string, SummaryIndexData>
history.load_summary(summary_id)            -- string?
history.delete_summary(summary_id)          -- boolean
```

## Events

All emitted as Neovim `User` autocmds:

| Event | Payload (`args.data`) |
|---|---|
| `CodeCompanionHistoryTitleSet` | `{ bufnr, title }` |
| `CodeCompanionHistoryTitleRenamed` | `{ bufnr, title }` |
| `CodeCompanionHistorySummarySaved` | `{ summary, path }` |
| `CodeCompanionHistorySummaryDeleted` | `{ summary_ids, paths }` |

## Architecture

- **Storage (`storage.lua` + `utils.lua`):** Pure `vim.uv` / `vim.fs` persistence in `<dir_to_save>/` (`index.json`, `chats/<save_id>.json`, `summaries_index.json`, `summaries/<summary_id>.md`). All writes use atomic sibling temp files (`0600`) + `fsync` + `fs_rename`, strict ID path-traversal validation, collision-resistant `<sec>_<pid>_<seq>` IDs, batched multi-deletes, and cross-instance mtime-validated caches.
- **Lifecycle (`init.lua`):** Saves on `CodeCompanionChatDone`, `CodeCompanionChatClosed` (skipping empty buffers), and `CodeCompanionChatModel`; syncs native titles via `CodeCompanionChatTitle` and `chat:set_title()`; cancels stale title requests on `CodeCompanionChatCleared` / `Closed`.
- **Background LLM Requests (`title_generator.lua`, `summary_generator.lua`):** Uses `codecompanion.interactions.background` so all v20 HTTP adapters (nested & legacy handlers) work seamlessly with non-streaming calls and request cancellation.
- **UI & Pickers (`ui.lua`, `pickers/*.lua`):** Restores lossless `messages` (sanitizing orphaned `tool_calls`), live `tool_registry` via `sessions.serializer.restore_tools`, `ui_lines` for both buffer and v20 split-input layouts, `cwd`, `model`, and ACP `session/load`; caches previews with a 50-entry mtime-validated LRU cache.

## Related Extensions

- [MCP Hub](https://github.com/ravitemer/mcphub.nvim)
- [VectorCode](https://github.com/Davidyz/VectorCode)

## Acknowledgements

Special thanks to:
- [Oli Morris](https://github.com/olimorris) for creating [CodeCompanion.nvim](https://codecompanion.olimorris.dev)
- [David](https://github.com/Davidyz) for [VectorCode](https://github.com/Davidyz/VectorCode) and the semantic summary search integration
- Community contributors whose PRs, issues, and ideas shaped v2.0.0 (`@cenk1cenk2`, `@nick-galluzzo`, `@unclenull`, `@xhebox`, `@mrjones2014`, `@powerman`, `@euri10`, `@Bastes`, `@bsolar17`, `@dtrckd`, `@madsamjp`, `@gsalbuquerque-orb`, `@csy19960309`, `@shun095`, `@DBL2017`, `@fleesk`, `@Producerey`, `@dyamon`, `@amadeus`, `@PascalKont`).

## License

MIT
