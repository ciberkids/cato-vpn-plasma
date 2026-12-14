/*
 * Cato VPN: a system-tray widget for the Cato Networks Linux client (cato-sdp 5.x).
 *
 *   Left click   popup with the connection details
 *   Right click  Connect / Disconnect / Cancel / Open sign-in page / Refresh / Disconnect and hide
 *
 * The work is done by ~/.local/bin/cato-vpnctl (status JSON, connect,
 * disconnect, signin, office-hint). Cato runs on demand: connect starts the cato-client and
 * cato-dem services, disconnect stops them.
 *
 * Polling is cheap: every 3 s a shell probe reads the unit state and the tun
 * devices and routes. `cato-vpnctl status` reaches the daemon only:
 *   - when the probe result changes
 *   - every 5 s while connecting or while the popup is open
 *   - every 90 s otherwise
 * Each cato-sdp call adds about 2 KB to ~/.cato/cato-sdp.log.
 *
 * Sign-in: when the daemon waits for a browser sign-in (status "signin": "pending",
 * e.g. an expired session), the popup and the menu offer "Open sign-in page", and a
 * notification with a "Sign in" button appears once per pending sign-in.
 *
 * Unofficial, not affiliated with Cato Networks. The widget alone (e.g. from the KDE
 * Store) is not enough: without the helper or the Cato client it shows "Setup needed"
 * and links to the install steps at https://github.com/ciberkids/cato-vpn-plasma.
 */
import QtQuick
import QtQuick.Layouts

import org.kde.kirigami as Kirigami
import org.kde.plasma.components as PlasmaComponents3
import org.kde.plasma.core as PlasmaCore
import org.kde.plasma.extras as PlasmaExtras
import org.kde.plasma.plasmoid
import org.kde.plasma.plasma5support as P5Support

