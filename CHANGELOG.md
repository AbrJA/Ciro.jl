# Changelog

All notable changes to this project are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and this project
adheres to [Semantic Versioning](https://semver.org/).

## [Unreleased]

### Added

- Native ABI handshake: `ciro_abi_version()` in `lib/ciro.c` is checked by
  `Backend.__init__`; a missing/mismatched library disables `:uring` with a
  clear warning and `:auto` falls back to `:sockets`.
- Versioned gap report, execution plan and benchmark baselines
  (`docs/INFORME_GAPS.md`, `docs/PLAN_GAPS.md`, `docs/BENCHMARKS.md`,
  `benchmarks/`); `.gitignore` now tracks the harness while keeping build and
  scratch artifacts out.
- `benchmarks/e2e_bench.jl`: self-contained keep-alive benchmark reporting
  throughput, p50/p95/p99 and errors (informational, not a CI gate).
- Strict end-to-end allocation budgets in `benchmarks/alloc_bench.jl`
  (`pipeline static` / `pipeline param`).
- CI gates for allocation budgets, docs build, a single-thread test job and an
  informational benchmark job; Linux CI asserts that the native backend is
  active instead of silently skipped.

### Changed

- io_uring engine tasks are pinned to one Julia thread each with
  `Threads.@threads :static`; `run_eventloop_threaded!` rejects
  `nworkers > Threads.nthreads()`.
- Worker→loop reply queue (`UringIO.replies`) is bounded
  (`max_pending + workers + 64`); synchronous early/shed replies are delivered
  inline on the loop thread and the queue is closed/drained on shutdown.
- `ServerMetrics` counters are sharded per thread (snapshot sums shards) to
  avoid global atomic contention per request.
- `AsyncJob` is parametric over context/catcher/reply types with a function
  barrier in the async worker; `Base.invokelatest` is intentionally retained
  for user handlers/catchers across `start!`/`stop!` cycles.
- `SocketsIO` reuses a per-connection read buffer and a sweep snapshot scratch
  (no `readavailable`/`collect` allocations in the socket loop); `AccessLog`
  reuses a lock-protected escape buffer.
- `ServerRuntime` pads `running` and `conn_count` onto separate cache lines;
  the global connection admission counter stays global to preserve the exact
  server-wide `max_connections` cap.
- `docs/DESIGN_LESSONS.md` resynced with the current API and gates;
  `docs/PROBLEMAS_PENDIENTES.md` and `docs/INFRA_BLOCKED_FEATURES.md` marked
  historical; README and architecture docs document threading, ABI, benchmark
  and AOT/`--trim` status.

### Fixed

- Data race in the cached HTTP `Date` header: publication now uses atomic
  acquire/release fields instead of an unsynchronised `Ref{String}`.
- Buffers passed to `queue_write!` are explicitly kept alive with
  `GC.@preserve` (alongside pending-write ownership) until their CQE.

### Known limitations

- JLL binary distribution is still blocked on the Yggdrasil recipe (PR 16239).
- AOT/`--trim` is not supported or tested in 0.1.0.
- `Base.invokelatest` removal awaits a documented world-age contract and tests
  for repeated `start!`/`stop!` plus handler redefinition.
