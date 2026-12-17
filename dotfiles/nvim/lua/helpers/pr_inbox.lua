local M = {}
local state = require("helpers.pr_inbox_state")
local snapshot
local pending

local function cache_context()
    local config = require("octo.config").values
    local directory = vim.env.GH_CONFIG_DIR or vim.fs.joinpath(vim.env.XDG_CONFIG_HOME
        or vim.fs.joinpath(vim.env.HOME, ".config"), "gh")
    local stat = vim.uv.fs_stat(vim.fs.joinpath(directory, "hosts.yml"))
    local account = vim.system({ "git", "config", "--get", "gh.user" }, { text = true }):wait()
    -- Account switches update hosts.yml. Hash the context without storing tokens
    -- or reading credential files, and never reuse another account's snapshot.
    return vim.fn.sha256(vim.json.encode({
        command = config.gh_cmd, host = config.github_hostname, environment = config.gh_env,
        token = vim.env.GH_TOKEN or vim.env.GITHUB_TOKEN, gh_host = vim.env.GH_HOST,
        config_directory = directory, modified = stat and stat.mtime,
        repository_account = account.code == 0 and vim.trim(account.stdout) or "",
        working_directory = vim.fn.getcwd(),
    }))
end

local titles = vim.tbl_extend("error", state.titles, {
    all = "Combined PR inbox",
    followup = "Previously reviewed PRs",
})

local badges = {
    review = { "REVIEW", "100;180;255" },
    team = { "TEAM", "190;155;255" },
    drafts = { "DRAFT", "175;185;200" },
    waiting = { "WAITING", "255;210;110" },
    action = { "ACTION", "255;125;145" },
    ready = { "MERGE", "120;220;160" },
    merging = { "MERGING", "120;220;160" },
    followup = { "FOLLOW-UP", "155;190;190" },
}

local function strip_color(text)
    return (text:gsub("\27%[[%d;]*m", ""))
end

