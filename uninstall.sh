#!/bin/sh
# cato-vpn-plasma uninstaller.
#
#   ./uninstall.sh            remove helpers, app-menu entry and the Plasma widget
#                             (keeps ~/.config/cato-vpn-plasma/office.conf)
#   ./uninstall.sh --system   remove the on-demand service copies and the polkit rule (sudo).
#                             Cato's own units are then active again but NOT enabled; to restore
#                             start at boot: sudo systemctl enable cato-client cato-dem
set -eu

PLUGIN=io.github.ciberkids.catovpn
LEGACY=org.local.catovpn            # the widget id before 1.3
BINDIR=${BINDIR:-$HOME/.local/bin}
APPDIR=${XDG_DATA_HOME:-$HOME/.local/share}/applications
say() { printf '==> %s\n' "$*"; }

if [ "${1:-}" = "--system" ]; then
    for f in /etc/systemd/system/cato-client.service /etc/systemd/system/cato-dem.service \
             /etc/polkit-1/rules.d/50-cato-vpn-plasma.rules; do
        if [ -e "$f" ]; then sudo rm -f "$f"; say "removed $f"; fi
    done
    sudo systemctl daemon-reload
    say "left /etc/systemd/resolved.conf in place (harmless default copy)"
    exit 0
fi

rm -f "$BINDIR/cato-vpnctl" "$BINDIR/cato-vpn-show" "$APPDIR/$PLUGIN.desktop" "$APPDIR/$LEGACY.desktop"
say "removed helpers and app-menu entry"
for p in "$PLUGIN" "$LEGACY"; do
    if command -v kpackagetool6 >/dev/null 2>&1 && kpackagetool6 -t Plasma/Applet -s "$p" >/dev/null 2>&1; then
        kpackagetool6 -t Plasma/Applet -r "$p" >/dev/null && say "removed the Plasma widget $p"
    fi
done
command -v kbuildsycoca6 >/dev/null 2>&1 && kbuildsycoca6 >/dev/null 2>&1 || true
