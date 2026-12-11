--!nonstrict
-- ============================================================================
-- shared.luau — Shared design tokens, state decoders, and UI helpers for
-- SoM/airvpn-bluetit.
--
-- Principles:
-- 1. Native Noctalia Design System:
--    Matches Noctalia's internal spacing (4/8/12/16), type scale (11/13/14/16),
--    glyph sizing (16), and dynamic shell.corner_radius_scale so cards, bars,
--    and tiles blend seamlessly alongside built-in shell surfaces.
-- 2. Retained-Tree Safe Rendering:
--    Noctalia retains widget properties across re-renders when omitted; NO_FILL
--    explicitly clears transient backgrounds so hover/selected fills never stick.
-- 3. Cheap Cross-Entry State:
--    The background service publishes compact JSON strings ("snapshot" and
--    "catalog") via noctalia.state so bar, panel, shortcut, and desktop entries
--    decode only when changed.
-- ============================================================================

local M = {}

M.PLUGIN = "SoM/airvpn-bluetit"
M.PANEL_ID = M.PLUGIN .. ":panel"
M.DESKTOP_ID = M.PLUGIN .. ":desktop"
M.SERVICE_ID = M.PLUGIN .. ":service"

M.tr = noctalia.tr

-- Explicit transparent fill so retained UI nodes clear old backgrounds cleanly.
M.NO_FILL = "#00000000"

-- Noctalia's native spacing and typography scale (matching lib/ui/style.h).
M.XS, M.SM, M.MD, M.LG = 4, 8, 12, 16
M.F_MINI, M.F_CAPTION, M.F_BODY, M.F_TITLE = 11, 13, 14, 16
M.GLYPH_SIZE = 16

-- Corner radius scaled dynamically by [shell] corner_radius_scale.
local radiusScale = nil
function M.radius(base)
    if radiusScale == nil then
        local v = noctalia.getSetting and noctalia.getSetting("shell.corner_radius_scale")
        radiusScale = tonumber(v) or 1
    end
    return base * radiusScale
end

function M.bool(v, default)
    if v == nil then return default end
    if type(v) == "boolean" then return v end
    if type(v) == "string" then return v == "true" end
    return default
end

function M.cfg(key, default)
    local v = noctalia.getConfig(key)
    if v == nil then return default end
    return v
end

function M.decodeJson(raw)
    if type(raw) ~= "string" or raw == "" then return nil end
    local ok, tbl = pcall(noctalia.json.decode, raw)
    if not ok or type(tbl) ~= "table" then return nil end
    return tbl
end

-- Dispatch an asynchronous command to service.luau via noctalia.state.
local cmdSeq = 0
function M.sendCmd(action, payload)
    cmdSeq += 1
    local msg = {
        action = action,
        seq = cmdSeq,
        at = os.time(),
    }
    if type(payload) == "table" then
        for k, v in pairs(payload) do
            msg[k] = v
        end
    end
    noctalia.state.set("cmd", noctalia.json.encode(msg))
end

-- ── Formatting ───────────────────────────────────────────────────────────────

-- Format bits per second into crisp human-readable units (Kbps / Mbps / Gbps).
function M.formatRate(bps)
    bps = tonumber(bps) or 0
    if bps >= 1e9 then
        return string.format("%.2f Gbps", bps / 1e9)
    elseif bps >= 1e6 then
        local m = bps / 1e6
        return string.format(m >= 100 and "%.0f Mbps" or "%.1f Mbps", m)
    elseif bps >= 1e3 then
        return string.format("%.0f Kbps", bps / 1e3)
    end
    return string.format("%d bps", math.floor(bps))
end

-- Compact bar rate format (e.g. "14.2M", "320K", "0K") so status bars stay tight.
function M.compactRate(bps)
    bps = tonumber(bps) or 0
    if bps >= 1e9 then
        return string.format("%.1fG", bps / 1e9)
    elseif bps >= 1e6 then
        local m = bps / 1e6
        return string.format(m >= 10 and "%.0fM" or "%.1fM", m)
    elseif bps >= 1e3 then
        return string.format("%.0fK", bps / 1e3)
    end
    return "0K"
end

function M.formatBytes(n)
    n = tonumber(n) or 0
    if n >= 1024 ^ 3 then
        local g = n / 1024 ^ 3
        return string.format(g >= 10 and "%.1f GB" or "%.2f GB", g)
    elseif n >= 1024 ^ 2 then
        return string.format("%.1f MB", n / 1024 ^ 2)
    elseif n >= 1024 then
        return string.format("%.0f KB", n / 1024)
    end
    return string.format("%d B", math.floor(n))
