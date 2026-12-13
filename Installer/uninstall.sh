#!/bin/bash
# Uninstall Symphony Maestro
#
# Removes all installed components and restores the original Apogee HAL plugin.
# Usage: sudo /Applications/Maestro.app/Contents/Resources/uninstall.sh
#    or: sudo ./uninstall.sh
#
# This script is also bundled inside Maestro.app/Contents/Resources/ for convenience.

set -euo pipefail

# >>> apogee-kext-check
# Which of Apogee's kernel drivers are loaded now. Installer/uninstall.sh
# carries this block too, byte for byte (it has to work as a single downloaded
# file); Tools/test-installer-tools.sh fails when the two differ.
#
# Same pair as `pciKernelExtensions` in MaestroCore/OriginalApogeeDrivers.swift.
APOGEE_PCIE_KEXT_IDS=("com.apogeedigital.driver.Symphony64ThunderBridge" "com.apogeedigital.driver.Symphony64")

# The tests replace tools and the root folder through environment variables
# (APOGEE_ROOT, KMUTIL, KEXTSTAT, PLISTBUDDY, OSASCRIPT, SYSTEMEXTENSIONSCTL,
# CONSOLE_USER, PROBE_TIMEOUT). They are honoured only with
# MAESTRO_PREINSTALL_TEST=1, so nothing left in a user's environment can point
# a script running as root at another tool. $1 = variable name, $2 = real value.
test_override() {
    if [ "${MAESTRO_PREINSTALL_TEST:-}" = 1 ] && [ -n "${!1:-}" ]; then
        printf '%s\n' "${!1}"
    else
        printf '%s\n' "$2"
    fi
}

# Runs a probe with a deadline. $1 = seconds, the rest is the command. Prints
# the command's output and returns its status; when it is still running after
# the deadline it is killed, nothing is printed and 124 is returned.
run_with_timeout() {
    local seconds="$1" out pid ticks=0 status=0
    shift
    out="$(mktemp "${TMPDIR:-/tmp}/maestro-probe.XXXXXX" 2>/dev/null)" || return 125
    "$@" > "$out" 2>/dev/null &
    pid=$!
    while kill -0 "$pid" 2>/dev/null; do
        if [ "$ticks" -ge $((seconds * 10)) ]; then
            kill -9 "$pid" 2>/dev/null || true
            wait "$pid" 2>/dev/null || true
            rm -f "$out"
            return 124
        fi
        sleep 0.1
        ticks=$((ticks + 1))
    done
    wait "$pid" 2>/dev/null || status=$?
    cat "$out"
    rm -f "$out"
    return "$status"
}

# The loaded kernel extensions, as kmutil lists them, or kextstat when kmutil
# fails. Returns non-zero when neither answered within a few seconds: that is
# "could not check", never "none loaded".
loaded_kernel_extensions() {
    local seconds
    seconds="$(test_override PROBE_TIMEOUT 5)"
    run_with_timeout "$seconds" "$(test_override KMUTIL /usr/bin/kmutil)" showloaded --list-only \
        || run_with_timeout "$seconds" "$(test_override KEXTSTAT /usr/sbin/kextstat)"
}

# Which of the bundle identifiers given appear in a listing. $1 = the listing,
# the rest are identifiers. Whole identifiers only (-w): "...Symphony64" must
# not match "...Symphony64ThunderBridge". The listing goes to grep as a
# here-string: `printf | grep -q` under pipefail reports a match as a failure
# when grep leaves before printf has written everything (a listing over 64 KB).
kexts_listed() {
    local listing="$1" id
    shift
    for id in "$@"; do
        if grep -Fqw -- "$id" <<< "$listing"; then echo "$id"; fi
    done
    return 0
}

# Apogee's kernel drivers for the ThunderBridge or PCIe card that are loaded
# now, one identifier per line. Returns non-zero when it could not be checked.
loaded_apogee_pcie_kexts() {
    local loaded
    loaded="$(loaded_kernel_extensions)" || return 1
    kexts_listed "$loaded" "${APOGEE_PCIE_KEXT_IDS[@]}"
}
# <<< apogee-kext-check

APP="/Applications/Maestro.app"
DEXT_ID="com.danielraffel.maestro.thunderbridge"
REMOVAL_GUIDE_URL="https://github.com/danielraffel/unofficial-symphony-maestro-mk1/blob/dev/docs/UserManual.md#removing-apogees-original-drivers"

