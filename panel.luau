--!nonstrict
-- Net Mounts panel: the list of connections, the add/edit form and the log.
-- It never runs mountsctl itself; see service.luau.

local shared = require("./shared.luau")

local MUTED = "on_surface_variant"

local snap = nil
local isOpen = false
local view = "list" -- "list" | "form" | "log"
local query = "" -- list search
local logQuery = ""
local log = { text = "", path = "" }
local toast = nil -- { text, isError, untilMs }
local armed = nil -- { key, untilMs }: an action waiting for its second click
local focusSearch = 0 -- bumped to give the search box focus again

local form = nil
local formBase = "" -- the form as it was opened, to spot unsaved changes
local formSerial = 0 -- part of the input keys: inputs only take `value` when created
local formToken = "" -- answers to Test and Save count only for the form that asked
local testResult = nil
local passwordDropped = false

local render

-- ── Small helpers ────────────────────────────────────────────────────────────

local function trim(s)
    return noctalia.string.trim(s or "")
end

local function connections()
    return snap and snap.connections or {}
end

local function say(text, isError)
    toast = { text = text, isError = isError, untilMs = noctalia.nowMs() + 6000 }
    render()
end

local function isArmed(key)
    return armed ~= nil and armed.key == key and noctalia.nowMs() < armed.untilMs
end

-- True on the second click within 4 seconds.
local function confirm(key)
    if isArmed(key) then
        armed = nil
        return true
    end
    armed = { key = key, untilMs = noctalia.nowMs() + 4000 }
    render()
    return false
end

-- Every prop is always set: a button that takes the slot of a disabled one would
-- otherwise stay disabled.
local function button(props)
    return ui.button({
        key = props.key,
        text = props.text,
        glyph = props.glyph,
        variant = props.variant or "outline",
        controlSize = props.controlSize or "sm",
        tooltip = props.tooltip,
        enabled = props.enabled ~= false,
        selected = props.selected or false,
        onClick = props.onClick,
    })
end

local function label(text, size, color, extra)
    local props = { text = text, fontSize = size or 13, color = color or "on_surface" }
    for key, value in extra or {} do
        props[key] = value
    end
    return ui.label(props)
end

-- ── Form ─────────────────────────────────────────────────────────────────────

local function noLogin(f)
    return f.protocol == "nfs" or (f.protocol == "smb" and f.guest)
end

local function fingerprint(f)
    return noctalia.json.encode({
        f.name, f.protocol, f.host, f.port, f.user, f.domain, f.path, f.backend,
        tostring(f.guest), tostring(f.autostart), tostring(f.clearPassword), f.password,
    })
end

local function openForm(f)
    form = f
    formBase = fingerprint(f)
    formSerial += 1
    formToken = shared.nonce()
    testResult = nil
    passwordDropped = false
    armed = nil
    view = "form"
    render()
end

local function blankForm()
    return {
        id = "", name = "", protocol = "smb", host = "", port = "", user = "", domain = "", path = "",
        backend = "gio", guest = false, autostart = false, password = "", clearPassword = false,
        hasPassword = false, copyFrom = "", copyFromName = "",
    }
end

local function formFor(c)
    local f = blankForm()
    f.id, f.name, f.protocol, f.host = c.id, c.name, c.protocol, c.host
    f.port = c.port and string.format("%d", c.port) or ""
    f.user, f.domain, f.path = c.user or "", c.domain or "", c.path or ""
    f.backend, f.guest = c.backend, c.guest == true
    f.autostart, f.hasPassword = c.autostart == true, c.has_password == true
    return f
end

-- Same settings as a new connection. mountsctl copies the stored password itself, so it
-- never passes through here.
local function duplicateOf(c)
    local f = formFor(c)
    local names = {}
    for _, x in connections() do
        names[x.name:lower()] = true
    end
    local name, n = c.name .. " copy", 2
    while names[name:lower()] do
        name = `{c.name} copy {n}`
        n += 1
    end
    f.id, f.name, f.autostart, f.hasPassword = "", name, false, false
    if c.has_password then
        f.copyFrom, f.copyFromName = c.id, c.name
    end
    return f
