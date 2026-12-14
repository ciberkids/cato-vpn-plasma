# cato-vpn-plasma

A KDE Plasma 6 system-tray widget for the **Cato Networks Linux client** (`cato-sdp` 5.x),
the CLI-only client that ships without a tray icon. It also makes Cato start **on demand**
instead of at boot.

Unofficial: not made by, or affiliated with, Cato Networks.

<table>
<tr><th>Connected</th><th>Disconnected</th></tr>
<tr>
<td valign="top"><img src="docs/screenshots/connected.png" width="380" alt="Widget popup while connected: tunnel mode, connected since, duration, tunnel IP, PoP, DNS, traffic, latency, service, account, client"></td>
<td valign="top"><img src="docs/screenshots/disconnected.png" width="376" alt="Widget popup while disconnected: Cato is not running, service stopped"></td>
</tr>
</table>

<sub>Account, tunnel IP, PoP and DNS values are blurred in the screenshots.</sub>

- **Left click** opens a popup with the details:
  - connected since, duration
  - tunnel IP and device, PoP and its address
  - DNS servers, traffic, latency
  - account, user-identity reporting, client version
  - an optional office-network hint
- **Right click** shows Connect / Disconnect / Cancel connecting / Open sign-in page / Refresh status /
  Disconnect and hide.
- **Sign-in prompts**: when the session expires and Cato waits for a browser sign-in, the popup
  and the menu offer **Open sign-in page**, and a notification with a **Sign in** button appears.
- **Notifications** for connected, disconnected and *dropped* (sleep, network change).
- An **app-menu entry** "Cato VPN" and the hotkey **Meta+Alt+V** open the popup. They also bring
  the widget back if you hid it.
- The shield icon shows the state: green = connected, yellow = connecting, red = down.

Tested with Cato client 5.8.1 on Fedora 45 (Plasma 6.8, Wayland).

## How it works

| Piece | Role |
|---|---|
| `package/io.github.ciberkids.catovpn/` | The Plasma widget (QML). |
| `bin/cato-vpnctl` | Helper used by the widget, also handy in a terminal: `status` (JSON), `connect`, `disconnect`, `signin`, `office-hint`. |
| `bin/cato-vpn-show` | Opens the widget popup through kglobalaccel. The app-menu entry runs it. |
| `install.sh --system` | Writes copies of Cato's `cato-client` / `cato-dem` units **without `[Install]`**, plus a polkit rule that lets *your* user start and stop just those two units without a password. |

**Connect** starts `cato-client.service` and then `cato-dem.service`, waits for the daemon and
runs `cato-sdp start --use-systemd-resolv --reconn 30`. **Disconnect** runs `cato-sdp stop` (which
restores DNS) and stops both units. Because the unit copies have no `[Install]` section, Cato
never starts at boot. That holds even under an organisation's *Connect-On-Boot* policy, because
that policy only acts once the daemon runs. Cato's package re-runs `systemctl enable` on upgrades,
and with no `[Install]` section that does nothing.

Some details of the client the widget works around:

- **The daemon unit is no indicator.** It stays active while the VPN is down, so the widget asks
  the daemon instead.
- **`cato-sdp status` hangs while the daemon is stopped.** The unit is checked first, and every
  call has a timeout.
- **Each `cato-sdp` call adds about 2 KB to `~/.cato/cato-sdp.log`.** The widget polls a cheap
  shell probe every 3 s (unit state, tun devices and routes, default route). It runs
  `cato-vpnctl status` only when something changes, every 10 s while the daemon runs but is not
  connected, every 5 s while the popup is open, and otherwise every 90 s.