# What macOS lists as system extensions; empty when it cannot be asked.
system_extensions_listed() {
    "$(test_override SYSTEMEXTENSIONSCTL /usr/bin/systemextensionsctl)" list 2>/dev/null || true
}

# True when Maestro's driver extension is registered with macOS and activated.
# A copy macOS has already terminated and is waiting to uninstall
# ("[terminated waiting to uninstall on reboot]") does not count: it is not on
# the card, and the app leaves it out too (`isUninstalling`). The list is
# captured, then matched in one process: `systemextensionsctl list | grep -q`
# under pipefail can report a match as a failure.
maestro_dext_registered() {
    local listed
    listed="$(system_extensions_listed)"
    awk -v id="$DEXT_ID" 'index($0, id) && /\[activated/ && !/uninstall/ { found = 1 } END { exit !found }' <<< "$listed"
}

# The authentication dialog belongs to the console session. The sudo
# invoker may be a different user (for example, when uninstalling over SSH).
deactivate_maestro_driver() {
    local user uid app_id supported plist executable
    user="$(test_override CONSOLE_USER "$(stat -f %Su /dev/console 2>/dev/null || true)")"
    uid="$(id -u "$user" 2>/dev/null || true)"
    if [ -z "$user" ] || [ -z "$uid" ] || [ "$uid" -lt 501 ]; then
        echo "  Sign in to your Mac to confirm driver removal."
        return 1
    fi

    plist="$(test_override PLISTBUDDY /usr/libexec/PlistBuddy)"
    app_id="$("$plist" -c 'Print :CFBundleIdentifier' "$APP/Contents/Info.plist" 2>/dev/null || true)"
    supported="$("$plist" -c 'Print :MaestroSupportsDriverDeactivation' "$APP/Contents/Info.plist" 2>/dev/null || true)"
    executable="$APP/Contents/MacOS/MaestroApp"
    # Older executables ignore the flag and start the app.
    if [ "$app_id" != com.danielraffel.maestro ] || [ "$supported" != true ] || [ ! -x "$executable" ]; then
        echo "  This copy of the uninstaller could not find a Maestro app that can remove the driver."
        return 1
    fi

    launchctl asuser "$uid" /usr/bin/sudo -n -u "$user" -- "$executable" --deactivate-driver
}

forget_maestro_receipts() {
    local receipt
    # Evidence: og_source/symphonymk1/ApogeeUninstaller/Source/MainComponent.cpp:168-170
    # The original uninstaller also forgets its package receipts.
    # Current packages, then the identifiers earlier builds used (0.8.x).
    for receipt in com.generouscorp.maestro.core com.generouscorp.maestro.usb \
                   com.danielraffel.maestro com.danielraffel.maestro.hp \
                   com.danielraffel.maestro.thunderbridge.hp com.danielraffel.Maestro.asp-testfix; do
        if pkgutil --pkg-info "$receipt" >/dev/null 2>&1; then
            pkgutil --forget "$receipt" || echo "  Could not forget the installer receipt for $receipt." >&2
        fi
    done
}

# Why this script can refuse to run (the full account is in AGENTS.md,
# "Apogee's original drivers: what we do and why"): removing Maestro stops its
# driver extension, and with Apogee's kernel driver for the same card loaded,
# macOS's kernel crashes when either driver lets go of the card's interrupt.
# That Stop is the crash, so the uninstall does not start in that state; it
# says to shut down and disconnect the card first, as the user guide does.
# This script never removes or unloads anything of Apogee's (it only puts back
# a plug-in our own installer set aside), and must not start to: owner's
# decision. Returns 0, with the explanation printed, when the uninstall must
# not go ahead. A check that could not be made is not a reason to refuse.
uninstall_blocked_by_apogee_driver() {
    local loaded
    loaded="$(loaded_apogee_pcie_kexts)" || return 1
    [ -n "$loaded" ] || return 1
    maestro_dext_registered || return 1
    cat <<EOF
Symphony Maestro was not removed, and nothing was changed.

Apogee's original Symphony driver is loaded, and so is Maestro's driver.
Removing Maestro stops its driver, and with both drivers on the ThunderBridge
or PCIe card that can crash your Mac and make it restart repeatedly.

Do this first:
  1. Shut down your Mac and disconnect the ThunderBridge or PCIe chassis,
     then start up again.
  2. Run this script again.

Or remove Apogee's original drivers first, as described under
"Removing Apogee's original drivers" in the Maestro user guide:
  $REMOVAL_GUIDE_URL
EOF
    return 0
}

