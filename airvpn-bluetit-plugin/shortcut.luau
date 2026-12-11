--!nonstrict
-- ============================================================================
-- shortcut.luau — Control Center quick tile for SoM/airvpn-bluetit.
--
-- Illuminates when an AirVPN tunnel is active, showing the connected server
-- and ISO country code; surfaces daemon warnings if Bluetit is stopped or
-- waiting on the network gateway; opens the control panel on click.
-- ============================================================================

local S = require("./shared.luau")
local tr = S.tr

local snap = nil
local pending = ""

local function syncTile()
    local vis = S.visualState(snap, pending)
    local label = tr("plugin_name")
    local active = false

    if pending ~= "" then
        label = pending
    elseif snap then
        if snap.daemon_state ~= "ready" then
            label = vis.label
        elseif snap.vpn_state == "connected" then
            active = true
            local srv = (snap.server_name and snap.server_name ~= "") and snap.server_name or tr("ui.state_connected")
            if snap.country_code and snap.country_code ~= "" then
                srv = srv .. " (" .. snap.country_code .. ")"
            end
            label = srv
        elseif snap.vpn_state == "paused" then
            active = true
            label = tr("ui.state_paused")
        end
    end

    shortcut.setLabel(label)
    shortcut.setIcon(vis.glyph, "shield-lock")
    shortcut.setActive(active)
    shortcut.setEnabled(true)
end

noctalia.state.watch("snapshot", function(raw)
    snap = S.decodeJson(raw)
    syncTile()
end)

noctalia.state.watch("pending", function(val)
    pending = type(val) == "string" and val or ""
    syncTile()
end)

snap = S.decodeJson(noctalia.state.get("snapshot"))
pending = tostring(noctalia.state.get("pending") or "")
syncTile()

function onClick()
    noctalia.togglePanel(S.PANEL_ID)
end
