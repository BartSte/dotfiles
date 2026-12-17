local M = {}
local flash = require("helpers.selection_flash")

local FIELD_SEPARATOR = string.char(31)
local PANE_FORMAT = table.concat({
    "#{session_name}",
    "#{window_index}",
    "#{pane_index}",
    "#{pane_current_path}",
    "#{pane_title}",
    "#{pane_current_command}",
    "#{session_path}",
    "#{window_name}",
}, FIELD_SEPARATOR)

---@class CodexPane
---@field session string
---@field window string
---@field index string
---@field path string
---@field title string
---@field session_path string
---@field window_name string
---@field target string

local function notify(message, level)
    vim.notify(message, level, { title = "CodexSend" })
end

local function process_error(prefix, result)
    local detail = vim.trim(result.stderr or "")
    if detail == "" then
        detail = vim.trim(result.stdout or "")
    end
    if detail == "" then
        detail = "exit code " .. result.code
    end
    return prefix .. ": " .. detail
end

local function run(argv, on_exit)
    local ok, process = pcall(vim.system, argv, { text = true }, function(result)
        vim.schedule(function()
            on_exit(result)
        end)
    end)
    if not ok then
        notify("Could not start " .. argv[1] .. ": " .. tostring(process), vim.log.levels.ERROR)
        return false
    end
    return true
end

local function parse_panes(stdout)
    local panes = {}
    for _, line in ipairs(vim.split(stdout, "\n", { plain = true, trimempty = true })) do
        local fields = vim.split(line, FIELD_SEPARATOR, { plain = true })
        if #fields == 8 and fields[6] == "codex" then
            local pane = {
                session = fields[1],
                window = fields[2],
                index = fields[3],
                path = fields[4],
                title = fields[5],
                session_path = fields[7],
                window_name = fields[8],
                target = string.format("%s:%s.%s", fields[1], fields[2], fields[3]),
            }
            table.insert(panes, pane)
        end
    end
    return panes
end

local function send_to_pane(payload, pane, options)
    local config
    if options.directory then
        -- Keep this handoff literal even if the pane exits to a shell before delivery.
        config = vim.fn.tempname()
        vim.fn.writefile({ vim.json.encode({ reset = false, actions = { { regex = "^codex$", paste = "{0}" } } }) }, config)
        vim.fn.setfperm(config, "rw-------")
    end
    local argv = {
        "key2pane",
        "--session",
        pane.session,
        "--window",
        pane.window,
        "--index",
        pane.index,
    }
    if config then vim.list_extend(argv, { "--config", config, "--noreset" }) end
    vim.list_extend(argv, { "--", payload })
    local started = run(argv, function(result)
        if config then vim.fn.delete(config) end
        if result.code ~= 0 then
            notify(process_error("key2pane failed", result), vim.log.levels.ERROR)
            return
        end
        if options.on_success then options.on_success() end
        if options.focus then
            run({ "tmux", "select-window", "-t", pane.session .. ":" .. pane.window }, function(window_result)
                if window_result.code ~= 0 then
                    notify(process_error("Cannot focus Codex window", window_result), vim.log.levels.ERROR)
                    return
                end
                run({ "tmux", "select-pane", "-t", pane.target }, function(pane_result)
                    if pane_result.code ~= 0 then
                        notify(process_error("Cannot focus Codex pane", pane_result), vim.log.levels.ERROR)
                    end
                end)
            end)
        end
    end)
    if not started and config then vim.fn.delete(config) end
end

