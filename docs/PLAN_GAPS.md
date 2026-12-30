# Plan de cierre de brechas

Deriva de `docs/INFORME_GAPS.md` (IDs M*, C*, Z*, F*, K*, P*).
Convenciones: un commit atómico por tarea; WORKLOG + CHANGELOG cuando el cambio
sea visible; gates verdes entre tareas.

## Gates

- **G1** Suite principal (incluye Aqua + JET + acceptance):
  `JULIA_NUM_THREADS=4 julia --project=. -e 'using Pkg; Pkg.test()'`
- **G2** Budgets de allocations (estricto):
  `julia --project=. benchmarks/alloc_bench.jl`
- **G3** Docs:
  `julia --project=docs docs/make.jl`
- **G4** Benchmark end-to-end (informativo, no bloqueante):
  `julia --project=. benchmarks/e2e_bench.jl`
- **G5** C nativo (si cambia `lib/`): `make -C lib`
- Versión mínima soportada: Julia 1.10 LTS (CI). Validar cambios nuevos en LTS.

---

## Fase 0 — Gobernanza de artefactos y documentación

Objetivo: benchmarks/estándar versionados; docs alineados con la API actual.

- [x] **0.1** `.gitignore`: versionar `docs/INFORME_GAPS.md`,
  `docs/PLAN_GAPS.md`, `docs/DESIGN_LESSONS.md`, `docs/BENCHMARKS.md`;
  des-ignorar `/benchmarks/` manteniendo fuera `benchmarks/khttp/target/` y
  `bench/` (P1/M3).
- [x] **0.2** Resync `docs/DESIGN_LESSONS.md` con el estado real: sin
  `FakeTransport`/`Application`/`TransportToken`/`WSEndpoint`; comandos de gates
  actuales; `benchmarks/alloc_bench.jl`; referencia a INFORME/PLAN (K1).
- [x] **0.3** Marcar `docs/PROBLEMAS_PENDIENTES.md` e
  `docs/INFRA_BLOCKED_FEATURES.md` como históricos/obsoletos (siguen locales) y
  dejar sólo ítems abiertos reales (K1).
- [x] **0.4** Crear `CHANGELOG.md` (Keep a Changelog) con `[Unreleased]` (P2).
- Salida: `git status` limpio de artefactos de build; `G1` y `G3` verdes.

## Fase 1 — Línea base y gates de medición

Objetivo: contrato funcional medido antes de optimizar; techos reproducibles.

- [x] **1.1** `benchmarks/alloc_bench.jl`: agregar budget end-to-end del
  pipeline síncrono (parse head + `_build_request` + `dispatch` static/param con
  `Response` + `serialize_response!` en buffer reutilizado), sin telemetría;
  documentar cada budget con su número base (M2).
- [x] **1.2** `benchmarks/e2e_bench.jl` autocontenido (sin dependencias
  externas): levanta server en subproceso (patrón de `test/acceptance_test.jl`),
  cliente keep-alive con concurrencia fija, duración configurable; reporta
  throughput, p50/p95/p99, errores y opcionalmente allocation pipeline;
  parámetros: backend (`uring`/`sockets`), threads, conexiones, duración;
  cleanup por PID y timeouts (M1, M4).
- [x] **1.3** `docs/BENCHMARKS.md`: metodología, entorno, comandos y línea base
  local (alloc + e2e); aclarar qué no es comparable entre máquinas (M3/M4).
- [x] **1.4** CI (K2):
  - step/bloque `alloc_bench.jl` estricto en el job Linux (G2);
  - job `docs` con `julia --project=docs docs/make.jl` (G3);
  - job `bench` informativo `continue-on-error: true` (G4, duración corta);
  - verificar que en Linux el backend nativo no se omitió (K3).
- [x] **1.5** Z4 contrato: `GC.@preserve` en cada `ccall` de escritura/aaccept y
  en `queue_write!`/`queue_read_reuse!` donde corresponda; documentar en
  `src/Backend/engine.jl` quién mantiene vivo el buffer (`entry.pending`/
  `BufferPool`) y la prohibición de `release!` antes del CQE. Test de contrato
  liviano (sin estrés; el soak va en Fase 4).
- Salida: `G1`, `G2`, `G3`, `G4` corriendo; baseline en `BENCHMARKS.md`.
  Verificado: 1357/1357 en Julia 1.13.5 y 1.10.14; docs build OK.

## Fase 2 — Concurrencia

Objetivo: colas acotadas explícitas, sin data races, menos contención global.

- [x] **2.1 (C7, alto)** Reemplazar el caché de Date con publicación atómica
  correcta (`@atomic` sobre `sec::Int` + `str::String` con `:acquire`/`:release`
  si LTS 1.10 lo soporta; fallback: lock en lectura). Test multihilo leyendo
  mientras se fuerza refresco de segundo. Verificar en Julia 1.10.
  Hecho: `@atomic` fields (soportado en 1.10.14, verificado); test en
  `core_test.jl`.
