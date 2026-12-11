#!/usr/bin/env bats
# Behaviours of vps_check.sh, one test each. Run with run-in-docker.sh.

setup() {
  load helpers
  short_env
  OUT="$BATS_TEST_TMPDIR/results"
  WORK="$BATS_TEST_TMPDIR/work"
  mkdir -p "$WORK"
}

AXES_JSON='["cpu_clock","dilution","generation","network_path","storage_role"]'

@test "one command measures the five axes and writes report.txt and result.json" {
  run bash "$VPS_CHECK" --target 127.0.0.1 --no-install --results-dir "$OUT" --dir "$WORK"
  assert_status 0

  dir="$(result_dir "$OUT")"
  [ -s "$dir/report.txt" ]
  [ -s "$dir/result.json" ]
  [ -s "$dir/commands.log" ]

  jq -e --argjson axes "$AXES_JSON" '
    .schema == "vps_check/v1"
    and ((.axes | keys) == $axes)
    and ([.axes[].status] | all(. == "measured"))
    and .exit_code == 0' "$dir/result.json"
  # no leftover test file from the disk measurements
  [ ! -e "$WORK/vps_check_fio.dat" ]
  [ ! -e "$WORK/vps_check_fsync.dat" ]
}

@test "without --target the network axis is not_requested and the other axes are still measured" {
  run bash "$VPS_CHECK" --no-install --results-dir "$OUT" --dir "$WORK"
  assert_status 0

  dir="$(result_dir "$OUT")"
  jq -e '
    .axes.network_path.status == "not_requested"
    and ([.axes.cpu_clock, .axes.generation, .axes.dilution, .axes.storage_role]
         | all(.status == "measured"))
    and .exit_code == 0' "$dir/result.json"
  grep -q "No --target given" "$dir/report.txt"
}

@test "missing sysbench, fio and mtr skip only their parts with a reason and exit 3" {
  make_path_without "$BATS_TEST_TMPDIR/bin-none" sysbench fio mtr mtr-packet
  run env PATH="$BATS_TEST_TMPDIR/bin-none" /usr/bin/bash "$VPS_CHECK" \
    --target 127.0.0.1 --no-install --results-dir "$OUT" --dir "$WORK"
  assert_status 3

  dir="$(result_dir "$OUT")"
  jq -e '
    ([.axes[].status] | all(. == "skipped"))
    and .exit_code == 3
    and (.machine.vcpus >= 1)
    and (.reasons | length) > 0
    and (.axes.cpu_clock.reasons | join(" ") | contains("sysbench"))
    and (.axes.storage_role.reasons | join(" ") | contains("fio"))
    and (.axes.network_path.reasons | join(" ") | contains("mtr"))' "$dir/result.json"
  [ -s "$dir/report.txt" ]

  # Only fio missing: the parts that do not need it are still measured.
  make_path_without "$BATS_TEST_TMPDIR/bin-nofio" fio
  run env PATH="$BATS_TEST_TMPDIR/bin-nofio" /usr/bin/bash "$VPS_CHECK" \
    --target 127.0.0.1 --no-install --results-dir "$BATS_TEST_TMPDIR/out2" --dir "$WORK"
  assert_status 3
  dir="$(result_dir "$BATS_TEST_TMPDIR/out2")"
  jq -e '
    .axes.cpu_clock.status == "measured"
    and .axes.network_path.status == "measured"
    and .axes.generation.status == "partial"
    and .axes.storage_role.status == "skipped"' "$dir/result.json"
}