# Issue 70: the login agent that restores the saved ThunderBridge/PCIe routing
# with Maestro closed. Unloaded from every logged-in person's GUI session (the
# console user, the person who ran sudo, anyone kept logged in by fast user
# switching), its process waited for, then the plist and the machine-wide
# hardware-owner lock removed (otherwise it would load for every user at login
# and start a deleted binary). $1 = uid of the invoking user ("" when unknown).
RESTORE_AGENT_LABEL="com.danielraffel.Maestro.restore"
RESTORE_OWNER_LOCK_DEFAULT="/Library/Application Support/Maestro/hardware-owner.lock"
restore_agent_uids() {
    {
        local console cuid
        if [ -n "${1:-}" ]; then echo "$1"; fi
        console="$(test_override CONSOLE_USER "$(stat -f %Su /dev/console 2>/dev/null || true)")"
        cuid="$(id -u "$console" 2>/dev/null || true)"
        if [ -n "$console" ] && [ "$console" != root ] && [ -n "$cuid" ] && [ "$cuid" -ge 501 ]; then echo "$cuid"; fi
        "$(test_override PS /bin/ps)" -axo uid=,comm= 2>/dev/null | while read -r uid comm; do
            case "$comm" in */loginwindow) ;; *) continue ;; esac
            case "$uid" in ''|*[!0-9]*) continue ;; esac
            if [ "$uid" -ge 501 ]; then echo "$uid"; fi
        done
    } | sort -un || true
}

# The pids of the headless restore processes (any user), verified by the whole
# command line: the installed executable's exact path followed by exactly
# --restore-saved-state. The Maestro window (the same path with no argument),
# other arguments and look-alike paths are never matched.
RESTORE_AGENT_EXE="/Applications/Maestro.app/Contents/MacOS/MaestroApp"
restore_agent_pids() {
    "$(test_override PS /bin/ps)" -axo pid=,args= 2>/dev/null | while read -r pid args; do
        case "$pid" in ''|*[!0-9]*) continue ;; esac
        if [ "$args" = "$RESTORE_AGENT_EXE --restore-saved-state" ]; then echo "$pid"; fi
    done || true
}

restore_agent_running() {
    [ -n "$(restore_agent_pids)" ]
}

# Waits, bounded (about 10 s), until no restore process is left. True when gone.
wait_restore_agent_gone() {
    local ticks=0 max
    max="$(test_override RESTORE_STOP_TICKS 20)"
    while restore_agent_running && [ "$ticks" -lt "$max" ]; do
        sleep 0.5
        ticks=$((ticks + 1))
    done
    ! restore_agent_running
}

# Ends any restore process still alive after its job was unloaded: TERM, wait,
# KILL, wait. Fails (1) when one cannot be ended.
end_restore_agent() {
    local pid kill
    kill="$(test_override KILL /bin/kill)"
    wait_restore_agent_gone && return 0
    for pid in $(restore_agent_pids); do
        kill_one_restore_agent "$kill" -TERM "$pid"
    done
    wait_restore_agent_gone && return 0
    for pid in $(restore_agent_pids); do
        kill_one_restore_agent "$kill" -KILL "$pid"
    done
    wait_restore_agent_gone
}
kill_one_restore_agent() {
    echo "  restore agent process $3 is still running; sending ${2#-}"
    "$1" "$2" "$3" 2>/dev/null || true
}

# Returns 1, with nothing removed, when a restore process cannot be ended: a
# live one would keep the lock file and could start a second writer after a
# reinstall.
remove_restore_agent() {
    local uid
    for uid in $(restore_agent_uids "${1:-}"); do
        "$(test_override LAUNCHCTL /bin/launchctl)" bootout "gui/$uid/$RESTORE_AGENT_LABEL" 2>/dev/null || true
    done
    if ! end_restore_agent; then
        echo "ERROR: the Maestro background restore process (pid $(restore_agent_pids | tr '\n' ' ')) could not be stopped." >&2
        echo "Nothing more was removed. Force Quit it in Activity Monitor or restart your Mac, then run the uninstaller again." >&2
        return 1
    fi
    rm -f "$(test_override RESTORE_AGENT_PLIST "/Library/LaunchAgents/$RESTORE_AGENT_LABEL.plist")"
    rm -f "$(test_override RESTORE_OWNER_LOCK "$RESTORE_OWNER_LOCK_DEFAULT")"
}

