local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":h:h")
vim.opt.rtp:append(root)
local memory = require("helpers.pr_attention_state")
local temporary = vim.fn.tempname()
vim.env.XDG_STATE_HOME = temporary

local function pr()
    return { url = "https://github.com/example/project/pull/42", number = 42, title = "Example",
        repository = { nameWithOwner = "example/project" }, author = { login = "colleague" },
        headRefOid = string.rep("b", 40), updatedAt = "2026-11-06T10:00:00Z", isDraft = false,
        inbox_categories = { "review", "followup" }, reviews = { nodes = {
            { author = { login = "bart" }, state = "COMMENTED", submittedAt = "2026-11-05T10:00:00Z",
                commit = { oid = string.rep("a", 40) } },
        } } }
end

local item = pr()
local group, status = memory.describe(item, "bart")
assert(group == "review" and status == "UPDATED", "Submitted reviews establish the initial baseline")
-- A saved checkpoint from before the mark-checked action was removed.
local checkpoint_dir = vim.fs.joinpath(temporary, "codex", "pr-attention", "github.com", "bart", "checkpoints")
vim.fn.mkdir(checkpoint_dir, "p")
local record = { version = 1, host = "github.com", login = "bart", url = item.url, head = item.headRefOid,
    checked_at = "2026-11-06T10:00:00Z", fingerprint = memory.fingerprint(item),
    baseline_head = item.headRefOid, baseline_at = "2026-11-06T10:00:00Z" }
vim.fn.writefile({ vim.json.encode(record) }, vim.fs.joinpath(checkpoint_dir, vim.fn.sha256(item.url) .. ".json"))
assert(record.baseline_head == item.headRefOid)
local stored = assert(memory.read("github.com", "bart", item.url))
assert(select(2, memory.describe(item, "bart", stored)) == "CHECKED")
assert(not memory.read("github.com", "someone-else", item.url), "Accounts cannot share checkpoints")
assert(not memory.read("enterprise.example", "bart", item.url), "Hosts cannot share checkpoints")

local reordered = vim.json.decode(vim.json.encode(item))
assert(memory.fingerprint(reordered) == record.fingerprint, "Fingerprint survives JSON round trips")
reordered.title = "An unrelated title edit"
assert(memory.fingerprint(reordered) == record.fingerprint, "Unrelated fields alone do not invalidate a checkpoint")

item.updatedAt = "2026-11-06T11:00:00Z"
assert(select(2, memory.describe(item, "bart", stored)) == "ACTIVITY", "Feedback can change at an unchanged head")
item.headRefOid = string.rep("c", 40)
assert(select(2, memory.describe(item, "bart", stored)) == "UPDATED")
local deferred = assert(memory.defer("github.com", "bart", item, os.time() + 3600))
assert(select(2, memory.describe(item, "bart", deferred)) == "SNOOZED")
assert(memory.baseline(item, "bart", deferred) == stored.baseline_head, "Deferral must not advance the assessed head")
assert(select(2, memory.describe(item, "bart", deferred, os.time() + 7200)) == "UPDATED", "Due deferrals become eligible")
item.updatedAt = "2026-11-06T12:00:00Z"
assert(select(2, memory.describe(item, "bart", deferred)) ~= "SNOOZED", "New activity ends a deferral")

assert(memory.clear("github.com", "bart", item.url))
local no_assessment = assert(memory.defer("github.com", "bart", item, os.time() + 3600))
assert(memory.baseline(item, "bart", no_assessment) == string.rep("a", 40), "Snoozing alone is not an assessment")

item.author.login = "bart"
assert(memory.describe(item, "bart") == "waiting", "Authored PRs use their own inbox section")
item.reviews.nodes = {}
item.comments = { nodes = { { author = { login = "reviewer" }, updatedAt = "2026-11-06T11:00:00Z" } } }
assert(select(2, memory.describe(item, "bart")) == "ACTIVITY", "Ordinary comments on authored PRs cannot be hidden as waiting")
item.comments.nodes = {}
item.reviews.nodes = { { author = { login = "reviewer" }, state = "COMMENTED", submittedAt = "2026-11-06T11:00:00Z" } }
assert(select(2, memory.describe(item, "bart")) == "ACTIVITY", "COMMENTED reviews need inspection without CHANGES_REQUESTED")

local function connection(nodes)
    return { nodes = nodes or {}, pageInfo = { hasNextPage = false } }