@test "recorded /proc/stat and sysbench interval output give the hand-computed steal, CV and sustained_ratio" {
  # shellcheck disable=SC1090  # path is computed from BATS_TEST_DIRNAME
  VPS_CHECK_SOURCE_ONLY=1 source "$VPS_CHECK"

  # Per-interval steal% from fixtures/proc_stat_series.txt (each interval adds
  # 400 ticks; steal grows by 0, 4, 8, 20, 0 => 0, 1, 2, 5, 0 percent).
  # The guest column grows too but is already inside user, so it must not count.
  [ "$(steal_interval_pcts "$FIXTURES/proc_stat_series.txt" | tr '\n' ' ')" = "0.00 1.00 2.00 5.00 0.00 " ]
  [ "$(steal_stats "$FIXTURES/proc_stat_series.txt")" = "1.60 5.00 5" ]

  # fixtures/sysbench_report_interval.txt: 1100 1100 1000 1000 900 900 events/s.
  # mean 1000, sample variance 40000/5 = 8000, sd 89.44 => CV 8.94%.
  # first two 1100, last two 900 => sustained_ratio 900/1100 = 0.82.
  [ "$(sysbench_interval_eps "$FIXTURES/sysbench_report_interval.txt" | tr '\n' ' ')" = "1100.00 1100.00 1000.00 1000.00 900.00 900.00 " ]
  [ "$(sysbench_interval_eps "$FIXTURES/sysbench_report_interval.txt" | cv_pct)" = "8.94" ]
  [ "$(sysbench_interval_eps "$FIXTURES/sysbench_report_interval.txt" | sustained_split_ratio)" = "1100.00 900.00 0.82" ]

  # A ratio above 1 (the run got faster) must not be described as unchanged.
  [ "$(sustained_branch 1.63)" = "rose" ]
  [ "$(sustained_branch 1.00)" = "held" ]

  # Five repeats 1000 1010 990 1005 995: mean 1000, sum of squares 250,
  # sd = sqrt(250/4) = 7.91 => CV 0.79%; median 1000.
  [ "$(printf '%s\n' 1000 1010 990 1005 995 | cv_pct)" = "0.79" ]
  [ "$(printf '%s\n' 1000 1010 990 1005 995 | median)" = "1000.00" ]
}

@test "thread scaling is read together with threads_per_core, so 0.78 on SMT siblings is not called a middle value" {
  # shellcheck disable=SC1090
  VPS_CHECK_SOURCE_ONLY=1 source "$VPS_CHECK"

  [ "$(scaling_branch 0.78 2)" = "smt_siblings" ]
  [ "$(scaling_branch 0.52 2)" = "smt_siblings" ]
  [ "$(scaling_branch 1.00 1)" = "whole_cores" ]
  [ "$(scaling_branch 0.60 1)" = "below_whole_cores" ]
  # threads_per_core unknown: only the ratio range is left to go on.
  [ "$(scaling_branch 0.95 "not exposed")" = "range_whole" ]
  [ "$(scaling_branch 0.60 "not exposed")" = "range_low" ]
  [ "$(scaling_branch 0.78 "not exposed")" = "range_between" ]
  # The real threads_per_core value is part of the sentence.
  [[ "$(scaling_meaning smt_siblings 2)" == *"threads_per_core=2"* ]]
}

@test "sustained_ratio near 1.00 says the speed did not change during this run, with the run length" {
  # shellcheck disable=SC1090
  VPS_CHECK_SOURCE_ONLY=1 source "$VPS_CHECK"

  [ "$(sustained_branch 1.00)" = "held" ]
  [ "$(sustained_branch 0.97)" = "held" ]
  [ "$(sustained_branch 0.53)" = "fell" ]
  [ "$(sustained_branch 0.90)" = "fell_a_little" ]
  [ "$(sustained_branch 1.63)" = "rose" ]
  [ "$(sustained_branch "")" = "no_intervals" ]

  export SUSTAINED_SEC=60
  local b
  for b in held fell fell_a_little rose; do
    [[ "$(sustained_meaning "$b")" == *"60 s run"* ]]
  done
  # The held sentence also names its limit: a burst allowance already spent.
  [[ "$(sustained_meaning held)" == *"--long"* ]]
}

@test "disk_kind is described as the guest's device name, and storage_role carries the same note" {
  # shellcheck disable=SC1090
  VPS_CHECK_SOURCE_ONLY=1 source "$VPS_CHECK"

  [ "$(disk_kind_branch nvme)" = "guest_device_name" ]
  [ "$(disk_kind_branch scsi-or-sata)" = "guest_device_name" ]
  [ "$(disk_kind_branch "not resolvable")" = "not_resolvable" ]

  run bash "$VPS_CHECK" --no-install --results-dir "$OUT" --dir "$WORK"
  assert_status 0
  dir="$(result_dir "$OUT")"
  jq -e '
    ([.axes.generation.notes[], .axes.storage_role.notes[]]
      | map(select(.metric == "disk_kind")) | length) == 2' "$dir/result.json"
}

