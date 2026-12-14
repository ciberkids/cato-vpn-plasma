#!/bin/sh
# cato-vpn-plasma installer.
#
#   ./install.sh              user part: helpers, app-menu entry, Plasma widget (no root)
#   ./install.sh --system     system part, via sudo: on-demand Cato services + polkit rule
#                             (+ /etc/systemd/resolved.conf if your distro does not ship one)
#
# Options:
#   --no-plasma      user part without touching Plasma (no widget install, no tray changes)
#   --restart-plasma restart plasmashell at the end (needed once so the tray shows a new widget)
#   DESTDIR=/tmp/x ./install.sh --system   write the system files under DESTDIR only (no sudo,
#                                          no systemctl); handy to review or diff them first
set -eu

here=$(cd "$(dirname "$0")" && pwd)
PLUGIN=io.github.ciberkids.catovpn
LEGACY=org.local.catovpn            # the widget id before 1.3; install.sh migrates from it
BINDIR=${BINDIR:-$HOME/.local/bin}
APPDIR=${XDG_DATA_HOME:-$HOME/.local/share}/applications
CONFDIR=${XDG_CONFIG_HOME:-$HOME/.config}/cato-vpn-plasma
SHORTCUTS=${XDG_CONFIG_HOME:-$HOME/.config}/kglobalshortcutsrc

system=0 plasma=1 restart=0
for a in "$@"; do
    case "$a" in
        --system) system=1 ;;
        --no-plasma) plasma=0 ;;
        --restart-plasma) restart=1 ;;
        -h|--help) sed -n '2,14p' "$0"; exit 0 ;;
        *) echo "unknown option: $a" >&2; exit 2 ;;
    esac
done

say() { printf '==> %s\n' "$*"; }
warn() { printf 'warning: %s\n' "$*" >&2; }

# ----------------------------------------------------------------- system part
install_system() {
    dest=${DESTDIR:-}
    vendor=/usr/lib/systemd/system
    [ -f "$vendor/cato-client.service" ] || { echo "Cato client not installed ($vendor/cato-client.service missing)" >&2; exit 1; }
    if [ -n "$dest" ]; then
        SUDO=""
        say "writing system files under DESTDIR=$dest (no systemctl)"
    else
        SUDO=sudo
        say "disabling boot start of cato-client / cato-dem"
        $SUDO systemctl disable cato-client.service cato-dem.service 2>/dev/null || true
    fi
    $SUDO mkdir -p "$dest/etc/systemd/system" "$dest/etc/polkit-1/rules.d"
    for u in cato-client cato-dem; do
        [ -f "$vendor/$u.service" ] || continue
        tmp=$(mktemp)
        {
            echo "# Local copy without [Install]: Cato starts on demand (cato-vpn-plasma), not at boot."
            echo "# Cato package upgrades re-run \"systemctl enable\"; with no [Install] that is a no-op."
            awk '/^\[Install\]/{exit} {print}' "$vendor/$u.service" |
                if [ "$u" = cato-client ]; then
                    # the daemon exits with status 15 on SIGTERM; without this a clean stop is "failed"
                    sed 's/^Restart=always$/Restart=always\nSuccessExitStatus=15/'
                else cat; fi
        } > "$tmp"
        $SUDO install -m 644 "$tmp" "$dest/etc/systemd/system/$u.service"
        rm -f "$tmp"
        say "wrote $dest/etc/systemd/system/$u.service"
    done
    tmp=$(mktemp)
    sed "s/@USER@/$(id -un)/g" "$here/system/polkit/50-cato-vpn-plasma.rules.in" > "$tmp"
    $SUDO install -m 644 "$tmp" "$dest/etc/polkit-1/rules.d/50-cato-vpn-plasma.rules"
    rm -f "$tmp"
    say "wrote $dest/etc/polkit-1/rules.d/50-cato-vpn-plasma.rules (user $(id -un))"
    # `cato-sdp start --use-systemd-resolv` edits /etc/systemd/resolved.conf; some distros
    # (Fedora 45) only ship /usr/lib/systemd/resolved.conf, and the client then fails "to DNS".
    if [ ! -e "$dest/etc/systemd/resolved.conf" ] && [ -f /usr/lib/systemd/resolved.conf ]; then
        $SUDO install -m 644 /usr/lib/systemd/resolved.conf "$dest/etc/systemd/resolved.conf"
        say "copied the default resolved.conf to $dest/etc/systemd/resolved.conf"
    fi
    if [ -z "$dest" ]; then
        $SUDO systemctl daemon-reload
        say "cato-client is now: $(systemctl is-enabled cato-client.service 2>/dev/null || true) (static = on demand)"
    fi
}

