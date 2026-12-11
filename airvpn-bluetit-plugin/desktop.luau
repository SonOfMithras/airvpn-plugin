--!nonstrict
-- ============================================================================
-- desktop.luau — Adaptive desktop tile for SoM/airvpn-bluetit.
--
-- Displays live VPN tunnel status, server location & protocol, dual-series
-- download/upload throughput graph, Bluetit daemon recovery button when stuck,
-- and one-click Quick Connect + pinned favorite server/country chips.
-- ============================================================================

local S = require("./shared.luau")
local tr = S.tr

local title = tostring(S.cfg("desktop_title", "AirVPN"))
local showHeader = title ~= ""
local showGraph = S.bool(S.cfg("desktop_show_graph", true), true)
local showQuickTargets = S.bool(S.cfg("desktop_show_quick_targets", true), true)

local DEFAULT_WIDTH = 360
local snap = nil
local prefs = nil
local pending = ""

-- Adapt logical width to match the aspect ratio of the user's desktop widget box.
local function contentHeight()
    local h = S.MD * 2
    if showHeader then h += 24 + S.SM end
    h += 58 -- status & metrics block
    if showGraph then h += S.SM + 44 end
    if showQuickTargets then h += S.SM + 30 end
    return h * 0.92
end

local function boxAspect()
    local ok, widgets = pcall(noctalia.getSetting, "desktop_widgets.widget")
    if not ok or type(widgets) ~= "table" then return nil end
    local sum, n = 0, 0
    for _, w in pairs(widgets) do
        if type(w) == "table" and w.type == S.DESKTOP_ID and (w.box_width or 0) > 0 and (w.box_height or 0) > 0 then
            local t = (type(w.settings) == "table" and w.settings.desktop_title) or "AirVPN"
            if t == title then
                sum += w.box_width / w.box_height
                n += 1
            end
        end
    end
    return n > 0 and sum / n or nil
end

local lastAspect = nil
local function fitWidth()
    local aspect = boxAspect()
    if aspect then lastAspect = aspect end
    if not lastAspect then return DEFAULT_WIDTH end
    return math.clamp(math.floor(contentHeight() * lastAspect), 280, 760)
end

local function header(vis)
    return ui.row({
        key = "hdr",
        gap = S.SM,
        align = "center",
        onClick = function() noctalia.togglePanel(S.PANEL_ID) end,
    }, {
        ui.glyph({ name = vis.glyph, size = S.GLYPH_SIZE, color = vis.color }),
        ui.label({ text = title, fontSize = S.F_TITLE, fontWeight = "bold", flexGrow = 1 }),
        ui.row({
            fill = vis.badgeFill,
            radius = S.radius(5),
            paddingH = 6,
            paddingV = 2,
        }, {
            ui.label({ text = vis.label, fontSize = S.F_MINI, fontWeight = "bold", color = vis.color }),
        }),
    })
end

local function statusBody()
    local dState = snap.daemon_state or "stopped"
    if dState ~= "ready" then
        local msg = dState == "waiting_network" and tr("ui.daemon_waiting_title") or tr("ui.daemon_stopped")
        return ui.row({
            key = "daemon-warn",
            gap = S.SM,
            padding = S.SM,
            radius = S.radius(8),
            fill = "error/0.14",
            align = "center",
        }, {
            ui.column({ gap = 2, flexGrow = 1 }, {
                ui.label({ text = msg, fontSize = S.F_CAPTION, fontWeight = "bold", color = "error", maxLines = 1 }),
                ui.label({
                    text = (snap.daemon_detail and snap.daemon_detail ~= "") and snap.daemon_detail or tr("ui.daemon_stopped_body"),
                    fontSize = S.F_MINI,
                    color = "on_surface_variant",
                    maxLines = 1,
                }),
            }),
            ui.button({
                key = "desk-restart",
                text = tr("ui.action_restart_bluetit"),
                glyph = "refresh",
                controlSize = "sm",
                variant = "secondary",
                onClick = function() S.sendCmd("service", { service_action = "restart" }) end,
            }),
        })
    end

    if snap.vpn_state == "connected" or snap.vpn_state == "paused" then
        local locParts = {}
        if snap.server_location and snap.server_location ~= "" then table.insert(locParts, snap.server_location) end
        if snap.server_country and snap.server_country ~= "" then table.insert(locParts, snap.server_country) end
        if snap.vpn_type and snap.vpn_type ~= "" then table.insert(locParts, snap.vpn_type) end
        local sub = table.concat(locParts, " · ")

        return ui.row({ key = "conn-info", gap = S.MD, align = "center" }, {
            S.isoBadge(snap.country_code ~= "" and snap.country_code or "VP", 26),
            ui.column({ gap = 2, flexGrow = 1 }, {
                ui.row({ gap = S.SM, align = "center" }, {
                    ui.label({
                        text = (snap.server_name ~= "" and snap.server_name) or tr("ui.state_connected"),
                        fontSize = S.F_BODY,
                        fontWeight = "bold",
                        color = "primary",
                    }),
                    snap.conn_time ~= "" and ui.label({
                        text = snap.conn_time,
                        fontSize = S.F_MINI,
                        color = "on_surface_variant",
                    }) or ui.spacer(),
                }),
                ui.label({ text = sub, fontSize = S.F_MINI, color = "on_surface_variant", maxLines = 1 }),
            }),
            ui.column({ gap = 2, align = "end" }, {
                ui.label({
                    text = "↓ " .. S.formatRate(snap.rate_in_bps),
                    fontSize = S.F_CAPTION,
                    fontWeight = "bold",
                    color = "primary",
                }),
                ui.label({
                    text = "↑ " .. S.formatRate(snap.rate_out_bps),
                    fontSize = S.F_MINI,
                    color = "secondary",
                }),
            }),
        })
    end

    local nl = snap.network_lock or "off"
    local nlNote = tr("ui.netlock") .. ": " .. (nl == "persistent" and tr("ui.netlock_persistent") or (nl == "on" and tr("ui.netlock_on") or tr("ui.netlock_off")))
    return ui.row({ key = "idle-info", gap = S.SM, align = "center" }, {
        ui.column({ gap = 2, flexGrow = 1 }, {
            ui.label({ text = tr("ui.state_disconnected"), fontSize = S.F_BODY, fontWeight = "bold" }),
            ui.label({ text = nlNote, fontSize = S.F_MINI, color = "on_surface_variant", maxLines = 1 }),
        }),
        ui.button({
            key = "desk-qc",
            text = tr("ui.action_quick_connect"),
            glyph = "bolt-filled",
            controlSize = "sm",
            variant = "secondary",
            onClick = function() S.sendCmd("quick_connect") end,
        }),
    })
