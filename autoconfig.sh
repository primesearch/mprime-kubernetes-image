#!/usr/bin/env bash
# Build mprime's prime.txt from a user-supplied config plus what this container can actually use.
#
#   autoconfig.sh generate <config> <out> [<previous prime.txt>]
#   autoconfig.sh signature     # one line describing usable CPUs; changes when resources change
#
# What it decides:
#   * Usable CPUs = the process's allowed CPUs (cpuset), capped by the cgroup CPU quota.
#   * Hyperthreads are ignored: one CPU per physical core is counted.
#   * Workers: one per NUMA node that has usable cores (so a test never spans nodes), unless the
#     config sets NumWorkers. A configured NumWorkers/CoresPerTest/CoresPerWorker is clamped to
#     what is actually available.
#   * Memory is clamped to the cgroup memory limit minus 500MB (for mprime's own overhead, but never
#     below half the limit), if there is one.
#   * WorkerDiskSpace (mprime's temporary disk budget for PRP proof residues, per worker; its default is
#     12GB) is lowered so all workers together fit the work volume, keeping 600MB (MPRIME_DISK_RESERVE_MB) for save files and
#     proofs waiting to upload.
#   * ComputerGUID and [Internals] from the previous prime.txt are kept, so the identity survives restarts.
#
# If the config contains any [Worker #n] section, the user is managing workers by hand and only
# the identity/memory steps apply.
#
# Paths can be overridden for testing: MPRIME_SYSFS, MPRIME_PROC_STATUS, MPRIME_CPU_MAX, MPRIME_MEM_MAX.
set -euo pipefail

SYSFS=${MPRIME_SYSFS:-/sys}
PROC_STATUS=${MPRIME_PROC_STATUS:-/proc/self/status}
CPU_MAX=${MPRIME_CPU_MAX:-/sys/fs/cgroup/cpu.max}
CPU_CFS_QUOTA=${MPRIME_CFS_QUOTA:-/sys/fs/cgroup/cpu/cpu.cfs_quota_us}
CPU_CFS_PERIOD=${MPRIME_CFS_PERIOD:-/sys/fs/cgroup/cpu/cpu.cfs_period_us}
MEM_MAX=${MPRIME_MEM_MAX:-/sys/fs/cgroup/memory.max}
MEM_LIMIT_V1=${MPRIME_MEM_LIMIT_V1:-/sys/fs/cgroup/memory/memory.limit_in_bytes}
DISK_RESERVE_MB=${MPRIME_DISK_RESERVE_MB:-600}
DEFAULT_DISK_TENTHS_GB=120   # mprime's WorkerDiskSpace default, 12.0

log() { echo "[autoconfig] $*" >&2; }

