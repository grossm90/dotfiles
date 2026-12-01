-- Tells PICO-8 code apart from ordinary Lua, so the right language server,
-- formatter and completion rules can be chosen for each file.
--
-- A buffer counts as PICO-8 code when it is a cart (.p8), or a .lua file in
-- the same folder as a cart (a module the cart pulls in with #include).

local M = {}

function M.is_cart_buffer(bufnr)
    if bufnr == nil or bufnr == 0 then
        bufnr = vim.api.nvim_get_current_buf()
    end

    -- Checked on every keystroke by the completion menu, so remember the answer.
    local cached = vim.b[bufnr].pico8_cart
    if cached ~= nil then
        return cached
    end

    local name = vim.api.nvim_buf_get_name(bufnr)
    if name == "" then
        return false
    end

    local result = false
    if name:match("%.p8$") then
        result = true
    elseif name:match("%.lua$") then
        -- Look only in the file's own folder, never in subfolders.
        pcall(function()
            for entry, kind in vim.fs.dir(vim.fs.dirname(name)) do
                if kind ~= "directory" and entry:match("%.p8$") then
                    result = true
                    break
                end
            end
        end)
    end

    vim.b[bufnr].pico8_cart = result
    return result
end

-- The folder a cart and its modules live in.
function M.cart_dir(bufnr)
    return vim.fs.dirname(vim.api.nvim_buf_get_name(bufnr))
end

-- The PICO-8 language server learns about files by scanning the folder on
-- disk. A new, never-saved file is invisible to it, so it gives no
-- suggestions there. Saving a new cart module as soon as it is created
-- avoids that.
function M.setup()
    vim.api.nvim_create_autocmd("BufNewFile", {
        pattern = "*.lua",
        group = vim.api.nvim_create_augroup("pico8_save_new_modules", { clear = true }),
        callback = function(args)
            local buf = args.buf
            vim.schedule(function()
                if not vim.api.nvim_buf_is_valid(buf) or vim.bo[buf].buftype ~= "" then
                    return
                end
                if not M.is_cart_buffer(buf) then
                    return
                end
                if vim.uv.fs_stat(vim.api.nvim_buf_get_name(buf)) then
                    return
                end
                vim.api.nvim_buf_call(buf, function()
                    vim.cmd("silent! write")
                end)
            end)
        end,
    })

    M.setup_paren_pairing()
    M.setup_watchdog()
end

-- The PICO-8 language server has a bug: a function's "(" with no ")"
-- anywhere after it in the file sends its parser into an endless loop. The
-- server then stops answering and uses a whole CPU core until it is killed.
-- Typing "function name(" at the end of a file is enough to trigger it.
-- VS Code never shows this because it closes brackets automatically.
--
-- Two safeguards follow. Remove both once the server is fixed upstream.

-- Safeguard 1: in PICO-8 code, typing "(" also inserts the ")".
function M.setup_paren_pairing()
    local function char_after_cursor()
        local col = vim.api.nvim_win_get_cursor(0)[2]
        return vim.api.nvim_get_current_line():sub(col + 1, col + 1)
    end

    local function map(buf)
        if vim.b[buf].pico8_parens or not M.is_cart_buffer(buf) then
            return
        end
        vim.b[buf].pico8_parens = true

        vim.keymap.set("i", "(", function()
            local next_char = char_after_cursor()
            -- pair only where it helps: at the end of a line, or before
            -- a space or a closing bracket
            if next_char == "" or next_char:match("[%s%)%]%},]") then
                return "()<Left>"
            end
            return "("
        end, { buffer = buf, expr = true, desc = "PICO-8: insert () as a pair" })

        vim.keymap.set("i", ")", function()
            -- type over a ")" that is already there
            if char_after_cursor() == ")" then
                return "<Right>"
            end
            return ")"
        end, { buffer = buf, expr = true, desc = "PICO-8: step over an existing )" })
    end

    vim.api.nvim_create_autocmd("FileType", {
        pattern = "lua",
        group = vim.api.nvim_create_augroup("pico8_paren_pairing", { clear = true }),
        callback = function(args)
            map(args.buf)
        end,
    })
end

-- Safeguard 2: notice a stuck server and stop it, so it cannot run the
-- CPU and battery down for hours.
function M.setup_watchdog()
    local CHECK_EVERY_MS = 10000
    local waiting_since = {} -- client id -> time the unanswered check was sent

    local function stop_stuck(client)
        waiting_since[client.id] = nil
        pcall(function()
            client:stop(true)
        end)
        vim.notify(
            "The PICO-8 language server got stuck and was stopped.\n"
                .. "Usual cause: a function's ( with no ) after it. Fix that, then run :e to restart it.",
            vim.log.levels.WARN
        )
    end

    local function check()
        for _, client in ipairs(vim.lsp.get_clients({ name = "pico8_ls" })) do
            local id = client.id
            if waiting_since[id] then
                -- the previous check was never answered
                stop_stuck(client)
            elseif client.initialized then
                local buf = next(client.attached_buffers)
                if buf and vim.api.nvim_buf_is_valid(buf) then
                    waiting_since[id] = vim.uv.now()
                    local ok = pcall(function()
                        client:request("textDocument/documentSymbol", {
                            textDocument = { uri = vim.uri_from_bufnr(buf) },
                        }, function()
                            waiting_since[id] = nil
                        end, buf)
                    end)
                    if not ok then
                        waiting_since[id] = nil
                    end
                end
            end
        end
    end

    local timer = vim.uv.new_timer()
    timer:start(CHECK_EVERY_MS, CHECK_EVERY_MS, vim.schedule_wrap(function()
        pcall(check)
    end))

    -- Never leave a server running after Neovim exits.
    vim.api.nvim_create_autocmd("VimLeavePre", {
        group = vim.api.nvim_create_augroup("pico8_stop_on_exit", { clear = true }),
        callback = function()
            for _, client in ipairs(vim.lsp.get_clients({ name = "pico8_ls" })) do
                pcall(function()
                    client:stop(true)
                end)
            end
        end,
    })

    vim.api.nvim_create_user_command("Pico8Restart", function()
        for _, client in ipairs(vim.lsp.get_clients({ name = "pico8_ls" })) do
            waiting_since[client.id] = nil
            pcall(function()
                client:stop(true)
            end)
        end
        vim.defer_fn(function()
            vim.cmd("silent! edit")
        end, 500)
    end, { desc = "Stop the PICO-8 language server and start a fresh one" })
end

return M
