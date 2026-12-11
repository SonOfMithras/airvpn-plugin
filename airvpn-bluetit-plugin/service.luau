--!nonstrict
-- ============================================================================
-- service.luau — Background orchestrator for SoM/airvpn-bluetit.
--
-- State keys published via `noctalia.state`:
--   "snapshot" : raw JSON string from `bluetit-ctl.py status`
--   "catalog"  : raw JSON string of AirVPN servers & countries
--   "history"  : { down = {0..1}, up = {0..1}, peak_bps = number }
--   "prefs"    : { vpn_type = "wireguard"|"openvpn", favorites = { servers = {}, countries = {} } }
--   "pending"  : string label of any in-flight operation ("" when idle)
--   "last_err" : latest actionable error message ("" when clear)
-- ============================================================================

local S = require("./shared.luau")
local tr = S.tr

local HISTORY_LEN = 60
local MIN_GRAPH_PEAK_BPS = 1000000 -- 1 Mbps floor so idle noise stays flat

local pluginDir = noctalia.pluginDir() or ""
local dataDir = noctalia.pluginDataDir() or ""
local helperPath = pluginDir .. "/bin/bluetit-ctl.py"
local prefsPath = (dataDir ~= "") and (dataDir .. "/prefs.json") or nil

local pollInFlight = false
local catalogInFlight = false
local catalogLoadedLive = false
local lastVpnState = nil
local lastServerName = ""

local history = { down = {}, up = {}, raw_down = {}, raw_up = {}, peak_bps = MIN_GRAPH_PEAK_BPS }
local savedHist = noctalia.state.get("history")
if type(savedHist) == "table" then
    history.down = savedHist.down or {}
    history.up = savedHist.up or {}
    history.raw_down = savedHist.raw_down or {}
    history.raw_up = savedHist.raw_up or {}
    history.peak_bps = tonumber(savedHist.peak_bps) or MIN_GRAPH_PEAK_BPS
end

-- Load persisted favorites & preferred runtime protocol override
local prefs = {
    vpn_type = tostring(S.cfg("default_vpn_type", "wireguard")),
    favorites = { servers = {}, countries = {} },
}
if prefsPath then
    local rawPrefs = noctalia.readFile(prefsPath)
    local decoded = S.decodeJson(rawPrefs)
    if decoded then
        if type(decoded.favorites) == "table" then
            prefs.favorites.servers = type(decoded.favorites.servers) == "table" and decoded.favorites.servers or {}
            prefs.favorites.countries = type(decoded.favorites.countries) == "table" and decoded.favorites.countries or {}
        end
        if decoded.vpn_type == "wireguard" or decoded.vpn_type == "openvpn" then
            prefs.vpn_type = decoded.vpn_type
        end
    end
end

local function publishPrefs()
    noctalia.state.set("prefs", noctalia.json.encode(prefs))
    if prefsPath then
        noctalia.writeFile(prefsPath, noctalia.json.encode(prefs))
    end
end

publishPrefs()

local function shouldNotify()
    return S.bool(S.cfg("notify_events", true), true)
end

local function hasConfiguredCreds()
    local u = tostring(S.cfg("air_user", ""))
    local p = tostring(S.cfg("air_password", ""))
    return u ~= "" and p ~= ""
end

-- Write a short-lived credentials JSON file in pluginDataDir (unlinked immediately by bluetit-ctl.py).
local function stageCredsFile()
    local u = tostring(S.cfg("air_user", ""))
    local p = tostring(S.cfg("air_password", ""))
    local k = tostring(S.cfg("air_key", ""))
    if u == "" and p == "" and k == "" then
        return ""
    end
    if dataDir == "" then
        return ""
    end
    local path = dataDir .. "/.creds-" .. tostring(noctalia.nowMs and noctalia.nowMs() or os.time()) .. ".json"
    local ok = noctalia.writeFile(path, noctalia.json.encode({
        user = u,
        password = p,
        key = k,
    }))
    return ok ~= false and path or ""
end