end

-- First problem with the form, or nil. Mirrors the checks in mountsctl, so the reason
-- shows before Save is pressed.
local function formProblem(f)
    local host, path = trim(f.host), trim(f.path)
    if trim(f.name) == "" then
        return "Give it a name."
    elseif host == "" then
        return "Enter a host."
    elseif host:sub(1, 1) == "-" or host:find("[%s/@?#%%%[%]\\,;\"'<>=&|`$()]") then
        return "Host can't contain spaces, / or @ or other URL characters. Put the user in User, and write IPv6 without brackets."
    elseif host:find(":", 1, true) and not host:find("^[%x:.]+$") then
        return "Put the port in Port. A : in Host is only for IPv6 addresses."
    elseif not noLogin(f) and (f.user:find("[%s/@]") or f.user:sub(1, 1) == "-") then
        return "User can't contain spaces, / or @."
    end
    local port = trim(f.port)
    if port ~= "" and not (port:find("^%d+$") and tonumber(port) >= 1 and tonumber(port) <= 65535) then
        return "Port must be a number from 1 to 65535."
    elseif f.protocol == "smb" and path:gsub("^/+", "") == "" then
        return "SMB needs a share name."
    elseif ("/" .. path .. "/"):find("/../", 1, true) then
        return "Path can't contain '..'."
    elseif f.protocol == "sftp" and f.backend == "gio" and path ~= "" and path:sub(1, 1) ~= "/" then
        return "With gio, the path must start with /. sshfs also takes a path relative to your home."
    elseif f.protocol == "smb" and not f.guest and f.domain:find("[/@\\:]") then
        return "Domain can't contain / \\ @ or :."
    end
    return nil
end

local function formBody(f)
    local none = noLogin(f)
    local body = {
        id = f.id, name = f.name, protocol = f.protocol, host = f.host, user = none and "" or f.user,
        path = f.path, backend = f.backend, autostart = f.autostart,
    }
    body.port = tonumber(trim(f.port))
    if f.protocol == "smb" and f.guest then
        body.guest = true
    elseif f.protocol == "smb" and f.domain ~= "" then
        body.domain = f.domain
    end
    if none then
        body.clearPassword = f.hasPassword or nil
        return body
    end
    if f.password ~= "" then
        body.password = f.password
    elseif f.clearPassword then
        body.clearPassword = true
    elseif f.copyFrom ~= "" then
        body.copyPasswordFrom = f.copyFrom
    end
    return body
end

-- The form goes to mountsctl through an owner-only file in the runtime directory, which
-- lives in memory. Only its path is sent on, so a password is never in a command line,
-- where any local user could read it, or in the shared state.
local function submit(action)
    local problem = formProblem(form)
    if problem then
        say(problem, true)
        return
    end
    if snap and (snap.saving or snap.testing) then
        return
    end
    local runtime = noctalia.getenv("XDG_RUNTIME_DIR")
    if runtime == nil or runtime == "" then
        say("XDG_RUNTIME_DIR is not set, so there is no safe place to pass the password.", true)
        return
    end
    local file = `{runtime}/netmounts-req-{shared.nonce()}`
    if not noctalia.writeFile(file, noctalia.json.encode(formBody(form))) then
        say(`Can't write to {runtime}`, true)
        return
    end
    if action == "test" then
        testResult = nil
    end
    formToken = shared.nonce()
    shared.send(action, { file = file, token = formToken })
    render()
end

local function setField(key, value)
    form[key] = value
    if key == "password" then
        passwordDropped = false
    end
    testResult = nil
    formToken = "" -- a running Test no longer matches what is on screen
    if key == "protocol" and value ~= "sftp" then
        form.backend = "gio"
    end
    render()
end

local function leaveForm()
    if fingerprint(form) ~= formBase and not confirm("discard") then
        return
    end
    form = nil
    view = "list"
    render()
end

-- ── Views ────────────────────────────────────────────────────────────────────

