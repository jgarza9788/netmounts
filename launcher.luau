--!nonstrict
-- Launcher provider: "/mnt" lists the connections; typing a connection's name, or a word
-- like "nas" or "unmount", finds them from the normal search too.

local shared = require("./shared.luau")

local WORDS = { "net mounts", "mounts", "unmount", "network drives", "drives", "smb", "sftp", "nfs", "nas", "shares", "sshfs" }

-- Only the start of a word, and from 3 letters on, so it stays out of unrelated searches.
local function isKeyword(query)
    if #query < 3 then
        return false
    end
    for _, word in WORDS do
        if word:sub(1, #query) == query then
            return true
        end
    end
    return false
end

function onQuery(query)
    local filter = noctalia.string.trim(query or ""):lower()
    local snap = shared.snapshot() or { connections = {}, busy = {}, errors = {} }
    local keyword = isKeyword(filter)
    local rows = {}
    if filter == "" or keyword then
        table.insert(rows, {
            id = "panel",
            title = "Net Mounts",
            subtitle = `{shared.mountedCount(snap.connections)} of {#snap.connections} mounted`,
            glyph = shared.GLYPH,
            score = filter ~= "" and 100 or nil,
        })
    end
    for _, c in snap.connections do
        local score = nil
        if filter ~= "" then
            score = keyword and 50 or (#filter >= 2 and noctalia.fuzzyScore(filter, c.name)) or nil
        end
        if filter == "" or score then
            local verb = c.stale and "Remount" or (c.mounted and "Unmount" or "Mount")
            table.insert(rows, {
                id = "toggle:" .. c.id,
                title = `{verb} {c.name}`,
                subtitle = `{c.uri} · {(shared.stateOf(snap, c))}`,
                glyph = c.mounted and "plug-connected-x" or "plug-connected",
                score = score,
            })
        end
    end
    launcher.setResults(query, rows)
end

function onActivate(id)
    if id == "panel" then
        -- The launcher is itself a panel: open ours by name rather than toggling.
        noctalia.runAsync({ "noctalia", "msg", "panel-open", shared.PANEL })
        return
    end
    local conn = id:match("^toggle:(.+)$")
    if conn then
        shared.send("toggle", { id = conn })
    end
end