local function runHelper(args, callback)
    if not noctalia.commandExists("python3") then
        noctalia.state.set("last_err", "python3 not found in PATH")
        if callback then callback(nil) end
        return
    end
    local argv = { "python3", "-I", helperPath }
    if dataDir ~= "" then
        table.insert(argv, "--data-dir")
        table.insert(argv, dataDir)
    end
    for _, a in ipairs(args) do
        table.insert(argv, tostring(a))
    end
    noctalia.runAsync(argv, function(res)
        local out = type(res) == "table" and (res.stdout or res.body or "") or tostring(res or "")
        local parsed = S.decodeJson(out)
        if not parsed and type(out) == "string" then
            -- Handle trailing newline or extra lines
            for line in string.gmatch(out, "[^\r\n]+") do
                if string.sub(line, 1, 1) == "{" then
                    parsed = S.decodeJson(line)
                end
            end
        end
        if callback then callback(parsed, res) end
    end)
end

-- Maintain normalized 0..1 history arrays rescaled dynamically when peak grows,
-- plus raw bps samples for interactive ui.graph pointer hover scrubbing.
local rawDownBps = history.raw_down
local rawUpBps = history.raw_up

local function pushThroughput(downBps, upBps)
    table.insert(rawDownBps, math.max(0, tonumber(downBps) or 0))
    table.insert(rawUpBps, math.max(0, tonumber(upBps) or 0))
    while #rawDownBps > HISTORY_LEN do table.remove(rawDownBps, 1) end
    while #rawUpBps > HISTORY_LEN do table.remove(rawUpBps, 1) end

    local peak = MIN_GRAPH_PEAK_BPS
    for i = 1, #rawDownBps do
        if rawDownBps[i] > peak then peak = rawDownBps[i] end
        if rawUpBps[i] > peak then peak = rawUpBps[i] end
    end

    local normDown = {}
    local normUp = {}
    for i = 1, #rawDownBps do
        normDown[i] = math.clamp(rawDownBps[i] / peak, 0, 1)
        normUp[i] = math.clamp(rawUpBps[i] / peak, 0, 1)
    end
    history.down = normDown
    history.up = normUp
    history.raw_down = rawDownBps
    history.raw_up = rawUpBps
    history.peak_bps = peak
    noctalia.state.set("history", history)
end

local refreshCatalog -- forward declaration

local function pollStatus(afterCallback)
    if pollInFlight then
        if afterCallback then afterCallback() end
        return
    end
    pollInFlight = true
    runHelper({ "status" }, function(snap)
        pollInFlight = false
        if type(snap) == "table" then
            snap.has_settings_credentials = hasConfiguredCreds()
            snap.credentials_ready = snap.has_settings_credentials or (snap.has_rc_credentials == true)

            pushThroughput(snap.rate_in_bps or 0, snap.rate_out_bps or 0)
            noctalia.state.set("snapshot", noctalia.json.encode(snap))

            -- Emit API Level 56 interactive state-transition notifications when enabled
            local newState = snap.vpn_state
            local newServer = snap.server_name or ""
            if lastVpnState ~= nil and shouldNotify() then
                if newState == "connected" and (lastVpnState ~= "connected" or (newServer ~= "" and newServer ~= lastServerName)) then
                    local target = newServer ~= "" and (newServer .. (snap.server_country ~= "" and (" (" .. snap.server_country .. ")") or "")) or "AirVPN"
                    noctalia.notify(tr("plugin_name"), tr("ui.notify_connected", { target = target }), {
                        actions = {
                            { id = "default", label = tr("ui.action_open_panel") },
                            { id = "disconnect", label = tr("ui.action_disconnect") },
                        },
                        onAction = "onNotifyAction",
                    })
                elseif newState == "disconnected" and (lastVpnState == "connected" or lastVpnState == "paused") then
                    noctalia.notify(tr("plugin_name"), tr("ui.notify_disconnected"), {
                        actions = {
                            { id = "default", label = tr("ui.action_open_panel") },
                            { id = "quick_connect", label = tr("ui.action_quick_connect") },
                        },
                        onAction = "onNotifyAction",
                    })
                end
            end
            lastVpnState = newState
            if newServer ~= "" then lastServerName = newServer end

            -- Auto-fetch live server & country catalog once Bluetit D-Bus becomes ready
            if snap.daemon_state == "ready" and not catalogLoadedLive and not catalogInFlight then
                refreshCatalog(false)
            end
        end
        if afterCallback then afterCallback() end
    end)
end

