#!/bin/bash
#
#End-to-end test on this one Mac over loopback (127.0.0.1)
#
#Starts strast-send with the moving test pattern so no Screen Recording permission is needed
#Then two headless receivers connect at the same time
#Each receiver has to decode 120 frames and exit 0
#The sender gets stopped at the end whatever happens
#
#Usage:
#  scripts/e2e-test.sh              build release and run over 127.0.0.1
#  scripts/e2e-test.sh --bonjour    find the sender with Bonjour instead of an address
#  scripts/e2e-test.sh --debug      use a debug build (quicker to compile)
#  scripts/e2e-test.sh --frames N   frames each receiver must decode (default 120)
#  scripts/e2e-test.sh --slow-receiver
#                                   add a third receiver that reads at only 8 Mbit/s,
#                                   to check backpressure: it must have frames dropped
#                                   for it and stay close to live (mean latency under
#                                   1 s), while the other two keep at least 50 fps

set -uo pipefail
cd "$(dirname "$0")/.."

CONFIG=release
BONJOUR=0
FRAMES=120
RECEIVERS=2
SLOW=0
while [ $# -gt 0 ]; do
    case "$1" in
        --bonjour) BONJOUR=1 ;;
        --debug) CONFIG=debug ;;
        --frames) FRAMES="$2"; shift ;;
        --slow-receiver) SLOW=1 ;;
        -h|--help)
            sed -n '2,20p' "$0"
            exit 0
            ;;
        *) echo "Unknown option: $1"; exit 2 ;;
    esac
    shift
done

#The fast receivers only report a steady frame rate after 20 frames and the slow receiver check needs it
if [ "$SLOW" -eq 1 ] && [ "$FRAMES" -le 20 ]; then
    echo "--slow-receiver needs --frames 21 or more, so the other receivers' frame rate can be measured"
    exit 2
fi

echo "Building ($CONFIG)"
if ! swift build -c "$CONFIG" >/dev/null; then
    echo "Build failed"
    exit 1
fi
BIN="$(swift build -c "$CONFIG" --show-bin-path)"

LOGS="$(mktemp -d -t strast-e2e)"
#Random high port so two runs at once (or a leftover sender) don't clash
PORT=$(( 49152 + RANDOM % 10000 ))
#Unique Bonjour name so the receivers can't pick up some other sender
SERVICE="strast-e2e-$$"

SENDER_PID=""
RECEIVER_PIDS=()
cleanup()
{
    #The odd ${...+...} form keeps macOS's old bash happy with an empty list
    for pid in ${RECEIVER_PIDS[@]+"${RECEIVER_PIDS[@]}"}; do
        kill "$pid" 2>/dev/null
    done
    if [ -n "$SENDER_PID" ]; then
        kill "$SENDER_PID" 2>/dev/null
        wait "$SENDER_PID" 2>/dev/null
    fi
    #Deleting the logs here means it happens on every way out (a failure, an early exit or Ctrl-C)
    if [ -n "${LOGS:-}" ]; then
        rm -rf "$LOGS"
    fi
}
trap cleanup EXIT

SENDER_ARGS=(--test-pattern --port "$PORT" --fps 60 --bitrate 30)
if [ "$BONJOUR" -eq 1 ]; then
    SENDER_ARGS+=(--name "$SERVICE")
else
    SENDER_ARGS+=(--no-bonjour)
fi

echo "Starting sender on port $PORT"
"$BIN/strast-send" "${SENDER_ARGS[@]}" > "$LOGS/sender.log" 2>&1 &
SENDER_PID=$!

#Wait until it's listening (up to 10 seconds)
for _ in $(seq 1 100); do
    grep -q "Listening on TCP port" "$LOGS/sender.log" && break
    if ! kill -0 "$SENDER_PID" 2>/dev/null; then
        echo "The sender exited early:"
        cat "$LOGS/sender.log"
        exit 1
    fi
    sleep 0.1
done
#Still running but never listening, say so now instead of the receivers timing out 30 seconds later
if ! grep -q "Listening on TCP port" "$LOGS/sender.log"; then
    echo "The sender never started listening:"
    cat "$LOGS/sender.log"
    exit 1
fi

