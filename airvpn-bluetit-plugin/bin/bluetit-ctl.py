#!/usr/bin/env python3
"""
bluetit-ctl.py — Serialized AirVPN Bluetit & Goldcrest helper for Noctalia.

Architectural Principles:
1. D-Bus Client Serialization (flock):
   Goldcrest communicates with Bluetit (`org.airvpn.server`) by claiming the
   `org.airvpn.client` bus name on the system D-Bus. If two Goldcrest commands
   overlap, the second fails to own `org.airvpn.client`. Every Goldcrest call
   in this helper acquires an exclusive kernel flock so periodic telemetry
   polls and user actions never collide.
2. Three-Tier Daemon Health Detection:
   Combines `systemctl is-active bluetit.service` with D-Bus reachability and
   systemd unit log lines so we distinguish:
     - "ready": systemd active AND `org.airvpn.server` answering on D-Bus
     - "waiting_network": systemd active, stuck waiting for network gateway
     - "unresponsive": systemd active, D-Bus unavailable for another reason
     - "stopped": systemd service inactive or failed
3. Column-Span Table Parsing:
   Goldcrest aligns `--air-list` columns using C++ `setw` with a `----`
   underline row. Slicing rows by the character spans of the `----` underline
   handles multi-word countries ("United States") and cities ("New York")
   without fragile whitespace splitting.
"""

import argparse
import fcntl
import json
import os
import re
import subprocess
import sys
import time
from pathlib import Path
from typing import Any, Dict, List, Optional, Tuple

TIMESTAMP_PREFIX_RE = re.compile(r"^\d{4}-\d{2}-\d{2}\s+\d{2}:\d{2}:\d{2}\s+")

# Built-in fallback mapping for common AirVPN countries -> 2-letter ISO code.
COUNTRY_ISO_FALLBACK: Dict[str, str] = {
    "albania": "AL", "argentina": "AR", "australia": "AU", "austria": "AT",
    "belgium": "BE", "brazil": "BR", "bulgaria": "BG", "canada": "CA",
    "chile": "CL", "colombia": "CO", "croatia": "HR", "cyprus": "CY",
    "czech republic": "CZ", "czechia": "CZ", "denmark": "DK", "estonia": "EE",
    "finland": "FI", "france": "FR", "germany": "DE", "greece": "GR",
    "hong kong": "HK", "hungary": "HU", "iceland": "IS", "ireland": "IE",
    "israel": "IL", "italy": "IT", "japan": "JP", "latvia": "LV",
    "lithuania": "LT", "luxembourg": "LU", "malaysia": "MY", "mexico": "MX",
    "moldova": "MD", "netherlands": "NL", "new zealand": "NZ",
    "north macedonia": "MK", "norway": "NO", "peru": "PE", "poland": "PL",
    "portugal": "PT", "romania": "RO", "serbia": "RS", "singapore": "SG",
    "slovakia": "SK", "slovenia": "SI", "south africa": "ZA",
    "south korea": "KR", "spain": "ES", "sweden": "SE", "switzerland": "CH",
    "taiwan": "TW", "thailand": "TH", "turkey": "TR", "ukraine": "UA",
    "united arab emirates": "AE", "united kingdom": "GB",
    "united states": "US", "united states of america": "US", "usa": "US",
}


def runtime_dir(data_dir: Optional[str] = None) -> Path:
    """Return a private 0700 runtime directory (XDG_RUNTIME_DIR preferred over world-writable /tmp)."""
    xdg_rt = os.environ.get("XDG_RUNTIME_DIR", "").strip()
    if xdg_rt and os.path.isdir(xdg_rt):
        base = Path(xdg_rt) / "noctalia-airvpn-bluetit"
    elif data_dir:
        base = Path(data_dir) / "runtime"
    else:
        run_user = Path(f"/run/user/{os.getuid()}")
        base = (run_user if run_user.is_dir() else Path("/tmp")) / f"noctalia-airvpn-bluetit-{os.getuid()}"
    try:
        base.mkdir(mode=0o700, parents=True, exist_ok=True)
    except OSError:
        pass
    return base


def lock_path(data_dir: Optional[str] = None) -> str:
    return str(runtime_dir(data_dir) / "goldcrest.lock")


def net_sample_path(data_dir: Optional[str] = None) -> Path:
    return runtime_dir(data_dir) / "net-sample.json"


