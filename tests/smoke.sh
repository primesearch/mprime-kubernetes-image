#!/usr/bin/env bash
# Start the image the way Kubernetes does (read-only root, no capabilities, non-root) and check that
# mprime starts, honours a CPU limit, and stops quickly and cleanly on SIGTERM. Run: tests/smoke.sh <image>
set -euo pipefail
IMAGE=${1:?usage: smoke.sh <image>}
T=$(mktemp -d); chmod 777 "$T"; mkdir "$T/work"; chmod 777 "$T/work"
name=mprime-smoke-$$
cleanup() { docker rm -f "$name" >/dev/null 2>&1 || true; rm -rf "$T"; }
trap cleanup EXIT
printf 'StressTester=0\nV5UserID=smoke\nUsePrimenet=0\n' > "$T/prime.txt"
printf 'Test=N/A,20000003,64,0\n' > "$T/work/worktodo.txt"

docker run -d --name "$name" --read-only --cap-drop ALL --cpus=1 -m 1g -u 1000:1000 \
    -e MPRIME_RECHECK_SECONDS=0 -e POD_NAME=smoke-0 -e NODE_NAME=smoke-node \
    -v "$T/prime.txt:/config/prime.txt:ro" -v "$T/work:/mnt/mprime" "$IMAGE" >/dev/null

for _ in $(seq 1 120); do
    if grep -q 'stage 1 is' <<< "$(docker logs "$name" 2>&1)"; then break; fi
    sleep 1
done
logs=$(docker logs "$name" 2>&1)
grep -q 'Mersenne number primality test program version' <<< "$logs" || { echo "FAIL: mprime did not start"; echo "$logs"; exit 1; }
grep -q 'stage 1 is' <<< "$logs" || { echo "FAIL: no work progress"; echo "$logs"; exit 1; }
# A 1-CPU limit is below any runner's physical core count, so autoconfig must write it out
# (a limit equal to the core count is not a limit, and no CoresPerWorker line is written).
grep -q 'CoresPerWorker=1' <<< "$logs" || { echo "FAIL: CPU limit not applied"; echo "$logs"; exit 1; }
grep -q '^ComputerID=smoke-0' "$T/work/prime.txt" || { echo "FAIL: ComputerID"; exit 1; }

start=$(date +%s)
docker stop -t 30 "$name" >/dev/null
elapsed=$(( $(date +%s) - start ))
[ "$elapsed" -lt 10 ] || { echo "FAIL: stop took ${elapsed}s (mprime did not handle SIGTERM)"; exit 1; }
ls "$T"/work/m* >/dev/null 2>&1 || { echo "FAIL: no save file written on stop"; exit 1; }
echo "smoke test passed (stopped in ${elapsed}s)"