# ----------------------------------------------------------------- user part
applet_id_from_config() {    # $1 = plugin id (default: $PLUGIN)
    awk -v want="plugin=${1:-$PLUGIN}" '/^\[Containments\]/{grp=$0} $0 == want {print grp}' \
        "${XDG_CONFIG_HOME:-$HOME/.config}/plasma-org.kde.plasma.desktop-appletsrc" 2>/dev/null |
        sed -n 's/.*\[Applets\]\[\([0-9]*\)\]$/\1/p' | tail -1
}

wait_for_new_applet() {     # $1 = applet id before the change; prints the id Plasma uses now
    new=$(applet_id_from_config)
    i=0
    while [ $i -lt 20 ] && { [ -z "$new" ] || [ "$new" = "$1" ]; }; do
        sleep 0.5; i=$((i + 1))
        new=$(applet_id_from_config)
    done
    echo "$new"
}

stale_shortcut_cleanup() {
    # A package upgrade makes Plasma re-create the widget under a new applet id and leaves
    # the old "activate widget <id>" registered with the same key. Keep only the current
    # one in plasmashell; drop all of ours under plasmawindowed (standalone test runs).
    new_id=$1
    [ -f "$SHORTCUTS" ] || return 0
    awk '/^\[/{sec=$0} /^activate widget [0-9]+=.*,Activate Cato VPN Widget$/{
            n=$0; sub(/^activate widget /,"",n); sub(/=.*/,"",n); print sec, n }' "$SHORTCUTS" |
        while read -r sec old; do
            case "$sec" in
                "[plasmashell]") comp=plasmashell; [ "$old" = "$new_id" ] && continue ;;
                "[plasmawindowed]") comp=plasmawindowed ;;
                *) continue ;;
            esac
            busctl --user call org.kde.kglobalaccel /kglobalaccel org.kde.KGlobalAccel \
                unregister ss "$comp" "activate widget $old" >/dev/null 2>&1 &&
                say "removed stale shortcut entry $comp/activate widget $old"
        done
}

add_to_tray() {
    # Enable the widget in every system tray (extraItems + knownItems), like Configure System
    # Tray → Entries, and swap the legacy id for the new one in all four lists, so a widget
    # set to "Always shown" or "Hidden" keeps that choice. Through plasmashell, because it
    # overwrites hand edits of its config.
    script='var n=0; var ps=panels(); for (var i=0;i<ps.length;i++){ var ws=ps[i].widgets("org.kde.plasma.systemtray");
      for (var j=0;j<ws.length;j++){ var w=ws[j]; w.currentConfigGroup=["General"];
        var keys=["extraItems","knownItems","shownItems","hiddenItems"]; for (var k=0;k<keys.length;k++){ var v=w.readConfig(keys[k],[]);
          if (typeof v==="string") v=v?v.split(","):[]; var out=[];
          for (var x=0;x<v.length;x++){ var e=(v[x]==="'$LEGACY'")?"'$PLUGIN'":v[x]; if (out.indexOf(e)<0) out.push(e); }
          if (k<2 && out.indexOf("'$PLUGIN'")<0) out.push("'$PLUGIN'");
          if (out.join(",")!==v.join(",")){ w.writeConfig(keys[k],out); n++; } } w.reloadConfig(); } } print(n);'
    added=$(busctl --user call org.kde.plasmashell /PlasmaShell org.kde.PlasmaShell evaluateScript s "$script" 2>/dev/null |
            sed -E 's/^s "?([0-9]*)"?$/\1/') || added=""
    case "$added" in
        "") warn "could not reach plasmashell; add 'Cato VPN' via Configure System Tray → Entries" ;;
        0) say "already enabled in the system tray" ;;
        *) say "enabled in the system tray (restart Plasma once to show it)"; restart_needed=1 ;;
    esac
}

