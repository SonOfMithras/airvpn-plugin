--!nonstrict
-- ============================================================================
-- panel.luau — Attached control panel for SoM/airvpn-bluetit.
--
-- Features:
-- 1. Hero Connection & Throughput Card:
--    - Connected/Paused: ISO badge, server & location, protocol/cipher/endpoint,
--      copy-IP action, Pause/Resume, Reconnect, Disconnect, and a dual-series
--      download/upload throughput graph.
--    - Disconnected: One-click Quick Connect + standalone Network Lock toggle.
--    - Daemon Stuck/Stopped: Immediate diagnostic banner with one-click
--      Polkit-authenticated `bluetit.service` restart/start.
-- 2. Searchable, Sortable Server & Country Picker:
--    - Tabs for Servers, Countries, Favorites, and Daemon Management.
--    - Live filter input + sortable column headers (Score, Load %, Users,
--      Bandwidth, Name) with visual load gauges and favorite pinning.
-- 3. Two-Click Destructive Action Confirmation:
--    - Restarting/stopping Bluetit while connected uses a 4-second two-click
--      arming confirmation (matching Noctalia's native process-monitor UX).
-- ============================================================================

local S = require("./shared.luau")
local tr = S.tr

local MAX_VISIBLE_ROWS = 80
local COL_SCORE_W = 82
local COL_USERS_W = 78
local COL_BW_W = 108
local COL_LOAD_W = 112
local COL_ACT_W = 116
local COL_SRV_CNT_W = 88

local isOpen = false
local lastSnapRaw = nil
local lastCatRaw = nil
local lastPrefsRaw = nil

local snap = nil
local catalog = { servers = {}, countries = {}, ok = false }
local prefs = { vpn_type = tostring(S.cfg("default_vpn_type", "wireguard")), favorites = { servers = {}, countries = {} } }
local pending = ""
local lastErr = ""

local activeTab = "servers" -- "servers" | "countries" | "favorites" | "service"
local filter = ""
local filterGen = 0
local serverSort = "score" -- "score" | "load" | "users" | "bw" | "name"
local serverAsc = true
local countrySort = "servers" -- "servers" | "load" | "bw" | "name"
local countryAsc = false
local sampleIntervalMs = tonumber(S.cfg("interval_ms", 3000)) or 3000
local hoverSampleIdx = nil -- hovered sample index on hero throughput graph

local armed = nil -- { key = string, at = number }

local function isArmed(k)
    return armed ~= nil and armed.key == k and (os.time() - armed.at) <= 4
end

local function confirmAction(k, fn)
    if isArmed(k) then
        armed = nil
        fn()
    else
        armed = { key = k, at = os.time() }
    end
    render()
end

local function isFav(kind, id)
    local list = (kind == "country")
        and (prefs.favorites and prefs.favorites.countries or {})
        or (prefs.favorites and prefs.favorites.servers or {})
    for _, item in ipairs(list) do
        if item == id then return true end
    end
    return false
end

local function currentVpnType()
    return (prefs and prefs.vpn_type) or tostring(S.cfg("default_vpn_type", "wireguard"))
end

-- ── Header Bar ───────────────────────────────────────────────────────────────

local function headerBar(vis)
    local vType = currentVpnType()
    local wgActive = vType == "wireguard"

    return ui.row({ align = "center", gap = S.SM }, {
        ui.glyph({ name = vis.glyph, size = 18, color = vis.color }),
        ui.label({ text = tr("plugin_name"), fontSize = S.F_TITLE, fontWeight = "bold" }),
        ui.row({
            fill = vis.badgeFill,
            radius = S.radius(5),
            paddingH = 7,
            paddingV = 2,
        }, {
            ui.label({ text = vis.label, fontSize = S.F_MINI, fontWeight = "bold", color = vis.color }),
        }),
        ui.spacer(),
        -- Spaced protocol selector pills (WireGuard / OpenVPN) with centered text
        ui.row({ key = "proto-row", gap = S.XS, align = "center" }, {
            ui.button({
                key = "proto-wg-" .. (wgActive and "on" or "off"),
                text = "WireGuard",
                controlSize = "sm",
                contentAlign = "center",
                variant = wgActive and "secondary" or "outline",
                onClick = function() S.sendCmd("set_vpn_type", { vpn_type = "wireguard" }) end,
            }),
            ui.button({
                key = "proto-ovpn-" .. (not wgActive and "on" or "off"),
                text = "OpenVPN",
                controlSize = "sm",
                contentAlign = "center",
                variant = (not wgActive) and "secondary" or "outline",
                onClick = function() S.sendCmd("set_vpn_type", { vpn_type = "openvpn" }) end,
            }),
        }),
        ui.button({
            key = "hdr-refresh",
            glyph = "refresh",
            variant = "ghost",
            controlSize = "sm",
            tooltip = tr("ui.action_refresh_catalog"),
            onClick = function()
                S.sendCmd("poll")
                S.sendCmd("refresh_catalog")
            end,
        }),
        ui.button({
            key = "hdr-settings",
            glyph = "settings",
            variant = "ghost",
            controlSize = "sm",
            tooltip = tr("ui.open_settings"),
            onClick = function()
                if noctalia.openSettings then noctalia.openSettings() end
            end,
        }),
        ui.button({
            key = "hdr-close",
            glyph = "x",
            variant = "ghost",
            controlSize = "sm",
            tooltip = tr("ui.close_panel"),
            onClick = function() panel.close() end,
        }),
    })
end

-- ── Diagnostic & Error Banners ───────────────────────────────────────────────

local function alertBanners()
    local banners = {}

    if lastErr ~= "" then
        table.insert(banners, ui.row({
            key = "err-banner",
            gap = S.SM,
            padding = S.SM,
            radius = S.radius(8),
            fill = "error/0.16",
            align = "center",
        }, {
            ui.glyph({ name = "alert-circle", size = S.GLYPH_SIZE, color = "error" }),
            ui.label({ text = lastErr, fontSize = S.F_CAPTION, color = "error", flexGrow = 1, maxLines = 2 }),
            ui.button({
                key = "err-dismiss",
                glyph = "x",
                variant = "ghost",
                controlSize = "sm",
                onClick = function() S.sendCmd("clear_error") end,
            }),
        }))
    end

    if not snap then return banners end

    local dState = snap.daemon_state or "stopped"
    if dState == "waiting_network" or dState == "unresponsive" then
        table.insert(banners, ui.column({
            key = "daemon-stuck",
            gap = S.XS,
            padding = S.MD,
            radius = S.radius(9),
            fill = "error/0.14",
        }, {
            ui.row({ gap = S.SM, align = "center" }, {
                ui.glyph({ name = "alert-triangle", size = 18, color = "error" }),
                ui.label({
                    text = tr("ui.daemon_waiting_title"),
                    fontSize = S.F_BODY,
                    fontWeight = "bold",
                    color = "error",
                    flexGrow = 1,
                }),
                ui.button({
                    key = "stuck-restart-btn",
                    text = tr("ui.action_restart_bluetit"),
                    glyph = "refresh",
                    controlSize = "sm",
                    variant = "secondary",
                    onClick = function() S.sendCmd("service", { service_action = "restart" }) end,
                }),
            }),
            ui.label({
                text = tr("ui.daemon_waiting_body"),
                fontSize = S.F_CAPTION,
                color = "on_surface_variant",
            }),
        }))
    elseif dState == "stopped" then
        table.insert(banners, ui.row({
            key = "daemon-stopped",
            gap = S.MD,
            padding = S.MD,
            radius = S.radius(9),
            fill = "error/0.14",
            align = "center",
        }, {
            ui.glyph({ name = "plug-off", size = 20, color = "error" }),
            ui.column({ gap = 2, flexGrow = 1 }, {
                ui.label({ text = tr("ui.daemon_stopped"), fontSize = S.F_BODY, fontWeight = "bold", color = "error" }),
                ui.label({ text = tr("ui.daemon_stopped_body"), fontSize = S.F_CAPTION, color = "on_surface_variant" }),
            }),
            ui.button({
                key = "stopped-start-btn",
                text = tr("ui.action_start_bluetit"),
                glyph = "player-play",
                controlSize = "sm",
                variant = "secondary",
                onClick = function() S.sendCmd("service", { service_action = "start" }) end,
            }),
        }))
    elseif snap.vpn_state == "disconnected" and not snap.credentials_ready then
        table.insert(banners, ui.row({
            key = "creds-hint",
            gap = S.MD,
            padding = S.SM,
            radius = S.radius(8),
            fill = "tertiary/0.14",
            align = "center",
        }, {
            ui.glyph({ name = "lock", size = S.GLYPH_SIZE, color = "tertiary" }),
            ui.column({ gap = 2, flexGrow = 1 }, {
                ui.label({ text = tr("ui.creds_missing_title"), fontSize = S.F_CAPTION, fontWeight = "bold", color = "tertiary" }),
                ui.label({ text = tr("ui.creds_missing_body"), fontSize = S.F_MINI, color = "on_surface_variant" }),
            }),
            ui.button({
                key = "creds-open-btn",
                text = tr("ui.creds_open_settings"),
                glyph = "settings",
                controlSize = "sm",
                variant = "outline",
                onClick = function()
                    if noctalia.openSettings then noctalia.openSettings() end
                end,
            }),
        }))
    end

    return banners
end

-- ── Hero Connection & Telemetry Card ─────────────────────────────────────────

local function statPill(label, value, color)
    return ui.column({ gap = 2, flexGrow = 1 }, {
        ui.label({ text = label, fontSize = S.F_MINI, color = "on_surface_variant" }),
        ui.label({ text = value, fontSize = S.F_CAPTION, fontWeight = "bold", color = color or "on_surface", maxLines = 1 }),
    })
end

local function heroCard()
    local hist = noctalia.state.get("history") or {}

    if snap.vpn_state == "connected" or snap.vpn_state == "paused" then
        local isPaused = snap.vpn_state == "paused"
        local locLine = {}
        if snap.server_location and snap.server_location ~= "" then table.insert(locLine, snap.server_location) end
        if snap.server_country and snap.server_country ~= "" then table.insert(locLine, snap.server_country) end
        if snap.vpn_type and snap.vpn_type ~= "" then table.insert(locLine, snap.vpn_type) end
        if snap.cipher and snap.cipher ~= "" then table.insert(locLine, snap.cipher) end
        if snap.ping_ms and tonumber(snap.ping_ms) and tonumber(snap.ping_ms) > 0 then
            table.insert(locLine, tostring(snap.ping_ms) .. " ms")
        end

        local endpoint = snap.server_ip or "–"
        if snap.server_port and snap.server_port ~= "" then
            endpoint = endpoint .. ":" .. snap.server_port
            if snap.server_proto and snap.server_proto ~= "" then
                endpoint = endpoint .. " (" .. snap.server_proto .. ")"
            end
        end

        return ui.column({
            key = "hero-connected",
            gap = S.SM,
            padding = S.MD,
            radius = S.radius(9),
            fill = "surface_container",
        }, {
            ui.row({ gap = S.MD, align = "center" }, {
                S.isoBadge(snap.country_code ~= "" and snap.country_code or "VP", 30),
                ui.column({ gap = 2, flexGrow = 1 }, {
                    ui.row({ gap = S.SM, align = "center" }, {
                        ui.label({
                            text = (snap.server_name ~= "" and snap.server_name) or "AirVPN",
                            fontSize = S.F_TITLE,
                            fontWeight = "bold",
                            color = isPaused and "secondary" or "primary",
                        }),
                        snap.server_load and snap.server_load > 0 and ui.label({
                            text = tostring(snap.server_load) .. "% " .. string.lower(tr("ui.load")),
                            fontSize = S.F_MINI,
                            color = S.loadColor(snap.server_load),
                        }) or ui.spacer(),
                    }),
                    ui.label({
                        text = table.concat(locLine, " · "),
                        fontSize = S.F_MINI,
                        color = "on_surface_variant",
                        maxLines = 1,
                    }),
                }),
                ui.row({ gap = S.XS, align = "center" }, {
                    snap.server_ip ~= "" and ui.button({
                        key = "copy-ip",
                        glyph = "copy",
                        controlSize = "sm",
                        variant = "ghost",
                        tooltip = tr("ui.copy_ip") .. " (" .. snap.server_ip .. ")",
                        onClick = function() noctalia.copyToClipboard(snap.server_ip, "text/plain") end,
                    }) or ui.spacer(),
                    ui.button({
                        key = "hero-pause-" .. (isPaused and "res" or "pau"),
                        text = isPaused and tr("ui.action_resume") or tr("ui.action_pause"),
                        glyph = isPaused and "player-play" or "player-pause",
                        controlSize = "sm",
                        variant = "outline",
                        onClick = function() S.sendCmd(isPaused and "resume" or "pause") end,
                    }),
                    ui.button({
                        key = "hero-reconn",
                        glyph = "refresh",
                        controlSize = "sm",
                        variant = "outline",
                        tooltip = tr("ui.action_reconnect"),
                        onClick = function() S.sendCmd("reconnect") end,
                    }),
                    ui.button({
                        key = "hero-disc",
                        text = tr("ui.action_disconnect"),
                        glyph = "x",
                        controlSize = "sm",
                        variant = "destructive",
                        onClick = function() S.sendCmd("disconnect") end,
                    }),
                }),
            }),
            ui.graph({
                key = "hero-graph",
                values = hist.down or {},
                values2 = hist.up or {},
                color = "primary",
                color2 = "secondary",
                height = 36,
                lineWidth = 1.5,
                fillOpacity = 0.15,
                onPointerMove = function(normX, _normY)
                    local pts = hist.raw_down or hist.down or {}
                    if #pts == 0 then return end
                    local x = tonumber(normX) or 0
                    local idx = (#pts <= 1) and 1 or math.clamp(math.floor(x * (#pts - 1) + 1.5), 1, #pts)
                    if hoverSampleIdx ~= idx then
                        hoverSampleIdx = idx
                        render()
                    end
                end,
                onPointerLeave = function()
                    if hoverSampleIdx ~= nil then
                        hoverSampleIdx = nil
                        render()
                    end
                end,
            }),
            ui.row({ gap = S.MD, align = "center" }, (function()
                local rawD = hist.raw_down or {}
                local rawU = hist.raw_up or {}
                local downStr = "↓ " .. S.formatRate(snap.rate_in_bps) .. " (" .. (snap.bytes_in_str or "0 B") .. ")"
                local upStr = "↑ " .. S.formatRate(snap.rate_out_bps) .. " (" .. (snap.bytes_out_str or "0 B") .. ")"
                if hoverSampleIdx and #rawD > 0 then
                    local idx = math.clamp(hoverSampleIdx, 1, #rawD)
                    local ago = S.formatAgo(#rawD - idx, sampleIntervalMs)
                    downStr = "↓ " .. S.formatRate(rawD[idx] or 0) .. " (" .. ago .. ")"
                    upStr = "↑ " .. S.formatRate(rawU[idx] or 0) .. " (" .. ago .. ")"
                end
                return {
                    statPill(tr("ui.download"), downStr, "primary"),
                    statPill(tr("ui.upload"), upStr, "secondary"),
                    statPill(tr("ui.endpoint"), endpoint),
                    statPill(tr("ui.conn_time"), (snap.conn_time ~= "" and snap.conn_time) or "00:00:00"),
                }
            end)()),
        })
    end

    -- Disconnected / Idle Hero Card with Quick Connect & Standalone Network Lock
    local nl = snap.network_lock or "off"
    local isPersist = snap.network_lock_persistent == true
    local daemonReady = snap.daemon_state == "ready"

    local nlControls = {}
    if isPersist then
        table.insert(nlControls, ui.row({
            fill = "primary/0.16",
            radius = S.radius(5),
            paddingH = 7,
            paddingV = 3,
        }, {
            ui.label({ text = tr("ui.netlock") .. ": " .. tr("ui.netlock_persistent"), fontSize = S.F_MINI, fontWeight = "bold", color = "primary" }),
        }))
    elseif daemonReady then
        table.insert(nlControls, ui.label({ text = tr("ui.netlock") .. ":", fontSize = S.F_MINI, color = "on_surface_variant" }))
        for _, m in ipairs({
            { id = "off", label = tr("ui.netlock_off") },
            { id = "on", label = tr("ui.netlock_on") },
            { id = "noprivate", label = tr("ui.netlock_noprivate") },
        }) do
            local active = (nl == m.id)
            table.insert(nlControls, ui.button({
                key = "nl-" .. m.id .. (active and "-on" or ""),
                text = m.label,
                controlSize = "sm",
                contentAlign = "center",
                variant = active and "secondary" or "outline",
                onClick = function() S.sendCmd("netlock", { mode = m.id }) end,
            }))
        end
    end

    return ui.column({
        key = "hero-idle",
        gap = S.SM,
        padding = S.MD,
        radius = S.radius(9),
        fill = "surface_container",
    }, {
        ui.row({ gap = S.MD, align = "center" }, {
            ui.glyph({ name = "world", size = 24, color = daemonReady and "primary" or "on_surface_variant" }),
            ui.column({ gap = 2, flexGrow = 1 }, {
                ui.label({ text = tr("ui.quick_best"), fontSize = S.F_BODY, fontWeight = "bold" }),
                ui.label({ text = tr("ui.quick_connect_sub"), fontSize = S.F_MINI, color = "on_surface_variant" }),
            }),
            ui.button({
                key = "hero-qc",
                text = tr("ui.action_quick_connect"),
                glyph = "bolt-filled",
                controlSize = "sm",
                variant = "secondary",
                enabled = daemonReady,
                onClick = function() S.sendCmd("quick_connect") end,
            }),
        }),
        #nlControls > 0 and ui.row({ gap = S.SM, align = "center" }, nlControls) or ui.spacer(),
    })
end

-- ── Tabs & Search Toolbar ────────────────────────────────────────────────────

local function tabToolbar()
    local favCount = #((prefs.favorites and prefs.favorites.servers) or {})
        + #((prefs.favorites and prefs.favorites.countries) or {})

    local function tabBtn(id, label, glyph)
        local active = activeTab == id
        return ui.button({
            key = "tab-" .. id .. (active and "-on" or ""),
            text = label,
            glyph = glyph,
            controlSize = "sm",
            contentAlign = "center",
            variant = active and "secondary" or "outline",
            onClick = function()
                activeTab = id
                armed = nil
                render()
            end,
        })
    end

    local row1 = ui.row({ gap = S.SM, align = "center" }, {
        tabBtn("servers", tr("ui.tab_servers") .. " (" .. tostring(#(catalog.servers or {})) .. ")", "shield-check"),
        tabBtn("countries", tr("ui.tab_countries") .. " (" .. tostring(#(catalog.countries or {})) .. ")", "world"),
        tabBtn("favorites", tr("ui.tab_favorites") .. (favCount > 0 and (" (" .. tostring(favCount) .. ")") or ""), "star"),
        tabBtn("service", tr("ui.tab_service"), "adjustments-horizontal"),
        ui.spacer(),
        -- Always-accessible Restart Bluetit quick button
        ui.button({
            key = "bar-restart-" .. (isArmed("quick-restart") and "armed" or "idle"),
            text = isArmed("quick-restart") and tr("ui.click_again_confirm") or tr("ui.action_restart_bluetit"),
            glyph = isArmed("quick-restart") and "alert-triangle" or "refresh",
            controlSize = "sm",
            variant = isArmed("quick-restart") and "destructive" or "outline",
            tooltip = tr("ui.confirm_restart_tooltip"),
            onClick = function()
                if snap and (snap.vpn_state == "connected" or snap.vpn_state == "paused") then
                    confirmAction("quick-restart", function()
                        S.sendCmd("service", { service_action = "restart" })
                    end)
                else
                    S.sendCmd("service", { service_action = "restart" })
                end
            end,
        }),
    })

    if activeTab == "service" then
        return ui.column({ gap = S.XS }, { row1 })
    end

    local placeholder = (activeTab == "countries") and tr("ui.filter_countries") or tr("ui.filter_servers")
    local searchChildren = {
        ui.input({
            key = "search-" .. filterGen,
            value = filter,
            placeholder = placeholder,
            controlSize = "sm",
            flexGrow = 1,
            onChange = function(text)
                filter = text
                render()
            end,
        }),
    }
    if filter ~= "" then
        table.insert(searchChildren, ui.button({
            key = "clear-filter",
            glyph = "x",
            controlSize = "sm",
            variant = "ghost",
            onClick = function()
                filter = ""
                filterGen += 1
                render()
            end,
        }))
    end
    local row2 = ui.row({ gap = S.SM, align = "center" }, searchChildren)

    return ui.column({ gap = S.SM }, { row1, row2 })
end

-- ── Server List View ─────────────────────────────────────────────────────────

local function toggleServerSort(col)
    if serverSort == col then
        serverAsc = not serverAsc
    else
        serverSort = col
        -- Lower score & load are better (ascending); higher bandwidth/users descending
        serverAsc = (col == "score" or col == "load" or col == "name")
    end
    render()
end

local function serverHeader()
    local function colBtn(id, text, w, align)
        local active = serverSort == id
        return ui.button({
            key = "sh-" .. id .. (active and (serverAsc and "-asc" or "-desc") or ""),
            text = text,
            fontSize = S.F_MINI,
            height = 22,
            width = w,
            flexGrow = w == nil and 1 or nil,
            glyph = active and (serverAsc and "sort-ascending" or "sort-descending") or nil,
            glyphSize = 12,
            variant = "ghost",
            selected = active,
            contentAlign = align or "end",
            onClick = function() toggleServerSort(id) end,
        })
    end

    return ui.row({ gap = S.SM, paddingH = S.XS, align = "center" }, {
        colBtn("name", tr("ui.col_server"), nil, "start"),
        colBtn("score", tr("ui.col_score"), COL_SCORE_W),
        colBtn("users", tr("ui.col_users"), COL_USERS_W),
        colBtn("bw", tr("ui.bandwidth"), COL_BW_W),
        colBtn("load", tr("ui.col_load"), COL_LOAD_W),
        ui.row({ width = COL_ACT_W }, {}),
    })
end

local function filterAndSortServers(onlyFavorites)
    local src = catalog.servers or {}
    local needle = string.lower(filter or "")
    local out = {}
    for _, s in ipairs(src) do
        if (not onlyFavorites) or isFav("server", s.name) then
            if needle == ""
                or string.find(string.lower(s.name or ""), needle, 1, true)
                or string.find(string.lower(s.country or ""), needle, 1, true)
                or string.find(string.lower(s.location or ""), needle, 1, true)
                or string.lower(s.iso or "") == needle then
                table.insert(out, s)
            end
        end
    end

    table.sort(out, function(a, b)
        if serverSort == "name" then
            local x, y = string.lower(a.name or ""), string.lower(b.name or "")
            if serverAsc then return x < y end
            return x > y
        end
        local x, y
        if serverSort == "load" then
            x, y = a.load or 0, b.load or 0
        elseif serverSort == "users" then
            x, y = a.users or 0, b.users or 0
        elseif serverSort == "bw" then
            x, y = a.bw_bps or 0, b.bw_bps or 0
        else
            x, y = a.score or 99999, b.score or 99999
        end
        if x == y then
            return string.lower(a.name or "") < string.lower(b.name or "")
        end
        if serverAsc then return x < y end
        return x > y
    end)
    return out
end

local function serverRow(srv, idx)
    local isCurrent = snap and (snap.vpn_state == "connected" or snap.vpn_state == "paused") and snap.server_name == srv.name
    local fav = isFav("server", srv.name)
    local lColor = S.loadColor(srv.load)
    local daemonReady = snap and snap.daemon_state == "ready"

    local fill = S.NO_FILL
    if isCurrent then
        fill = "primary/0.12"
    elseif idx % 2 == 0 then
        fill = "surface_container/0.5"
    end

    local sub = srv.location or ""
    if srv.country and srv.country ~= "" then
        sub = (sub ~= "") and (sub .. ", " .. srv.country) or srv.country
    end
    if srv.max_bw and srv.max_bw ~= "" then
        sub = sub .. " · " .. srv.max_bw
    end

    return ui.row({
        key = "srv-" .. srv.name,
        gap = S.SM,
        paddingH = S.XS,
        paddingV = 4,
        radius = S.radius(6),
        fill = fill,
        align = "center",
    }, {
        S.isoBadge(srv.iso, 22),
        ui.column({ gap = 1, flexGrow = 1 }, {
            ui.label({
                text = srv.name,
                fontSize = S.F_CAPTION,
                fontWeight = isCurrent and "bold" or "medium",
                color = isCurrent and "primary" or "on_surface",
                maxLines = 1,
            }),
            ui.label({ text = sub, fontSize = S.F_MINI, color = "on_surface_variant", maxLines = 1 }),
        }),
        ui.row({ width = COL_SCORE_W, justify = "end" }, {
            ui.label({ text = tostring(srv.score or "–"), fontSize = S.F_CAPTION, color = "on_surface_variant" }),
        }),
        ui.row({ width = COL_USERS_W, justify = "end" }, {
            ui.label({ text = tostring(srv.users or 0), fontSize = S.F_CAPTION, color = "on_surface_variant" }),
        }),
        ui.row({ width = COL_BW_W, justify = "end" }, {
            ui.label({ text = S.compactRate(srv.bw_bps) .. "bps", fontSize = S.F_MINI, color = "on_surface" }),
        }),
        ui.row({ width = COL_LOAD_W, gap = S.XS, align = "center" }, {
            ui.row({ width = 32, justify = "end" }, {
                ui.label({ text = tostring(srv.load or 0) .. "%", fontSize = S.F_MINI, color = lColor }),
            }),
            ui.progress({
                progress = math.clamp((srv.load or 0) / 100, 0, 1),
                fill = lColor,
                width = COL_LOAD_W - 32 - S.XS,
                height = 3,
                radius = S.radius(2),
            }),
        }),
        ui.row({ width = COL_ACT_W, gap = S.XS, justify = "end", align = "center" }, {
            ui.button({
                key = "fav-" .. srv.name .. (fav and "-on" or ""),
                glyph = "star",
                glyphSize = 12,
                width = 24,
                height = 24,
                variant = fav and "secondary" or "ghost",
                tooltip = fav and tr("ui.favorite_remove") or tr("ui.favorite_add"),
                onClick = function() S.sendCmd("toggle_favorite", { kind = "server", id = srv.name }) end,
            }),
            isCurrent and ui.button({
                key = "act-on-" .. srv.name,
                text = tr("ui.action_disconnect"),
                fontSize = S.F_MINI,
                height = 24,
                variant = "outline",
                onClick = function() S.sendCmd("disconnect") end,
            }) or ui.button({
                key = "act-go-" .. srv.name,
                text = tr("ui.action_connect"),
                fontSize = S.F_MINI,
                height = 24,
                variant = "secondary",
                enabled = daemonReady,
                onClick = function() S.sendCmd("connect_server", { target = srv.name }) end,
            }),
        }),
    })
end

-- ── Country List View ────────────────────────────────────────────────────────

local function toggleCountrySort(col)
    if countrySort == col then
        countryAsc = not countryAsc
    else
        countrySort = col
        countryAsc = (col == "load" or col == "name")
    end
    render()
end

local function countryHeader()
    local function colBtn(id, text, w, align)
        local active = countrySort == id
        return ui.button({
            key = "ch-" .. id .. (active and (countryAsc and "-asc" or "-desc") or ""),
            text = text,
            fontSize = S.F_MINI,
            height = 22,
            width = w,
            flexGrow = w == nil and 1 or nil,
            glyph = active and (countryAsc and "sort-ascending" or "sort-descending") or nil,
            glyphSize = 12,
            variant = "ghost",
            selected = active,
            contentAlign = align or "end",
            onClick = function() toggleCountrySort(id) end,
        })
    end

    return ui.row({ gap = S.SM, paddingH = S.XS, align = "center" }, {
        colBtn("name", tr("ui.col_country"), nil, "start"),
        colBtn("servers", tr("ui.col_servers"), COL_SRV_CNT_W),
        colBtn("bw", tr("ui.bandwidth"), COL_BW_W),
        colBtn("load", tr("ui.col_load"), COL_LOAD_W),
        ui.row({ width = COL_ACT_W }, {}),
    })
end

local function filterAndSortCountries(onlyFavorites)
    local src = catalog.countries or {}
    local needle = string.lower(filter or "")
    local out = {}
    for _, c in ipairs(src) do
        if (not onlyFavorites) or isFav("country", c.iso) then
            if needle == ""
                or string.find(string.lower(c.name or ""), needle, 1, true)
                or string.find(string.lower(c.iso or ""), needle, 1, true) then
                table.insert(out, c)
            end
        end
    end

    table.sort(out, function(a, b)
        if countrySort == "name" then
            local x, y = string.lower(a.name or ""), string.lower(b.name or "")
            if countryAsc then return x < y end
            return x > y
        end
        local x, y
        if countrySort == "load" then
            x, y = a.load or 0, b.load or 0
        elseif countrySort == "bw" then
            x, y = a.bw_bps or 0, b.bw_bps or 0
        else
            x, y = a.servers or 0, b.servers or 0
        end
        if x == y then
            return string.lower(a.name or "") < string.lower(b.name or "")
        end
        if countryAsc then return x < y end
        return x > y
    end)
    return out
end

local function countryRow(c, idx)
    local isCurrent = snap and (snap.vpn_state == "connected" or snap.vpn_state == "paused") and snap.country_code == c.iso
    local fav = isFav("country", c.iso)
    local lColor = S.loadColor(c.load)
    local daemonReady = snap and snap.daemon_state == "ready"

    local fill = S.NO_FILL
    if isCurrent then
        fill = "primary/0.12"
    elseif idx % 2 == 0 then
        fill = "surface_container/0.5"
    end

    local sub = tostring(c.users or 0) .. " " .. string.lower(tr("ui.col_users"))
    if c.max_bw and c.max_bw ~= "" then
        sub = sub .. " · " .. tr("ui.col_max_bw") .. " " .. c.max_bw
    end

    return ui.row({
        key = "cnt-" .. c.iso,
        gap = S.SM,
        paddingH = S.XS,
        paddingV = 4,
        radius = S.radius(6),
        fill = fill,
        align = "center",
        onClick = function()
            -- Clicking a country row filters the Servers tab to that country!
            activeTab = "servers"
            filter = c.name
            filterGen += 1
            render()
        end,
    }, {
        S.isoBadge(c.iso, 22),
        ui.column({ gap = 1, flexGrow = 1 }, {
            ui.label({
                text = c.name .. " (" .. c.iso .. ")",
                fontSize = S.F_CAPTION,
                fontWeight = isCurrent and "bold" or "medium",
                color = isCurrent and "primary" or "on_surface",
                maxLines = 1,
            }),
            ui.label({ text = sub, fontSize = S.F_MINI, color = "on_surface_variant", maxLines = 1 }),
        }),
        ui.row({ width = COL_SRV_CNT_W, justify = "end" }, {
            ui.label({ text = tostring(c.servers or 0), fontSize = S.F_CAPTION, color = "on_surface" }),
        }),
        ui.row({ width = COL_BW_W, justify = "end" }, {
            ui.label({ text = S.compactRate(c.bw_bps) .. "bps", fontSize = S.F_MINI, color = "on_surface" }),
        }),
        ui.row({ width = COL_LOAD_W, gap = S.XS, align = "center" }, {
            ui.row({ width = 32, justify = "end" }, {
                ui.label({ text = tostring(c.load or 0) .. "%", fontSize = S.F_MINI, color = lColor }),
            }),
            ui.progress({
                progress = math.clamp((c.load or 0) / 100, 0, 1),
                fill = lColor,
                width = COL_LOAD_W - 32 - S.XS,
                height = 3,
                radius = S.radius(2),
            }),
        }),
        ui.row({ width = COL_ACT_W, gap = S.XS, justify = "end", align = "center" }, {
            ui.button({
                key = "cfav-" .. c.iso .. (fav and "-on" or ""),
                glyph = "star",
                glyphSize = 12,
                width = 24,
                height = 24,
                variant = fav and "secondary" or "ghost",
                tooltip = fav and tr("ui.favorite_remove") or tr("ui.favorite_add"),
                onClick = function() S.sendCmd("toggle_favorite", { kind = "country", id = c.iso }) end,
            }),
            ui.button({
                key = "cgo-" .. c.iso,
                text = tr("ui.action_connect"),
                fontSize = S.F_MINI,
                height = 24,
                variant = "secondary",
                enabled = daemonReady,
                onClick = function() S.sendCmd("connect_country", { target = c.iso }) end,
            }),
        }),
    })
end

-- ── Daemon & Network Recovery Tab ────────────────────────────────────────────

local function serviceManagementTab()
    local isActive = snap and snap.service_active == true
    local isEnabled = snap and snap.service_enabled == true
    local dState = snap and snap.daemon_state or "stopped"

    return ui.column({ gap = S.MD, flexGrow = 1 }, {
        ui.column({
            gap = S.SM,
            padding = S.MD,
            radius = S.radius(9),
            fill = "surface_container",
        }, {
            ui.row({ gap = S.SM, align = "center" }, {
                ui.glyph({
                    name = dState == "ready" and "shield-check" or "alert-triangle",
                    size = 18,
                    color = dState == "ready" and "primary" or "error",
                }),
                ui.column({ gap = 2, flexGrow = 1 }, {
                    ui.label({ text = "bluetit.service", fontSize = S.F_BODY, fontWeight = "bold" }),
                    ui.label({
                        text = tr("ui.systemd_status_fmt", {
                            active = isActive and tr("ui.systemd_active") or tr("ui.systemd_inactive"),
                            enabled = isEnabled and tr("ui.systemd_enabled") or tr("ui.systemd_disabled"),
                            dbus = dState,
                        }),
                        fontSize = S.F_MINI,
                        color = "on_surface_variant",
                    }),
                }),
            }),
            (snap and snap.daemon_detail and snap.daemon_detail ~= "") and ui.label({
                text = snap.daemon_detail,
                fontSize = S.F_MINI,
                color = "on_surface_variant",
            }) or ui.spacer(),
            ui.row({ gap = S.SM, align = "center" }, {
                ui.button({
                    key = "svc-restart-" .. (isArmed("svc-restart") and "armed" or "idle"),
                    text = isArmed("svc-restart") and tr("ui.click_again_confirm") or tr("ui.action_restart_bluetit"),
                    glyph = "refresh",
                    controlSize = "sm",
                    variant = isArmed("svc-restart") and "destructive" or "secondary",
                    tooltip = tr("ui.confirm_restart_tooltip"),
                    onClick = function()
                        confirmAction("svc-restart", function()
                            S.sendCmd("service", { service_action = "restart" })
                        end)
                    end,
                }),
                (not isActive) and ui.button({
                    key = "svc-start",
                    text = tr("ui.action_start_bluetit"),
                    glyph = "player-play",
                    controlSize = "sm",
                    variant = "outline",
                    onClick = function() S.sendCmd("service", { service_action = "start" }) end,
                }) or ui.button({
                    key = "svc-stop-" .. (isArmed("svc-stop") and "armed" or "idle"),
                    text = isArmed("svc-stop") and tr("ui.click_again_confirm") or tr("ui.action_stop_bluetit"),
                    glyph = "plug-off",
                    controlSize = "sm",
                    variant = isArmed("svc-stop") and "destructive" or "outline",
                    tooltip = tr("ui.confirm_stop_tooltip"),
                    onClick = function()
                        confirmAction("svc-stop", function()
                            S.sendCmd("service", { service_action = "stop" })
                        end)
                    end,
                }),
                ui.button({
                    key = "svc-recover-" .. (isArmed("svc-recover") and "armed" or "idle"),
                    text = isArmed("svc-recover") and tr("ui.click_again_confirm") or tr("ui.action_recover_net"),
                    glyph = "tool",
                    controlSize = "sm",
                    variant = isArmed("svc-recover") and "destructive" or "ghost",
                    tooltip = tr("ui.confirm_recover_tooltip"),
                    enabled = dState == "ready",
                    onClick = function()
                        confirmAction("svc-recover", function()
                            S.sendCmd("recover")
                        end)
                    end,
                }),
            }),
        }),
        (snap and snap.pushed_dns and snap.pushed_dns ~= "") and ui.row({
            gap = S.SM,
            padding = S.MD,
            radius = S.radius(9),
            fill = "surface_container",
            align = "center",
        }, {
            ui.label({ text = tr("ui.pushed_dns") .. ":", fontSize = S.F_CAPTION, color = "on_surface_variant" }),
            ui.label({ text = snap.pushed_dns, fontSize = S.F_CAPTION, fontWeight = "bold", flexGrow = 1 }),
        }) or ui.spacer(),
    })
end

-- ── Main Render ──────────────────────────────────────────────────────────────

function render()
    if not isOpen then return end

    local rawSnap = noctalia.state.get("snapshot")
    if rawSnap ~= lastSnapRaw then
        lastSnapRaw = rawSnap
        snap = S.decodeJson(rawSnap)
    end

    local rawCat = noctalia.state.get("catalog")
    if rawCat ~= lastCatRaw then
        lastCatRaw = rawCat
        catalog = S.decodeJson(rawCat) or { servers = {}, countries = {}, ok = false }
    end

    local rawPrefs = noctalia.state.get("prefs")
    if rawPrefs ~= lastPrefsRaw then
        lastPrefsRaw = rawPrefs
        local dec = S.decodeJson(rawPrefs)
        if dec then prefs = dec end
    end

    pending = tostring(noctalia.state.get("pending") or "")
    lastErr = tostring(noctalia.state.get("last_err") or "")

    local vis = S.visualState(snap, pending)

    if not snap then
        panel.render(ui.column({ gap = S.MD }, {
            headerBar(vis),
            ui.label({ text = tr("ui.waiting_data"), color = "on_surface_variant" }),
        }))
        return
    end

    local root = {
        headerBar(vis),
    }

    for _, b in ipairs(alertBanners()) do
        table.insert(root, b)
    end

    table.insert(root, heroCard())
    table.insert(root, tabToolbar())

    if activeTab == "service" then
        table.insert(root, serviceManagementTab())
    elseif activeTab == "countries" then
        table.insert(root, countryHeader())
        local countries = filterAndSortCountries(false)
        local rows = {}
        for i = 1, math.min(MAX_VISIBLE_ROWS, #countries) do
            table.insert(rows, countryRow(countries[i], i))
        end
        if #rows == 0 then
            table.insert(rows, ui.row({ padding = S.MD }, {
                ui.label({ text = tr("ui.catalog_empty"), color = "on_surface_variant" }),
            }))
        end
        table.insert(root, ui.scroll({ key = "country-list", flexGrow = 1, gap = 2 }, rows))
    elseif activeTab == "favorites" then
        local favCountries = filterAndSortCountries(true)
        local favServers = filterAndSortServers(true)
        local rows = {}
        for i, c in ipairs(favCountries) do
            table.insert(rows, countryRow(c, i))
        end
        for i, s in ipairs(favServers) do
            table.insert(rows, serverRow(s, #favCountries + i))
        end
        if #rows == 0 then
            table.insert(rows, ui.row({ padding = S.MD }, {
                ui.label({
                    text = tr("ui.favorites_empty"),
                    color = "on_surface_variant",
                }),
            }))
        end
        table.insert(root, ui.scroll({ key = "fav-list", flexGrow = 1, gap = 2 }, rows))
    else
        table.insert(root, serverHeader())
        local servers = filterAndSortServers(false)
        local rows = {}
        for i = 1, math.min(MAX_VISIBLE_ROWS, #servers) do
            table.insert(rows, serverRow(servers[i], i))
        end
        if #rows == 0 then
            table.insert(rows, ui.row({ padding = S.MD }, {
                ui.label({ text = tr("ui.catalog_empty"), color = "on_surface_variant" }),
            }))
        end
        table.insert(root, ui.scroll({ key = "server-list", flexGrow = 1, gap = 2 }, rows))
    end

    panel.render(ui.column({ gap = S.SM, flexGrow = 1 }, root))
end

function onOpen(context)
    isOpen = true
    armed = nil
    if type(context) == "string" and context ~= "" then
        activeTab = "servers"
        filter = context
        filterGen += 1
    end
    -- Trigger an immediate status poll on panel open so data is fresh
    S.sendCmd("poll")
    if #(catalog.servers or {}) == 0 and snap and snap.daemon_state == "ready" then
        S.sendCmd("refresh_catalog")
    end
    render()
end

function onClose()
    isOpen = false
    hoverSampleIdx = nil
end

noctalia.state.watch("snapshot", function() render() end)
noctalia.state.watch("catalog", function() render() end)
noctalia.state.watch("prefs", function() render() end)
noctalia.state.watch("pending", function() render() end)
noctalia.state.watch("last_err", function() render() end)
