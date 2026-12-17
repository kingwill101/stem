# Peer hello-world benchmarks: Stem vs durable_queue

Common-harness, same-machine comparison commissioned under plan 13
(benchmarks honesty). Both engines run the same workload shape:
submit N trivial echo tasks at fixed concurrency against in-memory
storage, warm up first, and time submit-to-completion.

## Workload (identical shape, different mechanisms — read before quoting)

- Stem (`bin/stem_bench.dart`): `StemApp.memory()`; per task,
  `handle.run(n)` waits for the typed result through broker + result
  backend, in batches of `concurrency`.
- durable_queue (`bin/durable_bench.dart`):
  `DurableQueue(storage: MemoryQueueStorage(), maxConcurrentTasks: c)`;
  enqueue N tasks and wait until the handler has completed N tasks.

This measures end-to-end submit→completion roundtrips, not raw enqueue
throughput. Stem's path carries more machinery per op by design
(broker + backend + worker pipeline, even in memory); durable_queue's
counts in-process handler completions. Treat the numbers as
"hello-world responsiveness on this machine", not as a throughput
verdict for either engine.

## Run it

```bash
cd benchmark/peer
dart pub get

# JIT
BENCH_RUNTIME=jit dart run bin/stem_bench.dart --tasks 2000 --concurrency 8 --warmup 200
BENCH_RUNTIME=jit dart run bin/durable_bench.dart --tasks 2000 --concurrency 8 --warmup 200

# AOT
dart compile exe bin/stem_bench.dart -o /tmp/stem_bench_aot
dart compile exe bin/durable_bench.dart -o /tmp/durable_bench_aot
BENCH_RUNTIME=aot /tmp/stem_bench_aot --tasks 2000 --concurrency 8 --warmup 200
BENCH_RUNTIME=aot /tmp/durable_bench_aot --tasks 2000 --concurrency 8 --warmup 200
```

Each run prints one JSON line (`engine`, `runtime`, `tasks`,
`concurrency`, `seconds`, `opsPerSecond`, `dart`).

## Recorded run (2026-12-17)

Machine: Intel Core i7-10510U, Linux x86_64 (Manjaro, kernel 7.3.4),
Dart 3.14.2 (stable) linux_x64. Versions: stem (repo checkout),
durable_queue 1.1.3. Single samples per cell except JIT (two samples);
absolute numbers will vary with machine load — rerun for your machine.

| Engine | Runtime | Sample 1 | Sample 2 |
|---|---|---:|---:|
| stem-memory | JIT | 1643.6 ops/s (1.217s) | 521.2 ops/s (3.837s) |
| stem-memory | AOT | 4320.4 ops/s (0.463s) | — |
| durable_queue-memory | JIT | 5133.0 ops/s (0.390s) | 4189.7 ops/s (0.477s) |
| durable_queue-memory | AOT | 23167.5 ops/s (0.086s) | — |

Observations, stated plainly:

- On this workload durable_queue is faster than Stem in both runtimes,
  across both JIT samples. Stem's JIT time varied 3x between samples
  (1.2s vs 3.8s) under machine load; its AOT run was steadier.
- AOT helps both engines substantially (Stem ~2.6x its best JIT sample;
  durable_queue ~4.5x). JIT-vs-AOT numbers are never compared across
  runtimes above; every cell is labelled.
- No peer-speed claim is made beyond this workload/machine. For
  store-backed throughput, use the repo harness in `../README.md`
  (`repodoc benchmark:throughput`), which reports JIT/AOT-labelled
  results per backend store.