- **Right after the unit starts, every `cato-sdp` call fails at once** ("Failed to connect to Cato
  client daemon": the daemon's IPC FIFO is not there yet). Connect waits until the daemon answers
  before it runs `cato-sdp start`.
- **Only an attached `cato-sdp start` opens the browser for sign-in.** The daemon hands the
  sign-in URL to the next client that talks to it, once; `status` only prints and logs it. If the
  daemon begins a sign-in by itself (expired session), a later `cato-sdp start` just says
  "Authentication is already in progress" and opens nothing. `cato-vpnctl` therefore treats a
  sign-in as pending when the newest URL in `~/.cato/cato-sdp.log` belongs to the current daemon
  run and the daemon listens on its `127.0.0.1` redirect port. It opens that URL itself (only
  `https://*.catonetworks.com` pages that redirect to `127.0.0.1`).
- **In office mode the client reports only "Connected to CATO VPN via office".** There is no
  tunnel, IP, PoP or duration, so the popup shows "first seen" instead.

## Install

Requirements:
- the Cato Networks Linux client (`cato-sdp`)
- Plasma 6
- Python 3
- `kpackagetool6`, `busctl`, `notify-send`

```sh
git clone https://github.com/ciberkids/cato-vpn-plasma
cd cato-vpn-plasma
./install.sh --system            # on-demand services + polkit rule (asks for sudo)
./install.sh --restart-plasma    # helpers, menu entry, widget; restarts plasmashell once
```

To review the system files before writing them, use `DESTDIR=/tmp/catovpn ./install.sh --system`.
That writes everything under `/tmp/catovpn` and runs no `sudo` or `systemctl`.

If the widget does not appear in the tray, right-click the tray arrow → **Configure System Tray →
Entries** and set *Cato VPN* to "Always shown".

### Widget from the KDE Store

The widget alone, from Plasma's **Get New Widgets**, cannot work: it needs `cato-vpnctl` in
`~/.local/bin` and the Cato client. Until both are there it shows **Setup needed** with a link
here. Run `./install.sh` (and optionally `--system`) as above; it keeps the installed widget.

To build the `.plasmoid` file that the store gets: `./build-plasmoid.sh` (writes `dist/`).

### Office hint (optional)

Cato decides whether you are in an office only after it is running. To get a hint while the VPN
is off:
1. Copy `examples/office.conf.example` to `~/.config/cato-vpn-plasma/office.conf`.
2. Fill in your office's DHCP search domain and/or its gateway IP + MAC.

The popup then shows "Office network detected — Connect will likely use office mode". Without the
file, the Network row is hidden.

## Update / uninstall

```sh
git pull && ./install.sh --restart-plasma   # upgrade; new QML loads only after a Plasma restart
```

Version 1.3 renamed the widget id from `org.local.catovpn` to `io.github.ciberkids.catovpn`.
`install.sh` moves the tray entry to the new id and removes the old widget and menu entry.

```sh
./uninstall.sh             # user part (keeps office.conf)
./uninstall.sh --system    # removes the unit copies and the polkit rule
```

## Troubleshooting

- **The widget stays on "Connecting…" and nothing opens in the browser.** The sign-in session
  expired and the daemon is waiting for a browser sign-in. Use **Open sign-in page** (popup or
  right-click), or run `cato-vpnctl signin`.
- **The tunnel comes up and drops right away, and the log says "Failed to DNS" / "Failed to read
  /etc/systemd/resolved.conf".** Your distro ships only `/usr/lib/systemd/resolved.conf`.
  `install.sh --system` copies it to `/etc`, which is what `--use-systemd-resolv` needs.
- **Your account requires a device certificate** (the daemon log says `CERT_NEEDED`). Convert your
  certificate and key to a `.p12` **with a non-empty passphrase**, then run
  `cato-sdp import-cert file.p12`. It reads the passphrase from a terminal only.
- **To debug the widget without a window**, run
  `QT_QPA_PLATFORM=offscreen timeout 20 plasmawindowed io.github.ciberkids.catovpn`. State changes are logged
  with `console.warn` (`journalctl --user | grep catovpn`); `console.log` is hidden on Fedora.
- **`kpackagetool6 -u` makes Plasma re-create the widget under a *new applet ID*, but from its
  cached *old* QML.** New code runs only after a plasmashell restart. Each re-creation also leaves
  a stale `activate widget <old id>` shortcut entry. `install.sh` removes stale entries and
  reminds you to restart (or does it, with `--restart-plasma`).

## License

GPL-2.0-or-later, see [LICENSE](LICENSE). Not affiliated with Cato Networks.