end
local authored = pr()
authored.author.login = "bart"
authored.reviewDecision = "REVIEW_REQUIRED"
authored.reviewRequests, authored.latestReviews, authored.latestOpinionatedReviews = connection(), connection(), connection()
assert(memory.review_requests(authored, "bart").request, "A required review with no pending request must need a request")
assert(select(2, memory.describe(authored, "bart")) == "ACTION")
local function review(reviewer, state, current)
    return { author = { login = reviewer }, state = state,
        commit = { oid = current and authored.headRefOid or string.rep("a", 40) } }
end
authored.latestReviews = connection({
    review("waiting", "CHANGES_REQUESTED", false),
    review("respond", "COMMENTED", true),
    review("rerequest", "CHANGES_REQUESTED", false),
    review("valid-approval", "APPROVED", true),
})
authored.latestOpinionatedReviews = connection({ review("respond", "CHANGES_REQUESTED", true) })
authored.reviewRequests = connection({ { requestedReviewer = { login = "waiting" } },
    { requestedReviewer = { slug = "team", organization = { login = "example" } } } })
local status = memory.review_requests(authored, "bart")
assert(vim.deep_equal(status.waiting, { "example/team", "waiting" })
    and vim.deep_equal(status.rerequest, { "rerequest" }) and vim.deep_equal(status.address, { "respond" })
    and not status.request and not status.incomplete, "Pending, old-head, and current-head decisions must stay distinct")
local before_request = memory.fingerprint(authored)
table.insert(authored.reviewRequests.nodes, { requestedReviewer = { login = "rerequest" } })
assert(#memory.review_requests(authored, "bart").rerequest == 0
    and memory.fingerprint(authored) ~= before_request, "A pending re-request must clear the reminder and invalidate a checkpoint")
table.remove(authored.reviewRequests.nodes)
authored.reviewRequests.pageInfo.hasNextPage = true
status = memory.review_requests(authored, "bart")
assert(status.incomplete and #status.waiting == 2 and #status.rerequest == 0 and not status.request,
    "Incomplete request data must preserve known pending requests and suppress guesses")
authored.reviewRequests.pageInfo.hasNextPage = false
authored.isDraft = true
assert(not memory.review_requests(authored, "bart"), "Drafts must not prompt for review requests")
authored.isDraft = false

local approvals = pr()
local previous_fingerprint = memory.fingerprint(approvals)
approvals.latestOpinionatedReviews = connection({ review("alice", "APPROVED", true) })
approvals.reviewRequests = connection({ { requestedReviewer = { login = "ben" } } })
assert(vim.deep_equal({ memory.approval_counts(approvals) }, { 1, 2 }))
assert(memory.fingerprint(approvals) == previous_fingerprint, "Approval labels must preserve existing checkpoints")
table.insert(approvals.latestOpinionatedReviews.nodes, review("ben", "APPROVED", true))
assert(vim.deep_equal({ memory.approval_counts(approvals) }, { 1, 2 }), "A re-requested reviewer still has a pending review")
approvals.reviewRequests = connection()
assert(vim.deep_equal({ memory.approval_counts(approvals) }, { 2, 2 }), "Both reviewers have approved")
approvals.reviewRequests.nodes = { { requestedReviewer = { slug = "team", organization = { login = "example" } } } }
local approved, total, note = memory.approval_counts(approvals)
assert(approved == 2 and total == nil and note == "Team review pending")
approvals.reviewRequests.pageInfo.hasNextPage = true
approved, total, note = memory.approval_counts(approvals)
assert(approved == 2 and total == nil and note == "Approval data incomplete")