end

function M.truncate(s, n)
    s = tostring(s or "")
    if not n or n <= 0 then return s end
    local okLen, charLen = pcall(utf8.len, s)
    if okLen and charLen then
        if charLen <= n then return s end
        local cutByte = utf8.offset(s, n)
        if cutByte then
            return string.sub(s, 1, cutByte - 1) .. "…"
        end
    end
    if #s <= n then return s end
    return string.sub(s, 1, n - 1) .. "…"
end

function M.formatAgo(samplesAgo, intervalMs)
    local totalSec = math.max(0, math.floor(samplesAgo * ((tonumber(intervalMs) or 3000) / 1000.0) + 0.5))
    if totalSec < 60 then
        return noctalia.tr("ui.ago_sec", { sec = totalSec })
    end
    return noctalia.tr("ui.ago_min_sec", { min = math.floor(totalSec / 60), sec = totalSec % 60 })
end

-- ── Visual Semantics ─────────────────────────────────────────────────────────

-- Map snapshot state -> { glyph, color, badgeFill, label }
function M.visualState(snap, pendingAction)
    local tr = M.tr
    if pendingAction and pendingAction ~= "" then
        return {
            glyph = "refresh",
            color = "tertiary",
            badgeFill = "tertiary/0.18",
            label = pendingAction,
        }
    end
    if not snap then
        return {
            glyph = "shield-lock",
            color = "on_surface_variant",
            badgeFill = "surface_container_high",
            label = "…",
        }
    end

    local dState = snap.daemon_state or "stopped"
    local vState = snap.vpn_state or "disconnected"

    if dState == "stopped" then
        return {
            glyph = "plug-off",
            color = "error",
            badgeFill = "error/0.18",
            label = tr("ui.state_service_down"),
        }
    elseif dState == "waiting_network" then
        return {
            glyph = "alert-triangle",
            color = "error",
            badgeFill = "error/0.18",
            label = tr("ui.state_waiting_net"),
        }
    elseif dState == "unresponsive" then
        return {
            glyph = "alert-circle",
            color = "error",
            badgeFill = "error/0.18",
            label = tr("ui.daemon_unresponsive"),
        }
    end

    if vState == "connected" then
        return {
            glyph = "shield-lock",
            color = "primary",
            badgeFill = "primary/0.18",
            label = tr("ui.state_connected"),
        }
    elseif vState == "paused" then
        return {
            glyph = "player-pause",
            color = "secondary",
            badgeFill = "secondary/0.18",
            label = tr("ui.state_paused"),
        }
    elseif vState == "connecting" then
        return {
            glyph = "refresh",
            color = "tertiary",
            badgeFill = "tertiary/0.18",
            label = tr("ui.state_connecting"),
        }
    end

    return {
        glyph = "shield-check",
        color = "on_surface_variant",
        badgeFill = "surface_container_high",
        label = tr("ui.state_disconnected"),
    }
end

-- Load percentage color (green/primary -> secondary -> error as load approaches 100%).
function M.loadColor(loadPct)
    local p = tonumber(loadPct) or 0
    if p >= 80 then return "error" end
    if p >= 50 then return "secondary" end
    return "primary"
end

-- Deterministic 2-letter ISO / server badge matching Noctalia's container palette.
local BADGE_PALETTE = {
    { "primary_container", "on_primary_container" },
    { "secondary_container", "on_secondary_container" },
    { "tertiary_container", "on_tertiary_container" },
}

function M.isoBadge(code, size)
    local text = string.upper(string.sub(tostring(code or "??"), 1, 2))
    if #text == 0 then text = "??" end
    local h = 0
    for i = 1, #text do
        h = (h * 31 + string.byte(text, i)) % 997
    end
    local pal = BADGE_PALETTE[h % #BADGE_PALETTE + 1]
    local w = math.floor((size or 20) * 1.35)
    local ht = size or 20
    return ui.row({
        width = w,
        height = ht,
        radius = M.radius(5),
        fill = pal[1],
        align = "center",
        justify = "center",
    }, {
        ui.label({
            text = text,
            fontSize = math.max(9, math.floor(ht * 0.5)),
            fontWeight = "bold",
            color = pal[2],
        }),
    })
end

return M