def sample_tun_stats(data_dir: Optional[str] = None) -> Optional[Dict[str, Any]]:
    """Read kernel rx/tx byte counters from tun0/avpn0 for real-time WireGuard/OpenVPN rates."""
    net_root = Path("/sys/class/net")
    iface_dir: Optional[Path] = None
    for candidate in ("tun0", "avpn0", "tun1"):
        p = net_root / candidate / "statistics"
        if p.is_dir():
            iface_dir = p
            break
    if iface_dir is None:
        return None

    try:
        rx = int((iface_dir / "rx_bytes").read_text(encoding="utf-8").strip())
        tx = int((iface_dir / "tx_bytes").read_text(encoding="utf-8").strip())
    except Exception:
        return None

    now = time.time()
    rate_in_bps = 0.0
    rate_out_bps = 0.0
    spath = net_sample_path(data_dir)
    if spath.is_file():
        try:
            prev = json.loads(spath.read_text(encoding="utf-8"))
            dt = now - float(prev.get("t", 0))
            prev_rx = int(prev.get("rx", rx))
            prev_tx = int(prev.get("tx", tx))
            if 0.2 <= dt <= 60.0 and rx >= prev_rx and tx >= prev_tx:
                rate_in_bps = ((rx - prev_rx) * 8.0) / dt
                rate_out_bps = ((tx - prev_tx) * 8.0) / dt
        except Exception:
            pass

    try:
        spath.write_text(json.dumps({"t": now, "rx": rx, "tx": tx}), encoding="utf-8")
    except OSError:
        pass

    return {
        "rx_bytes": rx,
        "tx_bytes": tx,
        "rate_in_bps": rate_in_bps,
        "rate_out_bps": rate_out_bps,
    }


def format_bytes_human(n: int) -> str:
    if n >= 1024 ** 3:
        return f"{n / (1024 ** 3):.2f} GB"
    if n >= 1024 ** 2:
        return f"{n / (1024 ** 2):.2f} MB"
    if n >= 1024:
        return f"{n / 1024:.1f} KB"
    return f"{n} B"


def strip_ts(line: str) -> str:
    return TIMESTAMP_PREFIX_RE.sub("", line.rstrip("\r\n"))


def run_cmd(argv: List[str], timeout: float = 8.0) -> Tuple[int, str, str]:
    try:
        proc = subprocess.run(
            argv,
            capture_output=True,
            text=True,
            timeout=timeout,
            check=False,
        )
        return proc.returncode, proc.stdout or "", proc.stderr or ""
    except subprocess.TimeoutExpired:
        return 124, "", f"Command timed out after {timeout:.0f}s"
    except FileNotFoundError as exc:
        return 127, "", str(exc)
    except Exception as exc:
        return 1, "", str(exc)