@test "a target whose last hop never answers is skipped with exit 3 and no latency values" {
  # shellcheck disable=SC1090
  VPS_CHECK_SOURCE_ONLY=1 source "$VPS_CHECK"
  [ "$(network_target_branch "???" 100.0)" = "no_answer" ]
  [ "$(network_target_branch 192.0.2.1 100.0)" = "no_answer" ]
  [ "$(network_target_branch 192.0.2.1 0.0)" = "no_loss" ]
  [ "$(network_target_branch 192.0.2.1 5.0)" = "some_loss" ]

  # A stub mtr prints a recorded report (documentation addresses only), so the
  # result does not depend on the network the test runs on.
  mkdir -p "$BATS_TEST_TMPDIR/stub"
  printf '#!/bin/sh\ncat "%s"\n' "$FIXTURES/mtr_no_answer.txt" >"$BATS_TEST_TMPDIR/stub/mtr"
  chmod +x "$BATS_TEST_TMPDIR/stub/mtr"
  run env PATH="$BATS_TEST_TMPDIR/stub:$PATH" bash "$VPS_CHECK" \
    --target 192.0.2.1 --no-install --results-dir "$OUT" --dir "$WORK"
  assert_status 3

  dir="$(result_dir "$OUT")"
  jq -e '
    .axes.network_path.status == "skipped"
    and (.axes.network_path.metrics.targets[0].avg_ms == null)
    and (.axes.network_path.metrics.targets[0].last_ms == null)
    and (.axes.network_path.reasons | join(" ") | contains("did not answer"))
    and (.axes.cpu_clock.status == "measured")
    and .exit_code == 3' "$dir/result.json"
  if grep -q "avg=0.0ms" "$dir/report.txt"; then return 1; fi
}

@test "storage_role uses fdatasync as well as the read latency to choose its hint" {
  # shellcheck disable=SC1090
  VPS_CHECK_SOURCE_ONLY=1 source "$VPS_CHECK"

  [ "$(storage_role_branch "" 1000)" = "no_read" ]
  [ "$(storage_role_branch 288.8 1073.2)" = "network_like" ]
  [ "$(storage_role_branch 436.2 1925.1)" = "network_like" ]
  [ "$(storage_role_branch 436.2 100)" = "network_like" ]
  [ "$(storage_role_branch 148 185)" = "local_fast" ]
  [ "$(storage_role_branch 148 "")" = "local_read_only" ]
  [ "$(storage_role_branch 150 1200)" = "local_slow_sync" ]
  [ "$(storage_role_branch 250 500)" = "in_between" ]
  [ "$(storage_role_branch 250 "")" = "in_between" ]
}

@test "a run inside a container says so: steal is the host's and vCPUs are the cpuset" {
  # shellcheck disable=SC1090
  VPS_CHECK_SOURCE_ONLY=1 source "$VPS_CHECK"
  [ "$(container_branch 1 0 none)" = "in_container" ]
  [ "$(container_branch 0 1 none)" = "in_container" ]
  [ "$(container_branch 0 0 docker)" = "in_container" ]
  [ "$(container_branch 0 0 none)" = "not_container" ]
  [ "$(container_branch 0 0 "")" = "not_container" ]

  # The test image is a container, so a real short run must carry the note.
  run bash "$VPS_CHECK" --no-install --results-dir "$OUT" --dir "$WORK"
  assert_status 0
  dir="$(result_dir "$OUT")"
  jq -e '.axes.dilution.notes | any(.metric == "container" and .branch == "in_container")' "$dir/result.json"
  grep -q "Running inside a container" "$dir/report.txt"
}

@test "--dir with a character fio reads as a separator or comment is refused with exit 2 and touches nothing" {
  printf 'IMPORTANT-DATA\n' >"$WORK/victim"
  before="$(sha256sum "$WORK/victim")"
  for d in "$WORK/victim:$WORK/d" "$WORK/x;y" "$WORK/p#q" "$WORK/a b" "$WORK/n"$'\n'"z" "-x" ""; do
    run bash "$VPS_CHECK" --no-install --results-dir "$OUT" --dir "$d"
    assert_status 2
  done
  [ "$(sha256sum "$WORK/victim")" = "$before" ]
  [ ! -e "$WORK/x" ]
  [ ! -e "$WORK/p" ]
  [ ! -e "$WORK/d" ]
  # refused before anything ran
  [ ! -e "$OUT" ]
}

@test "the disk test files live in a private vps_check.XXXXXX directory under --dir and are gone afterwards" {
  mkdir -p "$BATS_TEST_TMPDIR/bin"
  cat >"$BATS_TEST_TMPDIR/bin/fio" <<'STUB'
#!/usr/bin/env bash
for a in "$@"; do
  case "$a" in --directory=*) stat -c '%a' "${a#--directory=}" >>"$FIO_DIR_MODES" ;; esac