local function group_badges(categories)
    local labels = {}
    for _, category in ipairs(categories) do
        local badge = badges[category]
        labels[#labels + 1] = "\27[1;38;2;20;22;30;48;2;" .. badge[2] .. "m " .. badge[1] .. " \27[0m"
    end
    return table.concat(labels, " ")
end

local search_fields = [[
    issueCount
    pageInfo { hasNextPage endCursor }
    nodes {
      ... on PullRequest {
        number title url state isDraft headRefOid updatedAt baseRefName headRefName
        additions deletions author { login }
        comments(last: 1) { nodes { id updatedAt author { login } } }
        recentComments: comments(last: 10) @include(if: $followup) {
          nodes { id updatedAt author { login } }
        }
        reviews(last: 20) {
          nodes { author { login } state submittedAt commit { oid } }
          pageInfo { hasPreviousPage }
        }
        timelineItems(last: 1, itemTypes: [REVIEW_REQUESTED_EVENT]) {
          nodes { ... on ReviewRequestedEvent { id createdAt } }
        }
        reviewRequests(first: 30) {
          nodes {
            requestedReviewer {
              ... on User { login }
              ... on Bot { login }
              ... on Team { slug organization { login } }
              ... on Mannequin { login }
            }
          }
          pageInfo { hasNextPage }
        }
        latestReviews(first: 30) @include(if: $authored) {
          nodes { author { login __typename } state commit { oid } }
          pageInfo { hasNextPage }
        }
        latestOpinionatedReviews(first: 30) {
          nodes { author { login __typename } state commit { oid } }
          pageInfo { hasNextPage }
        }
        mergeable mergeStateStatus reviewDecision isInMergeQueue
        repository { nameWithOwner }
        commits(last: 1) {
          nodes { commit { statusCheckRollup { state } } }
        }
      }
    }
]]

local function notify(message, level)
    vim.notify(message, level or vim.log.levels.INFO, { title = "PR inbox" })
end

local function graphql(query, variables, callback, on_error)
    local function fail(message)
        if on_error then on_error(message) else notify(message, vim.log.levels.ERROR) end
    end
    local config = require("octo.config").values
    local command = { config.gh_cmd or "gh", "api", "graphql", "--input", "-" }
    if config.github_hostname and config.github_hostname ~= "" then
        vim.list_extend(command, { "--hostname", config.github_hostname })
    end
    vim.system(command, {
        text = true,
        timeout = 30000,
        env = config.gh_env,
        stdin = vim.json.encode({ query = query, variables = variables }),
    }, vim.schedule_wrap(function(result)
        if result.code ~= 0 then
            fail(vim.trim(result.stderr or "") ~= "" and vim.trim(result.stderr) or "GitHub request failed.")
            return
        end
        local ok, response = pcall(vim.json.decode, result.stdout)
        if not ok or type(response) ~= "table" then
            fail("GitHub returned an invalid response.")
            return
        end
        if response.errors and response.errors ~= vim.NIL and #response.errors > 0 then
            fail(response.errors[1].message)
            return
        end
        if type(response.data) ~= "table" then
            fail("GitHub returned no data.")
            return
        end
        callback(response.data)
    end))
end

local function show(group, prs, updated_at, refreshing)
    local items = {}
    local group_width = 0
    for _, pr in ipairs(prs) do
        local _, reason = state.classify(pr)
        if group == "all" or vim.tbl_contains(pr.inbox_categories, group) then
            if group == "all" then
                pr.group_badges = group_badges(pr.inbox_categories)
                group_width = math.max(group_width, vim.fn.strdisplaywidth(strip_color(pr.group_badges)))
                pr.text = string.format("%s#%d  %s", pr.repository.nameWithOwner, pr.number, pr.title)
            else
                pr.text = string.format("%s#%d  %s  [%s]", pr.repository.nameWithOwner, pr.number, pr.title, reason)
            end
            items[#items + 1] = pr
        end
    end
    if #items == 0 then
        notify("No PRs: " .. titles[group])
        return
    end
    local lines, by_line, preview_entries = {}, {}, {}
    for _, item in ipairs(items) do
        local line = item.text:gsub("%c", " ")
        if group == "all" then
            local width = vim.fn.strdisplaywidth(strip_color(item.group_badges))
            line = item.group_badges .. string.rep(" ", group_width - width) .. "  │  " .. line
        end
        lines[#lines + 1] = line
        local key = strip_color(line)
        by_line[key] = item
        preview_entries[key] = {
            value = item.number,
            repo = item.repository.nameWithOwner,
            kind = "pull_request",
            ordinal = key,
            obj = item,
        }
    end
    local function selected_action(action)
        return function(selected)
            local item = selected and selected[1] and by_line[strip_color(selected[1])]
            if item then action(item) end
        end
    end
    local header = "Ctrl-r: refresh from GitHub"
    if updated_at then
        header = string.format("Snapshot: %ds old%s  |  %s", os.time() - updated_at,
            refreshing and " (background refresh requested)" or "", header)
    end
    require("fzf-lua").fzf_exec(lines, {
        prompt = string.format("%s (%d)> ", titles[group], #items),
        header = header,
        previewer = require("octo.pickers.fzf-lua.previewers").issue(preview_entries),
        fzf_opts = { ["--no-multi"] = true, ["--ansi"] = true },
        actions = {
            ["enter"] = selected_action(function(item)
                require("octo.utils").get_pull_request(item.number, item.repository.nameWithOwner)
            end),
            ["ctrl-b"] = selected_action(function(item) vim.ui.open(item.url) end),
            ["ctrl-y"] = selected_action(function(item) vim.fn.setreg("+", item.url) end),
            ["ctrl-e"] = selected_action(function(item) vim.fn.setreg("+", item.headRefOid) end),
            ["ctrl-r"] = function() M.open(group, { refresh = true }) end,
        },
        -- Override the global ctrl-e cursor-motion binding for this picker.
        keymap = { fzf = { ["ctrl-e"] = false } },
    })
end

local function filter_for(group, login)
    if group == "review" then
        return "user-review-requested:" .. login .. " -author:" .. login
    elseif group == "team" then
        return "team-review-requested-user:" .. login .. " -author:" .. login
    elseif group == "reviewed" then
        return "reviewed-by:" .. login .. " -author:" .. login
    end
    return "author:" .. login
end

local function fetch_combined(callback, on_error)
    local sources = { "review", "authored", "team", "reviewed" }
    local coverage = {}
    local results = {}
    local remaining = #sources
    local failed = false
    local query = [[
        query($search: String!, $first: Int!, $after: String, $authored: Boolean!, $followup: Boolean!) {
            viewer { login }
            matches: search(query: $search, type: ISSUE, first: $first, after: $after) {
    ]] .. search_fields .. "} }"

    local function finish_source(login)
        remaining = remaining - 1
        if remaining > 0 then return end
        local combined, by_url = {}, {}
        for _, source in ipairs(sources) do
            for _, pr in ipairs(results[source]) do
                local item = by_url[pr.url]
                if not item then
                    item = pr
                    item.inbox_categories = {}
                    by_url[pr.url] = item
                    combined[#combined + 1] = item
                end
                local category = source == "authored" and state.classify(pr)
                    or source == "reviewed" and "followup" or source
                item.inbox_categories[#item.inbox_categories + 1] = category
            end
        end
        callback(combined, login, coverage)
    end

    local function fetch_source(source)
        local items, seen = {}, {}
        results[source] = items
        local search = "is:pr is:open " .. filter_for(source, "@me") .. " sort:updated-desc"
        local function page(after, size, fetched)
            local variables = { search = search, first = math.min(size, 1000 - fetched), after = after,
                authored = source == "authored", followup = source == "reviewed" }
            graphql(query, variables, function(data)
                if failed then return end
                local connection = data.matches
                for _, pr in ipairs(connection.nodes) do
                    if pr ~= vim.NIL and pr.url and pr.state == "OPEN" and not seen[pr.url] then
                        seen[pr.url] = true
                        items[#items + 1] = pr
                    end
                end
                fetched = fetched + #connection.nodes
                coverage[source] = { count = connection.issueCount, complete = connection.issueCount <= 1000 }
                if connection.pageInfo.hasNextPage and fetched < 1000 then
                    page(connection.pageInfo.endCursor, size, fetched)
                    return
                end
                if connection.issueCount > 1000 then
                    notify("GitHub search limits " .. source .. " to 1,000 PRs. Results are incomplete.", vim.log.levels.WARN)
                end
                finish_source(data.viewer.login)
            end, function(message)
                if failed then return end
                if variables.first > 1 and message:find("HTTP 502", 1, true) then
                    page(after, math.floor(variables.first / 2), fetched)
                    return
                end
                failed = true
                on_error(string.format("GitHub PR search (%s): %s", source, message))
            end)
        end
        -- Reviewed PRs can take longer to load because each PR includes its review history.
        page(vim.NIL, source == "reviewed" and 5 or 50, 0)
    end
    for _, source in ipairs(sources) do
        fetch_source(source)
    end
end

local function load_snapshot(callback, quiet, on_error)
    local context = cache_context()
    if pending and pending.context == context then
        pending.callbacks[#pending.callbacks + 1] = { success = callback, quiet = quiet, error = on_error }
        return
    end
    local request = { context = context, callbacks = { { success = callback, quiet = quiet, error = on_error } } }
    pending = request
    -- Snapshot refreshes always go to GitHub. Reopening the picker does not.
    fetch_combined(function(prs, login, coverage)
        if pending == request then pending = nil end
        if cache_context() ~= context then
            for _, waiter in ipairs(request.callbacks) do
                if waiter.error then waiter.error("GitHub account context changed. Refresh again.") end
            end
            return
        end
        local host = require("octo.config").values.github_hostname
        if not host or host == "" then host = vim.env.GH_HOST or "github.com" end
        snapshot = { context = context, prs = prs, updated_at = os.time(), login = login, host = host,
            coverage = coverage }
        for _, waiter in ipairs(request.callbacks) do
            if waiter.success then waiter.success(snapshot) end
        end
    end, function(message)
        if pending == request then pending = nil end
        local reported = false
        for _, waiter in ipairs(request.callbacks) do
            if waiter.error then waiter.error(message) end
            if not waiter.quiet and not reported then
                notify(message, vim.log.levels.ERROR)
                reported = true
            end
        end
    end)
end

---Collect a fresh account-scoped snapshot for the persistent daily board.
function M.collect(callback, on_error)
    load_snapshot(callback, true, on_error)
end

---Warm every PR list without opening a picker or reporting background errors.
function M.prefetch()
    if snapshot and snapshot.context == cache_context() and os.time() - snapshot.updated_at < 30 then return end
    load_snapshot(nil, true)
end

function M.setup()
    if #vim.api.nvim_list_uis() == 0 then return end
    local group = vim.api.nvim_create_augroup("PrInboxPrefetch", { clear = true })
    vim.api.nvim_create_autocmd("FocusGained", { group = group, callback = M.prefetch })
    vim.defer_fn(function()
        if vim.v.exiting == vim.NIL then M.prefetch() end
    end, 1000)
end

function M.open(group, options)
    options = options or {}
    assert(titles[group], "Unknown PR inbox group: " .. tostring(group))
    if not options.refresh and snapshot and snapshot.context == cache_context() then
        local stale = os.time() - snapshot.updated_at >= 30
        if stale then M.prefetch() end
        show(group, snapshot.prs, snapshot.updated_at, stale)
        return
    end
    notify("Loading " .. titles[group] .. "...")
    load_snapshot(function(result) show(group, result.prs, result.updated_at) end, false)
end

return M