local function select_pane(payload, panes, options)
    if #panes == 0 then
        notify("No Codex pane exists in the current tmux session.", vim.log.levels.WARN)
        return
    end

    if #panes == 1 then
        send_to_pane(payload, panes[1], options)
        return
    end

    local panes_per_window = {}
    for _, pane in ipairs(panes) do
        panes_per_window[pane.window] = (panes_per_window[pane.window] or 0) + 1
    end

    local choices, lines = {}, {}
    for _, pane in ipairs(panes) do
        local number = pane.window
        if panes_per_window[pane.window] > 1 then
            number = number .. "." .. pane.index
        end
        choices[number] = pane
        local title = pane.title ~= "" and pane.title or "(no title)"
        local path = pane.path ~= "" and pane.path or "(no directory)"
        lines[#lines + 1] = string.format("%s  %s  %s", number, path, title)
    end
    lines[#lines + 1] = "Send to Codex window or pane: "

    vim.ui.input({ prompt = table.concat(lines, "\n") }, function(input)
        input = vim.trim(input or "")
        if input == "" then
            notify("Codex pane selection canceled.", vim.log.levels.INFO)
            return
        end
        local pane = choices[input]
        if pane == nil then
            notify("Select a window or pane number from the list.", vim.log.levels.WARN)
            return
        end
        send_to_pane(payload, pane, options)
    end)
end

---Send text to a Codex pane, optionally in a specific worktree's session.
---@param payload string The text to send.
---@param options? table Worktree directory, focus flag, startup wait_ms, and on_success callback.
M.send = function(payload, options)
    options = options or {}
    if vim.fn.executable("tmux") ~= 1 then
        notify("The tmux executable is not available.", vim.log.levels.ERROR)
        return
    end
    if vim.fn.executable("key2pane") ~= 1 then
        notify("The key2pane executable is not available.", vim.log.levels.ERROR)
        return
    end

    local current_pane = vim.env.TMUX_PANE
    if current_pane == nil or current_pane == "" then
        notify("Neovim is not running in a tmux pane.", vim.log.levels.ERROR)
        return
    end

    local argv = { "tmux", "list-panes" }
    if options.directory then
        vim.list_extend(argv, { "-a" })
    else
        vim.list_extend(argv, { "-s", "-t", current_pane })
    end
    vim.list_extend(argv, { "-F", PANE_FORMAT })
    local function normalized(path)
        return vim.uv.fs_realpath(path) or vim.fs.normalize(path)
    end
    local directory = options.directory and normalized(options.directory)
    local deadline = vim.uv.hrtime() + (options.wait_ms or 0) * 1000000
    local function search()
        run(argv, function(result)
            if result.code ~= 0 then
                notify(process_error("tmux pane search failed", result), vim.log.levels.ERROR)
                return
            end
            local panes = parse_panes(result.stdout or "")
            if not directory then
                select_pane(payload, panes, options)
                return
            end
            panes = vim.tbl_filter(function(pane)
                local path = normalized(pane.path)
                return normalized(pane.session_path) == directory
                    and (path == directory or path:sub(1, #directory + 1) == directory .. "/")
            end, panes)
            if #panes == 0 and vim.uv.hrtime() < deadline then
                vim.defer_fn(search, 150)
            elseif #panes == 0 then
                notify("No Codex pane started in the PR worktree. Use C in the queue to copy the brief.", vim.log.levels.WARN)
            else
                if #panes > 1 then
                    local dedicated = vim.tbl_filter(function(pane) return pane.window_name == "codex" end, panes)
                    if #dedicated == 1 then panes = dedicated end
                end
                if #panes ~= 1 then
                    notify("Multiple Codex panes match the PR worktree. Use CodexSend in the intended session.", vim.log.levels.WARN)
                    return
                end
                send_to_pane(payload, panes[1], options)
            end
        end)
    end
    search()
end

---Format complete lines as a Markdown fenced block.
---@param lines string[] The lines to format.
---@param filetype string The Neovim filetype for the fence label.
---@return string fenced_text The formatted text.
M.fenced = function(lines, filetype)
    return string.format("```%s\n%s\n```", filetype, table.concat(lines, "\n"))
end

---Send the current buffer path.
M.send_path = function()
    local name = vim.api.nvim_buf_get_name(0)
    if name == "" then
        notify("The current buffer does not have a file name.", vim.log.levels.ERROR)
        return
    end
    M.send(vim.fs.normalize(vim.fn.fnamemodify(name, ":p")))
end

local function send_snippet(lines, region, selection_type)
    local buffer = vim.api.nvim_get_current_buf()
    local changedtick = vim.api.nvim_buf_get_changedtick(buffer)
    local first_pos, last_pos = region[1][1], region[#region][2]
    local name = vim.api.nvim_buf_get_name(buffer)
    if name == "" then
        name = "[unnamed buffer]"
    end

    local first, last = tostring(first_pos[2]), tostring(last_pos[2])
    if selection_type == "v" then
        first = first .. ":" .. math.max(1, first_pos[3])
        last = last .. ":" .. math.max(1, last_pos[3])
    end
    local location = first == last and first or first .. "-" .. last
    local unsaved = vim.bo.modified and " (unsaved edits)" or ""
    local payload = string.format("Source: %s:%s%s\n\n%s\n", name, location, unsaved, M.fenced(lines, vim.bo.filetype))
    M.send(payload, { on_success = function()
        if vim.api.nvim_buf_is_loaded(buffer) and vim.api.nvim_buf_get_changedtick(buffer) == changedtick then
            flash.show(buffer, region, selection_type, "codex")
        end
    end })
end

local function send_region(start_pos, end_pos, selection_type)
    local region = vim.fn.getregionpos(start_pos, end_pos, { type = selection_type, eol = true })
    if #region == 0 then
        return
    end

    local lines = vim.fn.getregion(start_pos, end_pos, { type = selection_type })
    send_snippet(lines, region, selection_type)
end

---Send complete lines from the current buffer.
---@param first_line integer The first one-based line number.
---@param last_line integer The last one-based line number.
M.send_lines = function(first_line, last_line)
    send_region({ 0, first_line, 1, 0 }, { 0, last_line, 1, 0 }, "V")
end

---Send the range selected by an operator motion.
---@param motion_type string The operator selection type: char, line, or block.
M.send_operator = function(motion_type)
    local region_types = { char = "v", line = "V", block = "\022" }
    send_region(vim.fn.getpos("'["), vim.fn.getpos("']"), region_types[motion_type])
end

---Send the exact active visual selection.
M.send_visual = function()
    send_region(vim.fn.getpos("v"), vim.fn.getpos("."), vim.fn.mode())
    vim.cmd.normal({ args = { vim.keycode("<Esc>") }, bang = true })
end

return M