done
exec /usr/bin/fio "$@"
STUB
  chmod +x "$BATS_TEST_TMPDIR/bin/fio"
  export FIO_DIR_MODES="$BATS_TEST_TMPDIR/modes"
  run env PATH="$BATS_TEST_TMPDIR/bin:$PATH" bash "$VPS_CHECK" --no-install --results-dir "$OUT" --dir "$WORK"
  assert_status 0

  dir="$(result_dir "$OUT")"
  # fio was given the private directory and a relative file name
  grep -Eq -- "--directory=${WORK}/vps_check\.[A-Za-z0-9]{6} " "$dir/commands.log"
  grep -q -- "--filename=vps_check_fio.dat" "$dir/commands.log"
  grep -q -- "--filename=vps_check_fsync.dat" "$dir/commands.log"
  # it was mode 0700 while fio ran (once per fio run)
  [ -s "$FIO_DIR_MODES" ]
  [ "$(sort -u "$FIO_DIR_MODES")" = "700" ]
  # nothing is left under --dir
  [ -z "$(ls -A "$WORK")" ]
}

@test "free space must cover the test files plus 1 GiB or 10% of the file system, and the margin is exact" {
  # shellcheck disable=SC1090
  VPS_CHECK_SOURCE_ONLY=1 source "$VPS_CHECK"
  [ "$(disk_margin_mb 2048)" = "1024" ]
  [ "$(disk_margin_mb 10240)" = "1024" ]
  [ "$(disk_margin_mb 20480)" = "2048" ]
  [ "$(disk_margin_mb 102400)" = "10240" ]

  # 2 GiB file system: need 64+64 MiB of files + 1024 MiB = 1152 MiB; 1100 MiB is not enough
  make_stub_df "$BATS_TEST_TMPDIR/dfbin"
  run env PATH="$BATS_TEST_TMPDIR/dfbin:$PATH" STUB_DF_SIZE_KB=2097152 STUB_DF_AVAIL_KB=1126400 \
    bash "$VPS_CHECK" --no-install --results-dir "$OUT" --dir "$WORK"
  assert_status 3
  dir="$(result_dir "$OUT")"
  jq -e '.axes.storage_role.status == "skipped"
    and (.axes.storage_role.reasons | join(" ") | contains("need 1152 MiB (test files plus 1024 MiB left free), have 1100 MiB"))' "$dir/result.json"
  [ -z "$(ls -A "$WORK")" ]
}

@test "when df gives no number for free space the disk part is skipped with a reason, not measured" {
  make_stub_df "$BATS_TEST_TMPDIR/dfbin"
  run env PATH="$BATS_TEST_TMPDIR/dfbin:$PATH" STUB_DF_SIZE_KB=2097152 STUB_DF_AVAIL_KB=NaN \
    bash "$VPS_CHECK" --no-install --results-dir "$OUT" --dir "$WORK"
  assert_status 3
  dir="$(result_dir "$OUT")"
  jq -e '.axes.storage_role.status == "skipped"
    and (.axes.storage_role.reasons | join(" ") | contains("could not read free space"))
    and (.axes.generation.reasons | join(" ") | contains("could not read free space"))
    and .exit_code == 3' "$dir/result.json"
  [ -z "$(ls -A "$WORK")" ]
}

@test "a HUP to the run's process group has stopped fio and removed the test files by the time it exits 129" {
  export VPS_CHECK_FIO_SEC=30
  set -m
  bash "$VPS_CHECK" --no-install --results-dir "$OUT" --dir "$WORK" >"$BATS_TEST_TMPDIR/hup.out" 2>&1 &
  pid=$!
  set +m
  # wait (up to 2 min) until fio is writing its test file
  ready=0
  for ((n = 0; n < 600; n++)); do
    if compgen -G "$WORK/vps_check.*/vps_check_fio.dat" >/dev/null && [ -n "$(fio_pids)" ]; then
      ready=1
      break
    fi
    sleep 0.2
  done
  if [ "$ready" -ne 1 ]; then
    kill -TERM -- "-$pid" 2>/dev/null || true
    cat "$BATS_TEST_TMPDIR/hup.out"
    return 1
  fi
  kill -HUP -- "-$pid"
  rc=0
  wait "$pid" || rc=$?
  [ "$rc" -eq 129 ]
  # the moment the script has exited, fio is gone and nothing is left under --dir
  [ -z "$(fio_pids)" ]
  [ -z "$(ls -A "$WORK")" ]
}