end

local function quickStrip()
    local items = {}
    local isActive = snap.vpn_state == "connected" or snap.vpn_state == "paused"

    if isActive then
        table.insert(items, ui.button({
            key = "d-disc",
            text = tr("ui.action_disconnect"),
            glyph = "x",
            controlSize = "sm",
            variant = "outline",
            onClick = function() S.sendCmd("disconnect") end,
        }))
        if snap.vpn_state == "paused" then
            table.insert(items, ui.button({
                key = "d-res",
                text = tr("ui.action_resume"),
                glyph = "player-play",
                controlSize = "sm",
                variant = "secondary",
                onClick = function() S.sendCmd("resume") end,
            }))
        else
            table.insert(items, ui.button({
                key = "d-pau",
                text = tr("ui.action_pause"),
                glyph = "player-pause",
                controlSize = "sm",
                variant = "ghost",
                onClick = function() S.sendCmd("pause") end,
            }))
        end
    end

    local favServers = (prefs and prefs.favorites and prefs.favorites.servers) or {}
    local favCountries = (prefs and prefs.favorites and prefs.favorites.countries) or {}
    local shown = 0

    for _, srv in ipairs(favServers) do
        if shown >= 3 then break end
        shown += 1
        local cur = snap.vpn_state == "connected" and snap.server_name == srv
        table.insert(items, ui.button({
            key = "fav-s-" .. srv .. (cur and "-on" or ""),
            text = srv,
            controlSize = "sm",
            variant = cur and "secondary" or "ghost",
            onClick = function() S.sendCmd("connect_server", { target = srv }) end,
        }))
    end

    for _, iso in ipairs(favCountries) do
        if shown >= 3 then break end
        shown += 1
        table.insert(items, ui.button({
            key = "fav-c-" .. iso,
            text = iso,
            glyph = "world",
            controlSize = "sm",
            variant = "ghost",
            onClick = function() S.sendCmd("connect_country", { target = iso }) end,
        }))
    end

    table.insert(items, ui.spacer())
    table.insert(items, ui.button({
        key = "d-open",
        glyph = "arrows-exchange",
        controlSize = "sm",
        variant = "ghost",
        tooltip = tr("plugin_name"),
        onClick = function() noctalia.togglePanel(S.PANEL_ID) end,
    }))

    return ui.row({ key = "qstrip", gap = S.XS, align = "center" }, items)
end

function render()
    if not snap then
        desktopWidget.render(ui.column({ width = fitWidth(), gap = S.SM, padding = S.MD }, {
            ui.label({ text = showHeader and title or tr("plugin_name"), fontSize = S.F_TITLE, fontWeight = "bold" }),
            ui.label({ text = tr("ui.waiting_data"), fontSize = S.F_CAPTION, color = "on_surface_variant" }),
        }))
        return
    end

    local vis = S.visualState(snap, pending)
    local children = {}

    if showHeader then
        table.insert(children, header(vis))
    end
    table.insert(children, statusBody())

    if showGraph and snap.daemon_state == "ready" then
        local hist = noctalia.state.get("history") or {}
        table.insert(children, ui.graph({
            key = "graph",
            values = hist.down or {},
            values2 = hist.up or {},
            color = "primary",
            color2 = "secondary",
            height = 38,
            lineWidth = 1.5,
            fillOpacity = 0.15,
        }))
    end

    if showQuickTargets and snap.daemon_state == "ready" then
        table.insert(children, quickStrip())
    end

    desktopWidget.render(ui.column({ width = fitWidth(), gap = S.SM, padding = S.MD }, children))
end

noctalia.state.watch("snapshot", function(raw)
    snap = S.decodeJson(raw)
    render()
end)

noctalia.state.watch("prefs", function(raw)
    prefs = S.decodeJson(raw)
    render()
end)

noctalia.state.watch("pending", function(val)
    pending = type(val) == "string" and val or ""
    render()
end)

snap = S.decodeJson(noctalia.state.get("snapshot"))
prefs = S.decodeJson(noctalia.state.get("prefs"))
pending = tostring(noctalia.state.get("pending") or "")
render()
