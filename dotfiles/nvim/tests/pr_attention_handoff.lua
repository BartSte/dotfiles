local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":h:h")
vim.opt.rtp:append(root)
vim.g.maplocalleader = ","
local temporary = vim.fn.tempname()
local directory = temporary .. "/worktree with spaces"
vim.fn.mkdir(directory, "p")
vim.env.XDG_STATE_HOME = temporary
local socket = "pr-attention-test-" .. vim.fn.getpid()
local actual_system, actual_executable = vim.system, vim.fn.executable
local function isolated_tmux(arguments)
    local argv = { "tmux", "-L", socket, "-f", "/dev/null" }
    vim.list_extend(argv, arguments)
    return argv
end
local function run_tmux(...)
    local result = actual_system(isolated_tmux({ ... }), { text = true }):wait()
    assert(result.code == 0, result.stderr)
    return vim.trim(result.stdout)
end
local ok, err = xpcall(function()
    local source = run_tmux("new-session", "-d", "-P", "-F", "#{pane_id}", "-s", "queue", "-c", directory, "cat")
    vim.env.TMUX, vim.env.TMUX_PANE = "isolated-test-server", source
    -- An interactive stand-in records its literal argument and stays alive in tmux.
    local fixture = temporary .. "/fixture.lua"
    vim.fn.writefile({
        'vim.fn.writefile({ vim.json.encode({ directory = vim.fn.getcwd(), prompt = arg[2], tmux = vim.env.TMUX, pane = vim.env.TMUX_PANE }) }, arg[1])',
        'vim.wait(60000, function() return false end)',
    }, fixture)
    local pr = { url = "https://github.com/example/project/pull/42", number = 42, title = "Example",
        repository = { nameWithOwner = "example/project" }, author = { login = "colleague" },
        headRefOid = string.rep("b", 40), inbox_categories = { "review" } }
    package.loaded["helpers.pr_inbox"] = { collect = function(callback)
        callback({ host = "github.com", login = "bart", updated_at = os.time(), prs = { pr }, coverage = {} })
    end }
    package.loaded["octo.config"] = { values = { gh_cmd = "gh" } }
    local calls, sessions, notices = {}, {}, {}
    local response_session, switched_to
    local fail_preparation, stale, closed, fail_launch, missing_codex = false, false, false, false, false
    local mergeable, fresh_author = "CONFLICTING", nil
    vim.notify = function(message) notices[#notices + 1] = message end
    vim.fn.executable = function(name) return name == "codex" and missing_codex and 0 or 1 end
    vim.system = function(argv, options, callback)
        calls[#calls + 1] = argv
        local result = { code = 0, stderr = "", stdout = "" }
        if argv[1] == "tmux" then
            local command = vim.list_slice(argv, 2)
            if command[1] == "switch-client" then
                -- The headless server has no attached client. Select the target window to check the target.
                local target = command[3]
                local done = callback
                callback = function(switch_result)
                    done(switch_result)
                    vim.schedule(function() switched_to = target end)
                end
                command[1] = "select-window"
            elseif command[1] == "new-window" then
                if fail_launch then
                    callback({ code = 1, stdout = "", stderr = "Synthetic tmux launch failure" })
                    return
                end
                local index = assert(vim.fn.index(command, "codex") + 1)
                assert(index > 0 and command[index + 1] == "--cd" and command[index + 2] == directory)
                local notify, prompt_index = nil, index + 3
                if command[prompt_index] == "-c" then
                    local config = assert(command[prompt_index + 1]:match("^notify=(.+)$"))
                    notify = vim.json.decode(config)
                    prompt_index = prompt_index + 2
                end
                local prompt = command[prompt_index]
                assert(#command == prompt_index, "Codex must receive one literal prompt argument")
                local output = temporary .. "/session-" .. (#sessions + 1) .. ".json"
                sessions[#sessions + 1] = { prompt = prompt, output = output, notify = notify }
                command = vim.list_slice(command, 1, index - 1)
                vim.list_extend(command, { "nvim", "--headless", "-u", "NONE", "-l", fixture, output, prompt })
            end
            return actual_system(isolated_tmux(command), options, callback)
        elseif argv[1] == "gh" then
            assert(argv[2] == "pr" and argv[3] == "view", "The queue must only read GitHub metadata")
            result.stdout = vim.json.encode({ headRefOid = stale and string.rep("c", 40) or pr.headRefOid,
                baseRefName = "main", headRefName = "feature/review", author = { login = fresh_author or pr.author.login },
                state = closed and "CLOSED" or "OPEN", mergeable = mergeable })
        elseif argv[1] == "tsp-pr" then
            assert(argv[2] == "--prepare-only" and argv[3] == "--expected-head" and argv[4] == pr.headRefOid)
            result.code = fail_preparation and 1 or 0
            result.stderr = fail_preparation and "Synthetic worktree update failure" or ""
            result.stdout = directory .. "\n"
        elseif argv[1] == "tsp" then
            if argv[2] == "--prepare-only" then
                assert(argv[3] == directory)
                response_session = response_session or run_tmux("new-session", "-d", "-P", "-F", "#{session_id}",
                    "-s", "response", "-n", "nvim", "-c", directory, "cat")
                result.stdout = response_session .. "\n"
            else
                assert(argv[2] == directory)
            end
        else error("Unexpected command: " .. argv[1]) end
        callback(result)
    end
    local queue = require("helpers.pr_attention")
    queue.open()
    local buffer = vim.api.nvim_get_current_buf()
    local tabs = #vim.api.nvim_list_tabpages()
    local function select_pr()
        for line, text in ipairs(vim.api.nvim_buf_get_lines(buffer, 0, -1, false)) do
            if text:find("project#42", 1, true) then vim.api.nvim_win_set_cursor(0, { line, 0 }); return end
        end
        error("PR missing")
    end
    local function mapping(key)
        for _, entry in ipairs(vim.api.nvim_buf_get_keymap(buffer, "n")) do
            if entry.lhs == key then return entry.callback end
        end
    end
    local function action(key) return assert(mapping(key), "Missing mapping: " .. key)() end
    local function wait_for_session(count, target)
        assert(vim.wait(3000, function()
            return #sessions == count and vim.fn.filereadable(sessions[count].output) == 1
                and run_tmux("list-panes", "-s", "-t", target or source, "-F", "#{@pr_attention_url}"):find(pr.url, 1, true)
        end), "Codex window did not start and register the PR")
        vim.wait(50)
        local captured = vim.json.decode(table.concat(vim.fn.readfile(sessions[count].output), "\n"))
        assert(run_tmux("display-message", "-p", "-t", "queue:", "#{pane_id}") == source,
            "A new Codex window must keep tmux focus on the queue")
        assert(captured.directory == directory and captured.prompt == sessions[count].prompt,
            "tmux must preserve the worktree and prompt literally")
        assert(vim.api.nvim_get_current_buf() == buffer and #vim.api.nvim_list_tabpages() == tabs,
            "Codex must leave Neovim on the queue without opening terminal buffers or tabs")
        return captured
    end
    local function close_codex(pane)
        run_tmux("kill-window", "-t", pane)
    end
    for _, key in ipairs({ "c", "C", "m", "M" }) do assert(not mapping(key), "Old Codex action remains: " .. key) end
    select_pr()
    vim.env.TMUX = nil
    action("R")
    assert(#calls == 0 and notices[#notices]:find("inside tmux", 1, true))
    vim.env.TMUX = "isolated-test-server"
    action("R")
    action("R")
    local captured = wait_for_session(1)
    local function review_window_name()
        return run_tmux("display-message", "-p", "-t", captured.pane, "#{window_name}")
    end
    local function notify_review(payload)
        local arguments = vim.list_extend(vim.deepcopy(assert(sessions[1].notify)), { payload })
        local env = { TMUX = captured.tmux, TMUX_PANE = captured.pane }
        local result = actual_system(arguments, { text = true, env = env }):wait()
        assert(result.code == 0, result.stderr)
    end
    assert(vim.tbl_contains(notices, "example/project#42 review started."))
    assert(review_window_name() == "codex-example-project-42 [reviewing]")
    local prompt = sessions[1].prompt
    for _, text in ipairs({ pr.url, pr.headRefOid, "$pr-post", "/review", "every pending comment", "Critically review my pending comments",
        "By pressing R, I authorize you", "Skip its draft approval step", "Write without waiting for confirmation",
        "Preserve existing pending comments", "Keep pending as the only review mode", "Never submit the review",
        "Anchor each finding inline on a valid line in the current PR diff", "preserve its existing text",
        "review remains PENDING", "_Codex (AI) for Bart._" }) do
        assert(prompt:find(text, 1, true), "Missing review requirement: " .. text)
    end
    local first_calls = #calls
    action("R")
    assert(vim.wait(1000, function() return #calls == first_calls + 2 end))
    vim.wait(50)
    assert(#sessions == 1 and run_tmux("display-message", "-p", "-t", "queue:", "#{pane_id}") == captured.pane,
        "Repeated actions must return to the existing Codex window")
    notify_review("")
    notify_review("invalid JSON")
    notify_review(vim.json.encode({ type = "agent-turn-complete", ["input-messages"] = { "Unrelated turn" } }))
    assert(review_window_name() == "codex-example-project-42 [reviewing]")
    local completion = vim.json.encode({ type = "agent-turn-complete", ["input-messages"] = { prompt } })
    notify_review(completion)
    notify_review(completion)
    assert(review_window_name() == "codex-example-project-42 [done]")

    -- Session lookup must survive a fresh module instance, including a stale queue head.
    vim.api.nvim_buf_delete(buffer, { force = true })
    package.loaded["helpers.pr_attention"] = nil
    queue = require("helpers.pr_attention")
    queue.open()
    buffer = vim.api.nvim_get_current_buf()
    select_pr()
    first_calls, stale = #calls, true
    action("R")
    assert(vim.wait(1000, function() return #calls == first_calls + 2 end))
    vim.wait(50)
    assert(#sessions == 1, "An existing conversation must reopen without preparing or resetting its worktree")
    close_codex(captured.pane)

    calls, stale, fail_preparation = {}, false, true
    action("R")
    assert(vim.wait(1000, function() return notices[#notices] == "Synthetic worktree update failure" end))
    assert(#sessions == 1)
    calls, fail_preparation, stale = {}, false, true
    action("R")
    assert(vim.wait(1000, function() return #calls == 2 end))
    vim.wait(50)
    assert(#sessions == 1, "A stale head must stop before worktree preparation")
    calls, stale, closed = {}, false, true
    action("R")
    assert(vim.wait(1000, function() return #calls == 2 end))
    vim.wait(50)
    assert(#sessions == 1, "A closed PR must not start a review")
    calls, closed, missing_codex = {}, false, true
    action("R")
    assert(#calls == 0 and #sessions == 1)
    missing_codex, fail_launch = false, true
    action("R")
    assert(vim.wait(1000, function() return notices[#notices]:find("Synthetic tmux launch failure", 1, true) ~= nil end))
    fail_launch = false

    calls = {}
    action(",po")
    assert(vim.wait(1000, function() return #calls == 4 end))
    assert(calls[4][1] == "tsp" and #sessions == 1)

    calls = {}
    action("F")
    assert(vim.wait(1000, function() return notices[#notices]:find("own PRs only", 1, true) ~= nil end))
    assert(#calls == 1, "A colleague's PR must not prepare a resolver worktree")
    pr.author.login, fresh_author = "bart", "colleague"
    calls = {}
    action("F")
    assert(vim.wait(1000, function() return #calls == 2 end))
    vim.wait(50)
    assert(#sessions == 1, "Fresh metadata must confirm ownership")
    calls, fresh_author, mergeable = {}, nil, "MERGEABLE"
    action("F")
    assert(vim.wait(1000, function() return #calls == 2 end))
    vim.wait(50)
    assert(#sessions == 1, "A PR without conflicts must not start a resolver")
    calls, mergeable = {}, "CONFLICTING"
    action("F")
    assert(vim.wait(1000, function() return response_session ~= nil end))
    local conflict = wait_for_session(2, response_session)
    assert(sessions[2].notify == nil, "Conflict resolution must not enable review notifications")
    prompt = sessions[2].prompt
    for _, text in ipairs({ pr.url, pr.headRefOid, "rebasing", "commit all intended", "no unfinished Git operation",
        "including forks", "ask me in this interactive session", "git status is clean", "Run the relevant tests",
        "Do not push", "explicit approval", "--force-with-lease=refs/heads/<source-branch>:<recorded-remote-SHA>",
        "only remaining Git operation" }) do
        assert(prompt:find(text, 1, true), "Missing conflict requirement: " .. text)
    end
    calls, switched_to, stale = {}, nil, true
    action(",po")
    assert(vim.wait(1000, function() return switched_to == response_session .. ":nvim" end))
    assert(#calls == 2, "The editor must open directly after a rebase without checking out the remote head")
    stale = false

    calls, pr.author.login = {}, "colleague"
    action("A")
    assert(vim.wait(1000, function() return notices[#notices] == "Review response is available for your own PRs only." end))
    assert(#calls == 1, "A colleague's PR must not prepare a response worktree")
    calls, pr.author.login, fresh_author = {}, "bart", "colleague"
    action("A")
    assert(vim.wait(1000, function() return notices[#notices] == "Review response requires an open PR that you authored." end))
    assert(#calls == 2, "A response requires fresh confirmation of ownership")
    calls, fresh_author, mergeable = {}, nil, "MERGEABLE"
    action("A")
    captured = wait_for_session(3, response_session)
    assert(sessions[3].notify == nil, "Review response must not enable review notifications")
    for _, text in ipairs({ pr.url, pr.headRefOid, "$pr-respond", "numbered changes and replies",
        "approval before making local changes or commits", "separate final approval before pushing commits or posting replies",
        ":DiffviewOpen", "<localleader>po in PR Attention", "_Codex (AI) for Bart._" }) do
        assert(captured.prompt:find(text, 1, true), "Missing response requirement: " .. text)
    end
    first_calls, switched_to = #calls, nil
    action("A")
    assert(vim.wait(1000, function() return switched_to == captured.pane end))
    vim.wait(50)
    assert(#calls == first_calls + 2 and #sessions == 3
        and run_tmux("display-message", "-p", "-t", "response:", "#{pane_id}") == captured.pane,
        "Repeated response actions must return to the existing Codex window")
    switched_to = nil
    action("F")
    assert(vim.wait(1000, function() return switched_to == conflict.pane end),
        "Conflict resolution must reopen its own pane while a response is open for the same PR")

    action("R")
    local review = wait_for_session(4)
    switched_to = nil
    action("R")
    assert(vim.wait(1000, function() return switched_to == review.pane end),
        "Review must reopen its own pane while author tasks are open for the same PR")
    close_codex(captured.pane)
    close_codex(conflict.pane)
    close_codex(review.pane)

    calls, switched_to, stale = {}, nil, true
    action(",po")
    assert(vim.wait(1000, function() return switched_to == response_session .. ":nvim" end))
    assert(#calls == 2 and #sessions == 4, "The editor must open directly after Codex exits, regardless of the PR head")

    run_tmux("kill-session", "-t", response_session)
    local legacy = run_tmux("new-window", "-d", "-P", "-F", "#{pane_id}", "-t", "queue:",
        "-n", "codex-example-project-42", "-c", directory, "cat")
    run_tmux("set-option", "-p", "-t", legacy, "@pr_attention_url", pr.url)
    calls, switched_to, response_session = {}, nil, nil
    action(",po")
    assert(vim.wait(1000, function() return response_session and switched_to == response_session .. ":nvim" end),
        "The editor must open for a conflict window started before dedicated PR sessions were added")
    assert(#calls == 4 and calls[2][1] == "tsp", "Opening a legacy conflict worktree must avoid checking the GitHub head")
    print("PASS: detached tmux launch, literal prompts, window switching, restart reuse, unchanged Neovim UI, and failure recovery")
end, debug.traceback)
actual_system(isolated_tmux({ "kill-server" }), { text = true }):wait()
vim.system, vim.fn.executable = actual_system, actual_executable
vim.fn.delete(temporary, "rf")
assert(ok, err)
