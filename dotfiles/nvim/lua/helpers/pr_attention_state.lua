local M = {}
local inbox = require("helpers.pr_inbox_state")

local function present(value)
    return value ~= nil and value ~= vim.NIL
end

function M.last_review(pr, login)
    local latest
    for _, review in ipairs((pr.reviews or {}).nodes or {}) do
        if present(review.author) and review.author.login == login and present(review.submittedAt)
            and present(review.commit) and (not latest or review.submittedAt > latest.submittedAt) then
            latest = review
        end
    end
    return latest
end

local function canonical(value)
    if type(value) ~= "table" then return vim.json.encode(value) end
    local parts = {}
    if vim.islist(value) then
        for _, item in ipairs(value) do parts[#parts + 1] = canonical(item) end
        return "[" .. table.concat(parts, ",") .. "]"
    end
    local keys = vim.tbl_keys(value)
    table.sort(keys)
    for _, key in ipairs(keys) do parts[#parts + 1] = vim.json.encode(key) .. ":" .. canonical(value[key]) end
    return "{" .. table.concat(parts, ",") .. "}"
end

function M.fingerprint(pr)
    -- updatedAt is an activity signal, not proof of a reply needing a response.
    return vim.fn.sha256(canonical({ head = pr.headRefOid, activity = pr.updatedAt, decision = pr.reviewDecision,
        mergeable = pr.mergeable, merge_state = pr.mergeStateStatus, draft = pr.isDraft, checks = pr.commits,
        reviews = pr.reviews, comments = pr.comments, recent_comments = pr.recentComments,
        requests = pr.timelineItems, categories = pr.inbox_categories,
        -- Only authored PRs include these connections in existing checkpoints.
        pending_reviews = pr.latestReviews and pr.reviewRequests, latest_reviews = pr.latestReviews,
        opinionated_reviews = pr.latestReviews and pr.latestOpinionatedReviews }))
end

local function connection_nodes(connection)
    if type(connection) ~= "table" or type(connection.nodes) ~= "table" then return {}, false end
    return connection.nodes, type(connection.pageInfo) == "table" and connection.pageInfo.hasNextPage == false
end

local function requested_reviewer(request)
    local reviewer = type(request) == "table" and request.requestedReviewer
    if type(reviewer) ~= "table" then return nil end
    if type(reviewer.login) == "string" then return reviewer.login end
    if type(reviewer.slug) == "string" and type(reviewer.organization) == "table"
        and type(reviewer.organization.login) == "string" then
        return reviewer.organization.login .. "/" .. reviewer.slug, true
    end
end

function M.approval_counts(pr)
    if not present(pr.reviewRequests) and not present(pr.latestOpinionatedReviews) then return nil end
    local requests, complete_requests = connection_nodes(pr.reviewRequests)
    local reviews, complete_reviews = connection_nodes(pr.latestOpinionatedReviews)
    local reviewers, teams = {}, {}
    local author = type(pr.author) == "table" and pr.author.login
    for _, review in ipairs(reviews) do
        if type(review) == "table"
            and (review.state == "APPROVED" or review.state == "CHANGES_REQUESTED" or review.state == "DISMISSED") then
            local reviewer = review.author
            if type(reviewer) ~= "table" or type(reviewer.login) ~= "string" then
                complete_reviews = false
            elseif reviewer.login ~= author then
                reviewers[reviewer.login] = review.state == "APPROVED"
            end
        end
    end
    for _, request in ipairs(requests) do
        local reviewer, team = requested_reviewer(request)
        if team then
            teams[reviewer] = true
        elseif reviewer and reviewer ~= author then
            reviewers[reviewer] = false
        elseif not reviewer then
            complete_requests = false
        end
    end
    local approved = 0
    for _, accepted in pairs(reviewers) do
        if accepted then approved = approved + 1 end
    end
    local total = vim.tbl_count(reviewers)
    if not (complete_requests and complete_reviews) then
        return approved, nil, "Approval data incomplete"
    end
    if next(teams) then
        return approved, nil, "Team review pending"
    end
    if total > 0 then return approved, total end
end

function M.review_requests(pr, login)
    if pr.isDraft or type(pr.author) ~= "table" or pr.author.login ~= login then return nil end
    local requests, complete_requests = connection_nodes(pr.reviewRequests)
    local reviews, complete_reviews = connection_nodes(pr.latestReviews)
    local opinionated, complete_opinionated = connection_nodes(pr.latestOpinionatedReviews)
    local result = { waiting = {}, address = {}, rerequest = {} }
    local waiting = {}
    for _, request in ipairs(requests) do
        local reviewer = requested_reviewer(request)
        if reviewer then waiting[reviewer] = true else complete_requests = false end
    end
    result.waiting = vim.tbl_keys(waiting)
    table.sort(result.waiting)
    result.incomplete = not (complete_requests and complete_reviews and complete_opinionated)

    local latest = {}
    local function remember(items, opinion)
        for _, review in ipairs(items) do
            local author = type(review) == "table" and review.author
            if type(author) == "table" and type(author.login) == "string" and author.login ~= login
                and (author.__typename == "User" or author.__typename == nil) then
                local previous = latest[author.login]
                -- A follow-up comment can leave an earlier change request in force.
                if not opinion or not previous
                    or (previous.state == "COMMENTED" and review.state == "CHANGES_REQUESTED") then
                    latest[author.login] = review
                end
            end
        end
    end
    remember(reviews, false)
    remember(opinionated, true)
    for reviewer, review in pairs(latest) do
        local commit = type(review.commit) == "table" and review.commit.oid
        if review.state == "CHANGES_REQUESTED" and commit and commit == pr.headRefOid and not waiting[reviewer] then
            result.address[#result.address + 1] = reviewer
        elseif not result.incomplete and not waiting[reviewer] and commit and commit ~= pr.headRefOid
            and (review.state == "CHANGES_REQUESTED"
                or (review.state == "COMMENTED" and pr.reviewDecision ~= "APPROVED")
                or ((review.state == "APPROVED" or review.state == "DISMISSED")
                    and pr.reviewDecision == "REVIEW_REQUIRED")) then
            result.rerequest[#result.rerequest + 1] = reviewer
        end
    end
    table.sort(result.address)
    table.sort(result.rerequest)
    result.request = not result.incomplete and pr.reviewDecision == "REVIEW_REQUIRED"
        and #result.waiting == 0 and #result.address == 0 and #result.rerequest == 0
    return result
end

function M.baseline(pr, login, checkpoint)
    local review = M.last_review(pr, login)
    if checkpoint and checkpoint.baseline_head
        and (not review or checkpoint.baseline_at >= review.submittedAt) then
        return checkpoint.baseline_head, "local checkpoint", checkpoint.baseline_at
    end
    return review and review.commit.oid or nil, "submitted review", review and review.submittedAt
end

function M.describe(pr, login, checkpoint, now, review_requests)
    local categories = pr.inbox_categories or {}
    local own = present(pr.author) and pr.author.login == login
    local group, reason
    if own then
        group, reason = inbox.classify(pr)
    elseif vim.tbl_contains(categories, "review") then
        group = "review"
    elseif vim.tbl_contains(categories, "team") then
        group = "team"
    elseif vim.tbl_contains(categories, "followup") then
        group = "followup"
    else
        return nil
    end
    local unchanged = checkpoint and checkpoint.fingerprint == M.fingerprint(pr)
    if unchanged then
        if checkpoint.snoozed_until and checkpoint.snoozed_until > (now or os.time()) then
            return group, "SNOOZED", "Deferred until " .. os.date("%Y-%m-%d", checkpoint.snoozed_until), true
        elseif not checkpoint.snoozed_until then
            return group, "CHECKED", "Unchanged since your checkpoint", true
        end
    end
    if own then
        if group == "drafts" then return group, "DRAFT", reason, false end
        if group == "merging" then return group, "MERGING", reason, false end
        review_requests = review_requests or M.review_requests(pr, login)
        if group == "ready" then return group, "MERGE?", "Merge candidate: inspect requirements", false end
        if group == "waiting" then
            if review_requests and (review_requests.request or #review_requests.rerequest > 0) then
                return group, "ACTION", "Review request needs attention", false
            end
            if checkpoint and not unchanged then
                return group, "ACTIVITY", "Activity or checks changed since your checkpoint: inspect context", false
            end
            local since = checkpoint and checkpoint.checked_at or ""
            for _, review in ipairs((pr.reviews or {}).nodes or {}) do
                if present(review.author) and review.author.login ~= login and present(review.submittedAt)
                    and review.submittedAt > since then
                    return group, "ACTIVITY", "Reviewer activity: inspect whether a response is needed", false
                end
            end
            for _, comment in ipairs((pr.comments or {}).nodes or {}) do
                if present(comment.author) and comment.author.login ~= login and comment.updatedAt > since then
                    return group, "ACTIVITY", "PR comment: inspect whether a response is needed", false
                end
            end
        end
        return group, group == "action" and "ACTION" or "WAITING", reason, false
    end
    local baseline, source, since = M.baseline(pr, login, checkpoint)
    if baseline and baseline ~= pr.headRefOid then
        return group, "UPDATED", "Code changed since " .. source, false
    end
    if group == "followup" then
        if not since then return nil end
        local comments = connection_nodes(pr.recentComments or pr.comments)
        for _, comment in ipairs(comments) do
            if type(comment.author) == "table" and comment.author.login ~= login
                and type(comment.updatedAt) == "string" and comment.updatedAt > since then
                return group, "ACTIVITY", "PR comment since " .. source, false
            end
        end
        local reviews = connection_nodes(pr.reviews)
        for _, review in ipairs(reviews) do
            if type(review.author) == "table" and review.author.login ~= login and review.state == "COMMENTED"
                and type(review.submittedAt) == "string" and review.submittedAt > since then
                return group, "ACTIVITY", "Review comment since " .. source, false
            end
        end
        return nil
    end
    if checkpoint then
        return group, "ACTIVITY", "Activity or check state changed: inspect context", false
    elseif baseline then
        return group, "REVIEWED", "Previously reviewed head: inspect requests and conversations", false
    end
    local incomplete = pr.reviews and pr.reviews.pageInfo and pr.reviews.pageInfo.hasPreviousPage
    return group, "NEW", incomplete and "No review found in recent history (history incomplete)"
        or "No previous review or checkpoint", false
end

local function checkpoint_path(host, login, url)
    for _, component in ipairs({ host, login }) do
        assert(type(component) == "string" and component:match("^[%w][%w._-]*$"), "Invalid account identity")
    end
    local root = vim.env.XDG_STATE_HOME or vim.fs.joinpath(vim.env.HOME, ".local", "state")
    return vim.fs.joinpath(root, "codex", "pr-attention", host, login, "checkpoints", vim.fn.sha256(url) .. ".json")
end

function M.read(host, login, url)
    local path = checkpoint_path(host, login, url)
    if not vim.uv.fs_stat(path) then return nil end
    local ok, record = pcall(function() return vim.json.decode(table.concat(vim.fn.readfile(path), "\n")) end)
    if not ok or type(record) ~= "table" or record.version ~= 1 or record.url ~= url
        or record.host ~= host or record.login ~= login or type(record.head) ~= "string"
        or type(record.checked_at) ~= "string" or type(record.fingerprint) ~= "string"
        or (record.baseline_head ~= nil and (type(record.baseline_head) ~= "string" or type(record.baseline_at) ~= "string"))
        or (record.snoozed_until ~= nil and type(record.snoozed_until) ~= "number") then
        return nil, "Invalid checkpoint preserved: " .. path
    end
    return record
end

function M.defer(host, login, pr, snoozed_until)
    local path = checkpoint_path(host, login, pr.url)
    local previous, read_error = M.read(host, login, pr.url)
    if read_error then return nil, read_error end
    vim.fn.mkdir(vim.fs.dirname(path), "p", 448)
    local record = { version = 1, host = host, login = login, url = pr.url, head = pr.headRefOid,
        checked_at = os.date("!%Y-%m-%dT%H:%M:%SZ"), fingerprint = M.fingerprint(pr),
        snoozed_until = snoozed_until, baseline_head = previous and previous.baseline_head,
        baseline_at = previous and previous.baseline_at }
    local temporary = path .. ".tmp-" .. vim.uv.os_getpid() .. "-" .. vim.uv.hrtime()
    local descriptor, err = vim.uv.fs_open(temporary, "wx", 384)
    if not descriptor then return nil, err end
    local encoded = vim.json.encode(record)
    local written, write_error = vim.uv.fs_write(descriptor, encoded, 0)
    vim.uv.fs_close(descriptor)
    if written ~= #encoded then
        vim.uv.fs_unlink(temporary)
        return nil, write_error or "Incomplete checkpoint write"
    end
    local renamed, rename_error = vim.uv.fs_rename(temporary, path)
    if not renamed then
        vim.uv.fs_unlink(temporary)
        return nil, rename_error
    end
    return record
end

function M.clear(host, login, url)
    local path = checkpoint_path(host, login, url)
    if not vim.uv.fs_stat(path) then return true end
    return vim.uv.fs_unlink(path)
end

return M
