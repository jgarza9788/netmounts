--!nonstrict
local FONT_WEIGHTS = { normal = 400, medium = 500, semibold = 600, bold = 700 }
-- Pollen takes one `font` table where Noctalia had fontSize and fontWeight.
local function withFont(make, props, ...)
    if props and (props.fontSize or props.fontWeight) then
        props.font = { size = props.fontSize, weight = FONT_WEIGHTS[props.fontWeight] or tonumber(props.fontWeight) }
        props.fontSize, props.fontWeight = nil, nil
    end
    return make(props, ...)
end
-- Bar widget: an icon with the number of mounted connections. Dimmed when nothing is
-- mounted, in the error color when a connection failed. Click opens Net Mounts (window
-- or panel, see the open_with setting), middle click refreshes.

local shared = require("./shared.luau")

local snap = nil

local function render()
    local list = snap and snap.connections or {}
    local listError = snap and shared.text(snap.listError)
    barWidget.setVisible(not (platform.getConfig("hide_when_empty") == true and #list == 0 and not listError))

    local mounted = shared.mountedCount(list)
    local rows, failed, busy = {}, false, false
    for _, c in list do
        local text, color = shared.stateOf(snap, c)
        failed = failed or color == "error"
        busy = busy or snap.busy[c.id] ~= nil
        table.insert(rows, { key = c.name, value = text })
    end
    if listError then
        rows = { { key = "Net Mounts", value = listError } }
    elseif #list == 0 then
        rows = { { key = "Net Mounts", value = "No connections yet" } }
    end

    local color = "on_surface/0.5"
    if failed or listError then
        color = "error"
    elseif busy then
        color = "tertiary"
    elseif mounted > 0 then
        color = "primary"
    end
    local children = { ui.glyph({ key = "icon", name = shared.GLYPH, color = color }) }
    if platform.getConfig("show_count") ~= false and #list > 0 then
        table.insert(children, withFont(ui.label, { key = "count", text = tostring(mounted), fontWeight = "bold", color = color }))
    end
    local container = barWidget.isVertical() and ui.column or ui.row
    barWidget.render(container({ gap = 4, align = "center" }, children))
    barWidget.setTooltip(rows)
end

platform.state.watch("nm.snapshot", function(encoded)
    snap = shared.decode(encoded)
    render()
end)

function update()
    platform.setUpdateInterval(10000)
    snap = snap or shared.snapshot()
    render()
end

function onConfigChanged()
    render()
end

function onClick()
    shared.open(true)
end

function onMiddleClick()
    shared.send("refresh")
end
