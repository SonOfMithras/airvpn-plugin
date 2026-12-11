# AirVPN Bluetit — Noctalia Goldcrest Plugin

A native [Noctalia v5.7](https://github.com/noctalia-shell/noctalia) plugin (`plugin_api = 60`) for controlling **AirVPN Suite (Bluetit + Goldcrest)** from within the desktop environment. Monitor live tunnel throughput and server ping, pick AirVPN servers or countries, pin favorites, toggle standalone Network Lock, and manage `bluetit.service` — all without leaving Noctalia.

<!-- PROJECT LOGO -->
<!-- ABOUT THE PROJECT -->

## Features

### Four Integrated Shell Surfaces

| Surface | Description |
|---|---|
| **Bar Widget** (`SoM/airvpn-bluetit:bar`) | Horizontal / vertical-aware status readout showing a shield icon, active server + ISO country code, live download/upload rates, structured two-column hover tooltips, left-click to open the control panel, and middle-click for quick toggle. |
| **Control Panel** (`SoM/airvpn-bluetit:panel`) | Hero telemetry card with dual-series throughput graph, WireGuard / OpenVPN protocol switcher, Quick Connect / Pause / Resume / Reconnect / Disconnect buttons, standalone Network Lock controls, and searchable/sortable Servers, Countries, Favorites, and Daemon tabs. |
| **Control Center Shortcut** (`SoM/airvpn-bluetit:shortcut`) | Quick tile that illuminates with the active server & country code when connected. |
| **Desktop Widget** (`SoM/airvpn-bluetit:desktop`) | Adaptive aspect-ratio desktop tile showing live status, a throughput graph, and one-click pinned favorites. |

### Other Highlights

- **Smart 3-Tier Daemon Diagnostics**: Distinguishes between *Daemon Ready*, *Waiting for Network Gateway*, and *Service Stopped* — offering one-click `pkexec systemctl restart bluetit.service` recovery.
- **Flexible Credential Handling**: Stores passwords in Noctalia's encrypted secret store (falls back to `~/.config/goldcrest.rc` when left empty).
- **i18n-Ready**: All UI strings use translation keys (`translations/en.json`). Passes `noctalia plugins lint` with 0 errors and 0 warnings.

<!-- REQUIREMENTS -->

## Requirements

| Requirement | Purpose |
|---|---|
| **AirVPN Suite ≥ 2.0** | `bluetit` daemon + `goldcrest` CLI must be installed |
| **`airvpn` group membership** | Required so `goldcrest` can talk to D-Bus (`org.airvpn.server`) without `sudo` |
| `python3`, `systemctl`, `pkexec` | Used by the plugin for daemon control and Polkit-authenticated restarts |

### Optional: Passwordless Service Restart via Polkit

By default, clicking **Restart Bluetit** prompts a Wayland Polkit auth agent. To skip the password prompt for members of the `airvpn` group, create `/etc/polkit-1/rules.d/50-airvpn-bluetit.rules`:

```javascript
polkit.addRule(function(action, subject) {
    if (action.id == "org.freedesktop.systemd1.manage-units" &&
        action.lookup("unit") == "bluetit.service" &&
        subject.isInGroup("airvpn")) {
        return polkit.Result.YES;
    }
});
```

<!-- INSTALLATION -->

## Installation

### From Noctalia Plugin Catalog (recommended)

1. Open **Noctalia → Plugins**
2. Search for **AirVPN Bluetit** (`SoM/airvpn-bluetit`)
3. Click **Install**

### Manual Install

1. Clone this repository:
   ```bash
   git clone https://github.com/SonOfMithras/airvpn-plugin.git ~/.config/noctalia/plugins/SoM/airvpn-bluetit
   ```
2. Restart Noctalia or run `noctalia plugins reload`.

### Configuration

Open the plugin settings in Noctalia to configure:

- **AirVPN credentials** (`air_user`, `air_password`, `air_key`) — stored encrypted
- **Default VPN type** — WireGuard (fastest) or OpenVPN
- **Network Lock default** — on, off, noprivate, or inherit AirVPN profile
- **Poll interval** — how often telemetry is refreshed (1000–30 000 ms)
- **Notification events** — toggle desktop notifications for connect/disconnect

<!-- USAGE -->

## Usage: Keybind & CLI IPC Commands

Automate actions from compositor keybinds or the shell via `noctalia msg plugin`:

```fish
# Toggle VPN (disconnect if active, quick-connect if disconnected)
noctalia msg plugin SoM/airvpn-bluetit:service all toggle

# Quick connect to the best automatic AirVPN server
noctalia msg plugin SoM/airvpn-bluetit:service all quick-connect

# Connect to a specific server or country ISO code
noctalia msg plugin SoM/airvpn-bluetit:service all connect-server Acamar
noctalia msg plugin SoM/airvpn-bluetit:service all connect-country NL

# Disconnect, pause, resume, reconnect
noctalia msg plugin SoM/airvpn-bluetit:service all disconnect
noctalia msg plugin SoM/airvpn-bluetit:service all pause
noctalia msg plugin SoM/airvpn-bluetit:service all resume
noctalia msg plugin SoM/airvpn-bluetit:service all reconnect

# Restart the bluetit daemon
noctalia msg plugin SoM/airvpn-bluetit:service all restart-service
```

<!-- METADATA -->

## Plugin Metadata

| Field | Value |
|---|---|
| **Plugin ID** | `SoM/airvpn-bluetit` |
| **Version** | 1.1.0 |
| **Author** | SoM |
| **License** | MIT |
| **Plugin API** | 60 (Noctalia v5.7) |
| **Tags** | vpn, airvpn, bluetit, wireguard, openvpn, network, security |
| **Dependencies** | goldcrest, bluetit, python3, systemctl, pkexec |

<!-- LICENSE -->

## License

This project is licensed under the [MIT License](LICENSE).
