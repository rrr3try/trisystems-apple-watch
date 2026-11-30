#!/bin/bash
set -euo pipefail
umask 077

usage() {
    cat <<'HELP'
Usage: install_trisystems_icloud.sh [--install | --status | --uninstall | --help]

Install or update the current user's macOS login agent (default: --install).
It checks ~/Downloads for TriSystems .workout exports from Firefox or Google Chrome and
copies verified workouts to iCloud Drive/TriSystems. Requires macOS 15+,
iCloud Drive, and the Xcode command line tools to build the local executable.

--status      Show whether the login agent is loaded and its last exit status.
--uninstall   Remove the login agent and its executable. Keep workout files.
HELP
}

action=${1:---install}
if [[ $# -gt 1 ]]; then usage >&2; exit 2; fi
case "$action" in
    --help|-h) usage; exit 0 ;;
    --install|--status|--uninstall) ;;
    *) usage >&2; exit 2 ;;
esac

label=local.trisystems.workout-relay
domain="gui/$(id -u)"
service="$domain/$label"
support="$HOME/Library/Application Support/TriSystemsWorkoutRelay"
agents="$HOME/Library/LaunchAgents"
plist="$agents/$label.plist"
executable="$support/TriSystemsWorkoutRelay"
error_log="$support/relay-errors.log"

loaded() { /bin/launchctl print "$service" >/dev/null 2>&1; }

if [[ "$action" == --status ]]; then
    if ! loaded; then
        echo "TriSystems workout relay is not loaded."
        exit 1
    fi
    echo "TriSystems workout relay is loaded (runs on demand)."
    /bin/launchctl print "$service" | awk '/^[[:space:]]*(state|runs|last exit code) =/{print; if ($1 == "last") exit}'
    if [[ -s "$error_log" ]]; then printf 'Error log: %s\n' "$error_log"; fi
    exit 0
fi

if [[ "$action" == --uninstall ]]; then
    if loaded; then /bin/launchctl bootout "$service"; fi
    /bin/rm -f "$plist" "$executable" "$error_log"
    if [[ -d "$support" ]]; then /bin/rmdir "$support" 2>/dev/null || true; fi
    echo "Uninstalled the TriSystems workout relay."
    exit 0
fi

version=$(/usr/bin/sw_vers -productVersion)
if (( ${version%%.*} < 15 )); then echo "macOS 15 or newer is required." >&2; exit 1; fi
if [[ ! -d "$HOME/Library/Mobile Documents/com~apple~CloudDocs" ]]; then
    echo "Enable iCloud Drive for this Mac before installing." >&2
    exit 1
fi
script_dir="$(cd "$(dirname "$0")" && pwd)"
staging=$(/usr/bin/mktemp -d "${TMPDIR:-/tmp}/trisystems-relay.XXXXXXXX")
trap '/bin/rm -rf "$staging"' EXIT
candidate="$staging/agent.plist"
/usr/bin/xcrun swiftc -O -target "$(/usr/bin/uname -m)-apple-macosx15.0" \
    -module-cache-path "$staging/modules" "$script_dir/../macos/TriSystemsWorkoutRelay.swift" \
    -o "$staging/TriSystemsWorkoutRelay"
"$staging/TriSystemsWorkoutRelay" --help >/dev/null

/usr/bin/plutil -create xml1 "$candidate"
/usr/bin/plutil -insert Label -string "$label" "$candidate"
/usr/bin/plutil -insert ProgramArguments -array "$candidate"
/usr/bin/plutil -insert ProgramArguments.0 -string "$executable" "$candidate"
/usr/bin/plutil -insert WatchPaths -array "$candidate"
/usr/bin/plutil -insert WatchPaths.0 -string "$HOME/Downloads" "$candidate"
/usr/bin/plutil -insert RunAtLoad -bool YES "$candidate"
# Retry after a coalesced filesystem event or a late browser origin attribute.
/usr/bin/plutil -insert StartInterval -integer 120 "$candidate"
/usr/bin/plutil -insert ThrottleInterval -integer 3 "$candidate"
/usr/bin/plutil -insert StandardErrorPath -string "$error_log" "$candidate"
/usr/bin/plutil -lint -s "$candidate"

/bin/mkdir -p "$support" "$agents"
if loaded; then /bin/launchctl bootout "$service"; fi
/usr/bin/install -m 700 "$staging/TriSystemsWorkoutRelay" "$executable"
/usr/bin/install -m 600 "$candidate" "$plist"
/bin/launchctl bootstrap "$domain" "$plist"
echo "Installed the TriSystems workout relay for this login and future logins."
