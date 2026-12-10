local M = {}
local memory = require("helpers.pr_attention_state")
local board, snapshot, rows, checkpoints = nil, nil, {}, {}
local show_all, loading, generation = false, false, 0
local context_directory
local opening = false
local merging = {}
local approval_icon = "✓"
local groups = { "Requested reviews", "Team requests", "Review follow-ups", "Your PRs" }
local namespace = vim.api.nvim_create_namespace("PrAttention")
local detail_namespace = vim.api.nvim_create_namespace("PrAttentionDetails")
local detail_rows = {}
local status_highlights = { NEW = "DiagnosticInfo", UPDATED = "DiagnosticWarn", ACTIVITY = "DiagnosticWarn",
    ACTION = "DiagnosticError", CHECKED = "Comment", SNOOZED = "Comment", WAITING = "Comment",
    REVIEWED = "Special", ["MERGE?"] = "DiagnosticHint", DRAFT = "Comment" }
local status_icons = { NEW = "", UPDATED = "", ACTIVITY = "", ACTION = "", CHECKED = "",
    SNOOZED = "󰒲", WAITING = "", REVIEWED = "", ["MERGE?"] = "", DRAFT = "" }

local function theme()
    local function color(group)
        return vim.api.nvim_get_hl(0, { name = group, link = false })
    end
    local normal = color("Normal")
    for name, source in pairs({ Title = "Title", Muted = "Comment", Rule = "WinSeparator",
        Repo = "Directory", Added = "DiagnosticHint", Removed = "DiagnosticError", Key = "Special" }) do
        vim.api.nvim_set_hl(0, "PrAttention" .. name,
            { fg = color(source).fg or normal.fg, bold = name == "Title", italic = false })
    end
    for status, source in pairs(status_highlights) do
        local foreground = color(source).fg or normal.fg or 0xaaaaaa
        vim.api.nvim_set_hl(0, "PrAttentionStatus" .. status:gsub("%W", ""),
            { fg = foreground, bold = false, italic = false })
    end
end

local function notify(message, level, options)
    vim.notify(message, level or vim.log.levels.INFO,
        vim.tbl_extend("force", { title = "PR attention" }, options or {}))
end

