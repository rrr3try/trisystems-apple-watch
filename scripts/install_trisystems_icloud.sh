#!/bin/bash
set -euo pipefail
umask 077

usage() {
    cat <<'HELP'
Usage: install_trisystems_icloud.sh [--install | --status | --uninstall | --help]

Install or update the current user's macOS login agent (default: --install).
It checks ~/Downloads for TriSystems .workout exports from Firefox or Google Chrome and
copies verified workouts to iCloud Drive/TriSystems. Requires macOS 15+ and
iCloud Drive. The Finder installer includes the relay. A source checkout also
needs the Xcode command line tools to compile it.

--status      Show whether the login agent is loaded and its last exit status.
--uninstall   Remove the login agent, its executable and local bookmark page.
              Keep downloaded and iCloud workouts.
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
page="$support/docs/trisystems_apple_watch.html"
userscript="$support/scripts/trisystems_apple_watch.user.js"

loaded() { /bin/launchctl print "$service" >/dev/null 2>&1; }

if [[ "$action" == --status ]]; then
    if ! loaded; then
        echo "TriSystems workout relay is not loaded."
        exit 1
    fi
    echo "TriSystems workout relay is loaded (runs on demand)."
    /bin/launchctl print "$service" | awk '/^\t(state|runs|last exit code) =/{print}'
    if [[ -s "$error_log" ]]; then printf 'Error log: %s\n' "$error_log"; fi
    exit 0
fi

# Serialize changes from the source installer and any open Finder installers.
# Keeping the descriptor open holds the lock. An interrupted process releases it.
/bin/mkdir -p "$HOME/Library/Caches"
exec 9>>"$HOME/Library/Caches/$label.install.lock"
if ! /usr/bin/lockf -s -t 30 9; then
    echo "Another installation is in progress. Please try again." >&2
    exit 1
fi

if [[ "$action" == --uninstall ]]; then
    if loaded; then /bin/launchctl bootout "$service"; fi
    /bin/rm -f "$plist" "$executable" "$error_log" "$page" "$userscript"
    /bin/rmdir "$support/docs" "$support/scripts" "$support" 2>/dev/null || true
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
if [[ "$script_dir" == *.app/Contents/Resources/scripts ]]; then
    worker="$script_dir/../../Helpers/TriSystemsWorkoutRelay"
    /usr/bin/codesign --verify --strict "$worker"
else
    worker="$staging/TriSystemsWorkoutRelay"
    /usr/bin/xcrun swiftc -O -target "$(/usr/bin/uname -m)-apple-macosx15.0" \
        -module-cache-path "$staging/modules" "$script_dir/../macos/TriSystemsWorkoutRelay.swift" \
        -o "$worker"
fi
"$worker" --help >/dev/null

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

sources=("$worker" "$candidate" "$script_dir/trisystems_apple_watch.user.js" "$script_dir/../docs/trisystems_apple_watch.html")
targets=("$executable" "$plist" "$userscript" "$page")
modes=(700 600 600 600)
changed=(0 0 0 0)
touched=(0 0 0 0)
for i in "${!targets[@]}"; do
    test -r "${sources[i]}" || { echo "Missing installer file: ${sources[i]}" >&2; exit 1; }
    target=${targets[i]}
    if [[ -L "$target" || ( -e "$target" && ! -f "$target" ) ]]; then
        echo "Unexpected installation target: $target" >&2
        exit 1
    fi
    if ! /usr/bin/cmp -s "${sources[i]}" "$target"; then
        changed[i]=1
        if [[ -f "$target" ]]; then /bin/cp -p "$target" "$staging/old-$i"; fi
    fi
done

/bin/mkdir -p "$support/docs" "$support/scripts" "$agents"
was_loaded=0
if loaded; then was_loaded=1; fi
reload=$(( !was_loaded || changed[0] || changed[1] ))

rollback_on_error() {
    local result=$?
    if (( result != 0 )); then
        for i in "${!targets[@]}"; do
            if (( touched[i] )); then
                if [[ -f "$staging/old-$i" ]]; then
                    /usr/bin/install -m "${modes[i]}" "$staging/old-$i" "${targets[i]}" || echo "Could not restore ${targets[i]}" >&2
                else
                    /bin/rm -f "${targets[i]}"
                fi
            fi
        done
        if (( was_loaded && reload )) && ! loaded; then
            /bin/launchctl bootstrap "$domain" "$plist" || echo "Could not restart the previous installation." >&2
        fi
    fi
    /bin/rm -rf "$staging"
}
trap rollback_on_error EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
if (( was_loaded && reload )); then /bin/launchctl bootout "$service"; fi
for i in "${!targets[@]}"; do
    if (( changed[i] )); then
        touched[i]=1
        /usr/bin/install -m "${modes[i]}" "${sources[i]}" "${targets[i]}"
    fi
done
if (( reload )); then /bin/launchctl bootstrap "$domain" "$plist"; fi
echo "Installed the TriSystems workout relay for this login and future logins."
