-- Lazy user-command shims so `:CodeCompanionHistory`, `:CodeCompanionSummaries`, and
-- `:CodeCompanionHistoryRefreshTitle` work even when `codecompanion.nvim` is lazy-loaded (Issue #71).
-- Once the history extension initializes, `History:_create_commands()` replaces these with direct commands.

local function ensure_loaded(action_fn)
    local ok, cc = pcall(require, "codecompanion")
    if not ok or not cc then
        vim.notify("codecompanion.nvim is not installed or failed to load", vim.log.levels.ERROR)
        return
    end
    local hist = cc.extensions and cc.extensions.history
    if not hist then
        vim.notify(
            "codecompanion-history extension is not enabled. Enable `extensions.history` in `codecompanion.setup()`.",
            vim.log.levels.WARN
        )
        return
    end
    action_fn(hist)
end

if vim.fn.exists(":CodeCompanionHistory") ~= 2 then
    vim.api.nvim_create_user_command("CodeCompanionHistory", function()
        ensure_loaded(function(hist)
            hist.browse_chats()
        end)
    end, { desc = "Open saved chats" })
end

if vim.fn.exists(":CodeCompanionSummaries") ~= 2 then
    vim.api.nvim_create_user_command("CodeCompanionSummaries", function()
        ensure_loaded(function()
            local ok, mod = pcall(require, "codecompanion._extensions.history")
            if ok and mod and mod._open_summaries then
                mod._open_summaries()
            end
        end)
    end, { desc = "Open saved summaries" })
end

if vim.fn.exists(":CodeCompanionHistoryRefreshTitle") ~= 2 then
    vim.api.nvim_create_user_command("CodeCompanionHistoryRefreshTitle", function()
        ensure_loaded(function(hist)
            if hist.refresh_title then
                hist.refresh_title()
            end
        end)
    end, { desc = "Regenerate title for the current chat" })
end
