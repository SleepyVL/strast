#!/bin/bash
#Runs one of the app bundles from scripts/build-apps.sh with its log in this terminal
#Launching through "open" makes macOS treat Strast as its own app for permissions instead of part of Terminal
#Usage:
#  scripts/run-app.sh sender [strast-send options]
#  scripts/run-app.sh receiver [strast-receive options]

set -euo pipefail
cd "$(dirname "$0")/.."

case "${1:-}" in
    sender)
        BUNDLE="build/Strast Sender.app"
        EXECUTABLE="strast-send"
        ;;
    receiver)
        BUNDLE="build/Strast Receiver.app"
        EXECUTABLE="strast-receive"
        ;;
    *)
        echo "Usage: scripts/run-app.sh sender|receiver [options]"
        exit 2
        ;;
esac
shift

if [ ! -d "$BUNDLE" ]; then
    echo "$BUNDLE isn't built yet. Run scripts/build-apps.sh first."
    exit 1
fi

#The log goes to this terminal so there has to be one, otherwise set -e would quietly end the script here
if ! TERMINAL="$(tty)"; then
    echo "run-app.sh needs to be run from a terminal window (it sends the app's log there)."
    exit 1
fi
PROCESS="$BUNDLE/Contents/MacOS/$EXECUTABLE"

stop()
{
    #SIGTERM lets Strast close its connections cleanly
    pkill -TERM -f "$PROCESS" 2>/dev/null || true
}
trap stop INT TERM

#-n starts a fresh copy, -W waits for it to quit
open -n -W --stdout "$TERMINAL" --stderr "$TERMINAL" "$BUNDLE" --args "$@" &
wait $! || true
