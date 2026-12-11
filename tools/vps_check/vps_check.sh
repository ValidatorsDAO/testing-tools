#!/usr/bin/env bash

###############################################################################
# vps_check.sh
#
# One-command check of five things that make same-spec servers differ.
# Works on VPS, cloud VMs and bare metal (Linux only).
#
#   1. cpu_clock     CPU boost and clock as the guest sees them
#   2. generation    instruction sets, memory bandwidth, disk kind, 4K QD1 reads
#   3. dilution      steal time, run-to-run variation, thread scaling, disk jitter
#   4. network_path  mtr path to the server(s) you will connect to (--target)
#   5. storage_role  durable-write latency and a hint: protected or performance
#
# It prints every command it runs, reports what it measured and what each value
# means, and gives no score, rank or verdict. A part that cannot be measured is
# reported as skipped with the reason; the rest still runs.
#
# Output: ${RESULTS_DIR:-$HOME/results}/vps_check_<host>_<UTC time>/
#   report.txt  result.json  commands.log  raw/
#
# Exit codes: 0 all requested parts measured, 3 some part skipped,
#             1 cannot continue, 2 bad arguments.
###############################################################################

# -----------------------------------------------------------------------------
# Bash guard
# -----------------------------------------------------------------------------
if [ -z "${BASH_VERSION:-}" ]; then
  echo "ERROR: This script requires bash. Do not run with 'sh'." >&2
  echo "Use: curl -fsSL <url> | bash -s -- [args]" >&2
  exit 2
fi
if [ "${BASH_VERSINFO[0]:-0}" -lt 4 ] ||
  { [ "${BASH_VERSINFO[0]}" -eq 4 ] && [ "${BASH_VERSINFO[1]:-0}" -lt 2 ]; }; then
  echo "ERROR: bash 4.2 or newer is required (found ${BASH_VERSION})." >&2
  exit 2
fi

export LC_ALL=C

VPS_CHECK_VERSION="0.1.0"
READ_FILE_NAME="vps_check_fio.dat"      # fixed names inside the mktemp -d work directory
FSYNC_FILE_NAME="vps_check_fsync.dat"
VPS_CHECK_SCHEMA="vps_check/v1"

# -----------------------------------------------------------------------------
# Rules of thumb. The only place thresholds live; README lists the same values.
# -----------------------------------------------------------------------------
RT_MHZ_FIXED_PCT=1          # idle vs load MHz within this % => looks fixed
RT_SUSTAINED_RISE_MIN=1.05  # sustained_ratio at or above => speed rose
RT_SUSTAINED_HELD_MIN=0.95  # sustained_ratio at or above => speed held
RT_SUSTAINED_DROP_MAX=0.85  # sustained_ratio at or below => clearly slower
RT_STEAL_LOW_PCT=1          # steal average below this => small
RT_STEAL_HIGH_PCT=5         # steal average at or above this => notable
RT_CV_STABLE_MAX_PCT=3      # CV% at or below => stable between repeats
RT_CV_VARIABLE_MIN_PCT=8    # CV% at or above => varied noticeably
RT_SCALING_FULL_MIN=0.90    # thread scaling at or above => whole cores
RT_SCALING_HALF_MAX=0.70    # thread scaling at or below => low (used only when threads_per_core is unknown)
RT_READ_NETWORK_MIN_US=400  # 4K QD1 read p50 at or above => network-like
RT_READ_LOCAL_MAX_US=200    # 4K QD1 read p50 at or below => local-disk-like
RT_FSYNC_FAST_MAX_US=300    # fdatasync p50 at or below => quick durable write
RT_FSYNC_SLOW_MIN_US=800    # fdatasync p50 at or above => slow durable write

AXES=(cpu_clock generation dilution network_path storage_role)

axis_title() {
  case "$1" in
    cpu_clock) echo "1. CPU boost and clock" ;;
    generation) echo "2. Generation: CPU, RAM, disk" ;;
    dilution) echo "3. Dilution: CPU, RAM, disk, network" ;;
    network_path) echo "4. Network path to your server" ;;
    storage_role) echo "5. Storage role: protected or performance" ;;
    *) echo "$1" ;;
  esac
}

###############################################################################
# Pure functions (no I/O except reading the files they are given).
# Source this file with VPS_CHECK_SOURCE_ONLY=1 to call them from tests.
###############################################################################

# num_cmp A OP B   OP is one of < <= > >= ==
num_cmp() {
  case "$2" in
    '<' | '<=' | '>' | '>=' | '==') ;;
    *) return 2 ;;
  esac
  awk -v a="$1" -v b="$3" "BEGIN{exit !(a $2 b)}"
}

is_number() { [[ "${1:-}" =~ ^-?(0|[1-9][0-9]*)(\.[0-9]+)?$ ]]; }

# median / mean / cv_pct / vmin / vmax read one number per line on stdin and
# print nothing when there is not enough input.
median() {
  sort -n | awk '{a[NR]=$1} END{
    if (NR == 0) exit
    if (NR % 2) printf "%.2f", a[(NR + 1) / 2]
    else printf "%.2f", (a[NR / 2] + a[NR / 2 + 1]) / 2 }'
}
mean() { awk '{s+=$1; n++} END{ if (n) printf "%.2f", s / n }'; }
# Coefficient of variation in percent, sample standard deviation (n-1).
cv_pct() {
  awk '{x[NR]=$1; s+=$1} END{
    if (NR < 2) exit
    m = s / NR
    if (m == 0) exit
    for (i = 1; i <= NR; i++) d += (x[i] - m) ^ 2
    printf "%.2f", sqrt(d / (NR - 1)) / m * 100 }'
}
vmin() { awk 'NR==1||$1<m{m=$1} END{ if (NR) printf "%.2f", m }'; }
vmax() { awk 'NR==1||$1>m{m=$1} END{ if (NR) printf "%.2f", m }'; }

# steal_interval_pcts FILE
# FILE holds consecutive "cpu " lines of /proc/stat. Prints the steal percent of
# each interval: delta steal / delta (user+nice+system+idle+iowait+irq+softirq+
# steal). guest columns are already inside user and are not added again.
steal_interval_pcts() {
  awk '$1 == "cpu" {
    t = 0
    for (i = 2; i <= 9; i++) t += $i
    s = $9 + 0
    if (have && t > pt) printf "%.2f\n", 100 * (s - ps) / (t - pt)
    pt = t; ps = s; have = 1 }' "$1"
}

# steal_stats FILE -> "avg max intervals" (nothing when fewer than 2 samples)
steal_stats() {
  steal_interval_pcts "$1" | awk '{
    s += $1
    if (NR == 1 || $1 > m) m = $1 }
    END{ if (NR) printf "%.2f %.2f %d\n", s / NR, m, NR }'
}

# sysbench output parsers
sysbench_eps() { awk '/events per second:/ {print $NF; exit}' "$1"; }
sysbench_interval_eps() {
  awk '/^\[ *[0-9]+s \]/ { for (i = 1; i <= NF; i++) if ($i == "eps:") print $(i + 1) }' "$1"
}
sysbench_mem_mibs() {
  awk 'match($0, /\([0-9.]+ MiB\/sec\)/) {
    s = substr($0, RSTART + 1, RLENGTH - 1); sub(/ MiB.*/, "", s); print s; exit }' "$1"
}

# sustained_split_ratio: per-interval events/s on stdin ->
# "first2_mean last2_mean ratio" (needs 4 or more intervals).
sustained_split_ratio() {
  awk '{x[NR]=$1} END{
    if (NR < 4) exit
    f = (x[1] + x[2]) / 2
    l = (x[NR - 1] + x[NR]) / 2
    if (f == 0) exit
    printf "%.2f %.2f %.2f\n", f, l, l / f }'
}

# cpuinfo_mhz_avg [FILE]: mean of the "cpu MHz" lines, whole MHz
cpuinfo_mhz_avg() {
  awk -F: '/^cpu MHz/ {s += $2; n++} END{ if (n) printf "%.0f", s / n }' "${1:-/proc/cpuinfo}"
}
# series_mid FILE: the middle line's value
series_mid() { awk '{x[NR]=$1} END{ if (NR) print x[int((NR + 1) / 2)] }' "$1"; }

# mtr_last_hop FILE -> "host loss_pct sent last avg best worst stdev hops"
mtr_last_hop() {
  awk '$1 ~ /^[0-9]+\.\|--$/ {
    n = $1; sub(/\..*/, "", n)
    loss = $3; sub(/%/, "", loss)
    line = $2 " " loss " " $4 " " $5 " " $6 " " $7 " " $8 " " $9 " " n
    found = 1 }
    END{ if (found) print line }' "$1"
}

# network_target_branch HOST LOSS_PCT: a last hop that is "???" or lost every
# probe never answered, so it has no latency to report.
network_target_branch() {
  if [[ "${1:-}" == "???" ]] || num_cmp "${2:-0}" '>=' 100; then echo "no_answer"
  elif num_cmp "${2:-0}" '>' 0; then echo "some_loss"
  else echo "no_loss"; fi
}
network_target_meaning() { # BRANCH TARGET
  case "$1" in
    no_answer) echo "$2 did not answer (ICMP may be filtered); latency to it was not measured." ;;
    some_loss) echo "Probes to the last hop were lost; one run is a snapshot, so repeat before drawing conclusions." ;;
    *) echo "No probe to the last hop was lost during this run; StDev is the round-trip jitter." ;;
  esac
}