local function search(key, value, placeholder, onChange)
    return ui.input({
        key = `{key}-{focusSearch}`,
        value = value,
        placeholder = placeholder,
        controlSize = "sm",
        focus = focusSearch > 0,
        onChange = onChange,
    })
end

local function closeButton()
    return button({
        key = "close",
        glyph = "x",
        variant = "ghost",
        tooltip = "Close (Esc)",
        onClick = function()
            panel.close()
        end,
    })
end

local function depWarnings()
    local d = snap and snap.deps
    if d == nil then
        return {}
    end
    local used = {}
    for _, c in connections() do
        used[c.backend == "sshfs" and "sshfs" or c.protocol] = true
    end
    if form then
        used[form.backend == "sshfs" and "sshfs" or form.protocol] = true
    end
    local w = {}
    local function need(ok, text)
        if not ok then
            table.insert(w, text)
        end
    end
    need(d.gio, "gio is missing. Install glib2.")
    need(d.secret_tool, "secret-tool is missing, so passwords can't be stored. Install libsecret.")
    local password = form ~= nil and not noLogin(form) and form.protocol == "smb"
    for _, c in connections() do
        password = password or c.has_password
    end
    need(d.keyring ~= false or not d.secret_tool or not password,
        "No keyring service is running, so passwords can't be stored. See Keyring in the README.")
    need(d.gvfs_sftp or not used.sftp, "SFTP with gio needs the gvfs package.")
    need(d.gvfs_smb or not used.smb, "SMB needs the gvfs-smb package.")
    need(d.gvfs_nfs or not used.nfs, "NFS needs the gvfs-nfs package.")
    need(d.sshfs or not used.sshfs, "sshfs is not installed. On Fedora: sudo dnf install fuse-sshfs")
    need(d.fusermount or not used.sshfs, "fusermount is missing, so sshfs can't unmount. Install fuse3.")
    return w
end

local function banner(key, text, color)
    return ui.row({ key = key, gap = 8, padding = 10, radius = 8, align = "center", fill = color .. "/0.14" }, {
        ui.glyph({ name = color == "error" and "alert-triangle" or "info-circle", size = 16, color = color }),
        label(text, 12, "on_surface", { flexGrow = 1, maxLines = 4 }),
    })
end

local function matches(c)
    local hay = table.concat({
        c.name, c.id, c.host, c.user or "", c.path or "", c.protocol, c.backend, c.uri, c.location or "",
        (shared.stateOf(snap, c)), c.autostart and "at login" or "",
    }, "\n"):lower()
    for word in query:lower():gmatch("%S+") do
        if not hay:find(word, 1, true) then
            return false
        end
    end
    return true
end

