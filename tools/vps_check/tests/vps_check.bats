#!/usr/bin/env bats
# Four behaviours of vps_check.sh, one test each. Run with run-in-docker.sh.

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

  # A ratio above 1 (the run got faster) must not be described as "held".
  [[ "$(sustained_meaning 1.63)" != *held* ]]
  [[ "$(sustained_meaning 1.00)" == *held* ]]

  # Five repeats 1000 1010 990 1005 995: mean 1000, sum of squares 250,
  # sd = sqrt(250/4) = 7.91 => CV 0.79%; median 1000.
  [ "$(printf '%s\n' 1000 1010 990 1005 995 | cv_pct)" = "0.79" ]
  [ "$(printf '%s\n' 1000 1010 990 1005 995 | median)" = "1000.00" ]
}
