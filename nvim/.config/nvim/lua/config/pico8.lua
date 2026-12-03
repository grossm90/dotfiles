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

-- Looks for what sets off the server bug: a function whose "(" has no ")"
-- anywhere after it. Returns the line number, or nil. It reads the raw text,
-- so a ")" in a later comment or string can hide a real case, and a
-- "function f(" inside a comment can be reported by mistake.
function M.unclosed_function_paren(bufnr)
    local text = table.concat(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false), "\n")
    local last_paren
    local from = 1
    while true do
        local _, paren = text:find("%f[%w_]function%f[^%w_][%s%w_%.:]*%(", from)
        if not paren then
            break
        end
        last_paren = paren
        from = paren + 1
    end
    -- If any function's ( is unclosed, the last one's is too.
    if last_paren and not text:find(")", last_paren + 1, true) then
        local _, newlines = text:sub(1, last_paren):gsub("\n", "")
        return newlines + 1
    end
    return nil
end

-- Every open buffer that is PICO-8 code.
local function cart_buffers()
    local bufs = {}
    for _, buf in ipairs(vim.api.nvim_list_bufs()) do
        if vim.api.nvim_buf_is_loaded(buf) and vim.bo[buf].buftype == "" and M.is_cart_buffer(buf) then
            table.insert(bufs, buf)
        end
    end
    return bufs
end

-- "player.lua, line 12" for the first open PICO-8 buffer with the trigger.
local function find_trigger()
    for _, buf in ipairs(cart_buffers()) do
        local line = M.unclosed_function_paren(buf)
        if line then
            return vim.fn.fnamemodify(vim.api.nvim_buf_get_name(buf), ":t") .. ", line " .. line
        end
    end
    return nil
end

-- Starts the PICO-8 server for every open PICO-8 buffer. It runs only
-- Neovim's own "attach the enabled servers" step, so unlike :e it works on a
-- file with unsaved changes. Returns how many buffers still need a save
-- (only on an older Neovim where that step cannot be called directly).
local function start_servers()
    local need_save = 0
    for _, buf in ipairs(cart_buffers()) do
        local ok = pcall(vim.api.nvim_exec_autocmds, "FileType", {
            group = "nvim.lsp.enable",
            buffer = buf,
        })
        if not ok then
            if vim.bo[buf].modified then
                need_save = need_save + 1
            else
                vim.api.nvim_buf_call(buf, function()
                    vim.cmd("edit")
                end)
            end
        end
    end
    return need_save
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
        local where = find_trigger()
        local cause = where and ("Likely cause: the function at " .. where .. " has a ( with no ) after it.")
            or "Usual cause: a function's ( with no ) after it."
        vim.notify(
            "The PICO-8 language server got stuck and was stopped.\n"
                .. cause
                .. "\nFix that, then run :Pico8Restart.",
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

    -- :Pico8Restart   stop the server if running, then start a fresh one
    -- :Pico8Restart!  the same, even if an unclosed ( would hang it again
    vim.api.nvim_create_user_command("Pico8Restart", function(opts)
        if not opts.bang then
            local where = find_trigger()
            if where then
                vim.notify(
                    "Not restarting: the function at " .. where .. " has a ( with no ) after it,\n"
                        .. "so the server would get stuck again. Fix it, or use :Pico8Restart! to start anyway.",
                    vim.log.levels.WARN
                )
                return
            end
        end

        for _, client in ipairs(vim.lsp.get_clients({ name = "pico8_ls" })) do
            waiting_since[client.id] = nil
            pcall(function()
                client:stop(true)
            end)
        end

        -- Wait (up to 2 s) for the old server to exit, then start a new one.
        local give_up_at = vim.uv.now() + 2000
        local function start_when_clear()
            if #vim.lsp.get_clients({ name = "pico8_ls" }) > 0 and vim.uv.now() < give_up_at then
                vim.defer_fn(start_when_clear, 100)
                return
            end
            local need_save = start_servers()
            if need_save > 0 then
                vim.notify("Save the file (:w), then run :Pico8Restart again.", vim.log.levels.WARN)
            elseif #cart_buffers() == 0 then
                vim.notify("No PICO-8 file is open, so there is nothing to start.", vim.log.levels.INFO)
            else
                vim.notify("PICO-8 language server restarted.", vim.log.levels.INFO)
            end
        end
        vim.defer_fn(start_when_clear, 100)
    end, { bang = true, desc = "Stop the PICO-8 language server and start a fresh one" })
end

return M