local function progress_notice(message, id)
    local spinner = { "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" }
    notify(message, nil, {
        id = id or "pr_attention_refresh",
        timeout = false,
        opts = function(notification)
            notification.icon = spinner[math.floor(vim.uv.hrtime() / (1e6 * 80)) % #spinner + 1]
        end,
    })
end

local function refresh_result(message, level)
    notify(message, level, { id = "pr_attention_refresh" })
end

local function feedback(message)
    notify(message, nil, { id = "pr_attention_action", timeout = 2000 })
end

local function label(pr)
    return pr.repository.nameWithOwner .. "#" .. pr.number
end

local function selected()
    if loading and not snapshot then
        feedback("The queue is still loading. Wait for the refresh to finish.")
        return nil
    end
    local pr = rows[vim.api.nvim_win_get_cursor(0)[1]]
    if not pr then feedback("No PR selected. Move the cursor to a PR row.") end
    return pr
end

local function pad(text, width, align_right)
    local spaces = string.rep(" ", math.max(0, width - vim.fn.strdisplaywidth(text)))
    return align_right and spaces .. text or text .. spaces
end

local function pr_activity(updated_at)
    if type(updated_at) == "string" then
        local date, time = updated_at:match("^(%d%d%d%d%-%d%d%-%d%d)T(%d%d:%d%d:%d%d)%.?%d*Z$")
        if date then return date, "Last activity " .. date .. " " .. time .. " UTC" end
    end
    return "—", "Last activity unavailable"
end

local function scratch(title, lines, filetype)
    vim.cmd("botright new")
    local buffer = vim.api.nvim_get_current_buf()
    vim.bo[buffer].buftype = "nofile"
    vim.bo[buffer].bufhidden = "wipe"
    vim.bo[buffer].swapfile = false
    vim.bo[buffer].filetype = filetype or "markdown"
    vim.api.nvim_buf_set_name(buffer, "pr-attention://" .. title .. "/" .. buffer)
    vim.api.nvim_buf_set_lines(buffer, 0, -1, false, lines)
    vim.bo[buffer].modifiable = false
    vim.keymap.set("n", "<C-c>", "<cmd>close<CR>", { buffer = buffer, silent = true })
    return buffer
end

local function show_details()
    if not board or not vim.api.nvim_buf_is_valid(board) then return end
    local focused = vim.api.nvim_get_current_buf() == board and rows[vim.api.nvim_win_get_cursor(0)[1]]
    vim.api.nvim_buf_clear_namespace(board, detail_namespace, 0, -1)
    for line, detail in pairs(detail_rows) do
        local selected = focused and focused.url == detail.pr.url
        if detail.blocker or selected or #detail.review_actions > 0 then
            local lines = { detail.parts }
            vim.list_extend(lines, detail.review_actions)
            if selected then vim.list_extend(lines, detail.context) end
            vim.api.nvim_buf_set_extmark(board, detail_namespace, line - 1, 0, {
                virt_lines = lines,
            })
        end
    end
end

local function review_details(status, indent, context)
    local actions = {}
    if not status then return actions end
    local function append(lines, text, group)
        lines[#lines + 1] = { { indent }, { text, group } }
    end
    if status.request then append(actions, "Request review", "DiagnosticWarn") end
    for _, reviewer in ipairs(status.rerequest) do
        append(actions, "Consider re-requesting @" .. reviewer, "DiagnosticWarn")
    end
    for _, reviewer in ipairs(status.address) do
        append(context, "Address feedback from @" .. reviewer, "DiagnosticWarn")
    end
    for _, reviewer in ipairs(status.waiting) do
        append(context, "Waiting on @" .. reviewer, "PrAttentionMuted")
    end
    if status.incomplete then append(context, "Review request status incomplete", "PrAttentionMuted") end
    return actions
end

local function pr_context(pr, login, indent, width, activity)
    local parts = { { indent, "PrAttentionMuted" } }
    local lines, used = {}, vim.fn.strdisplaywidth(indent)
    local function append(text, group)
        local size = vim.fn.strdisplaywidth(text)
        if #parts > 1 and used + 5 + size > width then
            lines[#lines + 1] = parts
            parts, used = { { indent, "PrAttentionMuted" } }, vim.fn.strdisplaywidth(indent)
        end
        if #parts > 1 then parts[#parts + 1] = { "  ·  ", "PrAttentionMuted" } end
        parts[#parts + 1] = { text, group or "PrAttentionMuted" }
        used = used + size + (#parts > 2 and 5 or 0)
    end
    if type(pr.author) == "table" and type(pr.author.login) == "string" then
        append(pr.author.login == login and "by you" or "@" .. pr.author.login)
    end
    if type(pr.baseRefName) == "string" then append(" " .. pr.baseRefName, "PrAttentionRepo") end
    local commits = (type(pr.commits) == "table" and pr.commits.nodes) or {}
    local commit = commits[1] and commits[1].commit
    local rollup = type(commit) == "table" and commit.statusCheckRollup
    local checks = type(rollup) == "table" and rollup.state
    local check_labels = { SUCCESS = { " CI passed", "DiagnosticHint" },
        FAILURE = { " CI failed", "DiagnosticError" }, ERROR = { " CI error", "DiagnosticError" },
        PENDING = { " CI pending", "DiagnosticWarn" }, EXPECTED = { " CI expected", "DiagnosticWarn" } }
    local check = check_labels[checks]
    if check then append(check[1], check[2]) else append("CI not reported") end
    local review_labels = { APPROVED = { approval_icon, "DiagnosticHint" },
        CHANGES_REQUESTED = { " changes requested", "DiagnosticWarn" }, REVIEW_REQUIRED = { " review required", "DiagnosticWarn" } }
    local review = review_labels[pr.reviewDecision]
    if review then append(review[1], review[2]) end
    append(activity)
    lines[#lines + 1] = parts
    return lines
end

local function render()
    if not board or not vim.api.nvim_buf_is_valid(board) then return end
    theme()
    local width = vim.o.columns
    for _, window in ipairs(vim.fn.win_findbuf(board)) do
        local info = vim.fn.getwininfo(window)[1]
        width = math.min(width, vim.api.nvim_win_get_width(window) - (info and info.textoff or 0))
    end
    local margin = "  "
    local lines, highlights = {}, {}
    local previous = vim.api.nvim_get_current_buf() == board and rows[vim.api.nvim_win_get_cursor(0)[1]]
    rows = {}
    detail_rows = {}
    local function add(text, group, pr)
        lines[#lines + 1] = text
        rows[#lines] = pr
        if group then highlights[#highlights + 1] = { line = #lines - 1, group = group } end
    end
    local function segments(parts, pr)
        local line = ""
        for _, part in ipairs(parts) do
            if part[2] then
                highlights[#highlights + 1] = { line = #lines, col = #line,
                    end_col = #line + #part[1], group = part[2] }
            end
            line = line .. part[1]
        end
        add(line, nil, pr)
    end
    local function controls(entries)
        local parts, used = { { margin } }, #margin
        for _, entry in ipairs(entries) do
            local size = vim.fn.strdisplaywidth(entry[1] .. " " .. entry[2]) + 4
            if used + size > width - #margin and #parts > 1 then
                segments(parts)
                parts, used = { { margin } }, #margin
            end
            parts[#parts + 1] = { entry[1], "PrAttentionKey" }
            parts[#parts + 1] = { " " .. entry[2] .. "    ", "PrAttentionMuted" }
            used = used + size
        end
        segments(parts)
    end
    segments({ { margin .. "  PR attention", "PrAttentionTitle" },
        { "   /   " .. os.date("%a, %d %b"), "PrAttentionMuted" } })
    if snapshot then
        local owners = {}
        for _, pr in ipairs(snapshot.prs) do
            local owner = pr.repository.nameWithOwner:match("^([^/]+)/")
            if owner then owners[owner] = true end
        end
        local common_owner = vim.tbl_count(owners) == 1 and next(owners) or nil
        add(margin .. snapshot.login .. " @ " .. snapshot.host .. (common_owner and "  ·  " .. common_owner or "")
            .. "  ·  " .. os.date("%H:%M", snapshot.updated_at), "PrAttentionMuted")
        local buckets, checked, waiting, active = { {}, {}, {}, {} }, 0, 0, 0
        local pr_width, added_width, removed_width = 0, 0, 0
        for _, pr in ipairs(snapshot.prs) do
            local reviews = memory.review_requests(pr, snapshot.login)
            local group, status, reason, quiet = memory.describe(pr, snapshot.login, checkpoints[pr.url], nil, reviews)
            if status == "CHECKED" or status == "SNOOZED" then checked = checked + 1
            elseif quiet then waiting = waiting + 1
            else active = active + 1 end
            if show_all or not quiet then
                local repository = common_owner and pr.repository.nameWithOwner:match("^[^/]+/(.+)$")
                    or pr.repository.nameWithOwner
                local label = repository .. "#" .. pr.number
                local added, removed = "+" .. (pr.additions or "?"), "−" .. (pr.deletions or "?")
                pr_width = math.max(pr_width, vim.fn.strdisplaywidth(label))
                added_width = math.max(added_width, vim.fn.strdisplaywidth(added))
                removed_width = math.max(removed_width, vim.fn.strdisplaywidth(removed))
                buckets[group][#buckets[group] + 1] = {
                    pr = pr, status = status, reason = reason, label = label, added = added, removed = removed,
                    reviews = reviews,
                }
            end
        end
        segments({ { margin }, { active .. " to inspect", "PrAttentionTitle" },
            { "   ·   " .. checked .. " checked/deferred   ·   " .. waiting .. " awaiting others", "PrAttentionMuted" } })
        if active == 0 then
            add("")
            add(margin .. "All caught up in this snapshot.", "PrAttentionMuted")
        end
        for index, bucket in ipairs(buckets) do
            table.sort(bucket, function(left, right) return left.pr.url < right.pr.url end)
            if #bucket > 0 then
                add("")
                segments({ { margin .. groups[index], "PrAttentionTitle" }, { "  " .. #bucket, "PrAttentionMuted" } })
            end
            for _, item in ipairs(bucket) do
                local pr = item.pr
                local activity_date, activity = pr_activity(pr.updatedAt)
                local indent = margin .. string.rep(" ", 4)
                local title = (pr.title or ""):gsub("%c", " ")
                local title_parts = {}
                if pr.isDraft == true and item.status ~= "DRAFT" then
                    title_parts[#title_parts + 1] = { status_icons.DRAFT .. "  ", "PrAttentionMuted" }
                end
                local approval, all_approved = memory.approval_summary(pr)
                if approval then
                    title_parts[#title_parts + 1] = { approval_icon .. " " .. approval .. "  ",
                        all_approved and "DiagnosticHint" or "PrAttentionMuted" }
                end
                local details = { { margin }, { pad(status_icons[item.status] or "?", 2), "PrAttentionStatus" .. item.status:gsub("%W", "") },
                    { "  " }, { pad(item.label, pr_width), "PrAttentionRepo" }, { "  " },
                    { pad(activity_date, 10), "PrAttentionMuted" }, { "  " },
                    { pad(item.added, added_width, true), "PrAttentionAdded" }, { " " },
                    { pad(item.removed, removed_width, true), "PrAttentionRemoved" } }
                local title_space = width - 3
                for _, part in ipairs(details) do title_space = title_space - vim.fn.strdisplaywidth(part[1]) end
                for _, part in ipairs(title_parts) do title_space = title_space - vim.fn.strdisplaywidth(part[1]) end
                if title_space >= 18 then
                    if vim.fn.strdisplaywidth(title) > title_space then
                        local length = vim.fn.strchars(title)
                        repeat
                            length = length - 1
                            title = vim.fn.strcharpart(title, 0, length)
                        until vim.fn.strdisplaywidth(title) <= title_space - 1
                        title = title .. "…"
                    end
                    details[#details + 1] = { "  " }
                    vim.list_extend(details, title_parts)
                    details[#details + 1] = { title, "PrAttentionTitle" }
                    segments(details, pr)
                else
                    segments(details, pr)
                    table.insert(title_parts, 1, { indent })
                    title_parts[#title_parts + 1] = { title, "PrAttentionTitle" }
                    segments(title_parts, pr)
                end
                local reason = item.reason:gsub("%c", " ")
                local parts = { { indent }, { item.status, "PrAttentionStatus" .. item.status:gsub("%W", "") },
                    { "  ·  " .. reason, "PrAttentionMuted" } }
                local context = pr_context(pr, snapshot.login, indent, width, activity)
                detail_rows[#lines] = { pr = pr, parts = parts, context = context,
                    review_actions = review_details(item.reviews, indent, context),
                    blocker = reason:lower():find("fail", 1, true) }
            end
        end
        add("")
        add(margin .. string.rep("─", math.max(1, math.min(width - 2 * #margin, 72))), "PrAttentionRule")
        controls({ { "<CR>", "open" }, { "R", "review" }, { "F", "conflicts" }, { "A", "respond" },
            { "m", "merge" }, { "M", "auto-merge" }, { "<C-r>", "refresh" }, { "?", "keys" } })
        if show_all then add(margin .. "Showing all PRs · a to hide quiet items", "PrAttentionMuted") end
    else
        add("  No PR snapshot available.", "PrAttentionMuted")
        controls({ { "<C-r>", "refresh" }, { "<C-c>", "close" } })
    end
    vim.bo[board].modifiable = true
    vim.api.nvim_buf_set_lines(board, 0, -1, false, lines)
    vim.api.nvim_buf_clear_namespace(board, namespace, 0, -1)
    for _, highlight in ipairs(highlights) do
        local options = { hl_group = highlight.group }
        if highlight.end_col then
            options.end_col = highlight.end_col
        else
            options.end_row, options.hl_eol = highlight.line + 1, true
        end
        vim.api.nvim_buf_set_extmark(board, namespace, highlight.line, highlight.col or 0, options)
    end
    vim.bo[board].modifiable = false
    if previous then
        for line = 1, #lines do
            local pr = rows[line]
            if pr and pr.url == previous.url then
                vim.api.nvim_win_set_cursor(0, { line, 0 })
                break
            end
        end
    end
    show_details()
end

local function board_window(restore)
    local saved = vim.w.pr_attention_options
    if restore then
        if saved then
            for option, value in pairs(saved) do vim.wo[option] = value end
            vim.w.pr_attention_options = nil
        end
        return
    end
    if saved then return end
    saved = {}
    for option, value in pairs({ number = true, relativenumber = true, signcolumn = "no", foldcolumn = "0",
        wrap = true, linebreak = true, breakindent = true, breakindentopt = "shift:4", cursorline = true,
        list = false, spell = false, colorcolumn = "" }) do
        saved[option] = vim.wo[option]
        vim.wo[option] = value
    end
    vim.w.pr_attention_options = saved
end

local function show_keys()
    scratch("keys", {
        "# PR attention", "", "Status", "    New PR", "    Updated code", "    New activity",
        "    Action required", "    Checked locally", "  󰒲  Deferred", "    Waiting for others",
        "    Previously reviewed", "    Merge candidate", "  " .. status_icons.DRAFT .. "  Draft",
        "  " .. approval_icon .. "  Approved (with reviewer count when available)", "",
        "Open", "  <CR>  Open in Octo", "  <C-b>  Open in the browser",
        "  D  Code changes and feedback since the last assessment", "  <localleader>po  Open the PR worktree editor",
        "", "Codex", "  R  Review the PR and add findings to a pending review automatically",
        "  F  Rebase and resolve your PR conflicts; commit everything and stop before pushing",
        "  A  Assess feedback in a dedicated PR session",
        "", "Merge", "  m  Merge the selected PR", "  M  Enable auto-merge for the selected PR",
        "", "Queue", "  d  Mark this snapshot checked", "  s  Defer until tomorrow", "  u  Undo the local checkpoint",
        "  a  Show or hide quiet PRs", "  <C-r>  Refresh", "  <C-c>  Close", "", "Press <C-c> to return.",
    })
end

local function checkpoint(snooze)
    local pr = selected()
    if not pr or not snapshot then return end
    local until_date
    if snooze then
        local tomorrow = os.date("*t")
        tomorrow.day, tomorrow.hour, tomorrow.min, tomorrow.sec = tomorrow.day + 1, 0, 0, 0
        until_date = os.time(tomorrow)
    end
    local record, err = memory.write(snapshot.host, snapshot.login, pr, until_date)
    if not record then notify(err, vim.log.levels.ERROR); return end
    checkpoints[pr.url] = record
    render()
    notify(snooze and "Deferred locally until tomorrow. New activity will resurface this PR."
        or "Checked this snapshot locally. No GitHub review was posted.")
end

local function command(arguments, callback, on_error)
    local config = require("octo.config").values
    local argv = { config.gh_cmd or "gh" }
    vim.list_extend(argv, arguments)
    vim.system(argv, { cwd = context_directory, env = config.gh_env, text = true, timeout = 30000 },
        vim.schedule_wrap(function(result)
            if result.code ~= 0 then
                local message = vim.trim(result.stderr or "")
                notify(message ~= "" and message or "GitHub request failed.", vim.log.levels.ERROR)
                if on_error then on_error() end
            else callback(result.stdout, result.stderr) end
        end))
end

local function merge_pr(auto)
    local pr = selected()
    if not pr then return end
    if pr.isDraft == true then
        notify("Mark " .. label(pr) .. " ready for review before merging.", vim.log.levels.WARN)
        return
    end
    local head = pr.headRefOid
    if type(head) ~= "string" or head == "" then
        notify("Refresh the queue to get the current commit for " .. label(pr) .. ".", vim.log.levels.WARN)
        return
    end
    if merging[pr.url] then
        feedback("A merge request for " .. label(pr) .. " is already in progress.")
        return
    end

    local method = require("octo.config").values.default_merge_method
    local action = auto and "Enable auto-merge for " or "Merge "
    local target = type(pr.baseRefName) == "string" and " into " .. pr.baseRefName or ""
    local question = action .. label(pr) .. target .. " (" .. method .. ")?"
    if auto then question = question .. "\nGitHub can merge immediately if all requirements are met." end
    if vim.fn.confirm(question, "&Yes\n&No", 2) ~= 1 then return end

    local argv = { "pr", "merge", pr.url, "--" .. method, "--match-head-commit", head }
    if auto then argv[#argv + 1] = "--auto" end
    merging[pr.url] = true
    local function done() merging[pr.url] = nil end
    command(argv, function(stdout, stderr)
        done()
        local message = vim.trim((stdout or "") .. "\n" .. (stderr or ""))
        notify(message ~= "" and message or "GitHub accepted the merge request for " .. label(pr) .. ".")
        M.refresh(true)
    end, done)
end

local function append_comparison(lines, comparison, baseline, head)
    if not baseline then
        lines[#lines + 1] = "Open the full PR in Octo to see the code changes before your first assessment."
        return
    end
    if baseline == head then
        lines[#lines + 1] = "The PR head matches the last assessment."
        return
    end
    if not comparison then return end
    vim.list_extend(lines, { baseline .. " → " .. head, "", "Comparison: " .. comparison.status })
    if comparison.status ~= "ahead" then
        lines[#lines + 1] = "History diverged or moved backwards. Compare both snapshots in the worktree."
    end
    vim.list_extend(lines, { "", "~~~diff" })
    for _, file in ipairs(comparison.files or {}) do
        local previous = file.previous_filename or file.filename
        vim.list_extend(lines, { "diff --git a/" .. previous .. " b/" .. file.filename,
            "--- a/" .. previous, "+++ b/" .. file.filename })
        if type(file.patch) == "string" then vim.list_extend(lines, vim.split(file.patch, "\n", { plain = true }))
        else lines[#lines + 1] = "[Patch unavailable: inspect this file in Octo or the worktree.]" end
    end
    lines[#lines + 1] = "~~~"
    if #(comparison.files or {}) >= 300 then
        lines[#lines + 1] = "GitHub returns at most 300 files. Use the worktree for a complete comparison."
    end
end

local function collect_feedback(items, pages, kind, login, since)
    for _, page in ipairs(pages) do
        for _, item in ipairs(page) do
            local author = type(item.user) == "table" and item.user.login or nil
            local timestamp = item.updated_at or item.submitted_at
            if item.state ~= "PENDING" and author ~= login and type(timestamp) == "string"
                and (not since or timestamp > since) then
                local description = kind
                if type(item.state) == "string" then description = description .. " (" .. item.state .. ")" end
                if type(item.path) == "string" then
                    description = description .. " · " .. item.path:gsub("%c", " ")
                    if type(item.line) == "number" then description = description .. ":" .. item.line end
                end
                items[#items + 1] = { description = description, author = author and "@" .. author or "Unknown author",
                    time = timestamp, body = item.body, url = type(item.html_url) == "string" and item.html_url or "" }
            end
        end
    end
end

local function changes()
    local pr = selected()
    if not pr then return end
    local login, host = snapshot.login, snapshot.host
    local baseline, source, since = memory.baseline(pr, login, checkpoints[pr.url])
    local repo = "repos/" .. pr.repository.nameWithOwner
    local pull = repo .. "/pulls/" .. pr.number
    local requests = {
        { name = "PR comments", endpoint = repo .. "/issues/" .. pr.number .. "/comments", kind = "Comment" },
        { name = "reviews", endpoint = pull .. "/reviews", kind = "Review" },
        { name = "inline comments", endpoint = pull .. "/comments", kind = "Inline comment" },
    }
    if baseline and baseline ~= pr.headRefOid then
        requests[#requests + 1] = { name = "code comparison", endpoint = repo .. "/compare/" .. baseline .. "..." .. pr.headRefOid }
    end
    local items, errors, remaining, comparison = {}, {}, #requests, nil
    local function finish()
        remaining = remaining - 1
        if remaining > 0 then return end
        table.sort(items, function(a, b)
            if a.time == b.time then return a.url < b.url end
            return a.time > b.time
        end)
        local title = since and ("Changes since " .. source .. " (" .. since .. ")") or "PR changes and feedback"
        local lines = { "# " .. label(pr), "", title, "", "## Feedback", "" }
        for _, item in ipairs(items) do
            vim.list_extend(lines, { "### " .. item.description .. " · " .. item.author .. " · " .. item.time, "", item.url })
            if type(item.body) == "string" and item.body ~= "" then
                lines[#lines + 1] = ""
                for _, line in ipairs(vim.split(item.body, "\r?\n")) do
                    lines[#lines + 1] = "    " .. line:gsub("%c", " ")
                end
            end
            lines[#lines + 1] = ""
        end
        if #items == 0 then
            local incomplete = errors["PR comments"] or errors.reviews or errors["inline comments"]
            vim.list_extend(lines, { incomplete and "No feedback in the available results." or "No new feedback.", "" })
        end
        vim.list_extend(lines, { "## Code changes", "" })
        append_comparison(lines, comparison, baseline, pr.headRefOid)
        if next(errors) then
            vim.list_extend(lines, { "", "## Unavailable", "" })
            for _, request in ipairs(requests) do
                if errors[request.name] then lines[#lines + 1] = "- " .. request.name end
            end
        end
        scratch("changes-since-review", lines)
        feedback("Opened changes for " .. label(pr) .. ".")
    end
    feedback("Loading changes for " .. label(pr) .. "...")
    for _, request in ipairs(requests) do
        local arguments = { "api", "--hostname", host }
        if request.kind then vim.list_extend(arguments, { "--paginate", "--slurp" }) end
        arguments[#arguments + 1] = request.endpoint
        command(arguments, function(output)
            local data = vim.json.decode(output)
            if request.kind then collect_feedback(items, data, request.kind, login, since)
            else comparison = data end
            finish()
        end, function()
            errors[request.name] = true
            finish()
        end)
    end
end

local author_actions = { conflicts = "Conflict resolution", respond = "Review response" }

local function open_worktree(pr, on_open, action)
    if not pr then return end
    if not vim.env.TMUX or vim.env.TMUX == "" then
        notify("Open Neovim inside tmux to use the worktree action."); return
    end
    if snapshot.host ~= "github.com" then notify("tsp-pr currently supports github.com repositories only."); return end
    if opening then notify("A PR worktree is already opening."); return end
    opening = true
    feedback("Preparing the worktree for " .. label(pr) .. "...")
    local directory = context_directory
    local login = snapshot.login
    -- Resolve fresh refs; tsp-pr keeps existing worktrees and their local changes.
    local fields = "baseRefName,headRefName,headRefOid"
        .. (on_open and ",author,state,mergeable" or "")
    command({ "pr", "view", pr.url, "--json", fields }, function(output)
        local refs = vim.json.decode(output)
        if refs.headRefOid ~= pr.headRefOid then
            opening = false
            notify("The head changed. Refresh and inspect the new snapshot before opening this worktree."); return
        end
        if on_open and refs.state ~= "OPEN" then
            opening = false
            notify("This action requires an open PR.", vim.log.levels.WARN)
            return
        end
        local author_action = author_actions[action]
        if author_action and (not refs.author or refs.author == vim.NIL or refs.author.login ~= login) then
            opening = false
            notify(author_action .. " requires an open PR that you authored.", vim.log.levels.WARN)
            return
        end
        if action == "conflicts" and refs.mergeable == "MERGEABLE" then
            opening = false
            feedback("GitHub reports no merge conflicts for " .. label(pr) .. ".")
            return
        end
        vim.system({ "tsp-pr", "--prepare-only", "--expected-head", pr.headRefOid, pr.repository.nameWithOwner,
            tostring(pr.number), refs.baseRefName, refs.headRefName },
            { cwd = directory, text = true }, vim.schedule_wrap(function(result)
                if result.code ~= 0 then
                    opening = false
                    notify(vim.trim(result.stderr), vim.log.levels.ERROR)
                    return
                end
                local path = result.stdout:gsub("\n$", "")
                if path == "" or vim.fn.isdirectory(path) ~= 1 then
                    opening = false
                    notify("tsp-pr did not return a valid worktree path.", vim.log.levels.ERROR)
                    return
                end
                if on_open then
                    on_open(path, refs)
                    return
                end
                vim.system({ "tsp", path }, { cwd = directory, text = true }, vim.schedule_wrap(function(session_result)
                    opening = false
                    if session_result.code ~= 0 then
                        notify(vim.trim(session_result.stderr), vim.log.levels.ERROR)
                    else
                        feedback("Opened the worktree for " .. label(pr) .. ".")
                    end
                end))
            end))
    end, function() opening = false end)
end

local function codex_prompt(pr, action)
    local prompt = {
        "PR: " .. pr.url,
        "Expected PR head: " .. pr.headRefOid,
        "Read the repository instructions and refresh the PR metadata before starting.",
        "Verify that the remote PR head and local HEAD match the expected head. Stop if either differs.",
    }
    if action == "conflicts" then
        vim.list_extend(prompt, {
            "Resolve this PR's conflicts by rebasing its branch onto the current base branch.",
            "You are authorized to fetch, rebase, resolve conflicts, run tests, and commit all intended resolution changes locally.",
            "First require a clean worktree and no unfinished Git operation. Preserve existing work and stop if these checks fail.",
            "Resolve the base repository, base branch, source repository, and source branch from fresh PR metadata, including forks.",
            "Record the remote source branch SHA before rebasing. It must match the expected PR head.",
            "Fetch the current base and rebase onto that exact fetched commit. Preserve the intent of both changes.",
            "If a resolution needs an unclear product decision, ask me in this interactive session and then continue.",
            "Run the relevant tests and inspect the complete resulting diff for unintended changes and conflict markers.",
            "Finish the rebase and commit all intended changes. Leave no staged, unstaged, or untracked resolution files.",
            "Verify that git status is clean and no rebase or merge remains in progress before declaring success.",
            "If tests fail or work remains blocked, explain the failure and do not claim the branch is ready to push.",
            "Do not push, post comments, or merge the PR without my explicit approval in this session.",
            "Show the final commits, resolution diff, test results, and exact force-push command for my inspection.",
            "Tell me that <localleader>po in PR Attention opens Neovim in this worktree for inspection.",
            "Target the fresh PR source repository and branch explicitly in that command, including for forks.",
            "Use --force-with-lease=refs/heads/<source-branch>:<recorded-remote-SHA>; never use plain --force.",
            "Stop for my review. The only remaining Git operation on success must be the force push, which I can approve or run myself.",
        })
    elseif action == "respond" then
        vim.list_extend(prompt, {
            "Use $pr-respond to assess reviewer feedback on this PR and propose numbered changes and replies.",
            "Ask for approval before making local changes or commits.",
            "Ask for separate final approval before pushing commits or posting replies.",
            "At final approval, show the worktree path and a :DiffviewOpen <expected-head>..<local-head> command with both commit SHAs.",
            "Tell me that <localleader>po in PR Attention opens Neovim in this worktree for inspection.",
            "End each proposed GitHub reply with this line: _Codex (AI) for Bart._",
        })
    else
        vim.list_extend(prompt, {
            "By pressing R, I authorize you to add your actionable findings to my pending GitHub review for this PR.",
            "Use $pr-post for the review and GitHub write procedure. Skip its draft approval step for this task.",
            "Reuse valid current-head /review findings or run /review. If /review is unavailable, review the current diff directly.",
            "Fetch my pending review body and every pending comment, including their IDs and diff targets.",
            "Critically review my pending comments against the current code as well as your own findings.",
            "Preserve existing pending comments and report any that need attention.",
            "Use Keep pending as the only review mode for this task. Never submit the review.",
            "Anchor each finding inline on a valid line in the current PR diff. Omit duplicate or resolved findings.",
            "If a finding has no valid diff anchor, use the pending review body only if you can preserve its existing text.",
            "Include this final line in each new comment and any text you add to the review body: _Codex (AI) for Bart._",
            "Before writing, revalidate the PR head, diff anchors, duplicates, and ownership of the pending review.",
            "Add actionable findings to my existing pending review or create one if needed. Write without waiting for confirmation.",
            "If no actionable findings remain, do not create an empty review.",
            "Verify that the review remains PENDING. Report the review ID or link, comments added, and any findings you could not add.",
        })
    end
    return table.concat(prompt, "\n")
end

local function tmux(arguments, callback)
    local argv = { "tmux" }
    vim.list_extend(argv, arguments)
    vim.system(argv, { text = true }, vim.schedule_wrap(function(result)
        if result.code ~= 0 then
            opening = false
            notify("Cannot open Codex window: " .. vim.trim(result.stderr or "tmux failed"), vim.log.levels.ERROR)
            return
        end
        callback(result.stdout or "")
    end))
end

local function prepare_worktree_session(pr, path, callback)
    vim.system({ "tsp", "--prepare-only", path }, { text = true }, vim.schedule_wrap(function(result)
        local session = vim.trim(result.stdout or "")
        if result.code ~= 0 or not session:match("^%$%d+$") then
            opening = false
            local message = vim.trim(result.stderr or "")
            notify(message ~= "" and message or "tsp did not return a PR session ID.", vim.log.levels.ERROR)
            return
        end
        tmux({ "set-option", "-t", session, "@pr_attention_worktree_url", pr.url }, function() callback(session) end)
    end))
end

local function worktree_session(pr, callback)
    local legacy_name = "codex-" .. pr.repository.nameWithOwner:gsub("/", "-") .. "-" .. pr.number
    local format = table.concat({ "#{session_id}", "#{@pr_attention_worktree_url}", "#{@pr_attention_response_url}",
        "#{@pr_attention_url}", "#{@pr_attention_action}", "#{window_name}", "#{pane_start_path}" }, "\t")
    tmux({ "list-panes", "-a", "-F", format }, function(output)
        local legacy_path
        for _, line in ipairs(vim.split(output, "\n", { trimempty = true })) do
            local session, worktree_url, response_url, url, action, name, path =
                unpack(vim.split(line, "\t", { plain = true }))
            if worktree_url == pr.url or (worktree_url == "" and response_url == pr.url) then
                callback(session)
                return
            end
            if url == pr.url and action == "" and name == legacy_name then legacy_path = path end
        end
        if legacy_path and vim.fn.isdirectory(legacy_path) == 1 then
            prepare_worktree_session(pr, legacy_path, callback)
        else
            callback(nil)
        end
    end)
end

local function open_pr_editor()
    local pr = selected()
    if not pr then return end
    if not vim.env.TMUX or vim.env.TMUX == "" then
        open_worktree(pr)
        return
    end
    if opening then feedback("A PR window is already opening."); return end
    opening = true
    worktree_session(pr, function(session)
        if session then
            tmux({ "switch-client", "-t", session .. ":nvim" }, function() opening = false end)
        else
            opening = false
            open_worktree(pr)
        end
    end)
end

local function launch_codex(pr, action, path, session)
    local name = "codex-" .. pr.repository.nameWithOwner:gsub("/", "-") .. "-" .. pr.number
    local suffix = ({ review = " [reviewing]", conflicts = " [conflicts]", respond = " [respond]" })[action]
    local window_name = name .. suffix
    -- Multiple command arguments make tmux execute Codex directly, without shell interpolation.
    local arguments = { "new-window", "-d", "-P", "-F", "#{pane_id}", "-t", session .. ":",
        "-n", window_name, "-c", path, "codex", "--cd", path }
    if action == "review" then
        local notifier = vim.fn.expand("~/dotfiles-linux/bin/tmux-pr-review-notify")
        local prompt_prefix = "PR: " .. pr.url .. "\nExpected PR head: " .. pr.headRefOid
        local command = { notifier, name, label(pr), prompt_prefix }
        vim.list_extend(arguments, { "-c", "notify=" .. vim.json.encode(command) })
    end
    arguments[#arguments + 1] = codex_prompt(pr, action)
    tmux(arguments, function(created)
        local pane = created:match("^(%%%d+)%s*$")
        if not pane then
            opening = false
            notify("tmux did not return the Codex pane ID.", vim.log.levels.ERROR)
            return
        end
        tmux({ "set-option", "-p", "-t", pane, "@pr_attention_url", pr.url, ";",
            "set-option", "-p", "-t", pane, "@pr_attention_action", action }, function()
            opening = false
            if action == "review" then
                notify(label(pr) .. " review started.")
            else
                notify(label(pr) .. " " .. author_actions[action]:lower() .. " started. Press <localleader>po to open its editor.")
            end
        end)
    end)
end

local function start_codex(action)
    local pr = selected()
    if not pr then return end
    local source = vim.env.TMUX_PANE
    if not vim.env.TMUX or vim.env.TMUX == "" or not source or source == "" then
        notify("Open Neovim inside tmux to use the Codex actions.", vim.log.levels.WARN)
        return
    end
    if opening then feedback("A PR window is already opening."); return end
    if vim.fn.executable("tmux") ~= 1 or vim.fn.executable("codex") ~= 1 then
        notify("The tmux and codex executables are required.", vim.log.levels.ERROR)
        return
    end
    opening = true
    local function prepare(session)
        opening = false
        local author_action = author_actions[action]
        if author_action and (not pr.author or pr.author == vim.NIL or pr.author.login ~= snapshot.login) then
            notify(author_action .. " is available for your own PRs only.", vim.log.levels.WARN)
            return
        end
        open_worktree(pr, function(path)
            if author_action then
                prepare_worktree_session(pr, path, function(target) launch_codex(pr, action, path, target) end)
            else
                launch_codex(pr, action, path, session)
            end
        end, action)
    end
    local fields = {
        "#{session_id}", "#{pane_id}", "#{pane_dead}", "#{@pr_attention_url}",
        "#{@pr_attention_action}", "#{window_name}", "#{@pr_attention_response_url}",
    }
    tmux({ "list-panes", "-a", "-F", table.concat(fields, "\t") }, function(output)
        local session
        for _, line in ipairs(vim.split(output, "\n", { trimempty = true })) do
            local owner_session, pane, dead, url, pane_action, name, response_url =
                unpack(vim.split(line, "\t", { plain = true }))
            if pane == source then session = owner_session end
            if dead == "0" and url == pr.url then
                if pane_action == "" then
                    -- Existing windows from before action metadata use these names and markers.
                    if name:match(" %[reviewing%]$") or name:match(" %[done%]$") then pane_action = "review"
                    elseif response_url == pr.url then pane_action = "respond"
                    else pane_action = "conflicts" end
                end
                if pane_action == action then
                    tmux({ "switch-client", "-t", pane }, function() opening = false end)
                    return
                end
            end
        end
        if session then
            prepare(session)
        else
            opening = false
            notify("Cannot identify the current tmux session.", vim.log.levels.ERROR)
        end
    end)
end

function M.refresh(force)
    if loading and not force then feedback("A queue refresh is already in progress."); return end
    loading = true
    generation = generation + 1
    local request = generation
    local request_directory = vim.fn.getcwd()
    progress_notice(snapshot and "Refreshing PR queue..." or "Loading PR queue...")
    require("helpers.pr_inbox").collect(function(result)
        if request ~= generation then return end
        context_directory = request_directory
        loading, snapshot, checkpoints = false, result, {}
        for _, pr in ipairs(result.prs) do
            local record, err = memory.read(result.host, result.login, pr.url)
            checkpoints[pr.url] = record
            if err then notify(err, vim.log.levels.WARN) end
        end
        render()
        refresh_result("PR queue refreshed.")
    end, function(message)
        if request ~= generation then return end
        loading = false
        refresh_result("Refresh failed. " .. (snapshot and "The previous snapshot remains visible. " or "")
            .. message, vim.log.levels.ERROR)
    end)
end

function M.open()
    if not board or not vim.api.nvim_buf_is_valid(board) then
        board = vim.api.nvim_create_buf(false, true)
        vim.api.nvim_buf_set_name(board, "pr-attention://daily")
        vim.bo[board].bufhidden = "hide"
        vim.bo[board].swapfile = false
        vim.bo[board].filetype = "pr_attention"
        vim.api.nvim_create_autocmd("BufWinEnter", { buffer = board, callback = function() board_window(false) end })
        vim.api.nvim_create_autocmd("BufWinLeave", { buffer = board, callback = function() board_window(true) end })
        vim.api.nvim_create_autocmd({ "CursorMoved", "BufEnter" }, { buffer = board, callback = show_details })
        local actions = {
            ["<CR>"] = function()
                local pr = selected()
                if pr then
                    feedback("Opening " .. label(pr) .. " in Octo...")
                    require("octo.utils").get_pull_request(pr.number, pr.repository.nameWithOwner)
                end
            end,
            d = function() checkpoint(false) end,
            s = function() checkpoint(true) end,
            u = function()
                local pr = selected()
                if not pr then return end
                local ok, err = memory.clear(snapshot.host, snapshot.login, pr.url)
                if not ok then notify(err, vim.log.levels.ERROR); return end
                checkpoints[pr.url] = nil
                render()
                feedback("Cleared the local checkpoint for " .. label(pr) .. ".")
            end,
            ["<C-r>"] = M.refresh,
            a = function()
                show_all = not show_all
                render()
                feedback(show_all and "Showing all PRs." or "Showing PRs that need attention.")
            end,
            D = changes, ["<localleader>po"] = open_pr_editor,
            R = function() start_codex("review") end,
            F = function() start_codex("conflicts") end,
            A = function() start_codex("respond") end,
            m = function() merge_pr(false) end,
            M = function() merge_pr(true) end,
            ["?"] = show_keys,
            ["<C-b>"] = function()
                local pr = selected()
                if not pr then return end
                local process, err = vim.ui.open(pr.url)
                if not process then notify(tostring(err), vim.log.levels.ERROR); return end
                feedback("Asked the browser to open " .. label(pr) .. ".")
            end,
            ["<C-c>"] = function() vim.cmd("enew"); feedback("Closed PR attention.") end,
        }
        for key, action in pairs(actions) do
            vim.keymap.set("n", key, action, { buffer = board, silent = true, desc = "PR attention: " .. key })
        end
    end
    vim.api.nvim_set_current_buf(board)
    board_window(false)
    render()
    M.refresh()
end

function M.setup()
    vim.api.nvim_create_user_command("PrAttention", M.open, { desc = "Daily PR queue with local review checkpoints" })
end

return M
