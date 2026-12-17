local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":h:h")
vim.opt.rtp:append(root)
vim.env.TMUX_PANE = "%1"
local separator = string.char(31)
local function pane(session, path, command, window_name, window, index)
    return table.concat({ session, window or "2", index or "0", path, "Codex", command, path, window_name or "codex" },
        separator)
end
local actual_system, actual_executable = vim.system, vim.fn.executable
vim.fn.executable = function() return 1 end
local calls, searches, sent, config_file = {}, 0
local payload = "Use $pr-attention.\nLiteral `code`, $(commands), and quotes: 'hello'."
local directory = "/tmp/project with spaces/pr-42"
vim.system = function(argv, _, callback)
    calls[#calls + 1] = argv
    local result = { code = 0, stdout = "", stderr = "" }
    if argv[1] == "tmux" and argv[2] == "list-panes" then
        searches = searches + 1
        assert(argv[3] == "-a")
        local available = { pane("unrelated", "/tmp/another-project", "codex") }
        if searches >= 2 then available[#available + 1] = pane("project--pr-42", directory, "codex") end
        result.stdout = table.concat(available, "\n")
    elseif argv[1] == "key2pane" then
        assert(argv[3] == "project--pr-42", "Handoffs must target the selected worktree's session")
        assert(argv[#argv] == payload, "The complete prompt must remain one literal argument")
        assert(vim.tbl_contains(argv, "--noreset"), "Pasting must not interrupt Codex")
        local index = assert(vim.fn.index(argv, "--config")) + 1
        config_file = argv[index + 1]
        local config = vim.json.decode(table.concat(vim.fn.readfile(config_file), "\n"))
        assert(#config.actions == 1 and config.actions[1].regex == "^codex$" and config.actions[1].paste == "{0}",
            "A pane that exits to a shell must not receive a shell action")
        assert(config.actions[1].keys == nil, "The prompt must not include an automatic Enter action")
        sent = true
    end
    callback(result)
end
require("helpers.codex").send(payload, { directory = directory, focus = true, wait_ms = 1000 })
assert(vim.wait(2000, function() return #calls >= 5 end))
assert(sent and searches == 2, "The handoff waits for Codex to start")
assert(calls[#calls - 1][2] == "select-window" and calls[#calls - 1][4] == "project--pr-42:2")
assert(calls[#calls][2] == "select-pane" and calls[#calls][4] == "project--pr-42:2.0")
assert(vim.fn.filereadable(config_file) == 0, "The temporary paste configuration must be cleaned up")

-- Existing mappings retain their current-session discovery behavior.
local current_session_sent, paste_succeeded, fail_paste = false, false, false
vim.system = function(argv, _, callback)
    local result = { code = 0, stdout = "", stderr = "" }
    if argv[2] == "list-panes" then
        assert(argv[3] == "-s" and argv[5] == "%1")
        result.stdout = pane("current", directory, "codex")
    elseif argv[1] == "key2pane" then
        assert(argv[3] == "current")
        current_session_sent = true
        if fail_paste then result.code = 1 end
    end
    callback(result)
end
require("helpers.codex").send("existing selection", { on_success = function() paste_succeeded = true end })
assert(vim.wait(1000, function() return current_session_sent and paste_succeeded end))
current_session_sent, paste_succeeded, fail_paste = false, false, true
local actual_notify = vim.notify
local failure_reported = false
vim.notify = function(message) failure_reported = message:find("key2pane failed", 1, true) ~= nil end
require("helpers.codex").send("failed selection", { on_success = function() paste_succeeded = true end })
assert(vim.wait(1000, function() return failure_reported end))
assert(current_session_sent and not paste_succeeded, "A failed paste must not trigger the success callback")

-- The selection uses actual tmux window numbers and distinguishes panes in the same window.
local actual_input = vim.ui.input
local selected, delivered, message
vim.ui.input = function(options, callback)
    assert(options.prompt:find("7  " .. directory, 1, true))
    assert(options.prompt:find("12.0  " .. directory, 1, true))
    assert(options.prompt:find("12.1  " .. directory, 1, true))
    callback(selected)
end
vim.notify = function(text) message = text end
vim.system = function(argv, _, callback)
    local result = { code = 0, stdout = "", stderr = "" }
    if argv[2] == "list-panes" then
        result.stdout = table.concat({
            pane("current", directory, "codex", "codex", "7"),
            pane("current", directory, "codex", "codex", "12"),
            pane("current", directory, "codex", "codex", "12", "1"),
        }, "\n")
    elseif argv[1] == "key2pane" then
        delivered = argv[5] .. "." .. argv[7]
    end
    callback(result)
end
for _, choice in ipairs({ { "7", "7.0" }, { "12.1", "12.1" } }) do
    selected, delivered = choice[1], nil
    require("helpers.codex").send("window selection")
    assert(vim.wait(1000, function() return delivered ~= nil end))
    assert(delivered == choice[2])
end
selected, delivered = "12", nil
require("helpers.codex").send("ambiguous window selection")
assert(vim.wait(1000, function() return message ~= nil end))
assert(delivered == nil and message == "Select a window or pane number from the list.")
vim.ui.input = actual_input
vim.notify = actual_notify
vim.system, vim.fn.executable = actual_system, actual_executable
print("PASS: worktree routing, literal delivery, focus, cleanup, existing mappings, and tmux window selection")

local codex = require("helpers.codex")
local snippets = {}
local on_success
codex.send = function(text, options)
    table.insert(snippets, text)
    on_success = options and options.on_success
end
vim.g.mapleader = " "
dofile(root .. "/lua/after/plugin/codex.lua")
dofile(root .. "/lua/after/plugin/highlight-yank.lua")
vim.api.nvim_set_hl(0, "CodexSentRegion", { bg = "Blue" })
vim.api.nvim_set_hl(0, "HighlightedyankRegion", { bg = "Green" })

local namespace = vim.api.nvim_get_namespaces().SelectionFlash
local function marks(buffer)
    return vim.api.nvim_buf_get_extmarks(buffer or 0, namespace, 0, -1, { details = true })
end

local function expect_flash(group, expected)
    local actual = {}
    for _, mark in ipairs(marks()) do
        local details = mark[4]
        assert(details.hl_group == group)
        actual[#actual + 1] = { mark[2], mark[3], details.end_row, details.end_col, details.hl_eol }
    end
    assert(vim.deep_equal(actual, expected), string.format("Expected %s, got %s", vim.inspect(expected), vim.inspect(actual)))
end

local function feed(keys)
    vim.api.nvim_feedkeys(vim.keycode(keys), "xt", false)
end

local function expect_sent(expected)
    assert(#snippets == 1, "Each mapping must send exactly one payload")
    assert(snippets[1] == expected, string.format("Expected %q, got %q", expected, snippets[1]))
    snippets = {}
end

local path = vim.fn.tempname() .. " source.lua"
vim.api.nvim_buf_set_name(0, path)
vim.api.nvim_buf_set_lines(0, 0, -1, false, { "abcdef", "ghijkl", "mnopqr" })
vim.bo.filetype = "lua"
vim.bo.modified = false

vim.api.nvim_win_set_cursor(0, { 2, 3 })
feed("<Space>aS")
expect_sent("Source: " .. path .. ":2\n\n```lua\nghijkl\n```\n")
assert(#marks() == 0, "The flash must wait for a successful paste")
on_success()
expect_flash("CodexSentRegion", { { 1, 0, 2, 0, true } })

vim.cmd("1,2CodexSend")
expect_sent("Source: " .. path .. ":1-2\n\n```lua\nabcdef\nghijkl\n```\n")

vim.api.nvim_win_set_cursor(0, { 1, 2 })
feed("<Space>asiw")
expect_sent("Source: " .. path .. ":1:1-1:6\n\n```lua\nabcdef\n```\n")
on_success()
expect_flash("CodexSentRegion", { { 0, 0, 0, 6, false } })

vim.api.nvim_win_set_cursor(0, { 3, 2 })
feed("vkh<Space>as")
expect_sent("Source: " .. path .. ":2:2-3:3\n\n```lua\nhijkl\nmno\n```\n")
assert(vim.fn.mode() == "n", "Visual send must reveal the flash after capturing the selection")
on_success()
expect_flash("CodexSentRegion", { { 1, 1, 2, 3, false } })

vim.api.nvim_win_set_cursor(0, { 1, 1 })
feed("<C-v>jl<Space>as<Esc>")
expect_sent("Source: " .. path .. ":1-2\n\n```lua\nbc\nhi\n```\n")
on_success()
expect_flash("CodexSentRegion", { { 0, 1, 0, 3, false }, { 1, 1, 1, 3, false } })

vim.bo.modified = true
vim.o.selection = "exclusive"
vim.api.nvim_win_set_cursor(0, { 1, 1 })
feed("vll<Space>as<Esc>")
expect_sent("Source: " .. path .. ":1:2-1:3 (unsaved edits)\n\n```lua\nbc\n```\n")
on_success()
expect_flash("CodexSentRegion", { { 0, 1, 0, 3, false } })

vim.api.nvim_win_set_cursor(0, { 3, 0 })
feed("yy")
expect_flash("HighlightedyankRegion", { { 2, 0, 3, 0, true } })
assert(vim.wait(600, function() return #marks() == 0 end), "The yank flash must expire")
vim.api.nvim_win_set_cursor(0, { 1, 0 })
feed("yiw")
expect_flash("HighlightedyankRegion", { { 0, 0, 0, 6, false } })
assert(vim.wait(600, function() return #marks() == 0 end))

feed("<Space>aS")
expect_sent("Source: " .. path .. ":1 (unsaved edits)\n\n```lua\nabcdef\n```\n")
vim.api.nvim_buf_set_lines(0, 0, 1, false, { "edited after send" })
on_success()
assert(#marks() == 0, "A buffer edit after sending must not flash a stale range")

feed("<Space>af")
expect_sent(path)
assert(on_success == nil, "Sending a path has no text to flash")
vim.cmd("CodexSend")
expect_sent(path)

vim.cmd("enew!")
vim.api.nvim_buf_set_lines(0, 0, -1, false, { "scratch" })
feed("<Space>aS")
expect_sent("Source: [unnamed buffer]:1 (unsaved edits)\n\n```\nscratch\n```\n")
print("PASS: source headers, selection boundaries, unsaved edits, plain paths, Codex and yank flashes")
