# vps_check

## Overview

`vps_check` is a one-command check for a rented Linux server. Run it on the machine and it measures five things that make two servers with the same spec behave differently, then prints one report you can read in a minute. It takes about 3 to 4 minutes by default.

It works the same on VPS, cloud VMs and bare metal. It is bash only, needs no root by default, and prints every command it runs.

It gives **no score, rank or pass/fail**. Each value comes with one line saying what the value means. The point is to compare two machines measured the same way, not to grade one.

## Run it

Do not run it on a server that is serving production traffic: it keeps every vCPU busy for about 60 s (300 s with `--long`), uses up to about half of the free memory, and writes about 1.3 GiB to disk.

One line, on the server you are testing. Pass the server you will actually connect to with `--target` so the network path is measured:

```bash
curl -fsSL https://raw.githubusercontent.com/ValidatorsDAO/testing-tools/main/tools/vps_check/vps_check.sh | bash -s -- --target <server you will connect to>
```

Or clone first:

```bash
git clone https://github.com/ValidatorsDAO/testing-tools.git
bash testing-tools/tools/vps_check/vps_check.sh --target <server you will connect to>
```

`--target` can be repeated. Without it the network axis is reported as `not_requested` and everything else still runs.

Options:

| Option | Meaning |
|---|---|
| `--target HOST` | Server you will connect to; the path to it is measured with `mtr`. Repeatable. |
| `--dir DIR` | Directory for the disk test files (default `/var/tmp`). Only letters, digits and `/ . _ + -` are accepted, and the value must not start with `-` (exit 2 otherwise): fio reads `:` `;` `#` in a path as separators or comments. The files go in a private `vps_check.XXXXXX` directory made inside it and removed at the end. Needs the test files (about 1.3 GiB) plus 1 GiB or 10% of the file system, whichever is larger, free; otherwise the disk part is skipped with the numbers in the reason. |
| `--long` | Longer measurements: sustained run 300 s, fio 30 s per run, fdatasync 60 s, mtr 100 probes. |
| `--no-install` | Do not install missing tools; skip the parts that need them. |
| `--results-dir DIR` | Where result directories are created (default `$RESULTS_DIR`, else `$HOME/results`). |
| `-h`, `--help` | Show usage. |

The tools it needs are `sysbench`, `fio`, `jq` and (with `--target`) `mtr`. If one is missing, the script installs it only when it is root or `sudo -n` works, and before installing it prints why root is needed and the exact command. With `--no-install`, or when neither root nor passwordless sudo is available, the parts that need the missing tool are reported as `skipped` with the reason and the rest still run.

At the start it prints a plan: each measurement with its expected seconds and the total.

## The five axes

### 1. `cpu_clock` - CPU boost and clock

- Reads the CPU model, vendor, whether a hypervisor flag is present, and the virtualization type.
- Reads the MHz the guest sees (`cpu MHz` in `/proc/cpuinfo`) once before load and once in the middle of the sustained run.
- Reads the cpufreq files if the machine exposes them: `scaling_driver`, `scaling_governor`, `cpuinfo_max_freq`, `scaling_max_freq`, `cpufreq/boost`, `amd_pstate/status`. Missing ones are reported as `not exposed`.
- Runs `sysbench cpu --threads=1 --cpu-max-prime=20000` several times and reports the median events per second. This is the same profile as `node_bench` with `threads=1`, so the numbers can be compared.
- Runs `sysbench cpu` on all vCPUs for the sustained period with a report every few seconds. `sustained_ratio` is the mean of the last two intervals divided by the mean of the first two.

What the values mean: if idle and load MHz are equal, the guest probably sees a fixed nominal value and the 1-thread events per second is the number to compare. A `sustained_ratio` near 1.00 means speed did not change during this run (60 s by default); a clearly lower value means it fell while the load continued (a boost ending, heat or a cap are typical causes). A shared-core or burstable VM whose burst allowance is already spent starts slow and also gives about 1.00, so to see that, compare the 1-thread events per second of two runs taken some time apart, or measure longer with `--long`.

### 2. `generation` - new CPU, RAM, disk?