-- Exercise the board through its real buffer mappings, with synthetic read-only discovery.
local callbacks, on_error
local notifications, actual_notify = {}, vim.notify
vim.notify = function(message, level, options)
    notifications[#notifications + 1] = { message = message, level = level, options = options }
end
package.loaded["helpers.pr_inbox"] = { collect = function(success, failure) callbacks, on_error = success, failure end }
package.loaded["helpers.pr_attention"] = nil
local board = require("helpers.pr_attention")
board.open()
local buffer = vim.api.nvim_get_current_buf()
local function content() return table.concat(vim.api.nvim_buf_get_lines(buffer, 0, -1, false), "\n") end
local initial_notice = notifications[#notifications]
assert(initial_notice.message == "Loading PR queue..." and initial_notice.options.timeout == false)
local notification_count = #notifications
board.refresh()
assert(#notifications == notification_count + 1
    and notifications[#notifications].options.id ~= initial_notice.options.id,
    "A repeated refresh must explain the busy state without replacing the loader")
assert(not content():find("Loading", 1, true), "Loading belongs in notifications, not the board")
on_error("Synthetic initial failure")
assert(notifications[#notifications].level == vim.log.levels.ERROR)
assert(not notifications[#notifications].message:find("previous snapshot", 1, true),
    "An initial failure must not claim that a previous snapshot exists")
board.refresh()
item = pr()
callbacks({ host = "github.com", login = "bart", updated_at = os.time(), prs = { item }, coverage = {} })
local completed_notice = notifications[#notifications]
assert(completed_notice.options.id == initial_notice.options.id and completed_notice.options.timeout ~= false,
    "A successful refresh must replace the persistent loader with a temporary result")
local function action(key)
    for _, mapping in ipairs(vim.api.nvim_buf_get_keymap(buffer, "n")) do
        if mapping.lhs == key then return mapping.callback() end
    end
    error("Missing mapping: " .. key)
end
for _, mapping in ipairs(vim.api.nvim_buf_get_keymap(buffer, "n")) do
    assert(mapping.lhs ~= "D" and mapping.lhs ~= "d" and mapping.lhs ~= ",f", "Removed mappings must stay absent")
end
vim.api.nvim_win_set_cursor(0, { 1, 0 })
local before_invalid_action = content()
action("s")
assert(content() == before_invalid_action and notifications[#notifications].message:find("No PR selected", 1, true),
    "An action on the header must explain why it did nothing")
for line, text in ipairs(vim.api.nvim_buf_get_lines(buffer, 0, -1, false)) do
    if text:find("project#42", 1, true) then vim.api.nvim_win_set_cursor(0, { line, 0 }); break end
end
action("s")
assert(content():find("0 to inspect", 1, true), "Deferring a snapshot hides its local queue item")
action("a")
assert(content():find("󰒲", 1, true), "Deferred items remain inspectable with their status icon")
assert(notifications[#notifications].message == "Showing all inbox PRs.", "The filter key must acknowledge the new state")
action("<C-C>")
assert(vim.api.nvim_get_current_buf() ~= buffer, "The close shortcut must leave the queue")
board.open()
assert(notifications[#notifications].message == "Refreshing PR queue...", "Returning must start a refresh")
assert(not content():find("refreshing", 1, true), "Refresh progress must not alter the board")
local previous_content = content()
local opened
package.loaded["octo.utils"] = { get_pull_request = function(number, repository)
    opened = repository .. "#" .. number
end }
assert(vim.fn.search("project#42", "cw") > 0, "The previous PR row must be visible on return")
action("<CR>")
assert(opened == "example/project#42", "The displayed PR must open while the refresh is pending")
local open_in_browser = vim.ui.open
local opened_url
vim.ui.open = function(url)
    opened_url = url
    return {}
end
action("<C-B>")
vim.ui.open = open_in_browser
assert(opened_url == item.url, "The browser shortcut must open the selected PR URL")
on_error("Synthetic network failure")
assert(content() == previous_content, "A failed refresh must preserve the previous board")
local failed_notice = notifications[#notifications]
assert(failed_notice.message:find("Synthetic network failure", 1, true)
    and failed_notice.level == vim.log.levels.ERROR
    and failed_notice.options.id == initial_notice.options.id and failed_notice.options.timeout ~= false,
    "A failed refresh must replace the persistent loader with an error notification")

local actual_system = vim.system
package.loaded["octo.config"] = { values = { gh_cmd = "gh" } }
local actual_confirm = vim.fn.confirm
local decision, prompt, merge_argv, finish_merge = 2
vim.fn.confirm = function(message, _, default)
    assert(default == 2, "Merge confirmation must default to No")
    prompt = message
    return decision
end
package.loaded["octo.config"].values.default_merge_method = "squash"
vim.system = function(argv, _, callback)
    merge_argv, finish_merge = argv, callback
end
assert(vim.fn.search("project#42", "cw") > 0)
action("m")
assert(prompt:find("example/project#42", 1, true) and not merge_argv, "Canceling must skip the merge")
decision = 1
item.isDraft = true
action("M")
assert(not merge_argv and notifications[#notifications].level == vim.log.levels.WARN, "Drafts cannot be merged")
item.isDraft = false
action("m")
assert(vim.deep_equal(merge_argv, { "gh", "pr", "merge", item.url, "--squash", "--match-head-commit", item.headRefOid }))
action("M")
assert(merge_argv[#merge_argv] == item.headRefOid, "A second merge must wait for the first to finish")
finish_merge({ code = 1, stderr = "Head commit changed" })
assert(vim.wait(100, function() return notifications[#notifications].message == "Head commit changed" end))
action("M")
assert(vim.deep_equal(merge_argv,
    { "gh", "pr", "merge", item.url, "--squash", "--match-head-commit", item.headRefOid, "--auto" }))
local previous_collect = callbacks
finish_merge({ code = 0, stderr = "Auto-merge enabled" })
assert(vim.wait(100, function() return callbacks ~= previous_collect end), "A successful merge must refresh the queue")
assert(notifications[#notifications - 1].message == "Auto-merge enabled")
callbacks({ host = "github.com", login = "bart", updated_at = os.time(), prs = { item }, coverage = {} })
vim.fn.confirm = actual_confirm
vim.system = actual_system
vim.notify = actual_notify

-- Selection details must not move PR rows or intercept normal cursor movement.
vim.api.nvim_set_current_buf(buffer)
local second = pr()
second.url, second.number, second.reviews = "https://github.com/example/project/pull/43", 43, { nodes = {} }
second.updatedAt = vim.NIL
second.author = vim.NIL
second.isDraft = true
second.latestOpinionatedReviews = connection()
second.reviewRequests = connection({ { requestedReviewer = { login = "alice" } } })
item.additions, item.deletions = 34, 12
item.baseRefName, item.reviewDecision = "develop", "APPROVED"
item.latestOpinionatedReviews = connection({ review("alice", "APPROVED", true) })
item.reviewRequests = connection({ { requestedReviewer = { login = "ben" } } })
item.commits = { nodes = { { commit = { statusCheckRollup = { state = "SUCCESS" } } } } }
second.commits = { nodes = { { commit = { statusCheckRollup = vim.NIL } } } }
board.refresh()
callbacks({ host = "github.com", login = "bart", updated_at = os.time(), prs = { item, second }, coverage = {} })
local function details()
    return vim.api.nvim_buf_get_extmarks(buffer, vim.api.nvim_create_namespace("PrAttentionDetails"),
        0, -1, { details = true })
end
local positions = {}
local board_lines = vim.api.nvim_buf_get_lines(buffer, 0, -1, false)
assert(not content():find("+34", 1, true), "Diff counts belong in the selection details")
for line, value in ipairs(board_lines) do
    if value:find("project#42", 1, true) then
        positions[1] = line
        assert(value:find("6 Nov", 1, true), "The PR row must show the day and abbreviated month")
        assert(value:match("project#42  @colleague  6 Nov"), "The PR row must show the author in its own column")
        assert(value:find("◐ 1/2", 1, true) < value:find("project#42", 1, true))
    elseif value:find("project#43", 1, true) then
        positions[2] = line
        assert(value:match("project#43  —" .. string.rep(" ", 11) .. "—"),
            "The author and date columns must stay aligned when their values are missing")
        assert(not value:find("", 1, true), "The separate draft column is obsolete")
        assert(value:find("○ 0/1", 1, true) < value:find("project#43", 1, true))
    end
end
assert(#positions == 2, "Both PR rows must be visible")
local stable_content = content()
vim.api.nvim_win_set_cursor(0, { 1, 0 })
vim.api.nvim_exec_autocmds("CursorMoved", { buffer = buffer })
assert(#details() == 0, "Ordinary details stay hidden when no PR is selected")
for _, line in ipairs(positions) do
    vim.api.nvim_win_set_cursor(0, { line, 0 })
    vim.api.nvim_exec_autocmds("CursorMoved", { buffer = buffer })
    local marks = details()
    local next_line = board_lines[line + 1] or ""
    local wrapped_title = next_line:match("^%s+.*Example$") and not next_line:find("project#", 1, true)
    local detail_row = wrapped_title and line or line - 1
    assert(#marks == 1 and marks[1][2] == detail_row, "Only the selected PR must show ordinary details")
    assert(content() == stable_content and vim.api.nvim_win_get_cursor(0)[1] == line,
        "Selection details must preserve buffer rows and cursor position")
    local text = vim.inspect(marks[1][4].virt_lines)
    if line == positions[1] then
        assert(text:find("@colleague", 1, true) and text:find("develop", 1, true)
            and text:find("CI passed", 1, true) and text:find("✓", 1, true),
            "Selected details must show the author, base branch, CI result, and review state")
        assert(text:find("Last activity 2026-11-06 10:00:00 UTC", 1, true),
            "Selected details must show the full GitHub activity timestamp")
        assert(text:find("+34", 1, true) and text:find("−12", 1, true), "Selected details must show the diff counts")
    else
        assert(text:find("Draft", 1, true), "Draft status remains available for a requested review")
        assert(text:find("CI not reported", 1, true) and not text:find("CI passed", 1, true),
            "Missing CI metadata must never imply success")
        assert(text:find("Last activity unavailable", 1, true), "Missing activity must be explicit in the details")
    end
end

local function sort_fixture(number, categories, updated_at, additions)
    local entry = pr()
    entry.number, entry.url = number, "https://github.com/example/project/pull/" .. number
    entry.inbox_categories, entry.updatedAt = categories, updated_at
    entry.additions, entry.deletions = additions, 0
    return entry
end
local newest = sort_fixture(44, { "review" }, "2026-12-10T10:00:00Z", 100)
newest.latestOpinionatedReviews, newest.reviewRequests = connection({ review("alice", "APPROVED", true) }), connection()
local team_review = sort_fixture(45, { "team", "followup" }, "2026-12-01T10:00:00Z", 100)
local smaller = sort_fixture(46, { "team" }, "2026-11-01T10:00:00Z", 1)
local sort_snapshot = { host = "github.com", login = "bart", updated_at = os.time(),
    prs = { item, second, newest, team_review, smaller }, coverage = {} }
board.refresh()
callbacks(sort_snapshot)
assert(content():find("10 Dec", 1, true), "Two-digit days must fit in the date column")
assert(content():find("✓ 1/1", 1, true), "Only full approval uses the check mark in the count column")
local actual_select = vim.ui.select
local sort_label, sort_prompt
vim.ui.select = function(items, options, callback)
    sort_prompt = options.prompt
    for _, entry in ipairs(items) do
        if options.format_item(entry) == sort_label then callback(entry); return end
    end
    callback(nil)
end
local function locate(text)
    for line, value in ipairs(vim.api.nvim_buf_get_lines(buffer, 0, -1, false)) do
        if value:find(text, 1, true) then return line end
    end
    error("Missing row: " .. text)
end
vim.api.nvim_win_set_cursor(0, { locate("project#42"), 0 })
sort_label = "Newest activity"
action("S")
assert(sort_prompt == "Sort Needs your review")
assert(locate("project#44") < locate("project#42") and locate("project#42") < locate("project#43"))
assert(vim.api.nvim_win_get_cursor(0)[1] == locate("project#42"), "Sorting must keep the selected PR under the cursor")
assert(locate("project#45") < locate("project#46"), "Sorting one group must leave other groups in their own order")
vim.api.nvim_win_set_cursor(0, { locate("Needs your teams' review"), 0 })
sort_label = "Smallest diff"
action("S")
assert(sort_prompt == "Sort Needs your teams' review" and locate("project#46") < locate("project#45"))
assert(vim.api.nvim_win_get_cursor(0)[1] == locate("Needs your teams' review"), "Sorting must keep the heading under the cursor")
board.refresh()
callbacks(sort_snapshot)
assert(locate("project#44") < locate("project#42") and locate("project#46") < locate("project#45"),
    "Refresh must preserve each group's sort order")
vim.ui.select = actual_select

board.refresh()
callbacks({ host = "github.com", login = "bart", updated_at = os.time(), prs = { authored }, coverage = {} })
vim.api.nvim_win_set_cursor(0, { 1, 0 })
vim.api.nvim_exec_autocmds("CursorMoved", { buffer = buffer })
local request_details = vim.inspect(details())
assert(content():match("project#42  @bart"), "The author column must show the login for your own PRs")
assert(request_details:find("Consider re-requesting @rerequest", 1, true), "Re-request reminder must display without selection")
for line, text in ipairs(vim.api.nvim_buf_get_lines(buffer, 0, -1, false)) do
    if text:find("project#42", 1, true) then vim.api.nvim_win_set_cursor(0, { line, 0 }); break end
end
vim.api.nvim_exec_autocmds("CursorMoved", { buffer = buffer })
request_details = vim.inspect(details())
assert(request_details:find("Waiting on @waiting", 1, true) and request_details:find("Address feedback from @respond", 1, true),
    "Selecting an authored PR must show pending reviewers and current-head feedback")

-- GitHub's inbox sections appear in order, and waiting work shows in the default view.
local inbox_sections = {
    { "Needs your review", { inbox_categories = { "review", "team" } } },
    { "Needs your teams' review", { inbox_categories = { "team", "followup" } } },
    { "Your drafts", { isDraft = true } },
    { "Waiting for review or checks", { reviewDecision = "REVIEW_REQUIRED" } },
    { "Needs action", { mergeStateStatus = "BEHIND" } },
    { "Ready to merge", { mergeStateStatus = "CLEAN", mergeable = "MERGEABLE" } },
    { "Merging", { isInMergeQueue = true, reviewDecision = "REVIEW_REQUIRED" } },
}
local inbox_prs = { sort_fixture(60, { "followup" }, "2026-12-01T10:00:00Z", 1) }
for i, section in ipairs(inbox_sections) do
    local entry = sort_fixture(60 + i, {}, "2026-12-01T10:00:00Z", 1)
    if i > 2 then entry.author.login = "bart" end
    inbox_prs[#inbox_prs + 1] = vim.tbl_extend("force", entry, section[2])
end
action("a")
board.refresh()
callbacks({ host = "github.com", login = "bart", updated_at = os.time(), prs = inbox_prs, coverage = {} })
local previous_row = 0
for i, section in ipairs(inbox_sections) do
    local heading = locate("  " .. section[1] .. "  1")
    local row = locate("project#" .. (60 + i))
    assert(heading > previous_row and heading < row, "Inbox order or classification changed for " .. section[1])
    previous_row = row
end
for _, old in ipairs({ "Review follow-ups", "Your PRs", "project#60" }) do
    assert(not content():find(old, 1, true), old .. " should be absent from the inbox")
end

local comment_followup = sort_fixture(68, { "followup" }, "2026-12-01T10:00:00Z", 1)
comment_followup.headRefOid = comment_followup.reviews.nodes[1].commit.oid
comment_followup.recentComments = connection({
    { author = { login = "colleague" }, updatedAt = "2026-11-06T10:00:00Z" },
    { author = { login = "bart" }, updatedAt = "2026-11-07T10:00:00Z" },
})
local no_followup = sort_fixture(69, { "followup" }, "2026-12-01T10:00:00Z", 1)
no_followup.headRefOid = no_followup.reviews.nodes[1].commit.oid
no_followup.comments = connection({ { author = { login = "bart" }, updatedAt = "2026-11-06T10:00:00Z" } })
vim.list_extend(inbox_prs, { comment_followup, no_followup })
board.refresh()
callbacks({ host = "github.com", login = "bart", updated_at = os.time(), prs = inbox_prs, coverage = {} })
assert(not content():find("project#68", 1, true), "Follow-ups are hidden by default")
action("F")
local followup_heading = locate("  Review follow-ups  2")
assert(followup_heading > locate("project#67") and locate("project#60") > followup_heading)
assert(locate("project#68") > followup_heading, "A later conversation comment must surface at the same head")
assert(not content():find("project#69", 1, true), "General activity and your own comments must not create a follow-up")
vim.api.nvim_win_set_cursor(0, { locate("project#68"), 0 })
action("s")
assert(not content():find("project#68", 1, true), "A deferral hides the visible follow-up")
comment_followup.recentComments.nodes[1].updatedAt = "2099-01-01T00:00:00Z"
board.refresh()
callbacks({ host = "github.com", login = "bart", updated_at = os.time(), prs = inbox_prs, coverage = {} })
assert(locate("project#68") > locate("Review follow-ups"), "New activity must resurface a deferred PR")
inbox_prs[1].inbox_categories = { "review", "followup" }
board.refresh()
callbacks({ host = "github.com", login = "bart", updated_at = os.time(), prs = inbox_prs, coverage = {} })
assert(locate("project#60") < locate("Needs your teams' review"), "A review request takes precedence over a follow-up")
assert(locate("  Review follow-ups  1") < locate("project#68"), "A re-requested PR must appear only once")
action("F")
assert(not content():find("Review follow-ups", 1, true) and not content():find("project#68", 1, true))
assert(content():find("project#60", 1, true), "Turning off follow-ups must leave review requests visible")

vim.fn.delete(temporary, "rf")
print("PASS: review baselines, activity, deterministic fingerprints, account isolation, deferrals, persistence, and board actions")
