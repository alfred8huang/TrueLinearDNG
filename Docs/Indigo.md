# Indigo RAW 9 on iPhone

[简体中文](Indigo.zh-CN.md) · [Trial timings CSV](indigo-raw9.csv) · [Public verification scope](RAW9.md)

A standalone Release probe compared two experimental implementations on an iPhone 16 Pro Max running iOS 27.3. Both used the same 4024 × 3016 Project Indigo DNG. Public release v0.1.0 needs a separate benchmark.

| Full decode | Measured trials per variant | Baseline median | Optimized median | Time saved |
| --- | ---: | ---: | ---: | ---: |
| First image in a fresh process | 4 | 1212.54 ms | 1015.36 ms | 16.26% |
| Warm process with pixel cache cleared | 10 | 857.23 ms | 765.64 ms | 10.68% |

The first image in a fresh process missed the 800 ms target. All ten measured warm runs of the optimized variant finished under 800 ms. One device and one input give limited coverage. Performance on other devices, on ProRAW and after a system reboot remains unmeasured here.

## Comparison protocol

1. Process 512 rows at a time serially for the baseline. With more than 1536 MiB of available memory and more than 2592 image rows, the optimized path double-buffers strips of up to 2592 rows. Core Image renders on one thread while a worker checks the previous strip and converts FP32 to FP16. Keep RAW 9, native resolution, linear Display P3 and the same 17 controls.
2. Prepare the CIContext and output buffer before timing. Measure decoder entry to return, including internal reads, checks and rendering. Exclude app launch, harness input verification and output hashing. Clear the engine pixel cache before every decode. Leave system file caches intact.
3. Interleave variants in CSV trial order. Launch a process for each fresh trial. Run the warm series in one process with one warmup per variant. Exclude rows with warmup equal to 1, then compute median decode_ms by session and variant. Time saved is one minus the optimized median divided by the baseline median.
4. All 30 linear pixel buffers including warmups shared one SHA-256 digest. In separate export runs with normal caching, all 20 HEIF files at 24 MP and all 20 at 48 MP matched their respective baseline file digests. HEIF encoding remains lossy.

## Memory cost

Peak memory in separate export processes rose from 623.6 to 787.9 MiB at 24 MP and from 974.2 to 1139.8 MiB at 48 MP. Neither size triggered a memory warning. Host apps have additional memory costs. Devices with 6 GB of RAM remain untested.

The CSV contains timings and grouping fields for recalculating the table. Repeating the experiment requires an input image and the experimental implementations.
