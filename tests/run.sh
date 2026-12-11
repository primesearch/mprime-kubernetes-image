#!/usr/bin/env bash
# Tests for autoconfig.sh against fake sysfs/cgroup trees. Run: tests/run.sh
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
AUTOCONFIG=$HERE/../autoconfig.sh
export MPRIME_DISK_MB=${MPRIME_DISK_MB:-1000000}
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
fails=0

# mktopo <dir> <nodes> <cores_per_node> <threads_per_core>
# CPUs are numbered like Linux on x86: all first threads (node by node), then all second threads.
mktopo() {
    local d=$1 nodes=$2 cpn=$3 tpc=$4 t n c cpu core=0 ncores=$(( $2 * $3 ))
    for ((t = 0; t < tpc; t++)); do
        for ((n = 0; n < nodes; n++)); do
            for ((c = 0; c < cpn; c++)); do
                cpu=$(( t * ncores + n * cpn + c )); core=$(( n * cpn + c ))
                mkdir -p "$d/devices/system/cpu/cpu$cpu/topology" "$d/devices/system/cpu/cpu$cpu/node$n"
                echo 0 > "$d/devices/system/cpu/cpu$cpu/topology/physical_package_id"
                echo "$core" > "$d/devices/system/cpu/cpu$cpu/topology/core_id"
                sibs=(); for ((k = 0; k < tpc; k++)); do sibs+=($(( k * ncores + core ))); done
                (IFS=,; echo "${sibs[*]}") > "$d/devices/system/cpu/cpu$cpu/topology/thread_siblings_list"
            done
        done
    done
}

# check <name> <expected prime.txt keys, space separated KEY=VALUE or [Worker..]> ; uses $OUT
expect() {
    local name=$1; shift
    local got want
    got=$(grep -E '^(NumWorkers|CoresPerWorker|CoresPerTest|Memory|WorkerDiskSpace|ComputerID|ComputerGUID|\[Worker #[0-9]+\]|Foo)' "$OUT" | tr '\n' ' ')
    want="$* "; [ -n "$*" ] || want=""
    if [ "$got" = "$want" ]; then echo "ok   $name"; else echo "FAIL $name"; echo "     want: $want"; echo "     got:  $got"; fails=$((fails + 1)); fi
}

# run <name> <allowed cpus> <cpu.max or ""> <mem.max or ""> <config text> ; sets OUT
run() {
    local name=$1 allowed=$2 cpumax=$3 mem=$4 cfg=$5
    printf 'Cpus_allowed_list:\t%s\n' "$allowed" > "$T/status"
    rm -f "$T/cpu.max" "$T/mem.max"
    [ -z "$cpumax" ] || echo "$cpumax" > "$T/cpu.max"
    [ -z "$mem" ] || echo "$mem" > "$T/mem.max"
    printf '%s\n' "$cfg" > "$T/config"
    OUT=$T/out.txt
    MPRIME_SYSFS=$T/sys MPRIME_PROC_STATUS=$T/status MPRIME_CPU_MAX=$T/cpu.max MPRIME_MEM_MAX=$T/mem.max \
        MPRIME_CFS_QUOTA=/nonexistent MPRIME_MEM_LIMIT_V1=/nonexistent \
        "$AUTOCONFIG" generate "$T/config" "$OUT" ${PREV:+"$PREV"} 2>"$T/err"
}

# --- 1 node, 4 cores, no SMT
rm -rf "${T:?}/sys"; mktopo "$T/sys" 1 4 1
run "single node" 0-3 "max 100000" "" "V5UserID=x"; expect "single node -> 1 worker" NumWorkers=1