# "0-3,8,10-11" -> one number per line
expand_list() {
    local part lo hi
    IFS=, read -ra parts <<< "$1"
    for part in "${parts[@]}"; do
        [ -n "$part" ] || continue
        if [[ $part == *-* ]]; then
            lo=${part%-*}; hi=${part#*-}
            seq "$lo" "$hi"
        else
            echo "$part"
        fi
    done
}

read_first() { local f; for f in "$@"; do [ -r "$f" ] && { cat "$f"; return 0; }; done; return 1; }

# Sets NODE_IDS (sorted, nodes that have usable cores) and CORES_IN_NODE[node] (count of physical cores).
detect_topology() {
    local allowed cpu dir node sib s covered=" " cpudir=$SYSFS/devices/system/cpu
    allowed=$(sed -n 's/^Cpus_allowed_list:[[:space:]]*//p' "$PROC_STATUS" 2>/dev/null || true)
    [ -n "$allowed" ] || allowed="0-$(( $(nproc --all) - 1 ))"
    declare -gA CORES_IN_NODE=()
    NODE_IDS=()
    local -a seen_nodes=()
    local -A allowed_set=()
    while read -r cpu; do allowed_set[$cpu]=1; done < <(expand_list "$allowed")
    while read -r cpu; do
        dir=$cpudir/cpu$cpu
        [ "$(cat "$dir/online" 2>/dev/null || echo 1)" = 0 ] && continue
        # skip this CPU if an already-counted CPU is its hyperthread sibling
        [[ $covered == *" $cpu "* ]] && continue
        sib=$(read_first "$dir/topology/core_cpus_list" "$dir/topology/thread_siblings_list" || echo "$cpu")
        while read -r s; do covered+="$s "; done < <(expand_list "$sib")
        node=0
        for n in "$dir"/node[0-9]*; do [ -e "$n" ] && node=${n##*/node}; done
        if [ -z "${CORES_IN_NODE[$node]:-}" ]; then seen_nodes+=("$node"); CORES_IN_NODE[$node]=0; fi
        CORES_IN_NODE[$node]=$(( CORES_IN_NODE[$node] + 1 ))
    done < <(printf '%s\n' "${!allowed_set[@]}" | sort -n)
    # shellcheck disable=SC2207
    NODE_IDS=($(printf '%s\n' "${seen_nodes[@]}" | sort -n))
    if [ ${#NODE_IDS[@]} -eq 0 ]; then NODE_IDS=(0); CORES_IN_NODE[0]=1; fi
}

# Echoes the whole-CPU quota (rounded down, at least 1), or nothing if unlimited.
cpu_quota() {
    local q p
    if [ -r "$CPU_MAX" ]; then
        read -r q p < "$CPU_MAX" || true
    elif [ -r "$CPU_CFS_QUOTA" ] && [ -r "$CPU_CFS_PERIOD" ]; then
        q=$(cat "$CPU_CFS_QUOTA"); p=$(cat "$CPU_CFS_PERIOD")
        [ "$q" = -1 ] && q=max
    else
        return 0
    fi
    [[ ${q:-max} =~ ^[0-9]+$ && ${p:-0} =~ ^[0-9]+$ && $p -gt 0 ]] || return 0
    local n=$(( q / p )); [ "$n" -ge 1 ] || n=1
    echo "$n"
}

# Memory limit in MB, or nothing if unlimited.
mem_limit_mb() {
    local v
    v=$(read_first "$MEM_MAX" "$MEM_LIMIT_V1" || true)
    [[ ${v:-max} =~ ^[0-9]+$ ]] || return 0
    [ "$v" -lt $(( 1 << 50 )) ] || return 0
    echo $(( v / 1048576 ))
}

# Size in MB of the filesystem holding the work directory.
disk_mb() {
    if [ -n "${MPRIME_DISK_MB:-}" ]; then echo "$MPRIME_DISK_MB"; return 0; fi
    df -Pm . 2>/dev/null | awk 'NR==2 {print $2}'
}

# Sets TOTAL_CORES, BUDGET, QUOTA and SIZES (array: usable cores per worker-node, consolidated onto as few nodes as possible)
plan() {
    detect_topology
    local node remaining take
    TOTAL_CORES=0
    for node in "${NODE_IDS[@]}"; do TOTAL_CORES=$(( TOTAL_CORES + CORES_IN_NODE[$node] )); done
    QUOTA=$(cpu_quota)
    BUDGET=$TOTAL_CORES
    [ -z "$QUOTA" ] || [ "$QUOTA" -ge "$BUDGET" ] || BUDGET=$QUOTA
    SIZES=()
    remaining=$BUDGET
    for node in "${NODE_IDS[@]}"; do
        [ "$remaining" -gt 0 ] || break
        take=${CORES_IN_NODE[$node]}; [ "$take" -le "$remaining" ] || take=$remaining
        SIZES+=("$take"); remaining=$(( remaining - take ))
    done
}

signature() {
    plan
    echo "cores=$TOTAL_CORES nodes=${#NODE_IDS[@]} sizes=${SIZES[*]} quota=${QUOTA:-none} mem=$(mem_limit_mb || true)"
}

generate() {
    local config=$1 out=$2 previous=${3:-}
    local line key val manual=0 user_workers="" user_cores="" user_mem="" user_disk="" have_id=0 in_global=1
    local -a global_lines=() other_lines=()

    if [ -f "$config" ]; then
        while IFS= read -r line || [ -n "$line" ]; do
            if [[ $line == \[* ]]; then in_global=0; [[ $line == "[Worker #"* ]] && manual=1; fi
            if [ $in_global = 0 ]; then other_lines+=("$line"); continue; fi
            key=${line%%=*}; val=${line#*=}; val=${val%%[[:space:]]}
            case $key in
                NumWorkers) user_workers=$val ;;
                CoresPerWorker|CoresPerTest) user_cores=${val%%,*} ;;
                Memory) user_mem=$val; continue ;;
                WorkerDiskSpace) user_disk=$val; continue ;;
                ComputerID) have_id=1 ;;
                ComputerGUID) continue ;;
            esac
            case $key in NumWorkers|CoresPerWorker|CoresPerTest) continue ;; esac
            global_lines+=("$line")
        done < "$config"
    fi

    local -a gen=() worker_sections=()
    plan
    log "usable: ${TOTAL_CORES} physical cores on ${#NODE_IDS[@]} NUMA node(s), cpu quota ${QUOTA:-none}, budget ${BUDGET}"

    if [ $manual = 1 ]; then
        log "config has [Worker #n] sections; leaving NumWorkers/CoresPerWorker alone"
        [ -z "$user_workers" ] || gen+=("NumWorkers=$user_workers")
        [ -z "$user_cores" ] || gen+=("CoresPerWorker=$user_cores")
    else
        local workers cores_each="" all_same=1 i
        if [ -n "$user_workers" ]; then
            workers=$user_workers
            [[ $workers =~ ^[0-9]+$ && $workers -ge 1 ]] || workers=1
            [ "$workers" -le "$BUDGET" ] || { log "NumWorkers=$workers exceeds $BUDGET usable cores; using $BUDGET"; workers=$BUDGET; }
        else
            workers=${#SIZES[@]}
        fi
        gen+=("NumWorkers=$workers")
        if [ -n "$user_cores" ]; then
            [[ $user_cores =~ ^[0-9]+$ && $user_cores -ge 1 ]] || user_cores=1
            local max_each=$(( BUDGET / workers ))
            cores_each=$user_cores
            if [ "$cores_each" -gt "$max_each" ]; then
                log "CoresPerWorker=$user_cores too many for $workers worker(s) on $BUDGET usable cores; using $max_each"
                cores_each=$max_each
            fi
            gen+=("CoresPerWorker=$cores_each")
        elif [ -z "$user_workers" ] && [ "$BUDGET" -lt "$TOTAL_CORES" ]; then
            # CPU quota limits us: say exactly how many cores each worker (one per node) gets.
            for i in "${!SIZES[@]}"; do [ "${SIZES[$i]}" = "${SIZES[0]}" ] || all_same=0; done
            if [ $all_same = 1 ]; then
                gen+=("CoresPerWorker=${SIZES[0]}")
            else
                for i in "${!SIZES[@]}"; do worker_sections+=("[Worker #$((i + 1))]" "CoresPerWorker=${SIZES[$i]}"); done
            fi
        fi
    fi

    local mem_limit; mem_limit=$(mem_limit_mb || true)
    if [ -n "$mem_limit" ]; then
        local cap=$(( mem_limit - 500 ))
        [ "$cap" -ge $(( mem_limit / 2 )) ] || cap=$(( mem_limit / 2 ))
        if [ -z "$user_mem" ] || [ "$user_mem" -gt "$cap" ] 2>/dev/null; then
            [ -z "$user_mem" ] || log "Memory=$user_mem is too close to the ${mem_limit}MB container limit (500MB is kept free); using $cap"
            user_mem=$cap
        fi
    fi
    [ -z "$user_mem" ] || gen+=("Memory=$user_mem")

    # Disk: all workers' proof residues must fit on the volume.
    local nworkers=${workers:-${user_workers:-${#SIZES[@]}}} dmb tenths want_tenths
    dmb=$(disk_mb || true)
    if [[ ${dmb:-} =~ ^[0-9]+$ && $dmb -gt $DISK_RESERVE_MB && $nworkers -ge 1 ]]; then
        tenths=$(( (dmb - DISK_RESERVE_MB) * 10 / 1024 / nworkers ))
        want_tenths=$DEFAULT_DISK_TENTHS_GB
        if [ -n "$user_disk" ]; then want_tenths=$(awk -v v="$user_disk" 'BEGIN { printf "%d", v * 10 }'); fi
        if [ "$tenths" -lt "$want_tenths" ]; then
            [ "$tenths" -ge 1 ] || tenths=1
            gen+=("WorkerDiskSpace=$(( tenths / 10 )).$(( tenths % 10 ))")
            log "work volume is ${dmb}MB for $nworkers worker(s): WorkerDiskSpace=$(( tenths / 10 )).$(( tenths % 10 ))GB per worker (default 12)"
        elif [ -n "$user_disk" ]; then
            gen+=("WorkerDiskSpace=$user_disk")
        fi
    elif [ -n "$user_disk" ]; then
        gen+=("WorkerDiskSpace=$user_disk")
    fi

    if [ $have_id = 0 ] && [ -n "${MPRIME_COMPUTER_ID:-}" ]; then
        gen+=("ComputerID=$MPRIME_COMPUTER_ID")
    fi

    {
        printf '%s\n' "${global_lines[@]}" "${gen[@]}"
        if [ -n "$previous" ] && [ -f "$previous" ]; then
            grep '^ComputerGUID=' "$previous" || true
        fi
        [ ${#worker_sections[@]} -eq 0 ] || printf '%s\n' "${worker_sections[@]}"
        [ ${#other_lines[@]} -eq 0 ] || printf '%s\n' "${other_lines[@]}"
        if [ -n "$previous" ] && [ -f "$previous" ]; then
            echo; sed -n '/^\[Internals\]/,$p' "$previous"
        fi
    } | sed '/^$/N;/^\n$/D' | sed '1{/^$/d}' > "$out"
    log "wrote $out: $(grep -E '^(NumWorkers|CoresPerWorker|Memory|WorkerDiskSpace|ComputerID)=' "$out" | tr '\n' ' ')"
}

case ${1:-} in
    generate) shift; generate "$@" ;;
    signature) signature ;;
    *) echo "usage: $0 generate <config> <out> [previous] | signature" >&2; exit 2 ;;
esac