- [x] **2.2 (C1)** Acotar `UringIO.replies` con capacidad justificada
  (`max_pending + workers + margen`), documentar la política al llenarse
  (bloqueo del worker = backpressure) y cerrar/drenar la cola en shutdown para
  no dejar workers bloqueados en `put!` (los `ack` pendientes se fallan).
  Tests: burst de replies, shutdown con workers encolados.
  Hecho: replies síncronos (early/shed) se entregan inline desde el loop;
  `_drain_done` cierra y drena la cola; test de capacidad/cierre en `core_test`.
- [x] **2.3 (C2)** Shardear `conn_count` por engine/adaptador (contador local +
  agregación en `server_status`/snapshot); sin `atomic_add!` global en
  accept/release. Medir/verificar que `max_connections` sigue siendo exacto.
  Resolución: se mantiene el contador global de admisión (necesario para el
  tope exacto server-wide) pero se lo separa de `running` con padding de cache
  line; las métricas por request sí van shardeadas (2.4). Accept/release no
  está en el path por request.
- [x] **2.4 (C3)** `ServerMetrics` con contadores por shard/thread y snapshot
  agregado (o justificar con medición que no hay contención). Mantener la API
  pública y el conteo exacto de los tests existentes.
  Hecho: shards por `Threads.threadid()` + snapshot suma; test concurrente en
  `telemetry_test.jl`.
- [x] **2.5 (C4, parte 1)** Medir con G4/G2 el costo real de `AsyncJob` `Any` +
  closures por request. Si el beneficio es claro: tipar `AsyncJob`/reply target
  sin romper handlers heterogéneos. **No** quitar `invokelatest` todavía.
  Hecho parcial: `AsyncJob{Ctx,Cat,Rep}` + `_execute_job` function barrier;
  actualizado luego a `AsyncJob{...,H}` (ver 3.4). `RouteResult.handler` sigue
  `Any` (tiparlo requiere routing compilado/Z3, diferido). `invokelatest` se
  mantiene a propósito solo para replies.
- [x] **2.6 (C5)** Garantizar o documentar afinidad de engine por thread: probar
  `Threads.@threads :static` o equivalente con tareas sticky; agregar test que
  valide que cada engine corre en su thread bajo `JULIA_NUM_THREADS=4`; si no es
  garantizable, documentar el límite y el porqué en `architecture.md`.
  Hecho: `Threads.@threads :static`, validación `nworkers <= nthreads()`, test
  de pinneo en `backend_test.jl`.
- [x] **2.7 (C6)** Documentar `SocketsIO` como loop único `@async` (no escala
  accept); evitar `collect(io.states)` en sweeps (iterar seguro sin copiar o
  snapshot reutilizado).
  Hecho: `architecture.md`/README + `scratch` reutilizable en `SocketsIO`.
- Salida: `G1`, `G2`, `G4` con números antes/después en `BENCHMARKS.md`.

## Fase 3 — FFI, memoria y dispatch

- [x] **3.1 (F2/F3)** `ciro_abi_version()` en `lib/ciro.c`; const esperada y
  check en `init_engine`/carga con error claro; smoke test que ejerce la
  función y falla si no coincide. `make -C lib` + `G1` (Linux).
- [x] **3.2 (Z1)** Buffer de lectura reutilizable en `SocketsIO` (por conexión o
  por IO, respetando el modelo single-task) sin cambiar semántica de parciales;
  test de frames partidos y allocations antes/después.
  Hecho: `SocketsEntry.rbuf` (8 KiB) + `wait_readnb`/`readbytes!`; aceptación
  sockets OK (e2e 8 conns subió ~48k→~52k en esta máquina).
- [x] **3.3 (Z2)** `AccessLog`: construir línea escapada en buffer reutilizable
  bajo lock (o justificar el costo con medición).
  Hecho: `_escape_log_field!` + `AccessLog.buf` bajo lock; escritura en una
  sección crítica.
- [x] **3.4 (C4, parte 2)** Retirar `invokelatest` donde sea seguro con diseño de
  world-age explícito; tests de ciclos `start!/stop!` y redefinición de handler;
  benchmark end-to-end mostrando impacto o documentar por qué se deja.
  Hecho: world-age fijado en `start!` (redefinir handler/catcher requiere
  `stop!/start!`; tests sync/async), `AsyncJob{Ctx,Cat,Rep,H}` con handler
  tipado y handler/catcher directos. Quedan 2 `Base.invokelatest` solo para
  replies por request (callbacks creados después de los workers), documentado
  en `architecture.md`/`CHANGELOG.md`.