# Sourced by Tools/test-installer-tools.sh for the functions above; run otherwise.
if [ "${BASH_SOURCE[0]}" != "$0" ]; then
    return 0
fi

if [ "$(id -u)" -ne 0 ]; then
    echo "ERROR: Must run as root (sudo $0)"
    exit 1
fi

# Before anything is asked or touched.
if uninstall_blocked_by_apogee_driver; then
    exit 1
fi

echo ""
echo "=== Symphony Maestro Uninstaller ==="
echo ""
echo "This will remove:"
echo "  - /Applications/Maestro.app"
echo "  - The Symphony ThunderBridge driver extension (if activated)"
echo "  - /Library/Audio/Plug-Ins/HAL/ApogeeSymIO.driver"
echo "  - /usr/local/bin/MaestroVolumeProxy"
echo "  - /Library/LaunchDaemons/com.danielraffel.Maestro.volumeproxy.plist"
echo "  - /Library/LaunchAgents/com.danielraffel.Maestro.restore.plist (and its loaded copy for every logged-in user)"
echo "  - /Library/Application Support/Maestro/hardware-owner.lock"
echo "  - /Library/Application Support/Maestro (the USB helper's saved level and digital settings)"
echo ""
echo "And restore the original Apogee HAL plugin (if it was disabled)."
echo ""

# Prompt for confirmation (skip if running non-interactively)
if [ -t 0 ]; then
    read -p "Proceed with uninstall? [y/N] " REPLY
    if [[ ! "$REPLY" =~ ^[Yy]$ ]]; then
        echo "Cancelled."
        exit 0
    fi
fi

echo ""

# ── 1. Kill running app + remove its per-user auto-launch agent ──────────────
echo "[1/8] Stopping Maestro app and removing its auto-launch agent..."
REAL_USER="${SUDO_USER:-$(whoami)}"
REAL_UID="$(id -u "$REAL_USER" 2>/dev/null || echo "")"
# The restore agent first, so launchd does not start it again meanwhile.
remove_restore_agent "$REAL_UID" || {
    echo "Uninstall stopped; the installation is otherwise intact."
    exit 1
}
pkill -x MaestroApp 2>/dev/null || true
sleep 1
# The app installs a per-user LaunchAgent that relaunches Maestro whenever a Symphony USB device
# is plugged in. If we don't remove it, after uninstall launchd keeps trying to spawn a deleted
# binary on every plug (throttled failures + an orphaned Login Items entry). We run as root, so
# target the INVOKING user's session, not root's.
AGENT_LABEL="com.danielraffel.Maestro.autolaunch"
if [ -n "$REAL_UID" ]; then
    launchctl bootout "gui/$REAL_UID/$AGENT_LABEL" 2>/dev/null || true
fi
AGENT_HOME="$(dscl . -read "/Users/$REAL_USER" NFSHomeDirectory 2>/dev/null | awk '{print $2}')"
[ -z "$AGENT_HOME" ] && AGENT_HOME="/Users/$REAL_USER"
rm -f "$AGENT_HOME/Library/LaunchAgents/${AGENT_LABEL}.plist"

# ── 2. Stop and unload proxy daemon ─────────────────────────────────────────
echo "[2/8] Stopping MaestroVolumeProxy..."
pkill -x MaestroVolumeProxy 2>/dev/null || true
sleep 1
launchctl bootout system/com.danielraffel.Maestro.volumeproxy 2>/dev/null || true

# ── 3. Remove proxy binary ──────────────────────────────────────────────────
echo "[3/8] Removing proxy binary..."
rm -f /usr/local/bin/MaestroVolumeProxy

# ── 4. Remove LaunchDaemon plist ─────────────────────────────────────────────
echo "[4/8] Removing LaunchDaemon plist..."
rm -f /Library/LaunchDaemons/com.danielraffel.Maestro.volumeproxy.plist
# The helper's saved state and its abandoned atomic-write files.
rm -f "/Library/Application Support/Maestro/volume-state" "/Library/Application Support/Maestro/digital-settings" \
    "/Library/Application Support/Maestro"/.volume-state.* \
    "/Library/Application Support/Maestro/protected-pairs" "/Library/Application Support/Maestro"/.protected-pairs.*