refreshCatalog = function(manual)
    if catalogInFlight then return end
    catalogInFlight = true
    if manual then
        noctalia.state.set("pending", tr("ui.catalog_loading"))
    end
    runHelper({ "catalog" }, function(cat)
        catalogInFlight = false
        if manual then
            noctalia.state.set("pending", "")
        end
        if type(cat) == "table" then
            if cat.ok and not cat.cached and (#(cat.servers or {}) > 0 or #(cat.countries or {}) > 0) then
                catalogLoadedLive = true
            end
            noctalia.state.set("catalog", noctalia.json.encode(cat))
        end
    end)
end

-- Seed cached catalog immediately from disk if present so panel opens instantaneously
if dataDir ~= "" then
    local cachedRaw = noctalia.readFile(dataDir .. "/catalog_cache.json")
    if cachedRaw and cachedRaw ~= "" then
        noctalia.state.set("catalog", cachedRaw)
    end
end

-- ── Action Executors ─────────────────────────────────────────────────────────

local function setPending(label)
    noctalia.state.set("pending", label or "")
end

local function reportResult(res, successToast)
    setPending("")
    if type(res) == "table" and res.ok then
        noctalia.state.set("last_err", "")
        if successToast and shouldNotify() then
            noctalia.notify(tr("plugin_name"), successToast)
        end
    else
        local errMsg = (type(res) == "table" and res.error) or "Operation failed"
        noctalia.state.set("last_err", tostring(errMsg))
        noctalia.notifyError(tr("plugin_name"), tostring(errMsg), {
            actions = {
                { id = "default", label = tr("ui.action_open_panel") },
                { id = "restart_bluetit", label = tr("ui.action_restart_bluetit") },
            },
            onAction = "onNotifyAction",
        })
    end
    pollStatus()
end

local function doConnect(mode, target, vpnTypeOverride)
    local vType = vpnTypeOverride or prefs.vpn_type or tostring(S.cfg("default_vpn_type", "wireguard"))
    local netLock = tostring(S.cfg("network_lock_default", "default"))
    local credsFile = stageCredsFile()

    setPending(tr("ui.state_connecting"))
    noctalia.state.set("last_err", "")

    local args = {
        "connect",
        "--mode", mode or "quick",
        "--vpn-type", vType,
        "--network-lock", netLock,
    }
    if target and target ~= "" then
        table.insert(args, "--target")
        table.insert(args, tostring(target))
    end
    if credsFile ~= "" then
        table.insert(args, "--creds-file")
        table.insert(args, credsFile)
    end

    runHelper(args, function(res)
        reportResult(res, nil)
    end)
end

local function doSimpleAction(subcmd, pendingLabel, toast)
    setPending(pendingLabel)
    noctalia.state.set("last_err", "")
    runHelper({ subcmd }, function(res)
        reportResult(res, toast)
    end)
end

local function doNetLock(mode)
    setPending(tr("ui.netlock") .. "…")
    noctalia.state.set("last_err", "")
    runHelper({ "netlock", mode }, function(res)
        reportResult(res, tr("ui.notify_netlock", { mode = mode }))
    end)
end

local function doServiceAction(act)
    setPending(tr("ui.daemon_restarting"))
    noctalia.state.set("last_err", "")
    runHelper({ "service", act }, function(res)
        if type(res) == "table" and res.ok and (act == "restart" or act == "start") then
            catalogLoadedLive = false
        end
        local toast = (act == "restart") and tr("ui.notify_restarted") or nil
        reportResult(res, toast)
    end)
end

local function toggleFavorite(kind, id)
    if not id or id == "" then return end
    local bucket = (kind == "country") and prefs.favorites.countries or prefs.favorites.servers
    local idx = nil
    for i, item in ipairs(bucket) do
        if item == id then
            idx = i
            break
        end
    end
    if idx then
        table.remove(bucket, idx)
    else
        table.insert(bucket, id)
    end
    publishPrefs()
end

-- ── Command Bus Watcher ──────────────────────────────────────────────────────

local lastSeq = -1
noctalia.state.watch("cmd", function(raw)
    local cmd = S.decodeJson(raw)
    if not cmd or not cmd.action then return end
    if cmd.seq and cmd.seq == lastSeq then return end
    lastSeq = cmd.seq or lastSeq

    local action = cmd.action
    if action == "quick_connect" then
        doConnect("quick", "", cmd.vpn_type)
    elseif action == "connect_server" and cmd.target then
        doConnect("server", cmd.target, cmd.vpn_type)
    elseif action == "connect_country" and cmd.target then
        doConnect("country", cmd.target, cmd.vpn_type)
    elseif action == "disconnect" then
        doSimpleAction("disconnect", tr("ui.state_disconnecting"), nil)
    elseif action == "pause" then
        doSimpleAction("pause", tr("ui.action_pause") .. "…", nil)
    elseif action == "resume" then
        doSimpleAction("resume", tr("ui.action_resume") .. "…", nil)
    elseif action == "reconnect" then
        doSimpleAction("reconnect", tr("ui.state_connecting"), nil)
    elseif action == "recover" then
        doSimpleAction("recover", tr("ui.action_recover_net") .. "…", nil)
    elseif action == "netlock" and cmd.mode then
        doNetLock(cmd.mode)
    elseif action == "service" and cmd.service_action then
        doServiceAction(cmd.service_action)
    elseif action == "refresh_catalog" then
        refreshCatalog(true)
    elseif action == "poll" then
        pollStatus()
    elseif action == "set_vpn_type" and (cmd.vpn_type == "wireguard" or cmd.vpn_type == "openvpn") then
        prefs.vpn_type = cmd.vpn_type
        publishPrefs()
    elseif action == "toggle_favorite" and cmd.kind and cmd.id then
        toggleFavorite(cmd.kind, cmd.id)
    elseif action == "clear_error" then
        noctalia.state.set("last_err", "")
    end
end)

-- ── Periodic Update & IPC ────────────────────────────────────────────────────

local intervalMs = math.clamp(math.floor(tonumber(S.cfg("interval_ms", 3000)) or 3000), 1000, 30000)
noctalia.setUpdateInterval(intervalMs)

function update()
    pollStatus()
end

-- API Level 56: Handle action button clicks on desktop notification toasts
function onNotifyAction(actionId, _context)
    if actionId == "default" then
        noctalia.togglePanel(S.PANEL_ID)
    elseif actionId == "disconnect" then
        doSimpleAction("disconnect", tr("ui.state_disconnecting"), nil)
    elseif actionId == "quick_connect" then
        doConnect("quick", "")
    elseif actionId == "restart_bluetit" then
        doServiceAction("restart")
    end
end

-- API Level 48: Immediately check tunnel & Bluetit gateway state on wake from sleep
function onSuspend()
    pollInFlight = false
end

function onResume()
    pollInFlight = false
    pollStatus()
end

-- Noctalia CLI IPC (`noctalia msg plugin SoM/airvpn-bluetit:service all <event> [payload]`)
function onIpc(event, payload)
    local arg = tostring(payload or ""):match("^%s*(.-)%s*$")
    if event == "quick-connect" or event == "connect" then
        if arg ~= "" then
            doConnect("server", arg)
        else
            doConnect("quick", "")
        end
    elseif event == "connect-server" and arg ~= "" then
        doConnect("server", arg)
    elseif event == "connect-country" and arg ~= "" then
        doConnect("country", arg)
    elseif event == "disconnect" then
        doSimpleAction("disconnect", tr("ui.state_disconnecting"), nil)
    elseif event == "toggle" then
        local snap = S.decodeJson(noctalia.state.get("snapshot"))
        if snap and (snap.vpn_state == "connected" or snap.vpn_state == "paused") then
            doSimpleAction("disconnect", tr("ui.state_disconnecting"), nil)
        else
            doConnect("quick", "")
        end
    elseif event == "pause" then
        doSimpleAction("pause", tr("ui.action_pause") .. "…", nil)
    elseif event == "resume" then
        doSimpleAction("resume", tr("ui.action_resume") .. "…", nil)
    elseif event == "reconnect" then
        doSimpleAction("reconnect", tr("ui.state_connecting"), nil)
    elseif event == "restart-service" or event == "restart-bluetit" then
        doServiceAction("restart")
    elseif event == "refresh" then
        refreshCatalog(true)
        pollStatus()
    end
end

-- Initial kick-off
pollStatus()
