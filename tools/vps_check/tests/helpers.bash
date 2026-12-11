# shellcheck shell=bash
# Shared setup for vps_check.bats.
# shellcheck disable=SC2034,SC2154
# SC2034: VPS_CHECK and FIXTURES are read by the bats file that loads this one.
# SC2154: status and output are set by bats' run.

VPS_CHECK="${BATS_TEST_DIRNAME}/../vps_check.sh"
FIXTURES="${BATS_TEST_DIRNAME}/fixtures"

# Short measurement lengths so a whole run takes seconds, not minutes.
short_env() {
  export VPS_CHECK_CPU_SINGLE_SEC=1
  export VPS_CHECK_CPU_REPEATS=2
  export VPS_CHECK_SUSTAINED_SEC=8
  export VPS_CHECK_MEM_SEC=1
  export VPS_CHECK_MEM_REPEATS=2
  export VPS_CHECK_FIO_SEC=2
  export VPS_CHECK_FIO_REPEATS=2
  export VPS_CHECK_FSYNC_SEC=2
  export VPS_CHECK_MTR_COUNT=2
  export VPS_CHECK_DISK_SIZE_MB=64
}

# assert_status N: fail with the captured output when the exit code differs.
assert_status() {
  if [ "$status" -ne "$1" ]; then
    echo "expected exit code $1, got $status"
    echo "$output"
    return 1
  fi
}

# result_dir OUT: the single vps_check_* directory created under OUT.
result_dir() {
  local d
  for d in "$1"/vps_check_*; do
    if [ -d "$d" ]; then
      printf '%s' "$d"
      return 0
    fi
  done
  return 1
}

# make_path_without DIR NAME...: DIR gets a symlink to every executable on the
# system except the named tools, so PATH=DIR hides exactly those tools.
make_path_without() {
  local dir="$1" src f name skip
  shift
  mkdir -p "$dir"
  for src in /usr/local/bin /usr/bin /usr/sbin; do
    for f in "$src"/*; do
      [ -x "$f" ] || continue
      name="${f##*/}"
      skip=0
      for n in "$@"; do
        if [ "$name" = "$n" ]; then skip=1; fi
      done
      if [ "$skip" -eq 0 ] && [ ! -e "$dir/$name" ]; then
        ln -s "$f" "$dir/$name"
      fi
    done
  done
}
