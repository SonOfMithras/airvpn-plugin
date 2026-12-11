--!nonstrict
-- ============================================================================
-- bar_widget.luau — Status bar readout styled like Noctalia's built-in widgets.
--
-- Displays a semantic shield/status glyph, optional active server (+ ISO code),
-- and optional compact live download/upload rates separated by a hairline
-- divider. Adapts automatically to horizontal and vertical bars, and renders
-- a structured two-column Noctalia hover tooltip.
-- ============================================================================

local S = require("./shared.luau")
local tr = S.tr

local displayMode = tostring(S.cfg("bar_display", "server_rates"))
local showCountry = S.bool(S.cfg("bar_show_country", true), true)

local lastRaw = nil
local snap = nil
local pending = ""

local function buildTooltip(vis)
    if not snap then
        return tr("plugin_name") .. ": " .. tr("ui.waiting_data")
    end

    local rows = {
        { tr("plugin_name"), vis.label },
    }

    local dState = snap.daemon_state or "stopped"
    if dState ~= "ready" then
        local detail = (snap.daemon_detail and snap.daemon_detail ~= "") and S.truncate(snap.daemon_detail, 44) or vis.label
        table.insert(rows, { tr("ui.bluetit_daemon"), detail })
        return rows
    end

    if snap.vpn_state == "connected" or snap.vpn_state == "paused" then
        local loc = snap.server_name or "AirVPN"
        if snap.server_location and snap.server_location ~= "" then
            loc = loc .. " · " .. snap.server_location
        end
        if snap.country_code and snap.country_code ~= "" then
            loc = loc .. " (" .. snap.country_code .. ")"
        end
        table.insert(rows, { tr("ui.col_server"), loc })
        if snap.vpn_type and snap.vpn_type ~= "" then
            local proto = snap.vpn_type
            if snap.server_proto and snap.server_proto ~= "" then
                proto = proto .. " · " .. snap.server_proto
                if snap.server_port and snap.server_port ~= "" then
                    proto = proto .. ":" .. snap.server_port
                end
            end
            table.insert(rows, { tr("ui.protocol"), proto })
        end
        table.insert(rows, {
            tr("ui.rates"),
            "↓ " .. S.formatRate(snap.rate_in_bps) .. " · ↑ " .. S.formatRate(snap.rate_out_bps),
        })
        table.insert(rows, {
            tr("ui.transferred"),
            "↓ " .. (snap.bytes_in_str or "0 B") .. " · ↑ " .. (snap.bytes_out_str or "0 B"),
        })
        if snap.conn_time and snap.conn_time ~= "" then
            table.insert(rows, { tr("ui.conn_time"), snap.conn_time })
        end
        if snap.ping_ms and tonumber(snap.ping_ms) and tonumber(snap.ping_ms) > 0 then
            table.insert(rows, { tr("ui.ping"), tostring(snap.ping_ms) .. " ms" })
        end
    end

    local nl = snap.network_lock or "off"
    local nlText = nl == "persistent" and tr("ui.netlock_persistent")
        or (nl == "on" and tr("ui.netlock_on") or tr("ui.netlock_off"))
    table.insert(rows, { tr("ui.netlock"), nlText })
    return rows
end

local function render()
    local vis = S.visualState(snap, pending)
    local vertical = barWidget.isVertical()
    local container = vertical and ui.column or ui.row

    local glyphColor = nil -- nil uses bar's native default on_surface color when idle
    if snap then
        if snap.daemon_state ~= "ready" then
            glyphColor = "error"
        elseif snap.vpn_state == "connected" then
            glyphColor = "primary"
        elseif snap.vpn_state == "paused" then
            glyphColor = "secondary"
        elseif snap.vpn_state == "connecting" or pending ~= "" then
            glyphColor = "tertiary"
        end
    end

    local children = {
        ui.glyph({ key = "g-" .. vis.glyph, name = vis.glyph, color = glyphColor }),
    }

    if displayMode ~= "icon" and not vertical then
        local mainText = vis.label
        if snap and snap.daemon_state == "ready" then
            if snap.vpn_state == "connected" or snap.vpn_state == "paused" then
                mainText = (snap.server_name and snap.server_name ~= "") and snap.server_name or vis.label
                if showCountry and snap.country_code and snap.country_code ~= "" then
                    mainText = mainText .. " · " .. snap.country_code
                end
            end
        end

        table.insert(children, ui.label({
            key = "lbl",
            text = mainText,
            color = (snap and snap.daemon_state ~= "ready") and "error" or nil,
        }))

        if displayMode == "server_rates" and snap and snap.vpn_state == "connected" then
            table.insert(children, ui.box({
                key = "div",
                width = 1,
                height = 14,
                fill = "on_surface/0.25",
            }))
            table.insert(children, ui.label({
                key = "rates",
                text = "↓" .. S.compactRate(snap.rate_in_bps) .. " ↑" .. S.compactRate(snap.rate_out_bps),
                color = "on_surface_variant",
            }))
        end
    end

    barWidget.render(container({ gap = S.SM, align = "center" }, children))
    barWidget.setTooltip(buildTooltip(vis))
end

noctalia.state.watch("snapshot", function(raw)
    if raw ~= lastRaw then
        lastRaw = raw
        snap = S.decodeJson(raw)
    end
    render()
end)

noctalia.state.watch("pending", function(val)
    pending = type(val) == "string" and val or ""
    render()
end)

lastRaw = noctalia.state.get("snapshot")
snap = S.decodeJson(lastRaw)
pending = tostring(noctalia.state.get("pending") or "")
render()

function onClick()
    noctalia.togglePanel(S.PANEL_ID)
end

-- Middle-click quick-toggles the VPN tunnel (disconnect if active, quick-connect if idle).
function onMiddleClick()
    if not snap or snap.daemon_state ~= "ready" then
        noctalia.togglePanel(S.PANEL_ID)
        return
    end
    if snap.vpn_state == "connected" or snap.vpn_state == "paused" then
        S.sendCmd("disconnect")
    else
        S.sendCmd("quick_connect")
    end
end
