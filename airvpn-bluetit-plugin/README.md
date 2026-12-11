# AirVPN Bluetit (`SoM/airvpn-bluetit`, `v1.1.0`, Plugin API 60)

A native Noctalia v5.7 (`plugin_api = 60`) plugin for controlling **AirVPN Suite (Bluetit + Goldcrest)**: monitor live tunnel throughput and server ping, pick AirVPN servers or countries, pin favorites, toggle standalone Network Lock, and restart `bluetit.service` directly from Noctalia.

## Features

- **Native Noctalia Aesthetic & Lint-Clean Architecture**:
  - Uses Noctalia's built-in spacing (`4 / 8 / 12 / 16`), typography scale (`11 / 13 / 14 / 16`), dynamic `[shell] corner_radius_scale`, `surface_container` card hierarchy, and full `translations/en.json` i18n keys (`noctalia plugins lint` passes with `0 errors, 0 warnings`).
- **Four Integrated Shell Surfaces**:
  - **Bar Widget (`SoM/airvpn-bluetit:bar`)**: Horizontal/vertical-aware status bar readout showing semantic shield icons, active server + ISO country code, live compact download/upload rates, structured two-column hover tooltips, left-click panel toggle, and middle-click quick VPN toggle.
  - **Control Panel (`SoM/airvpn-bluetit:panel`)**: Hero telemetry card with dual-series download/upload throughput graph, WireGuard/OpenVPN protocol switcher, Quick Connect, Pause/Resume, Reconnect, Disconnect, standalone Network Lock controls, and searchable/sortable **Servers**, **Countries**, **Favorites**, and **Daemon** tabs.
  - **Control Center Shortcut (`SoM/airvpn-bluetit:shortcut`)**: Quick tile illuminating with the active server & country code when connected.
  - **Desktop Widget (`SoM/airvpn-bluetit:desktop`)**: Adaptive aspect-ratio desktop tile with live status, throughput graph, and one-click pinned favorites.
- **Smart 3-Tier Bluetit Daemon Diagnostics & Service Restart**:
  - Distinguishes between **Daemon Ready** (D-Bus `org.airvpn.server` online), **Waiting for Network Gateway** (`bluetit.service` started before Wi-Fi at boot and hasn't opened D-Bus yet), and **Service Stopped**, offering one-click `pkexec systemctl restart bluetit.service` recovery.
- **Flexible Credential Handling**:
  - Supports Noctalia's encrypted secret store (`secret = true` on `air_password` in Plugin Settings) and automatically falls back to `~/.config/goldcrest.rc` when left empty.

## Requirements

- **AirVPN Suite 2.0+** (`bluetit` daemon + `goldcrest` CLI)
- Your user must belong to the `airvpn` group (required by `/etc/dbus-1/system.d/org.airvpn.client.conf` so `goldcrest` can talk to `org.airvpn.server` without `sudo`).
- `python3`, `systemctl`, and `pkexec` (Polkit agent for graphical authentication when restarting `bluetit.service`).

### Optional: Passwordless `bluetit.service` Restart via Polkit

By default, clicking **Restart Bluetit** prompts your Wayland Polkit authentication agent via `pkexec`. If you want members of the `airvpn` group to be able to start/stop/restart `bluetit.service` without entering a password each time, you can create `/etc/polkit-1/rules.d/50-airvpn-bluetit.rules` as root:

```javascript
polkit.addRule(function(action, subject) {
    if (action.id == "org.freedesktop.systemd1.manage-units" &&
        action.lookup("unit") == "bluetit.service" &&
        subject.isInGroup("airvpn")) {
        return polkit.Result.YES;
    }
});
```

## Noctalia CLI / Keybind IPC Commands

You can automate VPN actions from compositor keybinds or the `fish` shell using `noctalia msg plugin`:

```fish
# Toggle VPN (disconnects if active, Quick Connects if disconnected)
noctalia msg plugin SoM/airvpn-bluetit:service all toggle

# Quick Connect to best automatic AirVPN server
noctalia msg plugin SoM/airvpn-bluetit:service all quick-connect

# Connect to a specific AirVPN server or country ISO code
noctalia msg plugin SoM/airvpn-bluetit:service all connect-server Acamar
noctalia msg plugin SoM/airvpn-bluetit:service all connect-country NL

# Disconnect, pause, resume, or reconnect active session
noctalia msg plugin SoM/airvpn-bluetit:service all disconnect
noctalia msg plugin SoM/airvpn-bluetit:service all pause
noctalia msg plugin SoM/airvpn-bluetit:service all resume
noctalia msg plugin SoM/airvpn-bluetit:service all reconnect

# Restart bluetit.service
noctalia msg plugin SoM/airvpn-bluetit:service all restart-service
```
