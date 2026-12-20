# Changelog

All notable changes to `codecompanion-history.nvim` are documented in this file.

## [2.0.1] - 2026-12-20

### Fixed
- Fixed a crash during summary generation and a bug that returned a Lua table instead of text during title generation when a provider returned an HTTP error such as 429. Both now report the provider's message when available, without including response headers. Thanks to [@Andy-Zi](https://github.com/Andy-Zi) for [#82](https://github.com/ravitemer/codecompanion-history.nvim/pull/82).

## [2.0.0] - 2026-12-17

### Breaking Changes
- **Requires `codecompanion.nvim` >= v20.0.0 and Neovim >= 0.12.0** (matching CodeCompanion v20's minimum Neovim version).
- **Renamed VectorCode search tool from `memory` to `chat_history`** (configurable via `opts.memory.tool_name`) to avoid colliding with CodeCompanion's built-in `@{memory}` tool (Discussion #65).
- Removed dead internal methods (`UI:update_last_saved`, `UI:_change_model`, `utils.format_time`, `utils.remove_duplicates`).

### Added
- **CodeCompanion v20 Native Integration:**
  - Migrated title and summary generation to `codecompanion.interactions.background` (supports all v20 nested HTTP adapters: Gemini Interactions, OpenAI Responses, DeepSeek, Kimi, n8n, plus all legacy HTTP adapters).
  - Syncs titles bidirectionally with CodeCompanion's native `chat:set_title()` and `CodeCompanionChatTitle` event (reusing native titles instead of making duplicate LLM calls, #76).
  - Full support for v20 split-input chat layout (`display.chat.input.layout = "split"`) via `chat.prompt:get_session_lines()` / `restore_lines()`.
  - Re-resolves live tool schemas via `sessions.serializer.restore_tools()` instead of restoring function-stripped JSON schemas.
  - Registers chat keymaps with CodeCompanion's Chat Command Palette (`:CodeCompanionActions`).
  - Opt-in `memory.mount_to_native_memory = true` mounts `<dir_to_save>/summaries` directly into CodeCompanion's built-in `@{memory}` tool whitelist as `/chat_summaries` (no VectorCode required).
- **ACP Session & Model Persistence:**
  - Saves and resumes `acp_session_id` via ACP `session/load`, restores ACP models via v20 `config_options` (and legacy `_models`), and clears `_meta.sent` as a context fallback for agents without `loadSession` (#63, #73, #74, #75).
  - Cleanly disconnects booting ACP connections on `continue_last_chat` (#78).
  - Automatically resolves a configured HTTP fallback adapter (`interactions.background` → `chat` → `inline` → `cmd`) for ACP title and summary generation, silently deriving a first-message fallback title in pure-ACP setups and deduplicating repeated title error warnings.
- **Pickers & Navigation:**
  - Added `mini.pick` picker adapter (`picker = "mini"`) for full 5-picker parity with CodeCompanion.
  - Added live **Project / All Chats** scope toggle (`p` / `<M-p>`, `picker_keymaps.toggle_scope`) across Telescope, Snacks, fzf-lua, and `mini.pick`.
  - Added mtime-validated 50-entry LRU preview cache in `ui.lua`.
- **Title, Retention & Storage Features:**
  - Ad-hoc title refresh via `:CodeCompanionHistoryRefreshTitle` and `exports.refresh_title(chat)` (#64).
  - Configurable `title_generation_opts.language`, `max_words`, and custom `prompt` (`string | fun(ctx): string`) (#70).
  - `opts.max_chats` retention limit (#54), `opts.auto_save_filter` predicate (#49), and dynamic `opts.dir_to_save` function support (#58).
  - Lazy command shims in `plugin/codecompanion-history.lua` so `:CodeCompanionHistory` works when `codecompanion.nvim` is lazy-loaded (#71).
  - VectorCode `tool_opts.project_only` filtering (#51) and automatic reindexing on `CodeCompanionHistorySummaryDeleted` (Discussion #66).
- **Zero `plenary.nvim` Dependency:** All file I/O migrated to pure `vim.uv` / `vim.fs`.

### Fixed & Hardened
- **Atomic writes & permissions:** Writes use unique sibling temp files (`0600`) + `fsync` + `vim.uv.fs_rename`, preserving `{}` via `vim.empty_dict()` when empty and never wiping `summaries_index.json` on read/parse errors.
- **Security:** Enforced strict ID path-traversal validation (`utils.is_valid_id`) across every storage method, added `--` terminator before LLM-controlled keywords in VectorCode CLI queries, and made `remove_functions` cycle-safe.
- **Reliability & Bug Fixes:**
  - Fixed `handlers.chat_output` nil crash on v20 HTTP adapters.
  - Fixed table `msg.content` crashes (Anthropic / multimodal) and multibyte UTF-8 truncation corruption.
  - Filtered v20 `msg._meta.tag` (rules, files, images, PDFs), `msg.context.id`, and hidden messages from title generation (#57, #79) and omitted raw base64 payloads from summary prompts.
  - Switched auto-save to `CodeCompanionChatDone` / `Closed` / `Model` and stripped dangling unmatched `tool_calls` on restore (#43).
  - Updated `vectorcode.lua` to v20 tool `cmds(self, args, { output_cb })` and `output.{success,error}(self, data, { cmd, tools })` + `add_tool_output(self, { content })` signatures, respected `default_num`, fixed `opts.memory` merge order before `has_vectorcode()`, and scheduled async error logs.
  - Fixed `_change_adapter` for nested `config.adapters.http` / `acp`, preserved `cwd` on restore, normalized non-string table message content during chat buffer rendering (#53), disabled `nowait` on prefix-conflicting chat keymaps so layered bindings like `gcs` alongside built-in `gc` work (#72), prevented `format_title` from running on `"Deciding title..."` / `"Refreshing title..."` / `nil`, fixed `<Esc>` cancel in duplicate prompt, fixed `false` summary keymap disabling, fixed `generate_summary()` no-arg fallback, fixed `DefaultPicker:new` shared-class mutation, fixed Telescope/Snacks/fzf-lua picker edge cases, and fixed `log.lua` pre-setup recursion overflow.
- **Testing & CI:** Expanded MiniTest suite from 82 to 106 tests covering v20 compat, storage hardening, UI/restore, lifecycle, VectorCode, and all 5 pickers; updated CI matrix to Neovim `v0.12.0`, `stable`, and `nightly`.
