local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":h:h")
vim.opt.rtp:append(root)
package.loaded["octo.config"] = { values = { gh_cmd = "gh", github_hostname = "github.com" } }
local actual_system = vim.system
local requests, responses = {}, {}
local account = "bart"
vim.system = function(argv, options, callback)
    if argv[1] == "git" then return { wait = function() return { code = 0, stdout = account } end } end
    assert(argv[2] == "api" and argv[3] == "graphql", "Discovery must remain read-only")
    requests[#requests + 1] = vim.json.decode(options.stdin)
    responses[#responses + 1] = callback
end
local function item(number, author)
    return { url = "https://github.com/example/project/pull/" .. number, number = number, state = "OPEN",
        author = { login = author or "colleague" }, repository = { nameWithOwner = "example/project" } }
end
local function connection(nodes, next_page, count)
    return { nodes = nodes, pageInfo = { hasNextPage = next_page or false, endCursor = "cursor" },
        issueCount = count or #nodes }
end
local function respond(index, nodes, next_page)
    responses[index]({ code = 0, stdout = vim.json.encode({
        data = { viewer = { login = "bart" }, matches = connection(nodes, next_page) },
    }) })
end
local inbox = require("helpers.pr_inbox")
local result, failure
inbox.collect(function(value) result = value end, function(message) failure = message end)
assert(#requests == 4, "Each source needs its own request")
assert(requests[4].variables.search:find("reviewed%-by:@me"))
assert(requests[1].variables.search:find("%-author:@me"))
assert(requests[2].variables.authored and not requests[1].variables.authored
    and not requests[3].variables.authored and not requests[4].variables.authored,
    "Only authored PR discovery needs latest reviews for review reminders")
assert(requests[4].variables.followup and not requests[1].variables.followup and not requests[2].variables.followup
    and not requests[3].variables.followup and requests[4].query:find("recentComments: comments(last: 10)", 1, true),
    "Only the previously reviewed search needs extra comments for follow-ups")
assert(requests[1].query:find("reviewRequests(first: 30) {", 1, true)
    and requests[1].query:find("latestOpinionatedReviews(first: 30) {", 1, true),
    "All PR sources must fetch the approval and request data")
respond(1, { item(1) }, true)
respond(2, { item(2, "bart") })
respond(3, { item(1) })
respond(4, { item(3) })
assert(vim.wait(100, function() return #requests == 5 end), "Unfinished sources must paginate")
assert(requests[5].variables.after == "cursor" and requests[5].variables.search == requests[1].variables.search)
responses[5]({ code = 1, stderr = "gh: HTTP 502" })
assert(vim.wait(100, function() return #requests == 6 end), "HTTP 502 must retry the failed search")
assert(requests[6].variables.after == "cursor" and requests[6].variables.search == requests[5].variables.search)
assert(requests[6].variables.first < requests[5].variables.first, "Retry must reduce the page size")
respond(6, { item(4) })
assert(vim.wait(100, function() return result ~= nil end))
assert(result.login == "bart" and #result.prs == 4, "Sources must deduplicate canonical PR URLs")
assert(failure == nil, "Successful discovery must not call the error handler")
assert(vim.tbl_contains(result.prs[1].inbox_categories, "review") and vim.tbl_contains(result.prs[1].inbox_categories, "team"))

inbox.collect(function() error("An account change must not publish the old account's results") end,
    function(message) failure = message end)
account = "other-account"
for index = 7, 10 do respond(index, {}) end
assert(vim.wait(100, function() return failure ~= nil end), "Account changes must release waiting callers")
assert(failure:find("context changed", 1, true))
failure = nil
inbox.collect(function() error("Failed discovery must not publish an empty queue") end,
    function(message) failure = message end)
responses[11]({ code = 1, stderr = "Synthetic network failure" })
for index = 12, 14 do respond(index, {}) end
assert(vim.wait(100, function() return failure ~= nil end))
assert(failure == "GitHub PR search (review): Synthetic network failure")
vim.system = actual_system
print("PASS: read-only discovery, pagination, deduplication, follow-up coverage, and account changes")