- Instruction sets present and absent. x86: `avx2 avx512f avx512_vnni avx_vnni vaes vpclmulqdq sha_ni amx_tile`. aarch64: `asimd sve sve2 sha3 i8mm bf16`. Also the L3 cache size and threads per core from `lscpu`.
- Memory write bandwidth with `sysbench memory` (sequential, large block), three runs with one thread and three with all threads, median in MiB/s. The block is 256 MiB, lowered to fit in half of free memory per thread; a small block would fit in cache and would not measure RAM. For STREAM-class numbers use `node_bench`.
- Disk kind behind `--dir`: the parent disk name (`nvme`, `virtio-blk`, `scsi-or-sata`, ...), `rotational`, `model` and `write_cache` from sysfs. This is the device type as the guest sees it: a network-attached cloud disk also appears as an nvme or scsi device, so the name does not tell whether the disk is in the same machine or across a network; the latencies do. If the filesystem is not a plain block device (a container overlay, for example) it says `not resolvable`.
- 4K random read at queue depth 1 with `fio` (direct I/O, libaio), three runs, median p50 and p99 latency in microseconds. This is the same profile as `node_bench` `fio_4k_randread_qd1`, run shorter.
- The network driver of the default-route interface (for example `virtio_net`).

### 3. `dilution` - is the box shared?

- **Steal**: during the sustained run, `/proc/stat` is sampled once a second. Per interval, steal percent is the change in steal divided by the change in `user+nice+system+idle+iowait+irq+softirq+steal` (guest columns are already inside `user`). The report gives the mean and the maximum.
- **Run-to-run variation**: the coefficient of variation (CV%, sample standard deviation over mean) of the 1-thread repeats, the sustained intervals, and the memory bandwidth repeats.
- **Thread scaling**: the first sustained intervals' events per second divided by `vCPUs x` the 1-thread median. It is read together with `threads_per_core`. With 2 or more threads per core the vCPUs are SMT siblings: two vCPUs share one physical core, and how much the second thread adds depends on the CPU and the load (0.5 to 0.8 is common). With 1 thread per core, near 1.00 means each vCPU behaved like a whole core, and a lower value points to a host-side cap or other load. If `threads_per_core` is not exposed, only the ratio is left to go on.
- **Disk steadiness**: the min, max and max/min of the p99 read latency across the QD1 runs.
- Network jitter and loss are not measured again; see axis 4.

A steal of 0 can also mean the hypervisor does not report steal, so 0 does not prove nobody else was running.

### 4. `network_path` - where is it relative to your server?

For each `--target`, `mtr -r -w -n -c 20 HOST` (100 probes with `--long`). The report gives, for the last hop: loss, average, best, worst and standard deviation in milliseconds, and the hop count. There is no default target: only you know which server you will connect to.

If the last hop never answers (`???`, or every probe lost), the target is reported as not answering (ICMP may be filtered): its latency values are `null` in `result.json`, hops and loss are kept, and the axis is `skipped` (or `partial` when another target did answer), so the exit code is 3. Running it again gives the same result.

### 5. `storage_role` - protected or performance storage?