install_user() {
    for c in python3 busctl notify-send; do
        command -v "$c" >/dev/null 2>&1 || warn "$c not found"
    done
    command -v cato-sdp >/dev/null 2>&1 || warn "cato-sdp not found: install the Cato Networks Linux client first"

    mkdir -p "$BINDIR" "$APPDIR" "$CONFDIR"
    install -m 755 "$here/bin/cato-vpnctl" "$here/bin/cato-vpn-show" "$BINDIR/"
    say "installed cato-vpnctl and cato-vpn-show to $BINDIR"
    sed "s|@BINDIR@|$BINDIR|g" "$here/share/applications/$PLUGIN.desktop.in" > "$APPDIR/$PLUGIN.desktop"
    say "installed app-menu entry $APPDIR/$PLUGIN.desktop"
    if [ -e "$APPDIR/$LEGACY.desktop" ]; then
        rm -f "$APPDIR/$LEGACY.desktop"
        say "removed the old app-menu entry $APPDIR/$LEGACY.desktop"
    fi
    command -v kbuildsycoca6 >/dev/null 2>&1 && kbuildsycoca6 >/dev/null 2>&1 || true
    if [ ! -e "$CONFDIR/office.conf" ]; then
        say "optional: copy examples/office.conf.example to $CONFDIR/office.conf for the office hint"
    fi

    [ "$plasma" = 1 ] || return 0
    command -v kpackagetool6 >/dev/null 2>&1 || { warn "kpackagetool6 not found; widget not installed"; return 0; }
    old_id=$(applet_id_from_config)
    if kpackagetool6 -t Plasma/Applet -s "$PLUGIN" >/dev/null 2>&1; then
        kpackagetool6 -t Plasma/Applet -u "$here/package/$PLUGIN" >/dev/null
        say "upgraded the Plasma widget $PLUGIN"
        # Plasma re-creates the widget under a new applet id right away, but from its cached
        # old QML: the new code only runs after a plasmashell restart.
        new_id=$old_id
        if [ -n "$old_id" ]; then
            i=0
            while [ $i -lt 20 ]; do
                sleep 0.5; i=$((i + 1))
                new_id=$(applet_id_from_config)
                [ -n "$new_id" ] && [ "$new_id" != "$old_id" ] && break
            done
            [ "$new_id" != "$old_id" ] && say "widget re-created (applet id $old_id -> $new_id)"
        fi
        [ -n "$new_id" ] && stale_shortcut_cleanup "$new_id"
        restart_needed=1
    else
        kpackagetool6 -t Plasma/Applet -i "$here/package/$PLUGIN" >/dev/null
        say "installed the Plasma widget $PLUGIN"
    fi
    add_to_tray
    if kpackagetool6 -t Plasma/Applet -s "$LEGACY" >/dev/null 2>&1; then
        # Upgrade from a version before 1.3: add_to_tray has swapped the id in the tray,
        # so the old widget can go. Its "activate widget <id>" shortcut entry would keep
        # holding Meta+Alt+V, so drop it once the new widget has its applet id.
        legacy_id=$(applet_id_from_config "$LEGACY")
        kpackagetool6 -t Plasma/Applet -r "$LEGACY" >/dev/null && say "removed the old widget $LEGACY"
        new_id=$(wait_for_new_applet "$legacy_id")
        [ -n "$new_id" ] && stale_shortcut_cleanup "$new_id"
        restart_needed=1
    fi
}

restart_needed=0
if [ "$system" = 1 ]; then install_system; else install_user; fi
if [ "$restart" = 1 ]; then
    say "restarting plasmashell"
    systemctl --user restart plasma-plasmashell.service
elif [ "$restart_needed" = 1 ]; then
    say "restart Plasma to load the new widget code: systemctl --user restart plasma-plasmashell.service"
    say "(or re-run with --restart-plasma)"
fi