def run_goldcrest(args: List[str], timeout: float = 12.0, data_dir: Optional[str] = None) -> Tuple[int, str, str]:
    """Execute goldcrest while holding an exclusive per-user D-Bus client lock."""
    lpath = lock_path(data_dir)
    flags = os.O_CREAT | os.O_RDWR | getattr(os, "O_NOFOLLOW", 0)
    fd = os.open(lpath, flags, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as lock_file:
        fcntl.flock(lock_file.fileno(), fcntl.LOCK_EX)
        try:
            return run_cmd(["goldcrest"] + args, timeout=timeout)
        finally:
            fcntl.flock(lock_file.fileno(), fcntl.LOCK_UN)


def parse_rate_bps(text: str) -> float:
    """Convert Goldcrest rate strings ('24.5 Mbit/s', '410 Kbit/s', '0 bit/s') to bps."""
    m = re.search(r"([0-9]+(?:\.[0-9]+)?)\s*(Gbit/s|Mbit/s|Kbit/s|bit/s)", text, re.I)
    if not m:
        return 0.0
    val = float(m.group(1))
    unit = m.group(2).lower()
    if unit == "gbit/s":
        return val * 1e9
    if unit == "mbit/s":
        return val * 1e6
    if unit == "kbit/s":
        return val * 1e3
    return val


def parse_bytes_val(text: str) -> int:
    """Convert Goldcrest byte strings ('1.42 GB', '320.5 MB', '12 KB', '512 bytes') to bytes."""
    m = re.search(r"([0-9]+(?:\.[0-9]+)?)\s*(GB|MB|KB|bytes|B)\b", text, re.I)
    if not m:
        return 0
    val = float(m.group(1))
    unit = m.group(2).upper()
    if unit == "GB":
        return int(val * (1024 ** 3))
    if unit == "MB":
        return int(val * (1024 ** 2))
    if unit == "KB":
        return int(val * 1024)
    return int(val)


def parse_hms_seconds(hms: str) -> int:
    parts = hms.strip().split(":")
    if len(parts) == 3 and all(p.isdigit() for p in parts):
        return int(parts[0]) * 3600 + int(parts[1]) * 60 + int(parts[2])
    return 0


def check_rc_credentials() -> bool:
    """Match Goldcrest's exact RC lookup: ~/.config/goldcrest.rc if ~/.config exists, else ~/.goldcrest.rc."""
    home = Path.home()
    cfg_dir = home / ".config"
    rc_path = (cfg_dir / "goldcrest.rc") if cfg_dir.is_dir() else (home / ".goldcrest.rc")
    if not rc_path.is_file():
        return False
    try:
        has_user = False
        has_pass = False
        for raw in rc_path.read_text(encoding="utf-8", errors="replace").splitlines():
            line = raw.strip()
            if not line or line.startswith("#"):
                continue
            if re.match(r"^air-user\s+\S+", line):
                has_user = True
            elif re.match(r"^air-password\s+\S+", line):
                has_pass = True
        return has_user and has_pass
    except OSError:
        return False


def resolve_iso(country_name: str, iso_map: Optional[Dict[str, str]] = None) -> str:
    if not country_name:
        return ""
    key = country_name.strip().lower()
    if len(key) == 2 and key.isalpha():
        return key.upper()
    if iso_map and key in iso_map:
        return iso_map[key]
    if key in COUNTRY_ISO_FALLBACK:
        return COUNTRY_ISO_FALLBACK[key]
    return country_name.strip()[:2].upper()


def load_cached_iso_map(data_dir: Optional[str]) -> Dict[str, str]:
    mapping = dict(COUNTRY_ISO_FALLBACK)
    if not data_dir:
        return mapping
    cache_file = Path(data_dir) / "catalog_cache.json"
    if not cache_file.is_file():
        return mapping
    try:
        cached = json.loads(cache_file.read_text(encoding="utf-8"))
        for c in cached.get("countries", []):
            name = str(c.get("name", "")).strip().lower()
            iso = str(c.get("iso", "")).strip().upper()
            if name and iso:
                mapping[name] = iso
    except Exception:
        pass
    return mapping


def fetch_bluetit_log_hint() -> str:
    """Query recent systemd status lines only when Bluetit is inactive or D-Bus fails."""
    _, out_stat, _ = run_cmd(
        ["systemctl", "status", "bluetit.service", "--no-pager", "-n", "6"],
        timeout=3.0,
    )
    for line in reversed(out_stat.splitlines()):
        stripped = line.strip()
        if "bluetit[" in stripped:
            return stripped.split("]:", 1)[-1].strip() if "]:" in stripped else stripped
    return ""


def inspect_systemd_bluetit() -> Tuple[bool, bool, str]:
    """Single-call `systemctl show` fast-path (avoids 3 subprocesses + journald scan on healthy polls)."""
    rc, out, _ = run_cmd(
        ["systemctl", "show", "bluetit.service", "--property=ActiveState,UnitFileState"],
        timeout=3.0,
    )
    props: Dict[str, str] = {}
    if rc == 0 and out:
        for line in out.splitlines():
            k, sep, v = line.partition("=")
            if sep:
                props[k.strip()] = v.strip()

    is_active = props.get("ActiveState") == "active"
    is_enabled = props.get("UnitFileState", "").startswith("enabled")
    hint = "" if is_active else fetch_bluetit_log_hint()
    return is_active, is_enabled, hint


def parse_stats_into(out: str, result: Dict[str, Any], iso_map: Dict[str, str]) -> None:
    lines = [strip_ts(l).strip() for l in out.splitlines() if strip_ts(l).strip()]
    for line in lines:
        if line.startswith("Connected to AirVPN server "):
            # Format: Connected to AirVPN server Name (Location, Country)
            m = re.match(r"^Connected to AirVPN server\s+([^\s(]+)\s*\((.+)\)$", line)
            if m:
                result["server_name"] = m.group(1).strip()
                loc_country = m.group(2)
                if "," in loc_country:
                    loc, country = loc_country.rsplit(",", 1)
                    result["server_location"] = loc.strip()
                    result["server_country"] = country.strip()
                else:
                    result["server_country"] = loc_country.strip()
                result["country_code"] = resolve_iso(result.get("server_country", ""), iso_map)
            else:
                result["server_name"] = line.replace("Connected to AirVPN server", "").strip()

        elif " - Load:" in line and "Users" in line:
            m_u = re.search(r"Users[:\s]+(\d+)", line)
            m_l = re.search(r"Load:\s*(\d+)%?", line)
            m_b = re.search(r"Bandwidth:\s*([^-]+?)(?:\s+-\s+Max:|$)", line)
            m_m = re.search(r"Max:\s*(.+)$", line)
            if m_u:
                result["server_users"] = int(m_u.group(1))
            if m_l:
                result["server_load"] = int(m_l.group(1))
            if m_b:
                result["server_bw"] = m_b.group(1).strip()
            if m_m:
                result["server_max_bw"] = m_m.group(1).strip()

        elif line.startswith("AirVPN user:"):
            m_usr = re.search(r"AirVPN user:\s*([^-]+?)(?:\s+-\s+Key:|$)", line)
            m_key = re.search(r"Key:\s*(.+)$", line)
            if m_usr:
                result["air_user_active"] = m_usr.group(1).strip()
            if m_key:
                result["air_key_active"] = m_key.group(1).strip()

        elif line.startswith("VPN type:"):
            m_vt = re.search(r"VPN type:\s*(.+?)(?:\s+-\s+|$)", line)
            m_ci = re.search(r"Cipher:\s*(.+?)(?:\s+-\s+|$)", line)
            if m_vt:
                result["vpn_type"] = m_vt.group(1).strip()
            if m_ci:
                result["cipher"] = m_ci.group(1).strip()

        elif line.startswith("Server IP address:"):
            m_ip = re.search(r"Server IP address:\s*([^-]+?)(?:\s+-\s+|$)", line)
            m_pt = re.search(r"Port:\s*(\d+)", line)
            m_pr = re.search(r"Protocol:\s*(\S+)", line)
            if m_ip:
                result["server_ip"] = m_ip.group(1).strip()
            if m_pt:
                result["server_port"] = m_pt.group(1).strip()
            if m_pr:
                result["server_proto"] = m_pr.group(1).strip()

        elif "Server ping:" in line:
            m_pg = re.search(r"Server ping:\s*([0-9.]+)\s*s", line)
            if m_pg:
                result["ping_ms"] = int(round(float(m_pg.group(1)) * 1000))

        elif line.startswith("Pushed DNS:"):
            dns_part = line.split("Pushed DNS:", 1)[1].strip()
            if dns_part:
                result["pushed_dns"] = dns_part

        elif line.startswith("Connection time:"):
            hms = line.split("Connection time:", 1)[1].strip()
            result["conn_time"] = hms
            result["conn_seconds"] = parse_hms_seconds(hms)

        elif line == "Connection is paused":
            result["vpn_state"] = "paused"

        elif line.startswith("Transferred data:"):
            # Transferred data: In X, Out Y
            m = re.search(r"In\s+([^,]+),\s*Out\s+(.+)$", line)
            if m:
                in_s, out_s = m.group(1).strip(), m.group(2).strip()
                result["bytes_in_str"] = in_s
                result["bytes_out_str"] = out_s
                result["bytes_in"] = parse_bytes_val(in_s)
                result["bytes_out"] = parse_bytes_val(out_s)

        elif line.startswith("Current rate:"):
            m = re.search(r"In\s+([^,]+),\s*Out\s+(.+)$", line)
            if m:
                in_s, out_s = m.group(1).strip(), m.group(2).strip()
                result["rate_in_str"] = in_s
                result["rate_out_str"] = out_s
                result["rate_in_bps"] = parse_rate_bps(in_s)
                result["rate_out_bps"] = parse_rate_bps(out_s)

        elif line.startswith("Maximum rate:"):
            m = re.search(r"In\s+([^,]+),\s*Out\s+(.+)$", line)
            if m:
                result["max_rate_in_str"] = m.group(1).strip()
                result["max_rate_out_str"] = m.group(2).strip()


def cmd_status(data_dir: Optional[str]) -> Dict[str, Any]:
    is_active, is_enabled, log_hint = inspect_systemd_bluetit()
    has_rc_creds = check_rc_credentials()

    res: Dict[str, Any] = {
        "t": int(time.time() * 1000),
        "service_active": is_active,
        "service_enabled": is_enabled,
        "daemon_state": "stopped",
        "daemon_detail": log_hint,
        "bluetit_status_raw": "",
        "vpn_state": "disconnected",
        "network_lock": "off",
        "network_lock_persistent": False,
        "network_lock_detail": "",
        "has_rc_credentials": has_rc_creds,
        "server_name": "",
        "server_location": "",
        "server_country": "",
        "country_code": "",
        "server_load": 0,
        "server_users": 0,
        "server_bw": "",
        "server_max_bw": "",
        "vpn_type": "",
        "cipher": "",
        "server_ip": "",
        "server_port": "",
        "server_proto": "",
        "conn_time": "",
        "conn_seconds": 0,
        "bytes_in": 0,
        "bytes_out": 0,
        "bytes_in_str": "0 B",
        "bytes_out_str": "0 B",
        "rate_in_bps": 0.0,
        "rate_out_bps": 0.0,
        "rate_in_str": "0 bit/s",
        "rate_out_str": "0 bit/s",
    }

    if not is_active:
        return res

    rc, out, err = run_goldcrest(["--bluetit-status"], timeout=4.5, data_dir=data_dir)
    combined = (out + "\n" + err).strip()

    if "org.airvpn.server is not available" in combined or "DBusConnectorException" in combined:
        if not log_hint:
            log_hint = fetch_bluetit_log_hint()
            res["daemon_detail"] = log_hint
        if "waiting for network gateway" in log_hint.lower():
            res["daemon_state"] = "waiting_network"
        else:
            res["daemon_state"] = "unresponsive"
        if not res["daemon_detail"]:
            res["daemon_detail"] = "D-Bus service org.airvpn.server is not available"
        return res

    res["daemon_state"] = "ready"
    iso_map = load_cached_iso_map(data_dir)

    # Goldcrest 2.0 `--bluetit-status` includes both daemon lock info and full connection stats!
    lines = [strip_ts(l).strip() for l in combined.splitlines() if strip_ts(l).strip()]
    is_paused = False
    is_connected = False
    is_connecting = False

    for line in lines:
        low = line.lower()
        if line.startswith("Connected to AirVPN server ") or line.startswith("Connected to "):
            is_connected = True
        elif line == "Connection is paused" or "connection paused" in low:
            is_paused = True
        elif line.startswith("Bluetit status:"):
            raw_st = line.split("Bluetit status:", 1)[1].strip()
            res["bluetit_status_raw"] = raw_st
            low_st = raw_st.lower()
            if "pause" in low_st:
                is_paused = True
            elif "connected" in low_st and "not connected" not in low_st:
                is_connected = True
            elif "connect" in low_st:
                is_connecting = True
        elif "bluetit is connected to vpn" in low:
            is_connected = True
        elif "persistent network filter and lock" in low and "enabled" in low:
            res["network_lock"] = "persistent"
            res["network_lock_persistent"] = True
            res["network_lock_detail"] = line
        elif "network filter and lock" in low:
            res["network_lock_detail"] = line
            if "enabled" in low:
                res["network_lock"] = "on"
            elif "disabled" in low:
                res["network_lock"] = "off"

    if is_paused:
        res["vpn_state"] = "paused"
    elif is_connected:
        res["vpn_state"] = "connected"
    elif is_connecting:
        res["vpn_state"] = "connecting"
    else:
        res["vpn_state"] = "disconnected"

    if res["vpn_state"] in ("connected", "paused"):
        parse_stats_into(combined, res, iso_map)
        # Supplement WireGuard's periodic stats with live kernel tun0 counters
        tun = sample_tun_stats(data_dir)
        if tun is not None:
            if res["rate_in_bps"] <= 0 and tun["rate_in_bps"] > 0:
                res["rate_in_bps"] = tun["rate_in_bps"]
            if res["rate_out_bps"] <= 0 and tun["rate_out_bps"] > 0:
                res["rate_out_bps"] = tun["rate_out_bps"]
            if tun["rx_bytes"] > res["bytes_in"]:
                res["bytes_in"] = tun["rx_bytes"]
                res["bytes_in_str"] = format_bytes_human(tun["rx_bytes"])
            if tun["tx_bytes"] > res["bytes_out"]:
                res["bytes_out"] = tun["tx_bytes"]
                res["bytes_out_str"] = format_bytes_human(tun["tx_bytes"])
    else:
        try:
            net_sample_path(data_dir).unlink(missing_ok=True)
        except OSError:
            pass

    return res


def extract_table_spans(dash_line: str) -> List[Tuple[int, int]]:
    return [(m.start(), m.end()) for m in re.finditer(r"-+", dash_line)]


def slice_columns(line: str, spans: List[Tuple[int, int]]) -> List[str]:
    cols: List[str] = []
    n = len(spans)
    for i, (start, end) in enumerate(spans):
        # Extend the final column to EOL; for middle columns slice up to next column start
        col_end = len(line) if i == n - 1 else spans[i + 1][0]
        if start >= len(line):
            cols.append("")
        else:
            cols.append(line[start:min(len(line), col_end)].strip())
    return cols


def parse_country_table(raw: str) -> List[Dict[str, Any]]:
    lines = [strip_ts(l) for l in raw.splitlines()]
    countries: List[Dict[str, Any]] = []
    in_rows = False

    # Right-anchored pattern immune to multi-word country names AND wide bandwidth columns
    # e.g.: CA  Canada  38  7368  95.03 Gbit/s  148.00 Gbit/s  64%
    row_re = re.compile(
        r"^([A-Z0-9]{2,3})\s+(.+?)\s+(\d+)\s+(\d+)\s+([0-9.]+\s+\S+)\s+([0-9.]+\s+\S+)\s+(\d+)%?\s*$"
    )
    alt_re = re.compile(
        r"^([A-Z0-9]{2,3})\s+(.+?)\s+(\d+)\s+(\d+)\s+(\d+)%?\s+([0-9.]+\s+\S+)\s+([0-9.]+\s+\S+)\s*$"
    )

    for line in lines:
        s = line.strip()
        if not s:
            if in_rows and countries:
                break
            continue
        if re.match(r"^-{2,}(\s+-{2,})+$", s):
            in_rows = True
            continue
        if not in_rows:
            continue
        if s.startswith("**") or s.startswith("Open Source Project") or s.startswith("ERROR:"):
            break

        m = row_re.match(s)
        if m:
            iso, name, srv_s, usr_s, bw_s, max_bw_s, load_s = m.groups()
        else:
            m2 = alt_re.match(s)
            if not m2:
                continue
            iso, name, srv_s, usr_s, load_s, bw_s, max_bw_s = m2.groups()

        countries.append({
            "iso": iso.upper(),
            "name": name.strip() or iso.upper(),
            "servers": int(srv_s),
            "users": int(usr_s),
            "load": int(load_s),
            "bw": bw_s.strip(),
            "bw_bps": parse_rate_bps(bw_s),
            "max_bw": max_bw_s.strip(),
        })

    return countries


def parse_server_metric_table(raw: str) -> Tuple[str, List[Dict[str, str]]]:
    """
    Goldcrest 2.0 `--air-list --air-server` prints 4 columns:
      Name | Country | Location | <SortedMetric>
    Slice using the `----` underline spans so multi-word Country & Location stay intact.
    """
    lines = [strip_ts(l) for l in raw.splitlines()]
    spans: List[Tuple[int, int]] = []
    headers: List[str] = []
    rows: List[Dict[str, str]] = []
    in_rows = False

    for idx, line in enumerate(lines):
        s = line.strip()
        if not s:
            if in_rows and rows:
                break
            continue
        if re.match(r"^-{2,}(\s+-{2,})+$", s):
            spans = extract_table_spans(line)
            if idx > 0:
                headers = [h.lower() for h in slice_columns(lines[idx - 1], spans)]
            in_rows = True
            continue
        if not in_rows:
            continue
        if s.startswith("**") or s.startswith("Open Source Project") or s.startswith("ERROR:"):
            break

        if spans and len(spans) >= 4:
            cols = slice_columns(line, spans)
            row_map = {headers[i]: cols[i] for i in range(min(len(headers), len(cols)))}
            if row_map.get("name"):
                rows.append(row_map)

    metric_col = headers[-1] if len(headers) >= 4 else ""
    return metric_col, rows


def cmd_catalog(data_dir: Optional[str]) -> Dict[str, Any]:
    cache_path = Path(data_dir) / "catalog_cache.json" if data_dir else None

    rc_c, out_c, err_c = run_goldcrest(["--air-list", "--air-country", "all"], timeout=15.0, data_dir=data_dir)
    countries = parse_country_table(out_c + "\n" + err_c) if (rc_c == 0 or out_c) else []

    iso_map = dict(COUNTRY_ISO_FALLBACK)
    for c in countries:
        iso_map[c["name"].lower()] = c["iso"]

    # Fetch each metric view from Bluetit's local manifest cache and merge by server name
    by_name: Dict[str, Dict[str, Any]] = {}
    ordered_names: List[str] = []
    last_err_raw = ""

    for sort_key in ("score", "load", "users", "bandwidth", "maxbandwidth"):
        rc_s, out_s, err_s = run_goldcrest(
            ["--air-list", "--air-server", "earth", "--air-sort", sort_key],
            timeout=15.0,
            data_dir=data_dir,
        )
        if not (rc_s == 0 or out_s):
            last_err_raw = err_s or out_s
            continue
        _, rows = parse_server_metric_table(out_s + "\n" + err_s)
        for r in rows:
            name = r.get("name", "").strip()
            if not name:
                continue
            entry = by_name.get(name)
            if entry is None:
                country = r.get("country", "").strip()
                entry = {
                    "name": name,
                    "country": country,
                    "iso": resolve_iso(country, iso_map),
                    "location": r.get("location", "").strip(),
                    "score": 99999,
                    "load": 0,
                    "users": 0,
                    "bw": "0 bit/s",
                    "bw_bps": 0.0,
                    "max_bw": "",
                }
                by_name[name] = entry
                ordered_names.append(name)

            if "score" in r:
                entry["score"] = int(re.sub(r"\D", "", r["score"]) or "99999")
            if "load" in r:
                entry["load"] = int(re.sub(r"\D", "", r["load"]) or "0")
            if "users" in r:
                entry["users"] = int(re.sub(r"\D", "", r["users"]) or "0")
            if "bandwidth" in r:
                entry["bw"] = r["bandwidth"].strip()
                entry["bw_bps"] = parse_rate_bps(entry["bw"])
            if "max bandwidth" in r:
                entry["max_bw"] = r["max bandwidth"].strip()

    servers = [by_name[n] for n in ordered_names]

    if servers or countries:
        payload = {
            "ok": True,
            "updated_at": int(time.time()),
            "cached": False,
            "countries": countries,
            "servers": servers,
        }
        if cache_path:
            try:
                cache_path.parent.mkdir(parents=True, exist_ok=True)
                cache_path.write_text(json.dumps(payload), encoding="utf-8")
            except OSError:
                pass
        return payload

    if cache_path and cache_path.is_file():
        try:
            cached = json.loads(cache_path.read_text(encoding="utf-8"))
            cached["cached"] = True
            cached["ok"] = True
            return cached
        except Exception:
            pass

    raw_msg = last_err_raw or err_c or out_c
    err_msg = strip_ts(raw_msg.strip().splitlines()[-1]) if raw_msg else "Bluetit manifest unavailable"
    return {
        "ok": False,
        "error": err_msg,
        "updated_at": 0,
        "cached": False,
        "countries": [],
        "servers": [],
    }


def read_and_remove_creds(creds_file: Optional[str]) -> Dict[str, str]:
    if not creds_file:
        return {}
    p = Path(creds_file)
    if not p.is_file():
        return {}
    try:
        raw = p.read_text(encoding="utf-8")
        data = json.loads(raw)
        return data if isinstance(data, dict) else {}
    except Exception:
        return {}
    finally:
        try:
            p.unlink(missing_ok=True)
        except OSError:
            pass


def extract_error_line(stdout: str, stderr: str, fallback: str) -> str:
    combined = [strip_ts(l).strip() for l in (stdout + "\n" + stderr).splitlines() if strip_ts(l).strip()]
    for line in reversed(combined):
        if "error" in line.lower() or "cannot" in line.lower() or "denied" in line.lower() or "failed" in line.lower():
            return line
    return combined[-1] if combined else fallback


def cmd_connect(args: argparse.Namespace) -> Dict[str, Any]:
    creds = read_and_remove_creds(args.creds_file)
    user = str(creds.get("user", "")).strip()
    password = str(creds.get("password", "")).strip()
    key = str(creds.get("key", "")).strip()

    has_rc = check_rc_credentials()
    if (not user or not password) and not has_rc:
        return {
            "ok": False,
            "error": "Missing AirVPN credentials. Enter username & password in Plugin Settings or ~/.config/goldcrest.rc.",
            "missing_creds": True,
        }

    # Disconnect any active/paused session first and wait until Bluetit finishes teardown.
    def bluetit_has_session(text: str) -> bool:
        return (
            "Connected to AirVPN server " in text
            or "Connected to " in text
            or "Connection is paused" in text
            or "is connected to VPN" in text
        )

    data_dir = args.data_dir or None
    st_rc, st_out, st_err = run_goldcrest(["--bluetit-status"], timeout=4.5, data_dir=data_dir)
    if st_rc == 0 and bluetit_has_session(st_out + "\n" + st_err):
        run_goldcrest(["--disconnect"], timeout=12.0, data_dir=data_dir)
        for _ in range(12):
            time.sleep(0.5)
            chk_rc, chk_out, chk_err = run_goldcrest(["--bluetit-status"], timeout=4.0, data_dir=data_dir)
            if chk_rc == 0 and not bluetit_has_session(chk_out + "\n" + chk_err):
                break

    gc_args = ["--air-connect", "--async"]
    if args.mode == "server" and args.target:
        gc_args += ["--air-server", args.target]
    elif args.mode == "country" and args.target:
        gc_args += ["--air-country", args.target]

    if args.vpn_type in ("wireguard", "openvpn"):
        gc_args += ["--air-vpn-type", args.vpn_type]

    if args.network_lock in ("on", "off"):
        gc_args += ["--network-lock", args.network_lock]
    elif args.network_lock == "noprivate":
        gc_args += ["--network-lock", "on", "--allow-private-network", "no"]

    if user and password:
        gc_args += ["--air-user", user, "--air-password", password]
    if key:
        gc_args += ["--air-key", key]

    rc, out, err = run_goldcrest(gc_args, timeout=20.0, data_dir=data_dir)
    combined_low = (out + "\n" + err).lower()
    if rc != 0 or "error:" in combined_low:
        return {
            "ok": False,
            "error": extract_error_line(out, err, "Failed to initiate AirVPN connection"),
        }

    return {
        "ok": True,
        "mode": args.mode,
        "target": args.target or "Quick Connect",
    }


def cmd_simple_goldcrest(
    flag: str,
    label: str,
    extra: Optional[List[str]] = None,
    data_dir: Optional[str] = None,
) -> Dict[str, Any]:
    gc_args = [flag] + (extra or [])
    rc, out, err = run_goldcrest(gc_args, timeout=15.0, data_dir=data_dir)
    combined_low = (out + "\n" + err).lower()
    if rc != 0 or "error:" in combined_low:
        return {
            "ok": False,
            "error": extract_error_line(out, err, f"{label} failed"),
        }
    return {"ok": True}


def cmd_service(action: str, data_dir: Optional[str] = None) -> Dict[str, Any]:
    if action not in ("restart", "start", "stop"):
        return {"ok": False, "error": f"Unsupported service action: {action}"}
    rc, out, err = run_cmd(["pkexec", "systemctl", action, "bluetit.service"], timeout=95.0)
    if rc != 0:
        return {
            "ok": False,
            "error": extract_error_line(out, err, f"systemctl {action} bluetit.service failed (exit {rc})"),
        }
    # Give Bluetit a brief moment to initialize D-Bus after start/restart.
    if action in ("restart", "start"):
        for _ in range(8):
            time.sleep(0.5)
            chk_rc, chk_out, chk_err = run_goldcrest(["--bluetit-status"], timeout=2.5, data_dir=data_dir)
            if chk_rc == 0 and "org.airvpn.server is not available" not in (chk_out + chk_err):
                break
    return {"ok": True, "action": action}


def main() -> int:
    parser = argparse.ArgumentParser(description="AirVPN Bluetit controller for Noctalia")
    parser.add_argument("--data-dir", default="", help="Plugin data directory for caching")
    sub = parser.add_subparsers(dest="subcmd", required=True)

    sub.add_parser("status")
    sub.add_parser("catalog")

    p_conn = sub.add_parser("connect")
    p_conn.add_argument("--mode", choices=["quick", "server", "country"], default="quick")
    p_conn.add_argument("--target", default="")
    p_conn.add_argument("--vpn-type", default="wireguard")
    p_conn.add_argument("--network-lock", default="default")
    p_conn.add_argument("--creds-file", default="")

    sub.add_parser("disconnect")
    sub.add_parser("pause")
    sub.add_parser("resume")
    sub.add_parser("reconnect")
    sub.add_parser("recover")

    p_nl = sub.add_parser("netlock")
    p_nl.add_argument("mode", choices=["on", "noprivate", "off"])

    p_svc = sub.add_parser("service")
    p_svc.add_argument("action", choices=["restart", "start", "stop"])

    args = parser.parse_args()
    data_dir = args.data_dir or None

    if args.subcmd == "status":
        out = cmd_status(data_dir)
    elif args.subcmd == "catalog":
        out = cmd_catalog(data_dir)
    elif args.subcmd == "connect":
        out = cmd_connect(args)
    elif args.subcmd == "disconnect":
        out = cmd_simple_goldcrest("--disconnect", "Disconnect", data_dir=data_dir)
    elif args.subcmd == "pause":
        out = cmd_simple_goldcrest("--pause", "Pause", data_dir=data_dir)
    elif args.subcmd == "resume":
        out = cmd_simple_goldcrest("--resume", "Resume", data_dir=data_dir)
    elif args.subcmd == "reconnect":
        out = cmd_simple_goldcrest("--reconnect", "Reconnect", data_dir=data_dir)
    elif args.subcmd == "recover":
        out = cmd_simple_goldcrest("--recover-network", "Network recovery", data_dir=data_dir)
    elif args.subcmd == "netlock":
        out = cmd_simple_goldcrest("--network-lock", "Network Lock", [args.mode], data_dir=data_dir)
    elif args.subcmd == "service":
        out = cmd_service(args.action, data_dir=data_dir)
    else:
        out = {"ok": False, "error": f"Unknown command {args.subcmd}"}

    sys.stdout.write(json.dumps(out, separators=(",", ":")) + "\n")
    sys.stdout.flush()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