if [ "$BONJOUR" -eq 1 ]; then
    TARGET=(--sender "$SERVICE")
    echo "Receivers will find \"$SERVICE\" with Bonjour"
else
    TARGET=(--host "127.0.0.1:$PORT")
fi

for n in $(seq 1 "$RECEIVERS"); do
    "$BIN/strast-receive" --headless --frames "$FRAMES" --timeout 30 --name "e2e receiver $n" "${TARGET[@]}" > "$LOGS/receiver$n.log" 2>&1 &
    RECEIVER_PIDS+=($!)
done
echo "Started $RECEIVERS receivers, each needs $FRAMES frames"

if [ "$SLOW" -eq 1 ]; then
    #It only gets a few frames a second since dropping frames to stay live is the point
    #60 frames keeps it going long enough for a backlog to build if backpressure is broken, and for one 5 second stats line
    "$BIN/strast-receive" --headless --frames 60 --timeout 60 --throttle 8 --name "e2e slow receiver" "${TARGET[@]}" > "$LOGS/receiver3.log" 2>&1 &
    RECEIVER_PIDS+=($!)
    RECEIVERS=3
    echo "Started a slow receiver reading at 8 Mbit/s"
fi

FAILED=0
for n in $(seq 1 "$RECEIVERS"); do
    wait "${RECEIVER_PIDS[$((n - 1))]}"
    STATUS=$?
    echo
    echo "Receiver $n exited with $STATUS"
    sed 's/^/    /' "$LOGS/receiver$n.log"
    [ "$STATUS" -eq 0 ] || FAILED=1
done
RECEIVER_PIDS=()

#Let the sender notice the receivers leaving, then stop it
sleep 0.5
kill "$SENDER_PID" 2>/dev/null
wait "$SENDER_PID" 2>/dev/null
SENDER_PID=""
echo
echo "Sender log"
sed 's/^/    /' "$LOGS/sender.log"

#Exiting 0 only shows the receivers got their frames, a slow one can do that even with broken backpressure so check it properly
if [ "$SLOW" -eq 1 ]; then
    echo
    echo "Backpressure checks"

    #The sender has to have dropped frames for the slow receiver, stats lines look like "e2e slow receiver: 3.0 fps, 1.0 Mbit/s, 242 dropped, ..."
    if grep -Eq 'e2e slow receiver: .* [1-9][0-9]* dropped' "$LOGS/sender.log"; then
        echo "    ok: the sender dropped frames for the slow receiver"
    else
        echo "    FAILED: the sender never reported dropping frames for the slow receiver"
        FAILED=1
    fi

    #Has to stay close to live, working backpressure measured about 300 ms here and broken about 2 s so 1 s sits between
    MEAN="$(sed -nE 's/.*then mean ([0-9.]+) ms.*/\1/p' "$LOGS/receiver3.log" | tail -n 1)"
    if [ -z "$MEAN" ]; then
        echo "    FAILED: the slow receiver didn't report its latency"
        FAILED=1
    elif awk -v mean="$MEAN" 'BEGIN { exit !(mean < 1000) }'; then
        echo "    ok: the slow receiver's mean latency was $MEAN ms (limit 1000)"
    else
        echo "    FAILED: the slow receiver's mean latency was $MEAN ms (limit 1000)"
        FAILED=1
    fi

    #And the other two mustn't be held back by it
    for n in 1 2; do
        FPS="$(sed -nE 's/.*steady ([0-9.]+) fps.*/\1/p' "$LOGS/receiver$n.log" | tail -n 1)"
        if [ -z "$FPS" ]; then
            echo "    FAILED: receiver $n didn't report a steady frame rate"
            FAILED=1
        elif awk -v fps="$FPS" 'BEGIN { exit !(fps >= 50) }'; then
            echo "    ok: receiver $n kept $FPS fps (at least 50)"
        else
            echo "    FAILED: receiver $n only managed $FPS fps (at least 50 needed)"
            FAILED=1
        fi
    done
fi

echo
if [ "$FAILED" -eq 0 ]; then
    if [ "$SLOW" -eq 1 ]; then
        echo "PASS: every receiver decoded its frames, and backpressure kept the slow one live without holding the others back"
    else
        echo "PASS: every receiver decoded its frames"
    fi
    exit 0
fi
echo "FAIL"
exit 1