local function connectionCard(c)
    local text, color = shared.stateOf(snap, c)
    local busy = snap.busy[c.id] ~= nil
    local where = shared.text(c.location)
    local function send(action)
        return function()
            shared.send(action, { id = c.id })
        end
    end

    local actions = {}
    if snap.force[c.id] then
        table.insert(actions, button({
            key = "force", text = isArmed("force" .. c.id) and "Really force?" or "Force unmount",
            variant = "destructive", enabled = not busy,
            tooltip = "Detach it even though files are open. Programs using it will get errors.",
            onClick = function()
                if confirm("force" .. c.id) then
                    shared.send("force", { id = c.id })
                end
            end,
        }))
    end
    if c.mounted and not c.stale then
        table.insert(actions, button({ key = "open", glyph = "folder-open", text = "Open", enabled = not busy, onClick = send("open") }))
    end
    table.insert(actions, button({
        key = "toggle",
        text = c.stale and "Remount" or (c.mounted and "Unmount" or "Mount"),
        variant = c.mounted and not c.stale and "outline" or "primary",
        enabled = not busy,
        onClick = send("toggle"),
    }))

    local deleting = isArmed("delete" .. c.id)
    return ui.column({ key = "conn-" .. c.id, gap = 8, padding = 12, radius = 10, fill = "surface_container/0.6" }, {
        ui.row({ key = "main", gap = 10, align = "center" }, {
            ui.box({ width = 9, height = 9, radius = 5, fill = color }),
            ui.column({ gap = 2, flexGrow = 1 }, {
                label(c.name, 14, nil, { fontWeight = "bold", maxLines = 1 }),
                label(`{c.uri}  ·  {c.backend}`, 11, MUTED, { maxLines = 1 }),
            }),
            ui.row({ gap = 6, align = "center" }, actions),
        }),
        label(text .. (c.mounted and where and `  ·  {where}` or ""), 12, color, { key = "state", maxLines = 3 }),
        ui.row({ key = "tools", gap = 6, align = "center" }, {
            ui.toggle({
                key = "login",
                checked = c.autostart == true,
                enabled = not busy,
                onChange = function(value)
                    shared.send("autostart", { id = c.id, on = value == "true" or value == true })
                end,
            }),
            label("Mount at login", 12, MUTED, { flexGrow = 1 }),
            button({ key = "edit", glyph = "pencil", variant = "ghost", tooltip = "Edit", enabled = not busy, onClick = function()
                openForm(formFor(c))
            end }),
            button({ key = "copy", glyph = "copy", variant = "ghost", tooltip = "Duplicate", enabled = not busy, onClick = function()
                openForm(duplicateOf(c))
            end }),
            button({
                key = "delete", glyph = "trash", text = deleting and "Delete?" or nil,
                variant = deleting and "destructive" or "ghost", enabled = not busy,
                tooltip = "Unmount it and delete it with its stored password. Click twice.",
                onClick = function()
                    if confirm("delete" .. c.id) then
                        shared.send("delete", { id = c.id })
                    end
                end,
            }),
        }),
    })
end

local function showLog()
    view = "log"
    armed = nil
    shared.send("log")
    render()
end

local function listView()
    local list = connections()
    local mounted = shared.mountedCount(list)
    local cards = {}
    for _, c in list do
        if matches(c) then
            table.insert(cards, connectionCard(c))
        end
    end
    if #list == 0 then
        table.insert(cards, ui.column({ key = "empty", gap = 10, padding = 40, align = "center" }, {
            ui.glyph({ name = shared.GLYPH, size = 34, color = "on_surface/0.35" }),
            label(snap and snap.loaded and "No connections yet" or "Loading…", 14, MUTED),
        }))
    elseif #cards == 0 then
        table.insert(cards, label(`Nothing matches "{trim(query)}"`, 13, MUTED, { key = "nomatch" }))
    end
    return {
        ui.row({ key = "head", gap = 8, align = "center" }, {
            ui.glyph({ name = shared.GLYPH, size = 22, color = "primary" }),
            ui.column({ gap = 1, flexGrow = 1 }, {
                label("Net Mounts", 16, nil, { fontWeight = "bold" }),
                label(`{mounted} of {#list} mounted`, 12, MUTED),
            }),
            button({ key = "new", glyph = "plus", text = "New", variant = "primary", tooltip = "New connection (n)", onClick = function()
                openForm(blankForm())
            end }),
            button({ key = "mountall", text = "Mount all", enabled = mounted < #list, onClick = function()
                shared.send("mount_all")
            end }),
            button({ key = "unmountall", text = "Unmount all", enabled = mounted > 0, onClick = function()
                shared.send("unmount_all")
            end }),
            button({ key = "log", text = "Log", tooltip = "What failed and how to fix it (l)", onClick = showLog }),
            button({ key = "refresh", glyph = "refresh", variant = "ghost", tooltip = "Refresh (r)", onClick = function()
                shared.send("refresh")
            end }),
            closeButton(),
        }),
        search("search", query, "Search name, host, user, path, state…  (Ctrl+F)", function(value)
            query = value
            render()
        end),
        ui.scroll({ key = "list", gap = 8, flexGrow = 1 }, cards),
    }
end