# --- 2 NUMA nodes x 8 cores x 2 threads (32 CPUs)
rm -rf "${T:?}/sys"; mktopo "$T/sys" 2 8 2
run x 0-31 "max 100000" "" "V5UserID=x"; expect "2 nodes, SMT -> 2 workers" NumWorkers=2
run x 0-15 "max 100000" "" "V5UserID=x"; expect "2 nodes, only one thread of each core allowed -> 2 workers" NumWorkers=2
run x 0-3,8-11,16-19,24-27 "max 100000" "" "V5UserID=x"; expect "cpuset: 4 cores per node (with siblings) -> 2 workers" NumWorkers=2
run x 8-15,24-31 "max 100000" "" "V5UserID=x"; expect "cpuset: node 1 only -> 1 worker" NumWorkers=1
run x 0-31 "800000 100000" "" "V5UserID=x"; expect "quota 8 cores -> 1 worker x 8" NumWorkers=1 CoresPerWorker=8
run x 0-31 "1200000 100000" "" "V5UserID=x"; expect "quota 12 cores -> workers 8+4" NumWorkers=2 "[Worker #1]" CoresPerWorker=8 "[Worker #2]" CoresPerWorker=4
run x 0-31 "1600000 100000" "" "V5UserID=x"; expect "quota == cores -> mprime splits by node" NumWorkers=2
run x 0-31 "50000 100000" "" "V5UserID=x"; expect "quota < 1 cpu -> 1 core" NumWorkers=1 CoresPerWorker=1
run x 0-31 "max 100000" "" "NumWorkers=64"; expect "NumWorkers clamped to cores" NumWorkers=16
run x 0-31 "max 100000" "" "NumWorkers=4"; expect "NumWorkers honoured when it fits" NumWorkers=4
run x 0-31 "max 100000" "" "CoresPerTest=32"; expect "CoresPerTest clamped (2 workers x 8)" NumWorkers=2 CoresPerWorker=8
run x 0-31 "max 100000" "" "CoresPerWorker=3"; expect "CoresPerWorker below limit kept" NumWorkers=2 CoresPerWorker=3
run x 0-31 "max 100000" "" "NumWorkers=1
CoresPerTest=99"; expect "1 worker, cores clamped to all 16" NumWorkers=1 CoresPerWorker=16
run x 0-31 "max 100000" "" "V5UserID=x
[Worker #1]
CoresPerWorker=3"; expect "manual [Worker] sections left alone" "[Worker #1]" CoresPerWorker=3
if grep -q '^V5UserID=x' "$OUT"; then echo "ok   user lines preserved"; else echo "FAIL user lines preserved"; fails=$((fails+1)); fi

# --- 8 cores / 16 threads (e.g. a Rackspace Spot node) with a 15 CPU limit: limit is above the core count, so all 8 cores are used
rm -rf "${T:?}/sys"; mktopo "$T/sys" 1 8 2
run x 0-15 "1500000 100000" "" "V5UserID=x"; expect "8c/16t, limit 15 -> 1 worker on all 8 cores (nothing capped)" NumWorkers=1
run x 0-15 "800000 100000" "" "V5UserID=x"; expect "8c/16t, limit 8 -> 1 worker, 8 cores" NumWorkers=1
run x 0-15 "400000 100000" "" "V5UserID=x"; expect "8c/16t, limit 4 -> 4 cores" NumWorkers=1 CoresPerWorker=4
# the same machine, if the hypervisor hides SMT (16 single-thread cores): every vCPU looks like a core
rm -rf "${T:?}/sys"; mktopo "$T/sys" 1 16 1
run x 0-15 "1500000 100000" "" "V5UserID=x"; expect "16 cores, no visible SMT, limit 15 -> 15 cores" NumWorkers=1 CoresPerWorker=15
rm -rf "${T:?}/sys"; mktopo "$T/sys" 2 8 2   # back to the layout the tests below expect

# --- memory
run x 0-31 "max 100000" "1073741824" "Memory=1000"; expect "Memory 1000 with 1GiB limit -> limit-500 = 524" NumWorkers=2 Memory=524
run x 0-31 "max 100000" "1073741824" "Memory=500"; expect "Memory under cap kept" NumWorkers=2 Memory=500
run x 0-31 "max 100000" "1073741824" ""; expect "Memory unset with limit -> limit-500" NumWorkers=2 Memory=524
run x 0-31 "max 100000" "8589934592" ""; expect "8GiB limit, Memory unset -> 7692" NumWorkers=2 Memory=7692
run x 0-31 "max 100000" "536870912" ""; expect "small limit (512MiB): never below half -> 256" NumWorkers=2 Memory=256
run x 0-31 "max 100000" "max" "Memory=5000"; expect "no memory limit -> untouched" NumWorkers=2 Memory=5000

# --- disk (WorkerDiskSpace is per worker; 600MB is kept for save files and pending proofs)
MPRIME_DISK_MB=5120 run x 0-31 "max 100000" "" "V5UserID=x"; expect "5Gi volume, 2 workers -> 2.2GB each" NumWorkers=2 WorkerDiskSpace=2.2
MPRIME_DISK_MB=5120 run x 0-31 "max 100000" "" "NumWorkers=1"; expect "5Gi volume, 1 worker -> 4.4GB" NumWorkers=1 WorkerDiskSpace=4.4
MPRIME_DISK_MB=2048 run x 0-31 "max 100000" "" "NumWorkers=1"; expect "2GiB volume, 1 worker -> 1.4GB" NumWorkers=1 WorkerDiskSpace=1.4
MPRIME_DISK_MB=5120 run x 0-31 "max 100000" "" "NumWorkers=1
WorkerDiskSpace=2"; expect "user value below the cap is kept" NumWorkers=1 WorkerDiskSpace=2
MPRIME_DISK_MB=5120 run x 0-31 "max 100000" "" "NumWorkers=1
WorkerDiskSpace=9"; expect "user value above the cap is lowered" NumWorkers=1 WorkerDiskSpace=4.4
MPRIME_DISK_MB=500000 run x 0-31 "max 100000" "" "V5UserID=x"; expect "big disk -> default left alone" NumWorkers=2
MPRIME_DISK_MB=500000 run x 0-31 "max 100000" "" "WorkerDiskSpace=30"; expect "big disk, user value kept" NumWorkers=2 WorkerDiskSpace=30

# --- identity
printf 'ComputerGUID=abc123\n\n[Internals]\nPid=1\n' > "$T/prev.txt"
PREV=$T/prev.txt run x 0-31 "max 100000" "" "Foo=1"; expect "GUID kept" Foo=1 NumWorkers=2 ComputerGUID=abc123
grep -q '^\[Internals\]' "$OUT" && if grep -q '^Pid=1' "$OUT"; then echo "ok   [Internals] kept"; else echo "FAIL [Internals] kept"; fails=$((fails+1)); fi
unset PREV
MPRIME_COMPUTER_ID=pod-0 run x 0-31 "max 100000" "" "Foo=1"; expect "ComputerID from env" Foo=1 NumWorkers=2 ComputerID=pod-0
MPRIME_COMPUTER_ID=pod-0 run x 0-31 "max 100000" "" "ComputerID=mine"; expect "ComputerID in config wins" ComputerID=mine NumWorkers=2

# --- topology files missing (generic non-x86 kernels): each CPU counts as a core, one node
rm -rf "${T:?}/sys"; mkdir -p "$T/sys/devices/system/cpu"; for i in 0 1 2 3 4 5; do mkdir -p "$T/sys/devices/system/cpu/cpu$i"; done
run x 0-5 "max 100000" "" "V5UserID=x"; expect "no topology info -> 1 worker" NumWorkers=1
run x 0-5 "300000 100000" "" "V5UserID=x"; expect "no topology info, quota 3" NumWorkers=1 CoresPerWorker=3

# --- cgroup v1 quota
rm -rf "${T:?}/sys"; mktopo "$T/sys" 1 8 1
printf 'Cpus_allowed_list:\t0-7\n' > "$T/status"; echo 250000 > "$T/q"; echo 100000 > "$T/p"; printf 'x=1\n' > "$T/config"
MPRIME_SYSFS=$T/sys MPRIME_PROC_STATUS=$T/status MPRIME_CPU_MAX=/nonexistent MPRIME_CFS_QUOTA=$T/q MPRIME_CFS_PERIOD=$T/p MPRIME_MEM_MAX=/nonexistent MPRIME_MEM_LIMIT_V1=/nonexistent "$AUTOCONFIG" generate "$T/config" "$T/out.txt" 2>/dev/null
OUT=$T/out.txt; expect "cgroup v1 quota 2.5 -> 2 cores" NumWorkers=1 CoresPerWorker=2

# --- signature changes when resources change
rm -rf "${T:?}/sys"; mktopo "$T/sys" 2 4 2
sig() { MPRIME_SYSFS=$T/sys MPRIME_PROC_STATUS=$T/status MPRIME_CPU_MAX=$T/cpu.max MPRIME_MEM_MAX=/nonexistent MPRIME_CFS_QUOTA=/nonexistent MPRIME_MEM_LIMIT_V1=/nonexistent "$AUTOCONFIG" signature; }
printf 'Cpus_allowed_list:\t0-15\n' > "$T/status"; echo "max 100000" > "$T/cpu.max"; a=$(sig)
echo "400000 100000" > "$T/cpu.max"; b=$(sig)
printf 'Cpus_allowed_list:\t0-3\n' > "$T/status"; echo "max 100000" > "$T/cpu.max"; c=$(sig)
if [ "$a" != "$b" ] && [ "$a" != "$c" ] && [ "$(sig)" = "$c" ]; then echo "ok   signature tracks quota and cpuset"; else echo "FAIL signature ($a | $b | $c)"; fails=$((fails+1)); fi

echo; [ $fails = 0 ] && echo "all passed" || echo "$fails failed"
exit $((fails > 0))
