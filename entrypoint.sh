#!/usr/bin/env bash
# Supervise mprime in /mnt/mprime.
#
#  * Builds prime.txt from the mounted config (/config/prime.txt) and the resources this container
#    can actually use (see autoconfig.sh), on every start.
#  * Re-checks those resources every MPRIME_RECHECK_SECONDS (default 60; 0 = never). If the usable
#    CPUs, CPU quota or memory limit changed (e.g. in-place pod resize, cpuset change), mprime is
#    stopped gracefully (it writes its save files) and restarted with a fresh config.
#  * Forwards SIGTERM/SIGINT to mprime and waits for it to finish saving.
#
# Environment:
#   MPRIME_WORKDIR            default /mnt/mprime
#   MPRIME_CONFIG             default /config/prime.txt
#   MPRIME_COMPUTER_ID        template for ComputerID; {pod} and {node} are replaced, result is cut to
#                             mprime's 20-character limit (default "{pod}")
#   MPRIME_RECHECK_SECONDS    default 60
#   POD_NAME, NODE_NAME       from the downward API; POD_NAME falls back to the hostname
set -euo pipefail

WORKDIR=${MPRIME_WORKDIR:-/mnt/mprime}
CONFIG=${MPRIME_CONFIG:-/config/prime.txt}
RECHECK=${MPRIME_RECHECK_SECONDS:-60}
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
AUTOCONFIG=${MPRIME_AUTOCONFIG:-$HERE/autoconfig.sh}
MPRIME=${MPRIME_BIN:-/opt/mprime/mprime}

log() { echo "[entrypoint] $*"; }

cd "$WORKDIR"

POD_NAME=${POD_NAME:-$(hostname)}
NODE_NAME=${NODE_NAME:-unknown}
template=${MPRIME_COMPUTER_ID:-{pod\}}
id=${template//\{pod\}/$POD_NAME}; id=${id//\{node\}/$NODE_NAME}
if [ ${#id} -gt 20 ]; then
    log "ComputerID '$id' is longer than mprime's 20 characters; keeping the last 20"
    id=${id: -20}
fi
export MPRIME_COMPUTER_ID=$id
log "pod=$POD_NAME node=$NODE_NAME ComputerID=$MPRIME_COMPUTER_ID"

if [ ! -f "$CONFIG" ] && [ ! -f prime.txt ]; then
    echo "No prime.txt in $WORKDIR and no config at $CONFIG; mprime would prompt interactively." >&2
    exit 1
fi

# Previously stored node, to log when work moves to another machine.
if [ -f .node ] && [ "$(cat .node)" != "$NODE_NAME" ]; then
    log "NOTE: this work was last run on node $(cat .node); now on $NODE_NAME"
fi
echo "$NODE_NAME" > .node

pid=""; watcher=""; stopping=0; restart=0
trap 'stopping=1; [ -z "$pid" ] || kill -TERM "$pid" 2>/dev/null || true' TERM INT
trap 'restart=1; [ -z "$pid" ] || kill -TERM "$pid" 2>/dev/null || true' USR1

while :; do
    restart=0
    if [ -f "$CONFIG" ]; then
        "$AUTOCONFIG" generate "$CONFIG" prime.txt.new prime.txt 2>&1 | sed 's/^/[entrypoint] /'
        mv prime.txt.new prime.txt
    fi
    sig=$("$AUTOCONFIG" signature)
    log "starting mprime ($sig)"

    # -d: output to stdout so `kubectl logs` works
    "$MPRIME" -d -w"$WORKDIR" "$@" &
    pid=$!

    if [ "$RECHECK" -gt 0 ] 2>/dev/null; then
        parent=$$
        (
            while sleep "$RECHECK"; do
                now=$("$AUTOCONFIG" signature 2>/dev/null || echo "$sig")
                if [ "$now" != "$sig" ]; then
                    echo "[entrypoint] resources changed: '$sig' -> '$now'; restarting mprime"
                    kill -USR1 "$parent"
                    break
                fi
            done
        ) &
        watcher=$!
    fi

    rc=0
    while kill -0 "$pid" 2>/dev/null; do wait "$pid" || rc=$?; done
    [ -z "$watcher" ] || { kill "$watcher" 2>/dev/null || true; wait "$watcher" 2>/dev/null || true; watcher=""; }
    pid=""

    if [ $stopping = 1 ]; then log "stopped"; exit 0; fi
    if [ $restart = 1 ]; then log "restarting"; continue; fi
    log "mprime exited with status $rc"
    exit "$rc"
done