local function field(key, title, placeholder, extra)
    local props = {
        key = `{key}-{formSerial}`,
        value = form[key],
        placeholder = placeholder,
        controlSize = "sm",
        onChange = function(value)
            setField(key, value)
        end,
    }
    for name, value in extra or {} do
        props[name] = value
    end
    return ui.column({ key = "field-" .. key, gap = 4, flexGrow = 1 }, { label(title, 12, MUTED), ui.input(props) })
end

local function choice(key, title, options)
    local buttons = {}
    for _, option in options do
        table.insert(buttons, button({
            key = option[1],
            text = option[2],
            selected = form[key] == option[1],
            variant = form[key] == option[1] and "primary" or "outline",
            onClick = function()
                setField(key, option[1])
            end,
        }))
    end
    return ui.column({ key = "choice-" .. key, gap = 4 }, { label(title, 12, MUTED), ui.row({ gap = 6 }, buttons) })
end

local function switch(key, title)
    return ui.row({ key = "switch-" .. key, gap = 8, align = "center" }, {
        ui.toggle({
            key = "t",
            checked = form[key],
            onChange = function(value)
                setField(key, value == "true" or value == true)
            end,
        }),
        label(title, 13),
    })
end

local function formView()
    local f = form
    local saving, testing = snap and snap.saving, snap and snap.testing
    local rows = {
        field("name", "Name", "NAS", { focus = true }),
        choice("protocol", "Protocol", { { "smb", "SMB" }, { "sftp", "SFTP / SSH" }, { "nfs", "NFS" } }),
        ui.row({ key = "hostrow", gap = 10 }, {
            field("host", "Host", "nas.local"),
            ui.column({ width = 120 }, { field("port", "Port", "default") }),
        }),
    }
    if f.protocol == "smb" then
        table.insert(rows, switch("guest", "Guest access (no user or password)"))
    end
    if not noLogin(f) then
        local who = { field("user", "User", "optional") }
        if f.protocol == "smb" then
            table.insert(who, field("domain", "Domain or workgroup", "optional"))
        end
        table.insert(rows, ui.row({ key = "whorow", gap = 10 }, who))
    end
    table.insert(rows, field(
        "path",
        f.protocol == "smb" and "Share (and optional subfolder)" or (f.protocol == "nfs" and "Exported path" or "Path"),
        f.protocol == "smb" and "media" or (f.protocol == "nfs" and "/srv/media" or "/home/you")
    ))
    if not noLogin(f) then
        local hint = "kept in your keyring"
        if f.hasPassword and not f.clearPassword then
            hint = "stored; leave empty to keep it"
        elseif f.copyFrom ~= "" then
            hint = `copied from {f.copyFromName} unless you type one`
        elseif f.protocol == "sftp" then
            hint = "optional; SSH keys need none"
        end
        table.insert(rows, field("password", "Password", hint, { password = true }))
        if passwordDropped then
            table.insert(rows, label("The panel was closed, so type the password again.", 12, "tertiary", { key = "dropped" }))
        end
        if f.hasPassword then
            table.insert(rows, switch("clearPassword", "Remove the stored password"))
        end
        if f.protocol == "smb" and f.password == "" and f.copyFrom == "" and (not f.hasPassword or f.clearPassword) then
            table.insert(rows, label("SMB shares need a saved password to mount from here, or Guest access.", 12, MUTED, { key = "smbhint" }))
        end
    end
    if f.protocol == "sftp" then
        table.insert(rows, choice("backend", "Mount with", { { "gio", "gio (file manager)" }, { "sshfs", "sshfs (real folder)" } }))
        table.insert(rows, label(
            f.backend == "sshfs" and "Mounts in ~/Mounts/<name>. Every program can use it."
                or "Managed by GVfs. Some programs and terminals can't use it comfortably; pick sshfs if you need a normal folder.",
            12, MUTED, { key = "backendhint", maxLines = 2 }
        ))
    end
    table.insert(rows, switch("autostart", "Mount at login"))
    -- Outside the scroll area, so the answer is in view wherever the form is scrolled to.
    local result = nil
    if testResult then
        local text = testResult.message
        if testResult.fix ~= "" then
            text ..= "\n" .. testResult.fix
        end
        result = ui.column({
            key = "result", padding = 10, radius = 8, fill = testResult.ok and "primary/0.14" or "error/0.14",
        }, { label(text, 12, nil, { maxLines = 8 }) })
    end

    local problem = formProblem(f)
    local children = {
        ui.row({ key = "head", gap = 8, align = "center" }, {
            button({ key = "back", glyph = "arrow-left", text = isArmed("discard") and "Discard changes?" or "Back",
                variant = isArmed("discard") and "destructive" or "ghost", onClick = leaveForm }),
            label(f.id ~= "" and `Edit {f.name}` or "New connection", 16, nil, { fontWeight = "bold", flexGrow = 1, maxLines = 1 }),
            closeButton(),
        }),
        ui.scroll({ key = "form", gap = 12, flexGrow = 1 }, rows),
        ui.row({ key = "foot", gap = 8, align = "center" }, {
            label(problem or "", 12, MUTED, { flexGrow = 1, maxLines = 2 }),
            button({ key = "test", text = testing and "Testing…" or "Test", controlSize = "md",
                tooltip = "Connect with these settings without saving them",
                enabled = problem == nil and not testing and not saving, onClick = function()
                    submit("test")
                end }),
            button({ key = "save", text = saving and "Saving…" or "Save", variant = "primary", controlSize = "md",
                enabled = problem == nil and not testing and not saving, onClick = function()
                    submit("save")
                end }),
        }),
    }
    if result then
        table.insert(children, #children, result)
    end
    return children
end

-- An entry starts with a "YYYY-MM-DD HH:MM:SS" line; the lines under it belong to it.
local function logEntries()
    local entries, needle = {}, logQuery:lower()
    for line in (log.text .. "\n"):gmatch("(.-)\n") do
        if #entries == 0 or line:find("^%d%d%d%d%-%d%d%-%d%d %d%d:%d%d:%d%d") then
            table.insert(entries, { line })
        else
            table.insert(entries[#entries], line)
        end
    end
    local shown = {}
    for _, lines in entries do
        local text = trim(table.concat(lines, "\n"))
        if text ~= "" and (needle == "" or text:lower():find(needle, 1, true)) then
            table.insert(shown, text)
        end
    end
    return shown
end

local function logView()
    local rows = {}
    local entries = logEntries()
    -- Newest first, and only as many as anyone reads: each one is a native control.
    for i = #entries, math.max(1, #entries - 99), -1 do
        local head, rest = entries[i]:match("^([^\n]*)\n?(.*)$")
        local isError = head:find(" ERROR ", 1, true) ~= nil
        local parts = { label(head, 12, isError and "error" or "on_surface", { fontWeight = "bold", maxLines = 3 }) }
        if rest ~= "" then
            table.insert(parts, label(rest, 12, MUTED, { maxLines = 30 }))
        end
        table.insert(rows, ui.column({ key = "log" .. i, gap = 3, padding = 10, radius = 8, fill = "surface_container/0.6" }, parts))
    end
    if #rows == 0 then
        table.insert(rows, label(logQuery ~= "" and "Nothing in the log matches." or "The log is empty.", 13, MUTED))
    end
    return {
        ui.row({ key = "head", gap = 8, align = "center" }, {
            button({ key = "back", glyph = "arrow-left", text = "Back", variant = "ghost", onClick = function()
                view = "list"
                render()
            end }),
            label("Log", 16, nil, { fontWeight = "bold", flexGrow = 1 }),
            button({ key = "terminal", text = "Open in terminal", enabled = log.path ~= "", onClick = function()
                noctalia.runInTerminal("less +G '" .. log.path:gsub("'", "'\\''") .. "'")
            end }),
            button({ key = "clear", text = isArmed("clear") and "Clear the log?" or "Clear",
                variant = isArmed("clear") and "destructive" or "outline", onClick = function()
                    if confirm("clear") then
                        shared.send("log", { clear = true })
                    end
                end }),
            button({ key = "reload", glyph = "refresh", variant = "ghost", tooltip = "Reload (r)", onClick = function()
                shared.send("log")
            end }),
            closeButton(),
        }),
        search("logsearch", logQuery, "Search the log  (Ctrl+F)", function(value)
            logQuery = value
            render()
        end),
        ui.scroll({ key = "loglist", gap = 8, flexGrow = 1 }, rows),
    }
end

function render()
    if not isOpen then
        return
    end
    local children = view == "form" and form and formView() or (view == "log" and logView() or listView())
    local notes = {}
    if snap and shared.text(snap.listError) then
        table.insert(notes, banner("listerror", snap.listError, "error"))
    end
    if view ~= "log" then
        for i, text in depWarnings() do
            table.insert(notes, banner("dep" .. i, text, "error"))
        end
    end
    if toast then
        table.insert(notes, banner("toast", toast.text, toast.isError and "error" or "primary"))
    end
    for i, note in notes do
        table.insert(children, 1 + i, note)
    end
    panel.render(ui.column({ key = view, gap = 10, padding = 14, flexGrow = 1, align = "stretch" }, children))
end

-- ── Lifecycle ────────────────────────────────────────────────────────────────

noctalia.state.watch("nm.snapshot", function(encoded)
    snap = shared.decode(encoded) or snap
    render()
end)

local lastEvent = nil
noctalia.state.watch("nm.event", function(encoded)
    local e = shared.decode(encoded)
    if e == nil or e.n == lastEvent then
        return
    end
    lastEvent = e.n
    if e.kind == "toast" then
        say(e.text, e.isError)
    elseif e.kind == "log" then
        log = { text = e.text, path = e.path }
        render()
    elseif e.kind == "test" and form and e.token == formToken then
        testResult = { ok = e.ok, message = e.message, fix = e.fix }
        render()
    elseif e.kind == "saved" then
        if e.error then
            say(e.error, true)
            return
        end
        if form and e.token == formToken then
            form = nil
            view = "list"
        end
        say(`Saved {e.name}`, false)
    end
end)

local ticks = 0
function update()
    noctalia.setUpdateInterval(1000)
    if not isOpen then
        return
    end
    local now = noctalia.nowMs()
    if (toast and now > toast.untilMs) or (armed and now > armed.untilMs) then
        toast = toast and now <= toast.untilMs and toast or nil
        armed = armed and now <= armed.untilMs and armed or nil
        render()
    end
    ticks += 1
    if ticks % 5 == 0 and view == "list" then
        shared.send("refresh")
    end
end

-- Context: "log", "new", "edit <id>", or text to search the list for.
function onOpen(context)
    isOpen = true
    noctalia.state.set("nm.panel", "open")
    snap = shared.snapshot() or snap
    toast, armed, focusSearch = nil, nil, 0
    shared.send("open_panel")
    local text = trim(context)
    local edit = text:match("^edit (.+)$")
    if text == "log" then
        showLog()
    elseif form then
        view = "form" -- pick up the form where it was left
        formSerial += 1
    elseif text == "new" then
        openForm(blankForm())
    else
        view = "list"
        query = edit and "" or text
        for _, c in connections() do
            if c.id == edit then
                openForm(formFor(c))
            end
        end
    end
    render()
end

function onClose()
    isOpen = false
    noctalia.state.set("nm.panel", "closed")
    if form then
        if form.password ~= "" then
            form.password = ""
            passwordDropped = true
        end
        if fingerprint(form) == formBase and not passwordDropped then
            form = nil
        end
    end
end

function onKey(chord, pressed)
    if not pressed or view == "form" then
        return
    end
    if chord == "ctrl+f" then
        focusSearch += 1
        render()
    elseif chord == "q" then
        panel.close()
    elseif chord == "r" then
        shared.send(view == "log" and "log" or "refresh")
    elseif chord == "l" and view == "list" then
        showLog()
    elseif chord == "n" and view == "list" then
        openForm(blankForm())
    end
end