PlasmoidItem {
    id: root

    readonly property string ctl: "\"$HOME/.local/bin/cato-vpnctl\""
    readonly property string probeCmd: "systemctl is-active cato-client.service 2>/dev/null; "
        + "ls /sys/class/net | grep '^tun' | tr '\\n' ' '; echo; grep -c '^tun' /proc/net/route; "
        + "ip -4 route show default | sort | tr '\\n' ';'; echo; "
        // lines 4-5: is the setup complete? (lines 0-3 are read by position, so these come last)
        + "[ -x \"$HOME/.local/bin/cato-vpnctl\" ] && echo helper-ok || echo helper-missing; "
        + "command -v cato-sdp >/dev/null 2>&1 && echo client-ok || echo client-missing"
    readonly property string daemonErr: "The Cato daemon is not responding"
    readonly property string installUrl: "https://github.com/ciberkids/cato-vpn-plasma#install"

    property string setup: ""                // "" | helper | client: what is missing
    onSetupChanged: console.warn("catovpn: setup " + (setup || "complete"))

    property string vpnState: "unknown"      // connected | connecting | disconnected | unknown
    property var info: ({})
    property string op: ""                   // "" | connect | disconnect
    property int opId: 0
    property string errorText: ""
    property string unitState: ""
    property string fingerprint: ""
    property real lastStatusAt: 0
    property bool probeRunning: false
    property bool statusRunning: false
    property bool initialized: false
    property string lastStable: ""           // last connected/disconnected, for notifications
    property bool hiddenByUser: false
    property bool userStopped: false
    property real sinceMs: 0
    property bool sinceExact: false
    property real nowMs: Date.now()
    // Office-network hint (cato-vpnctl office-hint): a guess from the network, not Cato's verdict.
    property bool officeConfigured: false    // ~/.config/cato-vpn-plasma/office.conf exists
    property bool officeHint: false
    property var officeReasons: []
    property bool officeRunning: false
    property real officeCheckedAt: 0
    property string netFp: ""
    property bool signinNotified: false      // one notification per pending sign-in
    onOfficeHintChanged: console.warn("catovpn: office network hint " + officeHint + " " + JSON.stringify(officeReasons))

    readonly property bool unitActive: ["active", "activating", "reloading"].indexOf(unitState) >= 0
    readonly property bool signinPending: vpnState === "connecting" && info.signin === "pending"
    onSigninPendingChanged: {
        console.warn("catovpn: sign-in pending " + signinPending);
        if (!signinPending) { signinNotified = false; return; }
        if (op === "" && !signinNotified) {
            signinNotified = true;
            notifySignin();
        }
    }
    readonly property var rows: buildRows(nowMs)

    Plasmoid.icon: ({ connected: "security-high", connecting: "security-medium",
                      disconnected: "security-low", unknown: "security-medium" })[vpnState] || "network-vpn"
    Plasmoid.status: hiddenByUser ? PlasmaCore.Types.PassiveStatus : PlasmaCore.Types.ActiveStatus
    Plasmoid.busy: op !== ""

    toolTipMainText: "Cato VPN — " + stateLabel()
    toolTipSubText: {
        if (setup !== "")
            return setupText() + " · Left click: how to finish the setup";
        if (vpnState === "connected") {
            if (info.office === "yes")
                return "Office mode";
            return [info.pop, info.tunnel_ip].filter(x => !!x).join(" · ");
        }
        return (officeHint ? "Office network detected · " : "")
            + "Left click: details · Right click: connect / disconnect";
    }

    onExpandedChanged: {
        if (root.expanded) {
            console.warn("catovpn: popup opened");
            checkOffice();
            hiddenByUser = false;              // opening it (menu entry, shortcut, ^ area) un-hides it
            nowMs = Date.now();
            poll(true);
        }
    }

    Component.onCompleted: {
        console.warn("catovpn: widget loaded, applet id " + Plasmoid.id);
        // The id changes when the package is upgraded; cato-vpn-show and install.sh read it here.
        exec.run("echo " + Plasmoid.id + " > \"$XDG_RUNTIME_DIR/cato-vpn-plasma.applet-id\"", null);
        // Registers "activate widget <id>" with kglobalaccel, which the "Cato VPN" menu entry
        // (cato-vpn-show) invokes. The tray does not restore shortcuts from its children's
        // config, so set a default here; a shortcut chosen in the widget settings is kept.
        if (Plasmoid.globalShortcut.toString() === "")
            Plasmoid.globalShortcut = "Meta+Alt+V";
        console.warn("catovpn: global shortcut " + Plasmoid.globalShortcut.toString());
    }

    // ------------------------------------------------------------- helpers
    function setupText() {
        return ({ helper: "The cato-vpnctl helper is not installed",
                  client: "The Cato Networks Linux client (cato-sdp) is not installed" })[setup] || "";
    }

    function stateLabel() {
        if (setup !== "") return "Setup needed";
        if (op === "disconnect") return "Disconnecting…";
        if (op === "connect") return "Connecting…";
        return ({ connected: "Connected", connecting: "Connecting…",
                  disconnected: "Disconnected", unknown: "Checking…" })[vpnState];
    }

    function subtitle() {
        if (setup !== "")
            return setupText() + ". The widget needs it to read the status and to connect.";
        if (vpnState === "connected")
            return info.office === "yes" ? "Office mode — the office's Cato site carries the traffic, no tunnel"
                                         : "Tunnel mode — all traffic goes through Cato";
        if (op === "connect")
            return "Finish the sign-in in your browser if it asks";
        if (signinPending)
            return "Sign-in needed — finish it in your browser";
        if (vpnState === "disconnected")
            return unitActive ? "Cato service running, VPN down" : "Cato is not running";
        return "";
    }

    function humanBytes(n) {
        n = Number(n);
        if (!isFinite(n)) return "—";
        const units = ["B", "KiB", "MiB", "GiB", "TiB"];
        let i = 0;
        while (n >= 1024 && i < units.length - 1) { n /= 1024; i++; }
        return i === 0 ? n + " B" : n.toFixed(1) + " " + units[i];
    }

    function pad(n) { return (n < 10 ? "0" : "") + n; }

    function fmtDuration(sec) {
        sec = Math.max(0, Math.floor(sec));
        const d = Math.floor(sec / 86400), h = Math.floor(sec % 86400 / 3600);
        const m = Math.floor(sec % 3600 / 60), s = sec % 60;
        return (d ? d + "d " : "") + h + ":" + pad(m) + ":" + pad(s);
    }

    function fmtTime(ms) {
        const t = new Date(ms), now = new Date();
        const hms = pad(t.getHours()) + ":" + pad(t.getMinutes()) + ":" + pad(t.getSeconds());
        if (t.toDateString() === now.toDateString()) return hms;
        return t.toLocaleDateString(Qt.locale(), Locale.ShortFormat) + " " + hms;
    }

    function buildRows(now) {
        const r = [];
        const i = info;
        if (officeConfigured || (vpnState === "connected" && i.office === "yes"))
            r.push(["Network", networkText()]);
        if (officeHint && !(vpnState === "connected" && i.office === "yes"))
            r.push(["Detected by", officeReasons.join(", ")]);
        if (vpnState === "connected") {
            if (sinceMs) {
                r.push(["Connected since", fmtTime(sinceMs) + (sinceExact ? "" : "  (first seen)")]);
                r.push(["Duration", fmtDuration((now - sinceMs) / 1000)]);
            }
            if (i.tunnel_ip) r.push(["Tunnel IP", i.tunnel_ip + (i.dev ? "  (" + i.dev + ")" : "")]);
            if (i.pop) r.push(["PoP", i.pop + (i.pop_addr ? "  —  " + i.pop_addr : "")]);
            const dns = [i.dns1, i.dns2].filter(x => !!x).join(", ");
            if (dns) r.push(["DNS", dns]);
            if (i.rx !== undefined || i.tx !== undefined)
                r.push(["Traffic", "↓ " + humanBytes(i.rx) + "    ↑ " + humanBytes(i.tx)]);
            if (i.rtt) {
                const p = String(i.rtt).split("/");          // n/min/avg/max/last
                if (p.length === 5)
                    r.push(["Latency", p[2] + " ms avg, " + p[4] + " ms last (min " + p[1] + ", max " + p[3] + ")"]);
            }
        }
        const svc = ({ active: "running", inactive: "stopped", failed: "stopped",
                       activating: "starting", deactivating: "stopping" })[unitState] || unitState;
        if (svc) r.push(["Service", "cato-client " + svc]);
        const acct = [i.account, i.user].filter(x => !!x).join(" / ");
        if (acct) r.push(["Account", acct]);
        if (i.ua) {
            const sp = String(i.ua).indexOf(" ");
            r.push(["User identity", sp < 0 ? i.ua : i.ua.slice(0, sp) + ", last reported " + i.ua.slice(sp + 1)]);
        }
        if (i.version) r.push(["Client", "Cato " + i.version]);
        return r;
    }

    function shq(s) { return "'" + String(s).replace(/'/g, "'\\''") + "'"; }

    function notify(title, body, icon) {
        exec.run("notify-send -a 'Cato VPN' -i " + shq(icon) + " " + shq(title) + " " + shq(body || ""), null);
    }

    function notifySignin() {
        // -A waits for the user; the chosen action name is printed on stdout.
        exec.run("notify-send -a 'Cato VPN' -i security-medium -A signin='Sign in' "
                 + shq("Cato VPN: sign-in needed") + " "
                 + shq("Your Cato session expired. Sign in again in the browser to connect."),
                 function (out) {
                     if (out.trim() === "signin" && root.signinPending) root.openSignin();
                 });
    }

    // ------------------------------------------------------------- state
    function setState(st, details, err) {
        const old = vpnState;
        vpnState = st;
        if (details) {
            const keep = {};
            for (const k of ["account", "user", "version", "ua"])
                if (info[k] !== undefined) keep[k] = info[k];
            info = Object.assign(keep, details);
        }
        if (err !== null && err !== undefined) errorText = err;
        if (st === "connected") {
            if (info.since) {
                const s = info.since * 1000;
                if (!sinceMs || Math.abs(s - sinceMs) > 15000) sinceMs = s;
                sinceExact = true;
            } else if (!sinceMs) {
                sinceMs = Date.now();                       // office mode reports no duration
                sinceExact = false;
            }
        } else {
            sinceMs = 0;
            sinceExact = false;
        }
        if (old !== st)
            console.warn("catovpn: state " + old + " -> " + st);
        // Notify on changes between stable states; ignore a transient "unknown"/"connecting".
        if ((st === "connected" || st === "disconnected") && st !== lastStable) {
            if (initialized) {
                if (st === "connected") {
                    notify("Cato VPN connected",
                           info.office === "yes" ? "Office mode" : (info.pop ? "via " + info.pop : ""), "security-high");
                } else if (lastStable === "connected") {
                    if (userStopped) notify("Cato VPN disconnected", "", "security-low");
                    else notify("Cato VPN dropped",
                                "The connection went down (sleep, network change or the service stopped). "
                                + "Right-click the icon to reconnect.", "security-low");
                }
            }
            if (st === "connected") { userStopped = false; hiddenByUser = false; }
            lastStable = st;
            initialized = true;
        }
    }

    function poll(force) {
        if (probeRunning) return;
        probeRunning = true;
        exec.run(probeCmd, function (out) {
            probeRunning = false;
            const lines = out.split("\n");
            const prevUnit = unitState;
            unitState = (lines[0] || "").trim();
            const unitChanged = prevUnit !== unitState;
            const fp = (lines[1] || "").trim() + "|" + (lines[2] || "").trim();
            const nfp = (lines[3] || "").trim();
            // Without the helper every ctl call fails silently: show "Setup needed" instead.
            setup = (lines[4] || "").trim() === "helper-missing" ? "helper"
                  : (lines[5] || "").trim() === "client-missing" ? "client" : "";
            if (setup !== "") { fingerprint = fp; return; }
            if (nfp !== netFp || Date.now() - officeCheckedAt > 60000) {
                netFp = nfp;
                checkOffice();
            }
            if (op !== "") { fingerprint = fp; return; }
            if (!unitActive) {
                fingerprint = fp;
                setState("disconnected", {}, null);
                return;
            }
            const age = (Date.now() - lastStatusAt) / 1000;
            // Office mode has no tun device, so a running daemon that is not (yet) connected
            // is re-checked every 10 s instead of waiting for the 90 s fallback.
            const due = force || unitChanged || fp !== fingerprint
                || ((vpnState === "connecting" || vpnState === "unknown") && age > 5)
                || (vpnState !== "connected" && age > 10)
                || (root.expanded && age > 5) || age > 90;
            fingerprint = fp;
            if (due) refreshStatus();
        });
    }

    function checkOffice() {
        if (officeRunning) return;
        officeRunning = true;
        officeCheckedAt = Date.now();
        exec.run(ctl + " office-hint", function (out) {
            officeRunning = false;
            try {
                const r = JSON.parse(out);
                officeConfigured = r.configured !== false;
                officeReasons = r.reasons || [];      // before officeHint: its change handler logs them
                officeHint = !!r.office_network;
            } catch (e) {}
        });
    }

    function networkText() {
        if (vpnState === "connected" && info.office === "yes")
            return "Office — office mode confirmed by Cato";
        if (officeHint && vpnState === "connected")
            return "Office network detected, but Cato is using a tunnel";
        if (officeHint)
            return "Office network detected — Connect will likely use office mode";
        return "Not an office network";
    }

    function refreshStatus() {
        if (statusRunning || op !== "") return;
        statusRunning = true;
        lastStatusAt = Date.now();
        exec.run(ctl + " status", function (out) {
            statusRunning = false;
            if (op !== "") return;
            let d;
            try { d = JSON.parse(out); } catch (e) { setState("unknown", null, "cato-vpnctl gave no status"); return; }
            if (d.unit) unitState = d.unit;
            const clear = d.state === "connected" || errorText === daemonErr;
            setState(d.state, d, d.error ? d.error : (clear ? "" : null));
        });
    }

    // ------------------------------------------------------------- actions
    function connectVpn() {
        if (op !== "") return;
        const id = ++opId;
        op = "connect";
        userStopped = false;
        hiddenByUser = false;
        errorText = "";
        vpnState = "connecting";
        exec.run(ctl + " connect", function (out) {
            if (id !== opId) return;                       // cancelled
            op = "";
            let r = {};
            try { r = JSON.parse(out); } catch (e) {}
            if (r.error) errorText = r.error;
            if (r.signin === "opened") signinNotified = true;   // the browser is already open
            lastStatusAt = 0;
            poll(true);
        });
    }

    function openSignin() {
        exec.run(ctl + " signin", function (out) {
            let r = {};
            try { r = JSON.parse(out); } catch (e) {}
            errorText = r.ok ? "" : (r.error || "Could not open the sign-in page");
            lastStatusAt = 0;
            poll(true);
        });
    }

    function disconnectVpn(hide) {
        if (op === "disconnect") return;
        const id = ++opId;                                 // also cancels a running connect
        op = "disconnect";
        userStopped = true;
        exec.run(ctl + " disconnect", function (out) {
            if (id !== opId) return;
            op = "";
            let r = {};
            try { r = JSON.parse(out); } catch (e) {}
            setState("disconnected", {}, r.error ? r.error : "");
            if (hide) hiddenByUser = true;
            poll(true);
        });
    }

    Plasmoid.contextualActions: [
        PlasmaCore.Action {
            text: "Connect"
            icon.name: "security-high"
            visible: root.op === "" && root.setup === "" && (root.vpnState === "disconnected" || root.vpnState === "unknown")
            onTriggered: root.connectVpn()
        },
        PlasmaCore.Action {
            text: "Open install instructions"
            icon.name: "help-contents"
            visible: root.setup !== ""
            onTriggered: Qt.openUrlExternally(root.installUrl)
        },
        PlasmaCore.Action {
            text: "Disconnect"
            icon.name: "security-low"
            visible: root.op === "" && (root.vpnState === "connected" || root.vpnState === "connecting")
            onTriggered: root.disconnectVpn(false)
        },
        PlasmaCore.Action {
            text: "Cancel connecting"
            icon.name: "process-stop"
            visible: root.op === "connect"
            onTriggered: root.disconnectVpn(false)
        },
        PlasmaCore.Action {
            text: "Open sign-in page"
            icon.name: "internet-web-browser"
            visible: root.op === "" && root.signinPending
            onTriggered: root.openSignin()
        },
        PlasmaCore.Action {
            isSeparator: true
        },
        PlasmaCore.Action {
            text: "Refresh status"
            icon.name: "view-refresh"
            enabled: root.op === ""
            onTriggered: { root.lastStatusAt = 0; root.poll(true); }
        },
        PlasmaCore.Action {
            text: "Disconnect and hide"
            icon.name: "system-shutdown"
            enabled: root.op !== "disconnect"
            onTriggered: root.disconnectVpn(true)
        }
    ]

    // ------------------------------------------------------------- plumbing
    P5Support.DataSource {
        id: exec
        engine: "executable"
        connectedSources: []
        property var callbacks: ({})
        property int seq: 0
        readonly property int slots: 32

        // Source names come from a fixed ring of slots, never a fresh name per call.
        // DataSource.data is a QQmlPropertyMap: it never drops a key, and every new key
        // rebuilds its meta-object over all the old ones. A unique name per poll grew
        // plasmashell to a pegged core and 1.8 GB in 3.5 days. A slot comes round again
        // only after `slots` more calls, long after the engine has removed the finished
        // source, and a slot still in flight is skipped.
        function run(cmd, cb) {
            for (let i = 0; i < slots; ++i) {
                seq = (seq + 1) % slots;
                const src = cmd + " #catovpn" + seq;
                if (src in callbacks) continue;
                callbacks[src] = cb || null;
                connectSource(src);
                return;
            }
            console.warn("catovpn: all " + slots + " slots busy for: " + cmd);
        }

        onNewData: (sourceName, data) => {
            const cb = callbacks[sourceName];
            delete callbacks[sourceName];
            disconnectSource(sourceName);
            if (cb) cb(data["stdout"] || "", data["exit code"], data["stderr"] || "");
        }
    }

    Timer {
        interval: 3000
        running: true
        repeat: true
        triggeredOnStart: true
        onTriggered: root.poll(false)
    }

    Timer {                                                // live duration while the popup is open
        interval: 1000
        running: root.expanded && root.vpnState === "connected"
        repeat: true
        onTriggered: root.nowMs = Date.now()
    }

    // ------------------------------------------------------------- popup
    fullRepresentation: PlasmaExtras.Representation {
        Layout.minimumWidth: Kirigami.Units.gridUnit * 20
        Layout.preferredWidth: Kirigami.Units.gridUnit * 24
        Layout.minimumHeight: body.implicitHeight + Kirigami.Units.largeSpacing * 2
        Layout.preferredHeight: Layout.minimumHeight
        collapseMarginsHint: false

        header: PlasmaExtras.PlasmoidHeading {
            RowLayout {
                anchors.fill: parent
                spacing: Kirigami.Units.largeSpacing

                Kirigami.Icon {
                    source: Plasmoid.icon
                    Layout.preferredWidth: Kirigami.Units.iconSizes.medium
                    Layout.preferredHeight: Kirigami.Units.iconSizes.medium
                }
                ColumnLayout {
                    spacing: 0
                    Layout.fillWidth: true
                    PlasmaExtras.Heading {
                        level: 3
                        text: "Cato VPN — " + root.stateLabel()
                        Layout.fillWidth: true
                    }
                    PlasmaComponents3.Label {
                        text: root.subtitle()
                        visible: text !== ""
                        opacity: 0.7
                        wrapMode: Text.WordWrap
                        Layout.fillWidth: true
                    }
                }
            }
        }

        ColumnLayout {
            id: body
            anchors.fill: parent
            spacing: Kirigami.Units.smallSpacing

            Repeater {
                model: root.rows
                delegate: RowLayout {
                    required property var modelData
                    Layout.fillWidth: true
                    spacing: Kirigami.Units.largeSpacing
                    PlasmaComponents3.Label {
                        text: modelData[0]
                        opacity: 0.7
                        horizontalAlignment: Text.AlignRight
                        Layout.preferredWidth: Kirigami.Units.gridUnit * 7
                        Layout.alignment: Qt.AlignTop
                    }
                    PlasmaComponents3.Label {
                        text: modelData[1]
                        textFormat: Text.PlainText
                        wrapMode: Text.Wrap
                        Layout.fillWidth: true
                    }
                }
            }

            PlasmaComponents3.Button {
                text: "Open install instructions"
                icon.name: "help-contents"
                visible: root.setup !== ""
                onClicked: Qt.openUrlExternally(root.installUrl)
                Layout.alignment: Qt.AlignHCenter
                Layout.topMargin: Kirigami.Units.smallSpacing
            }

            PlasmaComponents3.Button {
                text: "Open sign-in page"
                icon.name: "internet-web-browser"
                visible: root.op === "" && root.signinPending
                onClicked: root.openSignin()
                Layout.alignment: Qt.AlignHCenter
                Layout.topMargin: Kirigami.Units.smallSpacing
            }

            PlasmaComponents3.Label {
                text: root.errorText
                visible: text !== ""
                color: Kirigami.Theme.negativeTextColor
                wrapMode: Text.WordWrap
                Layout.fillWidth: true
                Layout.topMargin: Kirigami.Units.smallSpacing
            }

            Item { Layout.fillHeight: true }

            PlasmaComponents3.Label {
                text: "Right-click the icon to connect or disconnect."
                opacity: 0.6
                font: Kirigami.Theme.smallFont
                wrapMode: Text.WordWrap
                Layout.fillWidth: true
            }
        }
    }
}