# fio_lat_us FILE read|sync -> "p50_us p99_us" from fio JSON (needs jq)
fio_lat_us() {
  # shellcheck disable=SC2016  # $l, $a, $b and $k are jq variables, not shell
  jq -r --arg k "$2" '
    (if $k == "sync" then .jobs[0].sync.lat_ns else .jobs[0].read.clat_ns end) as $l
    | ($l.percentile["50.000000"]) as $a
    | ($l.percentile["99.000000"]) as $b
    | select($a != null and $b != null)
    | "\($a) \($b)"' "$1" 2>/dev/null |
    awk '{printf "%.1f %.1f\n", $1 / 1000, $2 / 1000}'
}

# mem_block_mib AVAILABLE_MIB THREADS: block size that keeps every thread's
# buffer inside half of free memory, capped at 256 MiB (a small block fits in
# cache and would not measure DRAM).
mem_block_mib() {
  awk -v a="$1" -v t="$2" 'BEGIN{ b = int(a / (2 * t)); if (b > 256) b = 256; if (b < 1) b = 1; print b }'
}

disk_kind_from_name() {
  case "$1" in
    nvme*) echo "nvme" ;;
    vd*) echo "virtio-blk" ;;
    xvd*) echo "xen-blkfront" ;;
    sd*) echo "scsi-or-sata" ;;
    mmcblk*) echo "mmc" ;;
    md*) echo "md-raid" ;;
    dm-*) echo "device-mapper" ;;
    *) echo "other" ;;
  esac
}

# Meaning lines come in two parts: <name>_branch picks a stable key from the
# inputs, <name>_meaning turns that key into one sentence. Tests hold the key;
# the sentence can be reworded without breaking them.

# disk_kind_branch KIND: any resolved kind is the guest's device name.
disk_kind_branch() {
  if [[ "${1:-}" == "not resolvable" || -z "${1:-}" ]]; then echo "not_resolvable"; else echo "guest_device_name"; fi
}
disk_kind_meaning() { # BRANCH
  case "$1" in
    guest_device_name)
      echo "Device type as the guest sees it. Network-attached cloud disks also appear as nvme or scsi devices, so this name does not tell whether the disk is in the same machine or across a network; the latencies do." ;;
    *)
      echo "Kind of device behind the test directory; 'not resolvable' means the filesystem is not a plain block device (for example a container overlay)." ;;
  esac
}

# container_branch DOCKERENV CONTAINERENV VIRT_C: DOCKERENV and CONTAINERENV are
# 1 when /.dockerenv and /run/.containerenv exist; VIRT_C is the output of
# systemd-detect-virt -c ("none" when not in a container).
container_branch() {
  if [[ "${1:-0}" == 1 || "${2:-0}" == 1 ]]; then echo "in_container"
  elif [[ -n "${3:-}" && "$3" != "none" ]]; then echo "in_container"
  else echo "not_container"; fi
}
container_meaning() { # BRANCH
  if [[ "$1" == "in_container" ]]; then
    echo "Running inside a container: steal is the whole host's, and the vCPU count is the CPUs the container may use (cpuset), not a CPU quota."
  fi
}

# isa_present_absent ARCH FLAGS...: two lines, "present: ..." and "absent: ..."
isa_present_absent() {
  local arch="$1" want f present="" absent=""
  shift
  local flags=" $* "
  case "$arch" in
    x86_64 | i?86) want="avx2 avx512f avx512_vnni avx_vnni vaes vpclmulqdq sha_ni amx_tile" ;;
    aarch64 | arm64) want="asimd sve sve2 sha3 i8mm bf16" ;;
    *) want="" ;;
  esac
  for f in $want; do
    if [[ "$flags" == *" $f "* ]]; then present+="${present:+ }$f"; else absent+="${absent:+ }$f"; fi
  done
  printf 'present: %s\nabsent: %s\n' "${present:-none}" "${absent:-none}"
}

# Meaning lines. One English sentence each; no score, rank or verdict.
mhz_meaning() { # IDLE LOAD
  if ! is_number "${1:-}" || ! is_number "${2:-}"; then
    echo "cpu MHz is not exposed here; compare the 1-thread events/s instead."
    return 0
  fi
  if awk -v i="$1" -v l="$2" -v p="$RT_MHZ_FIXED_PCT" \
    'BEGIN{d = (l > i ? l - i : i - l); exit !(i > 0 && d / i * 100 < p)}'; then
    echo "Idle and load MHz match: the guest probably sees a fixed nominal value, so compare the 1-thread events/s instead."
  else
    echo "MHz differs between idle and load: the guest sees the clock move with load."
  fi
}
sustained_branch() { # RATIO
  if ! is_number "${1:-}"; then echo "no_intervals"
  elif num_cmp "$1" '>=' "$RT_SUSTAINED_RISE_MIN"; then echo "rose"
  elif num_cmp "$1" '>=' "$RT_SUSTAINED_HELD_MIN"; then echo "held"
  elif num_cmp "$1" '<=' "$RT_SUSTAINED_DROP_MAX"; then echo "fell"
  else echo "fell_a_little"; fi
}
sustained_meaning() { # BRANCH; the run length comes from SUSTAINED_SEC
  local sec="${SUSTAINED_SEC:-?}"
  case "$1" in
    no_intervals) echo "Not enough report intervals to compare the start with the end of the run." ;;
    rose) echo "Speed rose during this ${sec} s run (a warm-up, or other load on the host easing)." ;;
    held) echo "Speed did not change during this ${sec} s run. On a shared-core or burstable VM whose burst allowance is already spent, the run starts slow and also gives about 1.00: compare the 1-thread events/s of two runs taken some time apart, or measure longer with --long." ;;
    fell) echo "Speed fell during this ${sec} s run (a boost ending, heat or a cap are typical causes)." ;;
    *) echo "Speed fell a little during this ${sec} s run." ;;
  esac
}
steal_meaning() { # AVG MAX
  if ! is_number "${1:-}"; then
    echo "Steal time could not be read."
  elif num_cmp "$1" '==' 0 && num_cmp "${2:-0}" '==' 0; then
    echo "No steal was reported; some hypervisors never report steal, so 0 does not prove nobody else was running."
  elif num_cmp "$1" '>=' "$RT_STEAL_HIGH_PCT"; then
    echo "The hypervisor gave a notable share of this guest's vCPU time to others."
  elif num_cmp "$1" '>=' "$RT_STEAL_LOW_PCT"; then
    echo "Some vCPU time was taken by the hypervisor for others."
  else
    echo "Steal was small."
  fi
}
cv_meaning() { # LABEL CV
  if ! is_number "${2:-}"; then
    echo "$1: not enough repeats to compute variation."
  elif num_cmp "$2" '<=' "$RT_CV_STABLE_MAX_PCT"; then
    echo "$1: repeats agreed closely."
  elif num_cmp "$2" '>=' "$RT_CV_VARIABLE_MIN_PCT"; then
    echo "$1: repeats varied noticeably."
  else
    echo "$1: repeats varied somewhat."
  fi
}
# scaling_branch RATIO THREADS_PER_CORE: a ratio is only readable next to the
# thread layout, so threads_per_core decides first and the ratio second.
scaling_branch() {
  local r="${1:-}" t="${2:-}"
  if ! is_number "$r"; then echo "no_ratio"
  elif [[ "$t" =~ ^[1-9][0-9]*$ ]]; then
    if [[ "$t" -ge 2 ]]; then echo "smt_siblings"
    elif num_cmp "$r" '>=' "$RT_SCALING_FULL_MIN"; then echo "whole_cores"
    else echo "below_whole_cores"; fi
  elif num_cmp "$r" '>=' "$RT_SCALING_FULL_MIN"; then echo "range_whole"
  elif num_cmp "$r" '<=' "$RT_SCALING_HALF_MAX"; then echo "range_low"
  else echo "range_between"; fi
}
scaling_meaning() { # BRANCH THREADS_PER_CORE
  case "$1" in
    no_ratio) echo "Thread scaling could not be computed." ;;
    smt_siblings) echo "vCPUs are SMT siblings (threads_per_core=${2:-?}): two vCPUs share one physical core. How much the second thread adds depends on the CPU and the load; 0.5 to 0.8 is common." ;;
    whole_cores | range_whole) echo "Each vCPU behaved like a whole core." ;;
    below_whole_cores) echo "One thread per core but scaling is below whole cores: a host-side cap or other load is the usual cause." ;;
    range_low) echo "threads_per_core is not exposed. A low value is typical of vCPUs that are SMT siblings (0.5 to 0.8 is common) or of a host-side cap." ;;
    *) echo "threads_per_core is not exposed, so SMT siblings (0.5 to 0.8 is common) cannot be told from partly shared cores." ;;
  esac
}
# storage_role_branch READ_P50_US FSYNC_P50_US: a hint, never a verdict.
storage_role_branch() {
  local r="${1:-}" f="${2:-}"
  if ! is_number "$r"; then echo "no_read"
  elif num_cmp "$r" '>=' "$RT_READ_NETWORK_MIN_US"; then echo "network_like"
  elif num_cmp "$r" '>' "$RT_READ_LOCAL_MAX_US"; then
    if is_number "$f" && num_cmp "$f" '>=' "$RT_FSYNC_SLOW_MIN_US"; then echo "network_like"; else echo "in_between"; fi
  elif ! is_number "$f"; then echo "local_read_only"
  elif num_cmp "$f" '<=' "$RT_FSYNC_FAST_MAX_US"; then echo "local_fast"
  else echo "local_slow_sync"; fi
}
storage_role_meaning() { # BRANCH
  case "$1" in
    no_read) echo "No 4K QD1 read latency was measured, so no hint is given." ;;
    network_like) echo "Latency is in the range often seen on network-attached disks (replicated storage: each access crosses a network, and a durable write is copied to other machines before it returns)." ;;
    local_fast) echo "Reads are local-disk fast and durable writes are quick (performance-oriented; protection such as backups and replication is yours to arrange)." ;;
    local_read_only) echo "Read latency is in the range of a local disk; durable-write latency was not measured." ;;
    local_slow_sync) echo "Reads are local-disk fast but durable writes are slow (common on a drive without a power-protected write cache, or where writes are replicated)." ;;
    *) echo "In between; compare with another machine measured the same way." ;;
  esac
}