- [x] **3.5 (F1)** JLL nativo: receta Yggdrasil mergeada (PR 16239) y
  `Ciro_jll` v1.0.0+0 registrado en General; `Backend` resuelve en `__init__`
  `CIRO_LIB_PATH` > `Ciro_jll.libciro` > `:none` con `Libdl.dlopen`/`dlsym`
  cacheados; CI job `jll-linux` sin build local y jobs fuente con
  `CIRO_LIB_PATH`.
- Salida: `G5`, `G1`, `G2`, `G4`; sin allocations nuevas en hot path.

## Fase 4 — Cierre: correctitud, soak y docs

- [x] **4.1 (Z4)** Test de estrés de pools bajo RST/timeout y soak de cierre con
  handlers en vuelo; verificar liberación exacta de buffers/estados/fd.
  Hecho: acceptance "abrupt partial clients do not leak state" (RST sin leer
  respuesta + body parcial, ambos chequean fd growth y que el server siga
  respondiendo); el test de fd growth previo se mantiene.
- [x] **4.2** CI: matriz de threads (al menos `1` y `4`), docs build, benchmark
  informativo; verificar que tests nativos no se omitan en Linux (K2/K3).
- [x] **4.3 (K4)** Documentar estado AOT/`--trim` en README/architecture; si se
  implementa `juliac --trim`, agregar gate correspondiente.
- [x] **4.4** Alinear `README.md`, `docs/src/guide.md`, `docs/src/architecture.md`
  con API/limitaciones (hilos, sockets single-loop, async sin cancelación,
  streaming, timeout); `CHANGELOG.md` completo; `G3` como gate.
- [x] **4.5** Revisión final del checklist de `DESIGN_LESSONS.md` y actualizar
  `INFORME_GAPS.md` con el estado cerrado; números finales en `BENCHMARKS.md`.

## Fase 5 — Auditoría post-cierre (completado 2026-12-30)

- [x] Validación exacta de métodos, request-target, header CTL, params de
  router (`:String/:Int/:Float64/:UUID`), builders `AbstractString`, SSE
  CR/LF/NUL, auto-HEAD en wildcards, `Connection: close` de handler/stream.
- [x] Contención de errores: serialización inválida → 500, catcher/logger
  seguros, excepciones por conexión aisladas en uring y sockets.
- [x] `AsyncExecutor`: workers sobreviven a catcher; `pending` no se resetea en
  restart con handler en vuelo; telemetría pending se publica antes del `put!`.
- [x] Fix de `io_dispatch_async`: devuelve el `Bool` real y sockets entrega
  respuestas síncronas (404/405/shed) en el mismo request.
- [x] `413` temprano drena el body `Content-Length` antes de cerrar (sin RST);
  test EAGAIN→EOF limpio en acceptance.
- [x] `BufferPool` no retiene buffers >4× capacidad; `io_release` uring guarda
  doble finalización; `_submit!` falla fuerte; snapshots scratch en sweeps;
  `serialize_response!` revalida headers.
- [x] Tests de regresión agregados; suite 1443/1443 en 1.13.5 y 1.10.14; docs
  build OK; e2e sin regresión.
- [x] **Fase 6 post-auditoría (2026-12-30)**: wakeup `eventfd` +
  `IORING_OP_READ` (ABI handshake v1) + `io_post!` centralizado; `write_timeout_ms`
  (default 30 s, 0 off) en ambos backends con aborto de write sockets y fix de
  deadline en handlers; hook `on_close(engine)` con orden ring-exit→free
  `conn_t`; benchmark externo `run_bench.sh` para uring/sockets/khttp.
- [x] **Siguiente iteración (documentado en `INFORME_GAPS.md`)**: drain de
  rechazos chunked/400/431, `AccessLog` single-write, fuzz/property + soak
  (`test/fuzz_test.jl`, `benchmarks/soak.jl`, workflow programado) y
  world-age fijado en `start!` con `AsyncJob` tipado (handler/catcher sin
  `invokelatest`; replies con `invokelatest` documentado). JLL cerrado
  (`Ciro_jll` v1.0.0+0); quedan tipado `RouteResult`/router (compiled router) y
  AOT/`--trim` (spike documentado: requiere compiled router + limpieza trim +
  native loading trim-safe; `Ciro_jll` ya provee el artefacto Linux).

## Orden y dependencias

1. Fase 0 → Fase 1 (sin esto no hay línea base ni comparabilidad).
2. Fase 2 en orden: C7 primero (correctitud), luego C1, C2/C3, C5/C6, y C4
   medido al final.
3. Fase 3 depende de Fase 1 (benchmarks) para validar C4/Z1/Z2.
4. Fase 4 cierra gates y docs; el soak de Z4 no bloquea el inicio.
5. Fase 5 es la pasada de auditoría/validación final; sus pendientes quedan
   registrados en `INFORME_GAPS.md`.
