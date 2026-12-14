# Opening a large project

On December 13, 2026, zdit and Zed opened the same VS Code source tree on the same Mac. Each editor ran once to warm the caches. The tables show the next five runs per editor, alternating between editors. These are warm launches, not cold starts.

## Medians

| Metric | zdit `18effcf` | Zed 1.30.2 |
|---|---:|---:|
| First visible window | 0.18 s | 0.29 s |
| Time until CPU settled | 0.20 s | 0.97 s |
| CPU time until settled | 0.30 s | 3.00 s |
| Peak memory footprint | 123 MiB | 183 MiB |
| Peak resident set size (RSS) | 133 MiB | 277 MiB |
| Footprint at 90 s | 116 MiB | 172 MiB |
| RSS at 90 s | 113 MiB | 223 MiB |
| Sum of individual peak footprints | 159 MiB | 396 MiB |
| Sum of individual peak RSS values | 173 MiB | 641 MiB |
| Idle CPU, 60 to 90 s | 0.0% | 0.7% |
| Quit | 0.04 s | 0.47 s |

## What the numbers mean

A visible window does not mean the first frame is complete. A quiet CPU does not mean every feature is ready. The editors do different work at launch.

zdit lists files through Git, builds the tree, shows the root README, and reads Git status. It does not start an extension host or a language server. It builds the project symbol index on demand. In a separate headless run with `--bench`, the first symbols appeared after 7 ms and the index took 7.3 s to finish (334,487 symbols in 18,041 files). That work is not in the launch times above.

- **First visible window:** elapsed time from launch to the first on-screen layer-0 window wider than 400 points owned by the launched process.
- **Time until CPU settled:** elapsed time from launch to the start of the first two seconds after the window appeared in which the process tree used less than 10% of one core in every half-second interval.
- **CPU time until settled:** CPU seconds consumed by the process tree up to that point, not elapsed time.
- **Memory:** the harness sampled `proc_pid_rusage` every 250 ms and on process creation and exit. Footprint measures memory charged to the processes by macOS. RSS counts resident memory. A tree peak is the largest simultaneous sum across processes. Individual peaks can occur at different times, so their sum can be higher.
- **Idle CPU:** average process-tree CPU usage from 60 to 90 seconds after launch, as a percentage of one core. Results are rounded to one decimal place.
- **Quit:** time from the quit Apple event until all processes in the tree exited.

## Setup

- MacBook Pro, Apple M2 Max (12 CPU cores), 32 GB RAM, macOS 26.5.2. Other apps were running. One-minute load averages ranged from 2.5 to 6.6.
- VS Code `1.148.0` at `661626d0e72f`, shallow clone, 21,627 tracked files, no `node_modules`.
- zdit: optimized `./build.sh` build, launched directly with isolated preferences, recent projects, and ZDX home. No ZDX engine.
- Zed: separate user data directory, AI, automatic updates, and telemetry disabled.
- Harness: `rokartur/rscode` at `689638dbeb91`, unmodified `port/tools/bench` and its Zed launcher. Settings: `RUNS=5`, `IDLE_FROM=60`, `IDLE_SECONDS=30`.

## Samples in run order

Each column lists the five measurements for that editor, excluding the warm-up.

| Metric | zdit | Zed |
|---|---|---|
| First visible window (s) | 0.16 0.18 0.22 0.19 0.17 | 0.25 0.34 0.26 0.29 0.61 |
| Time until CPU settled (s) | 0.19 0.20 0.25 0.21 0.20 | 0.97 1.02 0.90 0.93 1.28 |
| CPU time until settled (s) | 0.28 0.30 0.39 0.31 0.29 | 3.00 3.16 3.07 2.96 2.67 |
| Peak footprint (MiB) | 123 123 123 122 122 | 183 185 178 182 185 |
| Peak RSS (MiB) | 136 133 133 133 133 | 276 279 277 276 279 |
| Footprint at 90 s (MiB) | 117 116 116 116 116 | 173 173 168 172 172 |
| RSS at 90 s (MiB) | 114 113 114 113 113 | 224 224 223 223 223 |
| Sum of peak footprints (MiB) | 146 160 165 159 151 | 396 349 401 352 405 |
| Sum of peak RSS values (MiB) | 158 174 179 173 163 | 641 542 667 547 664 |
| Idle CPU (%) | 0.0 0.0 0.0 0.0 0.0 | 0.6 0.7 0.6 0.7 0.7 |
| Quit (s) | 0.03 0.03 0.04 0.04 0.08 | 0.46 0.47 0.48 0.47 0.41 |