# JSON helpers (no jq needed to write result.json)
json_escape() {
  local s="$1"
  s=${s//\\/\\\\}
  s=${s//\"/\\\"}
  s=${s//$'\n'/\\n}
  s=${s//$'\r'/\\r}
  s=${s//$'\t'/\\t}
  s=$(printf '%s' "$s" | tr -d '\000-\010\013\014\016-\037')
  printf '%s' "$s"
}
json_str() { printf '"%s"' "$(json_escape "$1")"; }
json_scalar() { if is_number "$1"; then printf '%s' "$1"; else json_str "$1"; fi; }

###############################################################################
# Everything below runs only when the script is executed, not when sourced for
# tests. All of it lives in functions so that `curl | bash` reads the whole
# script before the first command runs.
###############################################################################

usage() {
  cat <<'EOF'
Usage:
  vps_check.sh [options]

Options:
  --target HOST       Server you will connect to; path measured with mtr.
                      Repeat for several servers. Without it the network axis
                      is reported as not_requested.
  --dir DIR           Directory for the disk test files (default: /var/tmp).
                      Letters, digits and / . _ + - only, not starting with -.
                      Needs the test files plus 1 GiB or 10% of the file system free.
  --long              Longer measurements (sustained 300s, fio 30s, mtr 100)
  --no-install        Do not install missing tools; skip the parts that need them
  --results-dir DIR   Where result directories are created
                      (default: $RESULTS_DIR or $HOME/results)
  -h, --help          Show this help

Examples:
  curl -fsSL https://raw.githubusercontent.com/ValidatorsDAO/testing-tools/main/tools/vps_check/vps_check.sh \
    | bash -s -- --target <server you will connect to>
EOF
}

die() { # RC MESSAGE
  local rc="$1"
  shift
  echo "ERROR: $*" >&2
  exit "$rc"
}

have() { command -v "$1" >/dev/null 2>&1; }

init_state() {
  declare -gA AX_STATUS AX_REASONS AX_KEYS AX_NOTES AX_MEASURED AX_MJSON AX_MDISP TOOL_WHY
  local a
  for a in "${AXES[@]}"; do
    AX_STATUS[$a]=""
    AX_REASONS[$a]=""
    AX_KEYS[$a]=""
    AX_NOTES[$a]=""
    AX_MEASURED[$a]=0
  done
  TARGETS=()
  WORK_DIR=""
  SINGLE_RUNS=()
  MEM1_RUNS=()
  MEMN_RUNS=()
  READ_P50_RUNS=()
  READ_P99_RUNS=()
  NET_JSON=()
  NET_DISP=()
  RECORDER_PID=""
  CHILD_PID=""
  COMMANDS_LOG=""
  RESULT_DIR=""
  RAW_DIR=""
  SUST_FIRST=""
  SUST_LAST=""
  SUST_RATIO=""
  SUST_CV=""
  STEAL_AVG=""
  STEAL_MAX=""
  STEAL_N=""
  MHZ_IDLE=""
  MHZ_LOAD=""
  FSYNC_P50=""
  FSYNC_P99=""
  DIR_OK=0
  DIR_WHY=""
  DISK_KIND=""
  DISK_WC=""
  CONTAINER_NOTE=""
}

ax_reason() { # AXIS TEXT
  if [[ -z "${AX_REASONS[$1]}" ]]; then AX_REASONS[$1]="$2"; else AX_REASONS[$1]+=$'\n'"$2"; fi
}
ax_metric_json() { # AXIS KEY JSON DISPLAY
  local a="$1" k="$2"
  if [[ -z "${AX_KEYS[$a]}" ]]; then
    AX_KEYS[$a]="$k"
  elif [[ $'\n'"${AX_KEYS[$a]}"$'\n' != *$'\n'"$k"$'\n'* ]]; then
    AX_KEYS[$a]+=$'\n'"$k"
  fi
  AX_MJSON["$a|$k"]="$3"
  AX_MDISP["$a|$k"]="$4"
}
ax_metric() { # AXIS KEY VALUE [UNIT]
  local j
  j=$(json_scalar "$3")
  ax_metric_json "$1" "$2" "$j" "$3${4:+ $4}"
}
ax_note() { # AXIS METRIC MEANING [BRANCH]
  local rec="$2"$'\t'"$3"
  if [[ -n "${4:-}" ]]; then rec+=$'\t'"$4"; fi
  if [[ -z "${AX_NOTES[$1]}" ]]; then AX_NOTES[$1]="$rec"; else AX_NOTES[$1]+=$'\n'"$rec"; fi
}
ax_measured() { AX_MEASURED[$1]=1; }

show_cmd() {
  local line="\$ $*"
  echo "$line"
  if [[ -n "$COMMANDS_LOG" ]]; then printf '%s\n' "$line" >>"$COMMANDS_LOG"; fi
  return 0
}

# run_to OUT ERR CMD...: show the command, run it with stdin closed and stdout /
# stderr in files. Runs in the background and is waited for so a signal reaches
# the trap at once.
run_to() {
  local out="$1" err="$2" rc=0
  shift 2
  show_cmd "$* > ${out#"$RESULT_DIR"/}"
  # HUP is ignored in the child (and so by what it starts), so after a hang-up
  # only cleanup's TERM reaches it: fio then stops its own job processes.
  (
    trap '' HUP
    exec "$@"
  ) </dev/null >"$out" 2>"$err" &
  CHILD_PID=$!
  wait "$CHILD_PID" || rc=$?
  CHILD_PID=""
  return "$rc"
}

err_tail() { # FILE...: last lines of the first non-empty file, on one line
  local f
  for f in "$@"; do
    if [[ -s "$f" ]]; then
      tail -n 3 "$f" | tr '\n' ' ' | sed 's/ *$//'
      return 0
    fi
  done
  printf 'no output'
}

why_tool() { printf '%s' "${TOOL_WHY[$1]:-$1 is not available}"; }

join_comma() {
  local out="" x
  for x in "$@"; do out+="${out:+, }$x"; done
  printf '%s' "$out"
}
json_num_array() {
  local out="" x
  for x in "$@"; do out+="${out:+,}$x"; done
  printf '[%s]' "$out"
}

read_sysfs() { # PATH -> contents or "not exposed"
  local v=""
  if [[ -r "$1" ]]; then v=$(tr -d '\n' <"$1" 2>/dev/null || true); fi
  if [[ -n "$v" ]]; then printf '%s' "$v"; else printf 'not exposed'; fi
}

# ---------------------------------------------------------------------------
# Arguments and profile
# ---------------------------------------------------------------------------
parse_args() {
  LONG=0
  NO_INSTALL=0
  TEST_DIR="/var/tmp"
  RESULTS_BASE="${RESULTS_DIR:-}"
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --target)
        [[ $# -ge 2 ]] || { usage >&2; die 2 "--target needs a host"; }
        [[ "$2" =~ ^[A-Za-z0-9][A-Za-z0-9._:-]*$ ]] || die 2 "invalid --target value: $2"
        TARGETS+=("$2")
        shift 2
        ;;
      --dir)
        [[ $# -ge 2 ]] || { usage >&2; die 2 "--dir needs a directory"; }
        # fio reads ':' as a file separator and ';' / '#' as a comment start in
        # --directory, so only a plain set of path characters is allowed.
        [[ "$2" =~ ^[A-Za-z0-9/._+-]+$ && "$2" != -* ]] ||
          die 2 "invalid --dir value: $2 (allowed: letters, digits and / . _ + -, not starting with -; fio reads : ; # in a path as separators or comments)"
        TEST_DIR="$2"
        shift 2
        ;;
      --results-dir)
        [[ $# -ge 2 ]] || { usage >&2; die 2 "--results-dir needs a directory"; }
        RESULTS_BASE="$2"
        shift 2
        ;;
      --long) LONG=1; shift ;;
      --no-install) NO_INSTALL=1; shift ;;
      -h | --help) usage; exit 0 ;;
      *) usage >&2; die 2 "unknown argument: $1" ;;
    esac
  done
}

posint_env() { # VAR DEFAULT -> sets the variable named by the env VPS_CHECK_<VAR>
  local name="$1" def="$2" val
  val="${!name:-$def}"
  [[ "$val" =~ ^[1-9][0-9]*$ ]] || die 2 "$name must be a positive integer (got: $val)"
  printf '%s' "$val"
}

apply_profile() {
  local d_sust=60 d_fio=10 d_fsync=15 d_mtr=20
  PROFILE="default"
  if [[ "$LONG" -eq 1 ]]; then
    PROFILE="long"
    d_sust=300; d_fio=30; d_fsync=60; d_mtr=100
  fi
  CPU_SINGLE_SEC=$(posint_env VPS_CHECK_CPU_SINGLE_SEC 5)
  CPU_REPEATS=$(posint_env VPS_CHECK_CPU_REPEATS 5)
  SUSTAINED_SEC=$(posint_env VPS_CHECK_SUSTAINED_SEC "$d_sust")
  MEM_SEC=$(posint_env VPS_CHECK_MEM_SEC 5)
  MEM_REPEATS=$(posint_env VPS_CHECK_MEM_REPEATS 3)
  FIO_SEC=$(posint_env VPS_CHECK_FIO_SEC "$d_fio")
  FIO_REPEATS=$(posint_env VPS_CHECK_FIO_REPEATS 3)
  FSYNC_SEC=$(posint_env VPS_CHECK_FSYNC_SEC "$d_fsync")
  MTR_COUNT=$(posint_env VPS_CHECK_MTR_COUNT "$d_mtr")
  DISK_SIZE_MB=$(posint_env VPS_CHECK_DISK_SIZE_MB 1024)
  FSYNC_SIZE_MB=$((DISK_SIZE_MB < 256 ? DISK_SIZE_MB : 256))
  FIO_RAMP_SEC=2
}

print_plan() {
  local single sust mem read fsync net total n=${#TARGETS[@]}
  single=$((CPU_SINGLE_SEC * CPU_REPEATS))
  sust=$SUSTAINED_SEC
  mem=$((MEM_SEC * MEM_REPEATS * 2))
  read=$(((FIO_SEC + FIO_RAMP_SEC) * FIO_REPEATS))
  fsync=$FSYNC_SEC
  net=$((MTR_COUNT * n))
  total=$((single + sust + mem + read + fsync + net))
  echo "vps_check ${VPS_CHECK_VERSION} - plan (${PROFILE} profile)"
  printf '  %-38s %5ss\n' "CPU, 1 thread x${CPU_REPEATS}" "$single"
  printf '  %-38s %5ss\n' "CPU, all vCPUs sustained + steal" "$sust"
  printf '  %-38s %5ss\n' "Memory bandwidth, 1 and all threads" "$mem"
  printf '  %-38s %5ss\n' "Disk 4K QD1 read x${FIO_REPEATS}" "$read"
  printf '  %-38s %5ss\n' "Disk fdatasync write" "$fsync"
  if [[ "$n" -gt 0 ]]; then
    printf '  %-38s %5ss\n' "Network path (mtr), ${n} target(s)" "$net"
  else
    printf '  %-38s %s\n' "Network path (mtr)" "none (no --target)"
  fi
  printf '  %-38s %5ss  (plus disk file layout; tool installs not counted)\n' "Total about" "$total"
  echo
}

# ---------------------------------------------------------------------------
# Results dir, cleanup
# ---------------------------------------------------------------------------
setup_results_dir() {
  local base ts host
  base="${RESULTS_BASE:-${HOME:-/tmp}/results}"
  ts=$(date -u +"%Y%m%dT%H%M%SZ")
  host=$(uname -n 2>/dev/null || echo host)
  RESULT_DIR="${base}/vps_check_${host}_${ts}"
  RAW_DIR="${RESULT_DIR}/raw"
  mkdir -p "$RAW_DIR" 2>/dev/null || die 1 "cannot create results directory: $RESULT_DIR"
  COMMANDS_LOG="${RESULT_DIR}/commands.log"
  : >"$COMMANDS_LOG" 2>/dev/null || die 1 "cannot write to results directory: $RESULT_DIR"
  STARTED_AT=$(date -u +"%Y-%m-%dT%H:%M:%SZ")
  START_EPOCH=$(date +%s)
  echo "Results: ${RESULT_DIR}"
  echo
}

start_recorder() { # STATFILE MHZFILE: once a second, until stop_recorder
  local statf="$1" mhzf="$2"
  (
    while :; do
      grep -m1 '^cpu ' /proc/stat >>"$statf" || true
      v=$(cpuinfo_mhz_avg /proc/cpuinfo)
      if [[ -n "$v" ]]; then echo "$v" >>"$mhzf"; fi
      sleep 1
    done
  ) &
  RECORDER_PID=$!
}
stop_recorder() {
  if [[ -n "${RECORDER_PID:-}" ]]; then
    kill "$RECORDER_PID" 2>/dev/null || true
    wait "$RECORDER_PID" 2>/dev/null || true
    RECORDER_PID=""
  fi
}

cleanup() {
  stop_recorder
  if [[ -n "${CHILD_PID:-}" ]]; then
    kill "$CHILD_PID" 2>/dev/null || true
    wait "$CHILD_PID" 2>/dev/null || true
    CHILD_PID=""
  fi
  remove_work_dir
}
# remove_work_dir: only the directory this run made with mktemp, and only its
# two fixed file names, then rmdir (never rm -r).
remove_work_dir() {
  if [[ -n "${WORK_DIR:-}" && "${WORK_DIR##*/}" == vps_check.?????? && -d "$WORK_DIR" ]]; then
    rm -f "$WORK_DIR/$READ_FILE_NAME" "$WORK_DIR/$FSYNC_FILE_NAME"
    rmdir "$WORK_DIR" 2>/dev/null || true
  fi
}
on_signal() { # NAME RC
  echo >&2
  echo "vps_check: interrupted (${1}); cleaning up" >&2
  cleanup
  trap - EXIT
  exit "$2"
}

# ---------------------------------------------------------------------------
# Tools
# ---------------------------------------------------------------------------
can_root() {
  [[ "${EUID:-$(id -u)}" -eq 0 ]] && return 0
  have sudo && sudo -n true >/dev/null 2>&1
}

detect_pm() {
  local pm
  for pm in apt-get dnf yum apk; do
    if have "$pm"; then printf '%s' "$pm"; return 0; fi
  done
  return 1
}

pkg_name() { # TOOL PM
  if [[ "$1" == "mtr" && "$2" == "apt-get" ]]; then printf 'mtr-tiny'; else printf '%s' "$1"; fi
}

# root_cmd: run "$@" as root (directly, or through sudo -n), showing it first.
root_cmd() {
  local -a c=("$@")
  if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then c=(sudo -n "${c[@]}"); fi
  show_cmd "${c[*]}"
  "${c[@]}" </dev/null >>"$RAW_DIR/install.log" 2>&1
}

ensure_tools() {
  local t missing=() pm="" updated=0 pkg rc
  for t in sysbench fio jq; do have "$t" || missing+=("$t"); done
  if [[ ${#TARGETS[@]} -gt 0 ]] && ! have mtr; then missing+=("mtr"); fi
  if [[ ${#missing[@]} -eq 0 ]]; then
    echo "Tools: sysbench fio jq$([[ ${#TARGETS[@]} -gt 0 ]] && echo ' mtr') are present."
    echo
    return 0
  fi

  if [[ "$NO_INSTALL" -eq 1 ]]; then
    for t in "${missing[@]}"; do TOOL_WHY[$t]="$t is not installed (--no-install was given)"; done
    echo "Missing tools: ${missing[*]} (--no-install given; the parts that need them are skipped)."
    echo
    return 0
  fi
  if ! can_root; then
    for t in "${missing[@]}"; do
      TOOL_WHY[$t]="$t is not installed and installing needs root or passwordless sudo (neither is available)"
    done
    echo "Missing tools: ${missing[*]}. Installing needs root or passwordless sudo; neither is available, so the parts that need them are skipped."
    echo
    return 0
  fi
  if ! pm=$(detect_pm); then
    for t in "${missing[@]}"; do TOOL_WHY[$t]="$t is not installed and no supported package manager was found (apt-get, dnf, yum, apk)"; done
    echo "Missing tools: ${missing[*]}. No supported package manager found; the parts that need them are skipped."
    echo
    return 0
  fi

  echo "Missing tools: ${missing[*]}."
  echo "Installing them needs root because ${pm} writes to system directories. Commands (output in raw/install.log):"
  for t in "${missing[@]}"; do
    pkg=$(pkg_name "$t" "$pm")
    rc=0
    case "$pm" in
      apt-get)
        # NEEDRESTART_* keep needrestart in list-only mode so no service is restarted.
        if [[ "$updated" -eq 0 ]]; then
          root_cmd env NEEDRESTART_MODE=l NEEDRESTART_SUSPEND=1 DEBIAN_FRONTEND=noninteractive apt-get update -qq || true
          updated=1
        fi
        root_cmd env NEEDRESTART_MODE=l NEEDRESTART_SUSPEND=1 DEBIAN_FRONTEND=noninteractive apt-get install -y "$pkg" || rc=$?
        ;;
      dnf) root_cmd dnf install -y "$pkg" || rc=$? ;;
      yum) root_cmd yum install -y "$pkg" || rc=$? ;;
      apk) root_cmd apk add --no-cache "$pkg" || rc=$? ;;
    esac
    if have "$t"; then
      echo "  installed: $t"
    else
      TOOL_WHY[$t]="$t could not be installed ($pm exit ${rc}: $(err_tail "$RAW_DIR/install.log"))"
      echo "  could not install: $t"
    fi
  done
  echo
}

# ---------------------------------------------------------------------------
# Observations that need no measurement tool
# ---------------------------------------------------------------------------
observe_machine() {
  HOSTNAME_S=$(uname -n 2>/dev/null || echo unknown)
  KERNEL=$(uname -r 2>/dev/null || echo unknown)
  ARCH=$(uname -m 2>/dev/null || echo unknown)
  VCPUS=$(nproc 2>/dev/null || grep -c '^processor' /proc/cpuinfo 2>/dev/null || echo 1)
  is_number "$VCPUS" || VCPUS=1
  MEM_TOTAL_MIB=$(awk '/^MemTotal:/ {printf "%d", $2 / 1024}' /proc/meminfo 2>/dev/null || true)
  MEM_AVAIL_MIB=$(awk '/^MemAvailable:/ {printf "%d", $2 / 1024}' /proc/meminfo 2>/dev/null || true)
  [[ -n "$MEM_AVAIL_MIB" ]] || MEM_AVAIL_MIB=$(awk '/^MemFree:/ {printf "%d", $2 / 1024}' /proc/meminfo 2>/dev/null || true)
  [[ -n "$MEM_TOTAL_MIB" ]] || MEM_TOTAL_MIB=0
  [[ -n "$MEM_AVAIL_MIB" ]] || MEM_AVAIL_MIB=0
  THREADS_PER_CORE=""
  L3_CACHE=""
  if have lscpu; then
    THREADS_PER_CORE=$(lscpu 2>/dev/null | awk -F: '/^Thread\(s\) per core/ {gsub(/ /, "", $2); print $2; exit}' || true)
    L3_CACHE=$(lscpu 2>/dev/null | awk -F: '/^L3 cache/ {sub(/^ +/, "", $2); print $2; exit}' || true)
  fi
  [[ -n "$THREADS_PER_CORE" ]] || THREADS_PER_CORE="not exposed"
  [[ -n "$L3_CACHE" ]] || L3_CACHE="not exposed"
  VIRT=""
  if have systemd-detect-virt; then VIRT=$(systemd-detect-virt 2>/dev/null || true); fi
  [[ -n "$VIRT" ]] || VIRT="unknown"
  local de=0 ce=0 virt_c="" cbranch
  if [[ -e /.dockerenv ]]; then de=1; fi
  if [[ -e /run/.containerenv ]]; then ce=1; fi
  if have systemd-detect-virt; then virt_c=$(systemd-detect-virt -c 2>/dev/null || true); fi
  cbranch=$(container_branch "$de" "$ce" "$virt_c")
  if [[ "$cbranch" == "in_container" ]]; then
    CONTAINER_NOTE=$(container_meaning "$cbranch")
    ax_note dilution container "$CONTAINER_NOTE" "$cbranch"
  fi

  local model vendor flags_line hyp
  model=$(awk -F: '/^model name/ {sub(/^ +/, "", $2); print $2; exit}' /proc/cpuinfo 2>/dev/null || true)
  vendor=$(awk -F: '/^vendor_id/ {sub(/^ +/, "", $2); print $2; exit}' /proc/cpuinfo 2>/dev/null || true)
  if have lscpu; then
    [[ -n "$model" ]] || model=$(lscpu 2>/dev/null | awk -F: '/^Model name/ {sub(/^ +/, "", $2); print $2; exit}' || true)
    [[ -n "$vendor" ]] || vendor=$(lscpu 2>/dev/null | awk -F: '/^Vendor ID/ {sub(/^ +/, "", $2); print $2; exit}' || true)
  fi
  [[ -n "$model" && "$model" != "-" ]] || model="not exposed"
  [[ -n "$vendor" ]] || vendor="not exposed"

  case "$ARCH" in
    x86_64 | i?86)
      if grep -qw hypervisor /proc/cpuinfo 2>/dev/null; then hyp="yes"; else hyp="no"; fi
      flags_line=$(awk -F: '/^flags/ {print $2; exit}' /proc/cpuinfo 2>/dev/null || true)
      ;;
    *)
      hyp="not exposed"
      flags_line=$(awk -F: '/^Features/ {print $2; exit}' /proc/cpuinfo 2>/dev/null || true)
      if [[ -z "$flags_line" ]] && have lscpu; then
        flags_line=$(lscpu 2>/dev/null | awk -F: '/^Flags/ {print $2; exit}' || true)
      fi
      ;;
  esac

  ax_metric cpu_clock model_name "$model"
  ax_metric cpu_clock vendor "$vendor"
  ax_metric cpu_clock arch "$ARCH"
  ax_metric cpu_clock hypervisor_flag "$hyp"
  ax_metric cpu_clock virt "$VIRT"
  MHZ_IDLE=$(cpuinfo_mhz_avg /proc/cpuinfo)
  if [[ -n "$MHZ_IDLE" ]]; then ax_metric cpu_clock mhz_before_load "$MHZ_IDLE" MHz; else ax_metric cpu_clock mhz_before_load "not exposed"; fi
  ax_metric cpu_clock cpufreq_scaling_driver "$(read_sysfs /sys/devices/system/cpu/cpu0/cpufreq/scaling_driver)"
  ax_metric cpu_clock cpufreq_scaling_governor "$(read_sysfs /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor)"
  ax_metric cpu_clock cpufreq_cpuinfo_max_freq "$(read_sysfs /sys/devices/system/cpu/cpu0/cpufreq/cpuinfo_max_freq)"
  ax_metric cpu_clock cpufreq_scaling_max_freq "$(read_sysfs /sys/devices/system/cpu/cpu0/cpufreq/scaling_max_freq)"
  ax_metric cpu_clock cpufreq_boost "$(read_sysfs /sys/devices/system/cpu/cpufreq/boost)"
  ax_metric cpu_clock amd_pstate_status "$(read_sysfs /sys/devices/system/cpu/amd_pstate/status)"

  local isa_out present absent
  # shellcheck disable=SC2086  # flags are intentionally split into words
  isa_out=$(isa_present_absent "$ARCH" $flags_line)
  present=$(sed -n 's/^present: //p' <<<"$isa_out")
  absent=$(sed -n 's/^absent: //p' <<<"$isa_out")
  ax_metric generation isa_present "$present"
  ax_metric generation isa_absent "$absent"
  ax_metric generation l3_cache "$L3_CACHE"
  ax_metric generation threads_per_core "$THREADS_PER_CORE"
  ax_metric generation nic_driver "$(nic_driver)"
  ax_note generation isa_present "Instruction sets present on this CPU; newer generations usually add more of them."
}

nic_driver() {
  local ifc drv
  ifc=$(awk '$2 == "00000000" {print $1; exit}' /proc/net/route 2>/dev/null || true)
  if [[ -z "$ifc" ]]; then printf 'not exposed (no default route)'; return 0; fi
  drv=$(readlink -f "/sys/class/net/${ifc}/device/driver" 2>/dev/null || true)
  if [[ -n "$drv" && -e "$drv" ]]; then printf '%s (%s)' "${drv##*/}" "$ifc"; else printf 'not exposed (%s)' "$ifc"; fi
}

# disk_margin_mb FS_MIB: free space that must remain after the test files are
# written: 1 GiB or 10% of the file system, whichever is larger.
disk_margin_mb() {
  local tenth=$(($1 / 10))
  if [[ "$tenth" -gt 1024 ]]; then printf '%s' "$tenth"; else printf '1024'; fi
}

# prepare_dir: create the test directory and work out which disk it is on.
prepare_dir() {
  local src dev dir="$TEST_DIR" size_kb avail_kb need_mb margin_mb df_line
  if [[ ! -d "$dir" ]]; then
    show_cmd mkdir -p "$dir"
    mkdir -p "$dir" 2>/dev/null || true
  fi
  if [[ ! -d "$dir" || ! -w "$dir" ]]; then
    DIR_WHY="test directory ${dir} does not exist or is not writable (choose one with --dir)"
    return 0
  fi
  df_line=$(df -Pk "$dir" 2>/dev/null | awk 'NR == 2 {print $2, $4}' || true)
  size_kb="" avail_kb=""
  read -r size_kb avail_kb <<<"$df_line" || true
  if ! [[ "$size_kb" =~ ^[0-9]{1,15}$ && "$avail_kb" =~ ^[0-9]{1,15}$ ]]; then
    DIR_WHY="could not read free space for ${dir} (choose another --dir)"
    return 0
  fi
  margin_mb=$(disk_margin_mb "$((10#$size_kb / 1024))")
  need_mb=$((DISK_SIZE_MB + FSYNC_SIZE_MB + margin_mb))
  if [[ $((10#$avail_kb / 1024)) -lt "$need_mb" ]]; then
    DIR_WHY="not enough free space in ${dir}: need ${need_mb} MiB (test files plus ${margin_mb} MiB left free), have $((10#$avail_kb / 1024)) MiB (choose another --dir)"
    return 0
  fi
  show_cmd mktemp -d "$dir/vps_check.XXXXXX"
  if ! WORK_DIR=$(mktemp -d "$dir/vps_check.XXXXXX" 2>/dev/null); then
    WORK_DIR=""
    DIR_WHY="could not create a private work directory in ${dir} (choose another --dir)"
    return 0
  fi
  DIR_OK=1

  src=$(df -P "$dir" 2>/dev/null | awk 'NR == 2 {print $1}' || true)
  DISK_KIND="not resolvable"
  local dev_note="not resolvable (filesystem source '${src:-unknown}' is not a block device)"
  if [[ "$src" == /dev/* ]]; then
    dev=""
    if have lsblk; then
      dev=$(lsblk -nsro NAME,TYPE "$src" 2>/dev/null | awk '$2 == "disk" {print $1}' | tail -n 1 || true)
    fi
    [[ -n "$dev" ]] || dev=$(basename "$src")
    DISK_KIND=$(disk_kind_from_name "$dev")
    dev_note="$dev"
    ax_metric generation disk_rotational "$(read_sysfs "/sys/block/${dev}/queue/rotational")"
    ax_metric generation disk_model "$(read_sysfs "/sys/block/${dev}/device/model")"
    DISK_WC=$(read_sysfs "/sys/block/${dev}/queue/write_cache")
    ax_metric generation disk_write_cache "$DISK_WC"
  fi
  ax_metric generation disk_device "$dev_note"
  ax_metric generation disk_kind "$DISK_KIND"
}

# ---------------------------------------------------------------------------
# Measurements
# ---------------------------------------------------------------------------
measure_cpu_single() {
  local i raw v fails=0 last=""
  if ! have sysbench; then
    ax_reason cpu_clock "1-thread CPU speed not measured: $(why_tool sysbench)"
    ax_reason dilution "run-to-run variation not measured: $(why_tool sysbench)"
    return 0
  fi
  for ((i = 1; i <= CPU_REPEATS; i++)); do
    raw="$RAW_DIR/sysbench_cpu_1thread_${i}.txt"
    if run_to "$raw" "$raw.err" sysbench cpu --threads=1 --cpu-max-prime=20000 --time="$CPU_SINGLE_SEC" run; then
      v=$(sysbench_eps "$raw")
      if [[ -n "$v" ]]; then SINGLE_RUNS+=("$v"); else fails=$((fails + 1)); last="no 'events per second' line in the output"; fi
    else
      fails=$((fails + 1))
      last=$(err_tail "$raw.err" "$raw")
    fi
  done
  if [[ ${#SINGLE_RUNS[@]} -eq 0 ]]; then
    ax_reason cpu_clock "1-thread CPU speed not measured: sysbench failed (${last})"
    ax_reason dilution "run-to-run variation not measured: sysbench failed (${last})"
    return 0
  fi
  if [[ "$fails" -gt 0 ]]; then
    ax_reason cpu_clock "${fails} of ${CPU_REPEATS} 1-thread sysbench runs failed (${last})"
  fi
  ax_measured cpu_clock
}

measure_sustained() {
  local raw="$RAW_DIR/sysbench_cpu_sustained.txt" statf="$RAW_DIR/proc_stat.txt" mhzf="$RAW_DIR/mhz_series.txt"
  local interval rc=0 split n
  if ! have sysbench; then
    ax_reason cpu_clock "sustained all-vCPU run not measured: $(why_tool sysbench)"
    ax_reason dilution "steal time and sustained interval variation not measured: $(why_tool sysbench)"
    return 0
  fi
  interval=$((SUSTAINED_SEC >= 30 ? 5 : 1))
  : >"$statf"
  : >"$mhzf"
  start_recorder "$statf" "$mhzf"
  run_to "$raw" "$raw.err" sysbench cpu --threads="$VCPUS" --cpu-max-prime=20000 --time="$SUSTAINED_SEC" --report-interval="$interval" run || rc=$?
  grep -m1 '^cpu ' /proc/stat >>"$statf" || true
  stop_recorder
  if [[ "$rc" -ne 0 ]]; then
    ax_reason cpu_clock "sustained all-vCPU run failed: $(err_tail "$raw.err" "$raw")"
    ax_reason dilution "steal time and sustained interval variation not measured: sysbench failed"
    return 0
  fi

  MHZ_LOAD=$(series_mid "$mhzf")
  if [[ -n "$MHZ_LOAD" ]]; then ax_metric cpu_clock mhz_under_load "$MHZ_LOAD" MHz; else ax_metric cpu_clock mhz_under_load "not exposed"; fi

  split=$(sysbench_interval_eps "$raw" | sustained_split_ratio)
  n=$(sysbench_interval_eps "$raw" | wc -l | tr -d ' ')
  SUST_CV=$(sysbench_interval_eps "$raw" | cv_pct)
  if [[ -n "$split" ]]; then
    read -r SUST_FIRST SUST_LAST SUST_RATIO <<<"$split"
    ax_measured cpu_clock
  else
    ax_reason cpu_clock "sustained_ratio not computed: only ${n} report interval(s) (need 4 or more; use a longer VPS_CHECK_SUSTAINED_SEC)"
  fi

  local stats
  stats=$(steal_stats "$statf")
  if [[ -n "$stats" ]]; then
    read -r STEAL_AVG STEAL_MAX STEAL_N <<<"$stats"
    ax_measured dilution
  else
    ax_reason dilution "steal time not computed: fewer than 2 samples of /proc/stat were recorded"
  fi
}

measure_memory() {
  local variant threads block i raw v out_list
  if ! have sysbench; then
    ax_reason generation "memory bandwidth not measured: $(why_tool sysbench)"
    ax_reason dilution "memory bandwidth variation not measured: $(why_tool sysbench)"
    return 0
  fi
  for variant in 1 all; do
    if [[ "$variant" == 1 ]]; then threads=1; else threads=$VCPUS; fi
    block=$(mem_block_mib "$MEM_AVAIL_MIB" "$threads")
    out_list=()
    for ((i = 1; i <= MEM_REPEATS; i++)); do
      raw="$RAW_DIR/sysbench_mem_${variant}_${i}.txt"
      if run_to "$raw" "$raw.err" sysbench memory --threads="$threads" --memory-oper=write --memory-access-mode=seq \
        --memory-block-size="${block}M" --memory-total-size=1000T --time="$MEM_SEC" run; then
        v=$(sysbench_mem_mibs "$raw")
        if [[ -n "$v" ]]; then out_list+=("$v"); fi
      fi
    done
    if [[ ${#out_list[@]} -eq 0 ]]; then
      ax_reason generation "memory bandwidth (${threads} thread(s)) not measured: sysbench failed ($(err_tail "$RAW_DIR/sysbench_mem_${variant}_1.txt.err" "$RAW_DIR/sysbench_mem_${variant}_1.txt"))"
      continue
    fi
    if [[ "$variant" == 1 ]]; then MEM1_RUNS=("${out_list[@]}"); MEM1_BLOCK=$block; else MEMN_RUNS=("${out_list[@]}"); MEMN_BLOCK=$block; fi
    ax_measured generation
  done
}

# fio_run JOBNAME OUTBASE ARGS...: run fio with JSON output, keep raw JSON.
fio_run() {
  local name="$1" base="$2" rc=0
  shift 2
  local out="$RAW_DIR/${base}.json" err="$RAW_DIR/${base}.err"
  run_to "$out" "$err" fio --name="$name" --output-format=json "$@" || rc=$?
  # fio can print notes before the JSON object; keep only the object.
  if [[ -s "$out" ]]; then
    sed -n '/^{/,$p' "$out" >"$out.tmp" && mv "$out.tmp" "$out"
  fi
  return "$rc"
}

measure_disk_read() {
  local i f p v rc
  local file="$WORK_DIR/$READ_FILE_NAME"
  if ! have fio; then
    ax_reason generation "4K QD1 read latency not measured: $(why_tool fio)"
    ax_reason dilution "disk jitter not measured: $(why_tool fio)"
    return 0
  fi
  if [[ "$DIR_OK" -ne 1 ]]; then
    ax_reason generation "4K QD1 read latency not measured: ${DIR_WHY}"
    ax_reason dilution "disk jitter not measured: ${DIR_WHY}"
    return 0
  fi
  for ((i = 1; i <= FIO_REPEATS; i++)); do
    rc=0
    fio_run read_4k_qd1 "fio_read_4k_qd1_${i}" --directory="$WORK_DIR" --filename="$READ_FILE_NAME" --rw=randread --bs=4k --iodepth=1 --direct=1 \
      --ioengine=libaio --time_based --ramp_time="$FIO_RAMP_SEC" --runtime="$FIO_SEC" --size="${DISK_SIZE_MB}M" || rc=$?
    if [[ "$rc" -ne 0 ]]; then
      ax_reason generation "4K QD1 read run ${i} failed: $(err_tail "$RAW_DIR/fio_read_4k_qd1_${i}.err" "$RAW_DIR/fio_read_4k_qd1_${i}.json")"
      ax_reason dilution "disk jitter: 4K QD1 read run ${i} failed"
      break
    fi
    if ! have jq; then
      ax_reason generation "4K QD1 read latency not extracted: $(why_tool jq) (fio JSON kept in raw/)"
      ax_reason dilution "disk jitter not extracted: $(why_tool jq)"
      break
    fi
    v=$(fio_lat_us "$RAW_DIR/fio_read_4k_qd1_${i}.json" read || true)
    if [[ -n "$v" ]]; then
      read -r f p <<<"$v"
      READ_P50_RUNS+=("$f")
      READ_P99_RUNS+=("$p")
    else
      ax_reason generation "4K QD1 read run ${i}: no latency percentiles in the fio JSON"
    fi
  done
  rm -f "$file"
  if [[ ${#READ_P50_RUNS[@]} -gt 0 ]]; then
    ax_measured generation
    ax_measured dilution
  fi
}

measure_fsync() {
  local file="$WORK_DIR/$FSYNC_FILE_NAME" rc=0 v
  if ! have fio; then
    ax_reason storage_role "durable-write latency not measured: $(why_tool fio)"
    return 0
  fi
  if [[ "$DIR_OK" -ne 1 ]]; then
    ax_reason storage_role "durable-write latency not measured: ${DIR_WHY}"
    return 0
  fi
  fio_run fdatasync_4k fio_fdatasync_4k --directory="$WORK_DIR" --filename="$FSYNC_FILE_NAME" --rw=write --bs=4k --ioengine=sync --fdatasync=1 \
    --size="${FSYNC_SIZE_MB}M" --time_based --runtime="$FSYNC_SEC" || rc=$?
  rm -f "$file"
  if [[ "$rc" -ne 0 ]]; then
    ax_reason storage_role "durable-write latency not measured: fio failed ($(err_tail "$RAW_DIR/fio_fdatasync_4k.err" "$RAW_DIR/fio_fdatasync_4k.json"))"
    return 0
  fi
  if ! have jq; then
    ax_reason storage_role "durable-write latency not extracted: $(why_tool jq) (fio JSON kept in raw/)"
    return 0
  fi
  v=$(fio_lat_us "$RAW_DIR/fio_fdatasync_4k.json" sync || true)
  if [[ -z "$v" ]]; then
    ax_reason storage_role "durable-write latency not found in the fio JSON (sync latency percentiles missing)"
    return 0
  fi
  read -r FSYNC_P50 FSYNC_P99 <<<"$v"
  ax_measured storage_role
}

measure_network() {
  local t i=0 raw rc line host loss snt last avg best wrst sd hops nb answered=0
  if [[ ${#TARGETS[@]} -eq 0 ]]; then
    AX_STATUS[network_path]="not_requested"
    ax_note network_path targets "No --target given: pass the server you will connect to (--target HOST) to measure the path to it."
    return 0
  fi
  if ! have mtr; then
    ax_reason network_path "path not measured: $(why_tool mtr)"
    return 0
  fi
  for t in "${TARGETS[@]}"; do
    i=$((i + 1))
    raw="$RAW_DIR/mtr_${i}.txt"
    rc=0
    run_to "$raw" "$raw.err" mtr -r -w -n -c "$MTR_COUNT" "$t" || rc=$?
    if [[ "$rc" -ne 0 ]]; then
      ax_reason network_path "mtr to ${t} failed: $(err_tail "$raw.err" "$raw")"
      continue
    fi
    line=$(mtr_last_hop "$raw")
    if [[ -z "$line" ]]; then
      ax_reason network_path "mtr to ${t}: no hop lines found in the output"
      continue
    fi
    read -r host loss snt last avg best wrst sd hops <<<"$line"
    nb=$(network_target_branch "$host" "$loss")
    if [[ "$nb" == "no_answer" ]]; then
      # Nothing came back, so the 0.0 values mtr prints are not latencies.
      NET_JSON+=("{\"target\":$(json_str "$t"),\"last_hop\":$(json_str "$host"),\"loss_pct\":${loss},\"sent\":${snt},\"last_ms\":null,\"avg_ms\":null,\"best_ms\":null,\"worst_ms\":null,\"stdev_ms\":null,\"hops\":${hops}}")
      NET_DISP+=("${t}: hops=${hops} loss=${loss}% no answer, latency not measured (${snt} probes)")
      ax_reason network_path "$(network_target_meaning "$nb" "$t")"
    else
      answered=$((answered + 1))
      NET_JSON+=("{\"target\":$(json_str "$t"),\"last_hop\":$(json_str "$host"),\"loss_pct\":${loss},\"sent\":${snt},\"last_ms\":${last},\"avg_ms\":${avg},\"best_ms\":${best},\"worst_ms\":${wrst},\"stdev_ms\":${sd},\"hops\":${hops}}")
      NET_DISP+=("${t}: hops=${hops} loss=${loss}% avg=${avg}ms best=${best}ms worst=${wrst}ms stdev=${sd}ms (${snt} probes)")
    fi
    # no_answer is already the reason above; the other branches add a note.
    if [[ "$nb" != "no_answer" ]]; then ax_note network_path "$t" "$(network_target_meaning "$nb" "$t")" "$nb"; fi
  done
  if [[ ${#NET_JSON[@]} -gt 0 ]]; then
    if [[ "$answered" -gt 0 ]]; then ax_measured network_path; fi
    local joined="" d disp=""
    for d in "${NET_JSON[@]}"; do joined+="${joined:+,}$d"; done
    for d in "${NET_DISP[@]}"; do disp+="${disp:+; }$d"; done
    ax_metric_json network_path targets "[${joined}]" "$disp"
  fi
}

# ---------------------------------------------------------------------------
# Assemble metrics and meanings
# ---------------------------------------------------------------------------
derive_axes() {
  local m cv p50 p99 scal single_med dk_branch dk_meaning sc_branch sr_branch
  single_med=$(printf '%s\n' "${SINGLE_RUNS[@]+"${SINGLE_RUNS[@]}"}" | sed '/^$/d' | median)

  # Axis 1
  if [[ -n "$single_med" ]]; then
    ax_metric cpu_clock single_thread_events_per_sec_median "$single_med" events/s
    ax_metric_json cpu_clock single_thread_events_per_sec_runs "$(json_num_array "${SINGLE_RUNS[@]}")" "$(join_comma "${SINGLE_RUNS[@]}")"
    ax_note cpu_clock single_thread_events_per_sec_median "sysbench cpu with max-prime 20000 on one thread (the same profile as node_bench threads=1); compare it across machines."
  fi
  ax_note cpu_clock mhz_under_load "$(mhz_meaning "$MHZ_IDLE" "$MHZ_LOAD")"
  if [[ -n "$SUST_RATIO" ]]; then
    ax_metric cpu_clock sustained_first_events_per_sec "$SUST_FIRST" events/s
    ax_metric cpu_clock sustained_last_events_per_sec "$SUST_LAST" events/s
    ax_metric cpu_clock sustained_ratio "$SUST_RATIO"
    ax_note cpu_clock sustained_ratio "$(sustained_meaning "$(sustained_branch "$SUST_RATIO")")" "$(sustained_branch "$SUST_RATIO")"
  fi
  ax_note cpu_clock cpufreq_scaling_driver "cpufreq values are what this machine exposes; a guest usually exposes none because the host manages the clock."

  # Axis 2
  if [[ ${#MEM1_RUNS[@]} -gt 0 ]]; then
    m=$(printf '%s\n' "${MEM1_RUNS[@]}" | median)
    ax_metric generation mem_write_1thread_median "$m" MiB/s
    ax_metric generation mem_block_1thread "${MEM1_BLOCK}" MiB
  fi
  if [[ ${#MEMN_RUNS[@]} -gt 0 ]]; then
    m=$(printf '%s\n' "${MEMN_RUNS[@]}" | median)
    ax_metric generation mem_write_all_threads_median "$m" MiB/s
    ax_metric generation mem_block_all_threads "${MEMN_BLOCK}" MiB
  fi
  if [[ ${#MEM1_RUNS[@]} -gt 0 || ${#MEMN_RUNS[@]} -gt 0 ]]; then
    ax_note generation mem_write_1thread_median "sysbench memory sequential write with a large block; for STREAM-class numbers use node_bench."
  fi
  if [[ ${#READ_P50_RUNS[@]} -gt 0 ]]; then
    p50=$(printf '%s\n' "${READ_P50_RUNS[@]}" | median)
    p99=$(printf '%s\n' "${READ_P99_RUNS[@]}" | median)
    ax_metric generation read_4k_qd1_p50_us "$p50" us
    ax_metric generation read_4k_qd1_p99_us "$p99" us
    ax_note generation read_4k_qd1_p50_us "Median of ${#READ_P50_RUNS[@]} run(s) of 4K random reads, queue depth 1, direct I/O (the same profile as node_bench fio_4k_randread_qd1)."
  fi
  dk_branch=$(disk_kind_branch "${DISK_KIND:-not resolvable}")
  dk_meaning=$(disk_kind_meaning "$dk_branch")
  ax_note generation disk_kind "$dk_meaning" "$dk_branch"

  # Axis 3
  if [[ -n "$STEAL_AVG" ]]; then
    ax_metric dilution steal_avg_pct "$STEAL_AVG" %
    ax_metric dilution steal_max_pct "$STEAL_MAX" %
    ax_metric dilution steal_intervals "$STEAL_N"
    ax_note dilution steal_avg_pct "$(steal_meaning "$STEAL_AVG" "$STEAL_MAX")"
  fi
  cv=$(printf '%s\n' "${SINGLE_RUNS[@]+"${SINGLE_RUNS[@]}"}" | sed '/^$/d' | cv_pct)
  if [[ -n "$cv" ]]; then
    ax_metric dilution single_thread_cv_pct "$cv" %
    ax_note dilution single_thread_cv_pct "$(cv_meaning "1-thread CPU" "$cv")"
  fi
  if [[ -n "$SUST_CV" ]]; then
    ax_metric dilution sustained_interval_cv_pct "$SUST_CV" %
    ax_note dilution sustained_interval_cv_pct "$(cv_meaning "Sustained all-vCPU intervals" "$SUST_CV")"
  fi
  if [[ ${#MEM1_RUNS[@]} -gt 1 ]]; then
    cv=$(printf '%s\n' "${MEM1_RUNS[@]}" | cv_pct)
    ax_metric dilution mem_write_1thread_cv_pct "$cv" %
    ax_note dilution mem_write_1thread_cv_pct "$(cv_meaning "Memory bandwidth (1 thread)" "$cv")"
  fi
  if [[ ${#MEMN_RUNS[@]} -gt 1 ]]; then
    cv=$(printf '%s\n' "${MEMN_RUNS[@]}" | cv_pct)
    ax_metric dilution mem_write_all_threads_cv_pct "$cv" %
    ax_note dilution mem_write_all_threads_cv_pct "$(cv_meaning "Memory bandwidth (all threads)" "$cv")"
  fi
  if [[ -n "$SUST_FIRST" && -n "$single_med" ]]; then
    scal=$(awk -v f="$SUST_FIRST" -v v="$VCPUS" -v s="$single_med" 'BEGIN{ if (v * s > 0) printf "%.2f", f / (v * s) }')
    if [[ -n "$scal" ]]; then
      ax_metric dilution thread_scaling "$scal"
      sc_branch=$(scaling_branch "$scal" "$THREADS_PER_CORE")
      ax_note dilution thread_scaling "$(scaling_meaning "$sc_branch" "$THREADS_PER_CORE")" "$sc_branch"
    fi
  fi
  if [[ ${#READ_P99_RUNS[@]} -gt 0 ]]; then
    local pmin pmax ratio
    pmin=$(printf '%s\n' "${READ_P99_RUNS[@]}" | vmin)
    pmax=$(printf '%s\n' "${READ_P99_RUNS[@]}" | vmax)
    ratio=$(awk -v a="$pmin" -v b="$pmax" 'BEGIN{ if (a > 0) printf "%.2f", b / a }')
    ax_metric dilution read_4k_qd1_p99_min_us "$pmin" us
    ax_metric dilution read_4k_qd1_p99_max_us "$pmax" us
    if [[ -n "$ratio" ]]; then ax_metric dilution read_4k_qd1_p99_max_over_min "$ratio"; fi
    ax_note dilution read_4k_qd1_p99_max_over_min "Spread of the 99th-percentile read latency across runs; a larger ratio means a less steady disk."
  fi
  ax_note dilution network "Network jitter and loss are in the network_path axis (StDev and loss per target); no separate measurement is made here."

  # Axis 5
  if [[ -n "$FSYNC_P50" ]]; then
    ax_metric storage_role fdatasync_4k_p50_us "$FSYNC_P50" us
    ax_metric storage_role fdatasync_4k_p99_us "$FSYNC_P99" us
    ax_note storage_role fdatasync_4k_p50_us "Latency of a 4K write followed by fdatasync: how long a durable write takes."
  fi
  if [[ ${#READ_P50_RUNS[@]} -gt 0 ]]; then
    ax_metric storage_role read_4k_qd1_p50_us "$p50" us
  fi
  ax_metric storage_role disk_kind "${DISK_KIND:-not resolvable}"
  ax_note storage_role disk_kind "$dk_meaning" "$dk_branch"
  if [[ -n "$DISK_WC" ]]; then ax_metric storage_role disk_write_cache "$DISK_WC"; fi
  if [[ ${#READ_P50_RUNS[@]} -gt 0 || -n "$FSYNC_P50" ]]; then
    sr_branch=$(storage_role_branch "${p50:-}" "$FSYNC_P50")
    ax_metric storage_role hint "$(storage_role_meaning "$sr_branch")"
    ax_note storage_role hint "A hint from latency alone, not a statement about how the provider builds its storage." "$sr_branch"
  fi
}

finalize_axes() {
  local a
  RC=0
  for a in "${AXES[@]}"; do
    if [[ "${AX_STATUS[$a]}" == "not_requested" ]]; then continue; fi
    if [[ -z "${AX_REASONS[$a]}" ]]; then
      AX_STATUS[$a]="measured"
    elif [[ "${AX_MEASURED[$a]}" -eq 1 ]]; then
      AX_STATUS[$a]="partial"
      RC=3
    else
      AX_STATUS[$a]="skipped"
      RC=3
    fi
  done
}

# ---------------------------------------------------------------------------
# Output
# ---------------------------------------------------------------------------
write_report() {
  local f="$RESULT_DIR/report.txt" a k line metric meaning _
  {
    echo "vps_check ${VPS_CHECK_VERSION}  (schema ${VPS_CHECK_SCHEMA}, ${PROFILE} profile)"
    echo "Host: ${HOSTNAME_S}   Kernel: ${KERNEL}   Arch: ${ARCH}"
    echo "Virtualization: ${VIRT}   vCPUs: ${VCPUS}   Threads per core: ${THREADS_PER_CORE}   Memory: ${MEM_TOTAL_MIB} MiB"
    echo "Started: ${STARTED_AT}   Finished: ${FINISHED_AT}   Elapsed: ${ELAPSED}s"
    if [[ ${#TARGETS[@]} -gt 0 ]]; then echo "Targets: ${TARGETS[*]}"; else echo "Targets: none"; fi
    if [[ -n "$CONTAINER_NOTE" ]]; then echo "Note: ${CONTAINER_NOTE}"; fi
    echo
    echo "Each value below is what this machine could see and measure. A line starting"
    echo "with '->' says what the value means. There is no score, rank or verdict."
    for a in "${AXES[@]}"; do
      echo
      echo "[$(axis_title "$a")]  (${a})  status: ${AX_STATUS[$a]}"
      if [[ -n "${AX_KEYS[$a]}" ]]; then
        while IFS= read -r k; do
          printf '  %-38s %s\n' "${k}:" "${AX_MDISP["$a|$k"]}"
        done <<<"${AX_KEYS[$a]}"
      fi
      if [[ -n "${AX_NOTES[$a]}" ]]; then
        while IFS=$'\t' read -r metric meaning _; do
          echo "  -> ${metric}: ${meaning}"
        done <<<"${AX_NOTES[$a]}"
      fi
      if [[ -n "${AX_REASONS[$a]}" ]]; then
        while IFS= read -r line; do echo "  skipped: ${line}"; done <<<"${AX_REASONS[$a]}"
      fi
    done
    echo
    echo "Files: report.txt  result.json  commands.log  raw/   (exit code ${RC})"
  } >"$f"
}

json_string_list() { # newline-separated text -> ["a","b"]
  local out="" line
  if [[ -n "$1" ]]; then
    while IFS= read -r line; do out+="${out:+,}$(json_str "$line")"; done <<<"$1"
  fi
  printf '[%s]' "$out"
}

write_json() {
  local f="$RESULT_DIR/result.json" a k first all_reasons="" line metric meaning branch
  for a in "${AXES[@]}"; do
    if [[ -n "${AX_REASONS[$a]}" ]]; then
      while IFS= read -r line; do all_reasons+="${all_reasons:+$'\n'}${a}: ${line}"; done <<<"${AX_REASONS[$a]}"
    fi
  done
  {
    printf '{\n'
    printf '  "schema": %s,\n' "$(json_str "$VPS_CHECK_SCHEMA")"
    printf '  "tool_version": %s,\n' "$(json_str "$VPS_CHECK_VERSION")"
    printf '  "started_at": %s,\n' "$(json_str "$STARTED_AT")"
    printf '  "finished_at": %s,\n' "$(json_str "$FINISHED_AT")"
    printf '  "elapsed_sec": %s,\n' "$ELAPSED"
    printf '  "profile": %s,\n' "$(json_str "$PROFILE")"
    printf '  "machine": {"hostname": %s, "kernel": %s, "arch": %s, "virt": %s, "vcpus": %s, "threads_per_core": %s, "mem_total_mib": %s},\n' \
      "$(json_str "$HOSTNAME_S")" "$(json_str "$KERNEL")" "$(json_str "$ARCH")" "$(json_str "$VIRT")" \
      "$VCPUS" "$(json_scalar "$THREADS_PER_CORE")" "$MEM_TOTAL_MIB"
    printf '  "reasons": %s,\n' "$(json_string_list "$all_reasons")"
    printf '  "axes": {\n'
    first=1
    for a in "${AXES[@]}"; do
      if [[ "$first" -eq 0 ]]; then printf ',\n'; fi
      first=0
      printf '    "%s": {\n' "$a"
      printf '      "status": %s,\n' "$(json_str "${AX_STATUS[$a]}")"
      printf '      "reasons": %s,\n' "$(json_string_list "${AX_REASONS[$a]}")"
      printf '      "metrics": {'
      if [[ -n "${AX_KEYS[$a]}" ]]; then
        local mfirst=1
        while IFS= read -r k; do
          if [[ "$mfirst" -eq 0 ]]; then printf ','; fi
          mfirst=0
          printf '\n        %s: %s' "$(json_str "$k")" "${AX_MJSON["$a|$k"]}"
        done <<<"${AX_KEYS[$a]}"
        printf '\n      '
      fi
      printf '},\n'
      printf '      "notes": ['
      if [[ -n "${AX_NOTES[$a]}" ]]; then
        local nfirst=1
        while IFS=$'\t' read -r metric meaning branch; do
          if [[ "$nfirst" -eq 0 ]]; then printf ','; fi
          nfirst=0
          if [[ -n "$branch" ]]; then
            printf '\n        {"metric": %s, "meaning": %s, "branch": %s}' "$(json_str "$metric")" "$(json_str "$meaning")" "$(json_str "$branch")"
          else
            printf '\n        {"metric": %s, "meaning": %s}' "$(json_str "$metric")" "$(json_str "$meaning")"
          fi
        done <<<"${AX_NOTES[$a]}"
        printf '\n      '
      fi
      printf ']\n'
      printf '    }'
    done
    printf '\n  },\n'
    printf '  "exit_code": %s\n' "$RC"
    printf '}\n'
  } >"$f"
}

main() {
  set -Eeuo pipefail
  init_state
  parse_args "$@"
  apply_profile
  [[ "$(uname -s 2>/dev/null)" == "Linux" ]] || die 1 "vps_check supports Linux only."
  setup_results_dir
  trap cleanup EXIT
  trap 'on_signal INT 130' INT
  trap 'on_signal TERM 143' TERM
  trap 'on_signal HUP 129' HUP
  print_plan
  ensure_tools
  observe_machine
  prepare_dir
  measure_cpu_single
  measure_sustained
  measure_memory
  measure_disk_read
  measure_fsync
  measure_network
  derive_axes
  finalize_axes
  FINISHED_AT=$(date -u +"%Y-%m-%dT%H:%M:%SZ")
  ELAPSED=$(($(date +%s) - START_EPOCH))
  write_report
  write_json
  echo
  cat "$RESULT_DIR/report.txt"
  echo
  echo "Results: ${RESULT_DIR}"
  exit "$RC"
}

if [[ "${VPS_CHECK_SOURCE_ONLY:-0}" == "1" ]]; then
  # Sourced by tests: functions are defined, main does not run. `return` only
  # works when sourced; `exit` covers the case of being executed with the flag.
  # shellcheck disable=SC2317
  return 0 2>/dev/null || exit 0
fi

main "$@"