- Runs `fio` 4K writes with `--fdatasync=1` (a write followed by a flush, for 15 s; 60 s with `--long`) and reports the p50 and p99 latency of the sync.
- Combines it with the QD1 read p50 into a one-line **hint**, from latency alone and never a verdict (`disk_kind` is only the guest's device name and is not used):
  - read p50 at or above 400 us: the range often seen on network-attached disks (replicated storage, each access crosses a network);
  - read p50 above 200 us and fdatasync p50 at or above 800 us: the same network-like range (a durable write copied to other machines before it returns is a common reason for that slowness);
  - read p50 at or below 200 us and fdatasync p50 at or below 300 us: local-disk fast reads and quick durable writes (performance-oriented; backups and replication are yours to arrange);
  - read p50 at or below 200 us and fdatasync p50 above 300 us: local-disk reads, but durable writes are slow (common on a drive without a power-protected write cache, or where writes are replicated);
  - otherwise: in between; compare with another machine.

## Rules of thumb

These are the only thresholds in the script (one block of constants at the top of `vps_check.sh`). They choose which meaning line is printed; they do not produce a grade.

| Constant | Value | Used for |
|---|---|---|
| `RT_MHZ_FIXED_PCT` | 1 | idle vs load MHz within this percent: "looks fixed" |
| `RT_SUSTAINED_RISE_MIN` | 1.05 | `sustained_ratio` at or above: "speed rose" |
| `RT_SUSTAINED_HELD_MIN` | 0.95 | `sustained_ratio` at or above (and below the rise value): "speed did not change" |
| `RT_SUSTAINED_DROP_MAX` | 0.85 | `sustained_ratio` at or below: "speed fell" |
| `RT_STEAL_LOW_PCT` | 1 | steal average at or above: "some steal" |
| `RT_STEAL_HIGH_PCT` | 5 | steal average at or above: "notable steal" |
| `RT_CV_STABLE_MAX_PCT` | 3 | CV% at or below: "repeats agreed closely" |
| `RT_CV_VARIABLE_MIN_PCT` | 8 | CV% at or above: "repeats varied noticeably" |
| `RT_SCALING_FULL_MIN` | 0.90 | thread scaling at or above: "whole cores" |
| `RT_SCALING_HALF_MAX` | 0.70 | thread scaling at or below, only when `threads_per_core` is not exposed: "low" |
| `RT_READ_NETWORK_MIN_US` | 400 | read p50 at or above: network-like |
| `RT_READ_LOCAL_MAX_US` | 200 | read p50 at or below: local-disk-like |
| `RT_FSYNC_FAST_MAX_US` | 300 | fdatasync p50 at or below: quick durable write |
| `RT_FSYNC_SLOW_MIN_US` | 800 | fdatasync p50 at or above (with read p50 above 200 us): network-like |

## What a guest can and cannot see

`vps_check` reports what the machine it runs on can see.

- The `cpu MHz` a guest reads is often a fixed nominal value, not the real clock. That is why the 1-thread events per second is the number to compare, not the MHz.
- Many hypervisors do not report steal time. A steal of 0 is a fact about the report, not proof that nobody else was running.
- A cpufreq directory is usually absent in a guest; the host manages the clock. It is reported as `not exposed`, not as a problem.
- Disk kind comes from the guest's device name and sysfs. A virtual disk can be backed by local or network storage, and network-attached cloud disks also show up as nvme or scsi devices; the `storage_role` hint is based on latency only.
- `sustained_ratio` only covers the run itself (60 s by default). A burstable or shared-core VM whose burst allowance is already spent starts slow and reports about 1.00; compare the 1-thread events per second of two runs taken some time apart.
- Inside a container, steal is the whole host's and the vCPU count is the CPUs the container may use (cpuset), not a CPU quota; the report says so on a line near its top.
- One run is a snapshot. Repeat at another time of day, and run the same command on each machine you compare.

## Output

Results go to `${RESULTS_DIR:-$HOME/results}/vps_check_<host>_<UTC time>/`:

| File | Content |
|---|---|
| `report.txt` | the one-page report: each axis with values and a meaning line; skipped parts with the reason |
| `result.json` | the same data for machines |
| `commands.log` | every command that was run (they are also printed as `$ ...`) |
| `raw/` | sysbench and mtr output, fio JSON, `/proc/stat` and MHz recordings |

`result.json`, `report.txt`, `commands.log` and `raw/` contain the host name, interface name, the `--target` addresses and the IPs of hops on the way. Hide them before you publish the files.

Example of the report (invented values; `<host>` is a placeholder):

```text
vps_check 0.1.0  (schema vps_check/v1, default profile)
Host: <host>   Kernel: 6.8.0-00-generic   Arch: x86_64
Virtualization: kvm   vCPUs: 4   Threads per core: 2   Memory: 7937 MiB
Started: 2026-01-01T00:00:00Z   Finished: 2026-01-01T00:03:40Z   Elapsed: 220s
Targets: 203.0.113.10

[1. CPU boost and clock]  (cpu_clock)  status: measured
  single_thread_events_per_sec_median:   1012.40 events/s
  sustained_ratio:                       0.98
  -> sustained_ratio: Speed did not change during this 60 s run. On a shared-core or burstable VM ...
...
[4. Network path to your server]  (network_path)  status: measured
  targets:  203.0.113.10: hops=9 loss=0.0% avg=12.3ms best=11.9ms worst=14.0ms stdev=0.6ms (20 probes)
```

### `result.json` contract

`schema` is `vps_check/v1`. Fields:

```text
schema, tool_version, started_at, finished_at, elapsed_sec, profile ("default" | "long"),
machine { hostname, kernel, arch, virt, vcpus, threads_per_core, mem_total_mib },
reasons [ "<axis>: <text>", ... ],
axes { cpu_clock, generation, dilution, network_path, storage_role }  each =
  { status: "measured" | "partial" | "skipped" | "not_requested",
    reasons [ ... ], metrics { ... }, notes [ { metric, meaning, branch? } ] },
exit_code
```

`branch` in a note is the stable key of the meaning line (for example `smt_siblings`); it is present only where the meaning was chosen by a rule.

`measured`: everything requested was measured (a `--target` that never answers is not "measured": see axis 4). `partial`: some part of the axis was skipped but something was measured. `skipped`: nothing in the axis could be measured (see `reasons`). `not_requested`: only for `network_path` when no `--target` was given.

### Exit codes

| Code | Meaning |
|---|---|
| 0 | everything requested was measured |
| 3 | some part was skipped (missing tool, failed measurement, no space, a `--target` that did not answer); the others ran |
| 1 | cannot continue (not Linux, results directory cannot be created) |
| 2 | bad arguments |

Not passing `--target` does not change the exit code.

## Advanced: shorten or lengthen the run

These environment variables override the profile. They exist so the tests can run in seconds; the defaults are what you should use to compare machines.

| Variable | Default (`--long`) | Meaning |
|---|---|---|
| `VPS_CHECK_CPU_SINGLE_SEC` | 5 | seconds per 1-thread sysbench run |
| `VPS_CHECK_CPU_REPEATS` | 5 | number of 1-thread runs |
| `VPS_CHECK_SUSTAINED_SEC` | 60 (300) | all-vCPU sustained run |
| `VPS_CHECK_MEM_SEC` | 5 | seconds per memory run |
| `VPS_CHECK_MEM_REPEATS` | 3 | memory runs for each of 1 thread and all threads |
| `VPS_CHECK_FIO_SEC` | 10 (30) | seconds per QD1 read run (plus a 2 s ramp) |
| `VPS_CHECK_FIO_REPEATS` | 3 | number of QD1 read runs |
| `VPS_CHECK_FSYNC_SEC` | 15 (60) | fdatasync run |
| `VPS_CHECK_MTR_COUNT` | 20 (100) | mtr probes per target |
| `VPS_CHECK_DISK_SIZE_MB` | 1024 | size of the QD1 read test file |

Values must be positive integers. The sustained run needs at least 4 report intervals to compute `sustained_ratio`.

## Relation to node_bench

`node_bench` is the long, fixed benchmark (thread sweep, STREAM, seven fio profiles over 32 GB). `vps_check` is the short check of five differences and reuses the same CPU and QD1 read profiles so the numbers line up. For a thread sweep, STREAM-class memory numbers or the full disk matrix, use `tools/node_bench/`.

## Tests

The tests use bats and shellcheck inside an Ubuntu 24.04 container, so nothing needs to be installed on your machine except docker:

```bash
bash tools/vps_check/tests/run-in-docker.sh
```

It runs shellcheck on the script and test helpers and then fifteen bats tests: a short run produces `report.txt` and `result.json` with all five axes; without `--target` the network axis is `not_requested`; missing tools skip only their parts with exit 3; recorded `/proc/stat` and sysbench output (in `tests/fixtures/`) give hand-computed steal, CV and `sustained_ratio`; six tests of the meaning lines; and five tests of what the script does to the disk and on a hang-up: a `--dir` with `:`, `;`, `#`, a space, a newline or a leading `-` is refused with exit 2 and an existing file named in it is unchanged, the fio files live in a mode 0700 `vps_check.XXXXXX` directory that is gone afterwards, the free-space need (files plus 1 GiB or 10%) is exact, a `df` that gives no number skips the disk part, and a HUP to the run's process group leaves no fio and no test file and exits 129. Each meaning line is chosen by a function that returns a stable key from the inputs (for example `scaling_branch 0.78 2` returns `smt_siblings`); the tests hold the key, and the sentence can be reworded. A stub `mtr` that prints a recorded report for an address that never answers checks the network case without a network. The parsing functions can be sourced with `VPS_CHECK_SOURCE_ONLY=1`.

## License

Apache License 2.0