rmdir "/Library/Application Support/Maestro" 2>/dev/null || true

# ── 5. Remove AudioServerPlugin ─────────────────────────────────────────────
echo "[5/8] Removing AudioServerPlugin..."
rm -rf /Library/Audio/Plug-Ins/HAL/ApogeeSymIO.driver

# ── 6. Restore legacy Apogee HAL plugin ─────────────────────────────────────
echo "[6/8] Restoring legacy Apogee HAL plugin..."
RESTORED=0
for BUNDLE_DIR in "/Library/Audio/Plug-Ins/HAL/Apogee/Symphony Systems/SymphonyIOUSBPlugIn.bundle" \
                   "/Library/Audio/Plug-Ins/HAL/Apogee/Symphony Systems/SymphonyPlugin.bundle" \
                   "/Library/Audio/Plug-Ins/HAL/Apogee/Symphony Systems/usbApogeePlugin.bundle"; do
    for SUFFIX in ".disabled-maestro" ".disabled-asp"; do
        DISABLED="$BUNDLE_DIR/Contents/Info.plist$SUFFIX"
        ORIGINAL="$BUNDLE_DIR/Contents/Info.plist"
        if [ -f "$DISABLED" ] && [ ! -f "$ORIGINAL" ]; then
            mv "$DISABLED" "$ORIGINAL"
            echo "  Restored: $(basename "$BUNDLE_DIR")"
            RESTORED=$((RESTORED + 1))
        fi
    done
done
if [ "$RESTORED" -eq 0 ]; then
    echo "  No disabled Apogee plugins found (nothing to restore)"
fi

# ── 7. Deactivate the ThunderBridge driver extension ─────────────────────────
# Deleting Maestro.app does NOT remove the activated system extension — it would orphan in
# /Library/SystemExtensions/ and stay registered. Deactivate it while the app still exists.
echo "[7/8] Deactivating ThunderBridge driver extension..."
DEXT_NEEDS_MANUAL=0
if maestro_dext_registered; then
    if ! deactivate_maestro_driver; then
        DEXT_NEEDS_MANUAL=1
        echo "  Automatic driver removal failed. See the instructions below."
    fi
else
    echo "  No ThunderBridge driver extension activated (nothing to deactivate)."
fi

# ── 8. Remove app (only if it's actually OUR app) ───────────────────────────
echo "[8/8] Removing Maestro.app..."
if [ -d "$APP" ]; then
    APP_ID="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$APP/Contents/Info.plist" 2>/dev/null || echo "")"
    if [ "$APP_ID" = "com.danielraffel.maestro" ]; then
        rm -rf "$APP"
    else
        echo "  Skipped: /Applications/Maestro.app has bundle id '$APP_ID' (not ours) — not removing."
    fi
fi

# ── Restart coreaudiod ───────────────────────────────────────────────────
echo ""
echo "Restarting coreaudiod..."
killall coreaudiod 2>/dev/null || true
sleep 3

forget_maestro_receipts

echo ""
if [ "$DEXT_NEEDS_MANUAL" -eq 1 ]; then
    echo "=== Uninstall needs one more step ==="
else
    echo "=== Uninstall complete ==="
fi
echo ""
echo "Symphony Maestro's app, plug-in, and volume service have been removed."
if [ "${DEXT_NEEDS_MANUAL:-0}" -eq 1 ]; then
    echo ""
    echo "ONE MANUAL STEP REMAINS — remove the Thunderbolt driver extension:"
    echo "  System Settings > General > Login Items & Extensions > Driver Extensions"
    echo "  → turn off / remove 'Symphony Thunderbridge'."
fi
if [ "$RESTORED" -gt 0 ]; then
    echo "The original Apogee HAL plugin has been restored."
    echo "You may need to reinstall Apogee software for full functionality:"
    echo "  https://knowledge.apogeedigital.com/hubfs/Software%20Installers/Symphony%20IO/SymphonyIO_Release_5.5.dmg"
fi
echo ""
echo "Log: /tmp/maestro-installer.log"
