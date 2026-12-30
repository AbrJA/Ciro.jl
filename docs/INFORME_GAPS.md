# Informe de brechas — Lecciones de performance y completitud

> Revisión estática sobre el commit `ca40021` (árbol limpio, 2026-12-29).
> No se corrieron benchmarks nuevos todavía: esa es la brecha M1.
> Decisiones aprobadas al cierre del informe: ver sección «Decisiones».

## Veredicto

Las lecciones aplican casi por completo. Ciro ya adoptó un estándar equivalente
(`docs/DESIGN_LESSONS.md`, origen Mongoose) y buena parte del código lo cumple.
Las brechas restantes son de **medición/gates**, **colas y contadores
compartidos**, **ABI/JLL** y **documentación desalineada**; no hay un defecto
estructural en el modelo single-writer de los event loops.

### Aplicabilidad por bloque

| Bloque de lecciones | Aplicabilidad | Estado |
|---|---|---|
| 1. Medición antes que intuición | Total | Parcial: hay microbench con budgets; falta end-to-end y techos en CI |
| 2. Arquitectura de concurrencia | Total, con traducción | Base single-writer sólida; gaps en colas, atomics globales, dispatch dinámico |
| 3. Memoria y zero-copy | Total | Muy avanzada; quedan allocations en sockets/log y verificación de pools |
| 4. Interoperabilidad y FFI | Total | Offsets/structs N/A (API C por accesores); JLL nativo (`Ciro_jll` v1.0.0+0) + check de ABI |
| 5. Correctitud y completitud | Total | Suite fuerte; docs internos desalineados y CI sin docs/bench/soak |
| 6. Proceso | Total, con tensión | WORKLOG/commits atómicos OK; benchmarks y docs internos estaban ignorados |

**No aplica tal cual**

- `Condition`/wakes: Ciro usa `Channel`; la lección equivalente (protocolo de
  cierre y `ack` encapsulado en `_run_stream`/`_sockets_close`) ya existe.
- Colas lock-free/spin propias: `Channel` + contador con shed explícito es el
  mecanismo correcto para el modelo; no agregar estructuras sin medir contención.
- `fieldoffset`/structs espejo: la API C es por accesores, no se copian structs
  grandes; sólo aplican ABI/versión y ownership de buffers.
- Static files/TLS/HTTP2/WS: fuera de alcance actual.

## Lo que ya cumple (no rehacer)

- Estado mutable con dueño único por engine (`src/Core/worker.jl:166`), sin locks
  en el loop uring; tablas por adaptador (`SocketsIO` en un solo task `@async`).
- Backpressure de streaming con `ack::Channel{Bool}(1)`
  (`src/Core/worker.jl:101-135`) y reply por conexión `Channel(1)` en sockets
  (`src/Core/sockets.jl:245`).
- Límites explícitos validados en construcción (`src/Core/server.jl:32-58`) y
  shed `503` + `Retry-After` por conexiones y por executor
  (`src/Runtime/executor.jl:150-180`).
- Zero-copy real: request views, `route!` con scratch, params como rangos,
  pools de buffers/conexiones; `GC.@preserve` en serialize/state.
- Gates: suite 1300+, acceptance wire en ambos backends, Aqua+JET dentro de
  `runtests`, CI LTS+latest en Linux/Windows/macOS.

## Hallazgos

Prioridad: **P0** correctitud/riesgo inmediato, **P1** viola una lección directa,
**P2** mejora medible, **P3** higiene/doc.
Esfuerzo: **S** <0.5d, **M** 0.5–2d, **L** >2d.

### 1. Medición

| ID | Hallazgo | Evidencia | Prio | Esf |
|---|---|---|---|---|
| M1 | Sin benchmark end-to-end en CI (throughput, p50/p99, errores, alloc/request). `run_bench.sh` es manual, sólo req/s, sin warmup ni pinneo; `alloc_bench.jl` es microbench | `.github/workflows/CI.yml`, `benchmarks/run_bench.sh`, `benchmarks/alloc_bench.jl` | P1 | M |
| M2 | Sin techo automático de alloc/latencia del pipeline completo (sólo microbench por pieza) | `benchmarks/alloc_bench.jl:27-48` | P1 | S |
| M3 | Línea base dispersa en docs internos ignorados; harness no versionado | `docs/BACKLOG.md:296-301`, `.gitignore` | P1 | S |
| M4 | `run_bench.sh` no controla entorno: 10s fijos, 256 conexiones, sin pinneo, sin matriz de threads ni backend `:sockets` | `benchmarks/run_bench.sh:13-16` | P2 | M |

### 2. Concurrencia

| ID | Hallazgo | Evidencia | Prio | Esf |
|---|---|---|---|---|
| C1 | Cola de replies worker→loop de uring sin cota (`Channel(Inf)`). En la práctica acotada por `max_pending=256` + acks de stream, pero el contrato no es explícito | `src/Core/worker.jl:189`, `:308` | P2 | S |
| C2 | `conn_count` es un `Atomic` global compartido por todos los engines (accept/release) | `src/Core/server.jl:65`, `src/Core/worker.jl:443,261` | P2 | S/M |
| C3 | `ServerMetrics` hace 3–5 `atomic_add!` globales por request; con telemetría activa hay contención/false sharing entre engines (`NullTelemetry` no paga) | `src/Interface/telemetry.jl:74-95` | P2 | M |
| C4 | `AsyncJob` con campos `Any` (`handler`, `catcher`, `reply`) y 5 usos de `Base.invokelatest` en el worker | `src/Runtime/executor.jl:24-28,114,136,140,147` | P2 | L |
| C5 | Afinidad task↔thread de `Threads.@spawn` por engine no garantizada ni testeada; hoy se sostiene por el `ccall` bloqueante | `src/Backend/eventloop.jl:97` | P2 | M |
| C6 | `SocketsIO` es un único loop `@async`; `collect(io.states)` en cada sweep (100 ms) asigna. Es límite de portabilidad a documentar | `src/Core/sockets.jl:258,271,277` | P2 | S/M |
| C7 | Caché de Date: `Ref{String}` global leído sin lock mientras otro thread lo escribe; la publicación se apoya en `_DATE_SEC` atómico, pero el `Ref` no tiene sincronización en el modelo de memoria | `src/HTTP/serialize.jl:10-28` | **P1** | S |

### 3. Memoria y zero-copy

| ID | Hallazgo | Evidencia | Prio | Esf |
|---|---|---|---|---|
| Z1 | `readavailable` asigna un buffer por lectura en el backend sockets | `src/Core/sockets.jl:173` | P2 | M |
| Z2 | `_escape_log_field` crea `IOBuffer` + `String` por línea de access log | `src/Interface/telemetry.jl:159-175,199-206` | P2 | S |
| Z3 | `RequestContext.params`/`RouteResult.params` tipados `Any` (boxing 320 B medido; diferido a pasada trim) | `src/Interface/types.jl:92`, `docs/BACKLOG.md:294-301` | P2 | L |
| Z4 | Buffers pasados a C vía `queue_write!` (`pointer(buf)`) se sostienen por rooting en `entry.pending`; falta `GC.@preserve` explícito y test de estrés de pools bajo RST/timeout | `src/Core/worker.jl:246-259`, `src/Backend/engine.jl:43-55` | P1 | M |

### 4. FFI

| ID | Hallazgo | Evidencia | Prio | Esf |
|---|---|---|---|---|
| F1 | **Cerrado**: JLL publicado (`Ciro_jll` v1.0.0+0, General); `Backend` resuelve `CIRO_LIB_PATH` > `Ciro_jll.libciro` > `:none` en `__init__` | `src/Backend/Backend.jl`, `Project.toml`, `lib/build_tarballs.jl` | P1 | M/L |
| F2 | Sin verificación de ABI/versión al iniciar; `lib/ciro.c` no expone símbolo de versión | `src/Backend/engine.jl:14`, `lib/ciro.c` | P1 | S/M |
| F3 | Sin smoke test de carga/ABI con mensaje claro ante librería incompatible | `test/backend_test.jl:7` | P1 | S |

### 5. Correctitud y completitud

| ID | Hallazgo | Evidencia | Prio | Esf |
|---|---|---|---|---|
| K1 | Docs desalineados: `PROBLEMAS_PENDIENTES.md` lista problemas ya resueltos; `INFRA_BLOCKED_FEATURES.md` describe chunked/timeouts/SSE bloqueados; `DESIGN_LESSONS.md` cita `test/runtests_stream.jl`, `bench/`, `CHANGELOG.md`, `FakeTransport`, `Application`, `TransportToken` | `docs/PROBLEMAS_PENDIENTES.md`, `docs/INFRA_BLOCKED_FEATURES.md`, `docs/DESIGN_LESSONS.md:43,204,357,543` | P2 | S |
| K2 | CI no corre build de docs, ni `alloc_bench.jl`, ni matriz de threads, ni soak/leak | `.github/workflows/CI.yml` | P1 | M |
| K3 | Tests nativos se omiten si falta `ciro.so`; CI debe garantizar que el job Linux no los omita | `test/backend_test.jl:5-7,134` | P2 | S |
| K4 | Estado AOT/`--trim` no documentado en README/architecture | `README.md`, `docs/src/architecture.md` | P2 | S (doc) / L (impl) |

### 6. Proceso

| ID | Hallazgo | Evidencia | Prio | Esf |
|---|---|---|---|---|
| P1 | `.gitignore` excluye `/benchmarks/`, `/WORKLOG.md`, `/ARCHITECTURE.md`, `/docs/*.md`: benchmarks y estándar no son parte versionada del proyecto | `.gitignore:15-24` | P1 | S/M |
| P2 | `CHANGELOG.md` ausente aunque el estándar lo exige | raíz del repo | P3 | S |
| P3 | Decisiones descartadas registradas sólo parcialmente (mayoría en WORKLOG ignorado) | `docs/BACKLOG.md:224-240` | P3 | S |

## Decisiones (2026-12-29)

1. **Artefactos**: versionar `docs/INFORME_GAPS.md`, `docs/PLAN_GAPS.md`,
   `docs/DESIGN_LESSONS.md`, `docs/BENCHMARKS.md` y `benchmarks/` (sin
   `benchmarks/khttp/target/` ni `bench/`). No publicarlos en `docs/src/`.
2. **CI**: allocations con gate estricto (deterministas); latencia/throughput en
   job informativo no bloqueante (`continue-on-error: true`) o manual, por ruido
   de runners compartidos.
3. **FFI**: check de ABI local (`ciro_abi_version()` + smoke test) y JLL
   publicado en Yggdrasil/General (`Ciro_jll` v1.0.0+0, primera ABI pública v1).
4. **`invokelatest`**: al final de Fase 2 / Fase 3, con benchmark end-to-end ya
   funcionando y tests de ciclos `start!`/`stop!`. Tipar `AsyncJob` se evalúa
   antes, sin eliminar `invokelatest` a ciegas.
5. **C7** (carrera del caché de Date) sube a prioridad alta y entra en Fase 2.
6. **Z4**: en Fase 1 sólo el contrato (`GC.@preserve` + documentación); el test
   de estrés de pools bajo RST/timeout va junto al soak de cierre (Fase 4).

## Estado de cierre (2026-12-29)

Verificado con `JULIA_NUM_THREADS=4 Pkg.test()` → **1357/1357** en Julia
1.13.5 y 1.10.14; `alloc_bench.jl` sin regresiones; docs build OK; e2e
informativo en `docs/BENCHMARKS.md`.

| Área | Estado |
|---|---|
| M1–M4 | **Cerrado**: `benchmarks/e2e_bench.jl`, `docs/BENCHMARKS.md`, CI alloc/docs/bench y línea base versionada |
| C1 | **Cerrado**: `UringIO.replies` acotada, replies síncronos inline, cierre/drenado en shutdown, tests |
| C2 | **Mitigado con decisión**: el contador de admisión sigue global para preservar `max_connections` exacto; padding de cache line respecto de `running`. Métricas por request sí shardeadas (C3) |
| C3 | **Cerrado**: `ServerMetrics` con shards por thread y snapshot agregado, test concurrente |
| C4 | **Parcial**: `AsyncJob{Ctx,Cat,Rep,H}` con handler tipado y function barrier; handler/catcher directos sin `invokelatest` (quedan 2 usos para replies por request) y world-age fijado en `start!` con tests de redefinición/restart; `RouteResult.handler/params::Any` queda por el router dinámico |
| C5 | **Cerrado**: engines fijados con `Threads.@threads :static`; `nworkers <= nthreads()`; test de pinneo |
| C6 | **Cerrado**: documentado `SocketsIO` single-loop + snapshot scratch reusable |
| C7 | **Cerrado**: caché de Date con campos atómicos acquire/release + test multihilo |
| Z1 | **Cerrado**: buffer de lectura reusable por conexión en sockets; parciales testeados por acceptance |
| Z2 | **Cerrado**: `_escape_log_field!` + buffer reutilizable en `AccessLog` bajo lock |
| Z3 | **Diferido**: `RouteResult.params::Any` / routing tipado (pasada trim) |
| Z4 | **Cerrado**: `GC.@preserve` + contrato documentado; acceptance con RST y body parcial + chequeo de fd |
| F1 | **Cerrado**: `Ciro_jll` v1.0.0+0 registrado en General (Linux, ABI v1) |
| F2/F3 | **Cerrado**: `ciro_abi_version()` + check en `Backend.__init__` + smoke test |
| K1/K2/K3/K4 | **Cerrado**: docs resync, CI docs/alloc/bench/thread-single, verificación de backend activo, estado AOT/trim documentado |
| P1–P3 | **Cerrado**: benchmarks/estándar/informe/plan versionados; `CHANGELOG.md` creado |

Pendientes explícitos para una próxima iteración (histórico; ver auditoría
post-cierre): retiro de `invokelatest` con contrato de world-age y benchmarks
de redefinición, tipado de `RouteResult`/router (Z3), y AOT/`--trim` real.

## Auditoría post-cierre (2026-12-30)

Validación exhaustiva de features y patrones; suite **1443/1443** en Julia
1.13.5 y 1.10.14, `alloc_bench` sin regresiones, docs build OK, e2e sin
regresión (~47–48k req/s a 64 conexiones en ambos backends).

### Corregido en esta pasada

| Hallazgo | Corrección |
|---|---|
| `Methods.from_string` aceptaba prefijos (`GEX`→GET, `POSX`→POST) | Comparación exacta del token; tests de todos los prefijos |
| Request-target no validado (p.ej. `GET not-a-target`) | Se acepta origin/absolute/`*`/authority(CONNECT); resto 400 |
| Headers de respuesta solo rechazaban CR/LF/NUL | Rechazo de todos los CTL salvo HTAB (RFC 9110) en construcción y serialización; `serialize_response!` revalida un vector mutado |
| Error de serialización de un `Response` mataba el loop uring | Fallback 500 + `Connection: close` + telemetría de excepción |
| Catcher/logger que lanzaban podían matar request/worker/start | `_safe_intercept`, `DefaultCatcher` y `_safe_log!`; workers sobreviven |
| `AsyncExecutor` reiniciado con handler en vuelo dejaba `pending` negativo; gauge pending podía restarse antes de sumarse | No se resetea `pending` en `start!`; telemetría se publica antes del `put!` y se revierte en fallo |
| `io_dispatch_async` devolvía `true` aunque la respuesta fuera síncrona (404/405/shed) → fase `:awaiting` incorrecta | Devuelve el booleano real; sockets entrega la respuesta síncrona; test keep-alive 404→200 |
| `413` temprano cerraba en medio de un upload (riesgo de RST) | Se drena el body `Content-Length` declarado antes de cerrar (test EAGAIN→EOF limpio) |
| Handler/stream con `Connection: close` no cerraba la conexión | Se honra en `_queue_response` y `http_stream_begin`; tests |
| `HEAD` automático faltaba en rutas wildcard | `_head_endpoint` compartido también para `*`; tests |
| Tipos/nombres inválidos de parámetros se aceptaban silenciosamente | Validación en registro (`:String/:Int/:Float64/:UUID`) |
| Builders solo aceptaban `String` | Aceptan `AbstractString` preservando el tipo |
| SSE permitía inyectar campos con CR/LF | Rechazo de CR/LF/NUL en `event`, `id` y comentarios |
| `BufferPool` retenía buffers gigantes para siempre | No se devuelven al pool si superan 4× la capacidad |
| `io_release` uring podía ejecutarse dos veces | Guarda `haskey` como sockets |
| Errores de `io_uring_submit` se ignoraban | `_submit!` falla fuerte; el evento se propaga y detiene el servidor |
| `collect(io.states)`/vector `expired` por tick en uring | Snapshot scratch reutilizable |
| Todo excepción en una conexión mataba el engine uring | `_handle_event`/`_deliver_reply!` contienen, loguean y retiran solo esa conexión |
| `validación de tests nativos` usaba `isfile` en vez del chequeo ABI | Tests gatean con `_LIB_AVAILABLE[]` |

También se probó empíricamente guardar `res/flags` en `Engine`: **empeoró**
(32 B por `wait_completion`/`poll_completion` vs 0 B con `Ref` locales
stack-allocated), así que se revirtió y quedó registrado como decisión.

### Pendiente / no completamente implementado

1. **Tipado de `RouteResult`/router (Z3) y replies**: `handler::Any`,
   `params::Any`, `RequestContext` erase; requiere routing compilado. El
   contrato de world-age ya quedó fijado en `start!` con tests de
   redefinición/restart; handler/catcher ya no usan `invokelatest` (solo quedan
   2 usos en replies por request, creados después de los workers).
2. **AOT/`--trim`**: no soportado/testado. Spike con Julia 1.13.5 `juliac
   --trim=unsafe-warn` sobre una app sockets mínima: 286 errores de trim
   verification (dominados por `repr`/show en errores de registro, `Endpoint`
   dinámico, `RouteResult.handler::Any`/`_invoke`, y path/ABI de la librería
   nativa); el binario compilado falla al ejecutar con `MethodError` en
   `Endpoint`. Requiere router compilado/estático y limpieza de errores con
   `repr`/show/trim-safe native loading (`Ciro_jll` ya provee el artefacto Linux).
3. **Parsers auxiliares**: `parse_content_type`/cookies son split simples
   (no manejan `;`/comillas escapadas complejas); multipart es más estricto.
4. **Cobertura**: fuzz/property determinista y soak mixto ya están en
   `test/fuzz_test.jl` y `benchmarks/soak.jl` (workflow programado
   `.github/workflows/soak.yml`); falta soak de horas local/manual y más
   `@inferred` guards fuera de routing; tests nativos corren solo en Linux
   (por diseño del backend).
5. **Extras fuera de alcance 0.1.0**: TLS, HTTP/2, WebSockets, static files;
   documentados como no implementados.

### Cerrado en la pasada post-auditoría (2026-12-30)

- **Wakeup uring (P1)**: `eventfd(EFD_NONBLOCK|EFD_CLOEXEC)` + `IORING_OP_READ`
  (spike kernel 6.18 sin `-EAGAIN`/io-wq), centinela `WAKE` propio (no NULL),
  `wake_pending` coalescing con limpieza antes del drain, rearme explícito y
  `io_post!`/`_UringSink` para todos los mensajes worker→loop; ABI handshake
  v1 (renumerada antes del primer release público).
  Medición: reply async tras idle p50 5.219→3.602 ms; gap SSE 5.066→3.542 ms
  (con `sleep(2ms)` midiendo ~3.09 ms, el overhead de wake bajó de ~2.1 a
  ~0.4–0.5 ms).
- **Escritura lenta**: `write_timeout_ms` (default `30_000`, `0` desactiva) en
  ambos backends; deadline en `:working→:writing` sin arrastrar deadlines de
  headers/body; sockets marca `inflight=:write` antes de ceder y aborta con
  `shutdown` del fd (compatible LTS vía `Base._fd`). Streaming sigue regido
  solo por `stream_timeout_ms`. Tests con cliente que no lee y con stream lento.
- **Cleanup fatal del engine**: hook `on_close(engine)` en factory de 4-tuple;
  orden `stop_wake` → `close_engine!` (cancela SQEs) → finalizar conexiones →
  liberar `conn_t` pooled; test de fallo inducido y de teardown unitario.
- **Benchmark externo**: `run_bench.sh` levanta/limpia Ciro `:uring`,
  Ciro `:sockets` y khttp en procesos separados y corre `oha` con pinneo
  opcional. Con cpusets disjuntos a nivel de core físico (servidor 0-3,
  cliente 4-7,12-15), resultados locales: uring ~467–502k req/s keep-alive y
  ~100–101k close; sockets ~50–51k keep-alive y ~17k close; khttp
  ~221–265k keep-alive y ~100–102k close. El supuesto “khttp gana close” era
  un artefacto de pinneo SMT/CPU counts (khttp crea más threads con más CPUs);
  a igual presupuesto de cores hay paridad en close. Perfil: ~75–80% del CPU
  en close es kernel/sys; C2 (`conn_count`), `_shrink_buffers!` y telemetría
  no son cuellos medibles (≤1–2% o ruido); `TCP_NODELAY` por accept costaba
  ~0.5–0.8 µs/conn y se volvió perezoso para keep-alive (ver
  `docs/BENCHMARKS.md §6`). `oha` en close satura su propio cliente
  (~100–102k); para escalado del servidor se usó `benchmarks/http_loadgen.rs`.
- **Bug de deadline derivado**: al ejecutar handlers se limpia el deadline de
  fase (un handler sync lento en sockets con `header_timeout_ms` bajo ya no se
  retira a mitad de `sleep`).
- **Request path async (medido con cliente externo)**: el snapshot compacto
  de request (`_async_request_context`) reduce `copy(ctx)` de ~2.0→0.22 µs/req
  y mejora async keep-alive +11–30% throughput / −15–20% CPU. La ablación de
  `invokelatest` dio ~4–6% CPU async (83 ns/llamada ×2); luego se fijó el
  contrato de world-age en `start!`, se tipó `AsyncJob{...,H}` y se retiró de
  handler/catcher (quedan solo replies por request para callbacks creados
  después de los workers). Microbench sync: build 257 ns/272 B, dispatch
  188 ns, handler 38 ns, serialize 86 ns; tipar `RouteResult` queda sin
  justificar frente al costo de syscalls/io_uring y del mismo `_build_request`.
- **`AccessLog` single-write**: la línea completa se arma en un `IOBuffer`
  reutilizable (además del buffer de path escapado) y se emite con un solo
  `write` bajo lock; test con IO que cuenta `unsafe_write` (1 por línea).
- **Drain de rechazos tempranos (400/413/431)**: `_arm_body_drain!` arma el
  drain seguro desde framing del head parseado (`Content-Length` único o
  `chunked` válido único, sin CL); `chunked` consume framing completo con el
  decoder (incluyendo bytes ya en `rbuf`) hasta el chunk final o
  `body_timeout_ms`, y los rechazos con framing ambiguo/malformado cierran
  directo. Tests de EOF limpio sin RST para 431+CL, 400+CL, 400+chunked,
  413 chunked anticipado y timeout de drain.
- **`ChunkedDecoder` entre requests keep-alive**: el soak/fuzz encontró que un
  segundo request `Transfer-Encoding: chunked` en la misma conexión veía su
  body vacío porque el decoder no se reseteaba; `_reset_decoder!` se aplica al
  preparar cada body chunked, con regresión en fuzz y acceptance async
  (ambos backends).
- **World-age y `AsyncJob` (C4)**: contrato fijado en `start!` (redefinir
  handler/catcher requiere `stop!`/`start!`, documentado y probado en sync y
  async); `AsyncJob{Ctx,Cat,Rep,H}` tipa el handler y handler/catcher corren
  sin `Base.invokelatest`; solo quedan 2 usos para replies por request
  (callbacks que pueden crearse después de los workers).
- **Fuzz/property y soak**: `test/fuzz_test.jl` (invariancia a splits de bytes,
  requests válidos/inválidos aleatorios, multipart mutado, paridad frozen vs
  generic del router) se ejecuta en la suite con seeds fijas; `benchmarks/soak.jl`
  mezcla tráfico/abusos y valida drenaje, fd/RSS y `/status`; workflow
  programado/extendido en `.github/workflows/soak.yml`.
- **JLL y ABI pública (F1)**: Yggdrasil PR 16239 mergeado (receta con
  `tag = "libciro-v$(version)"` y pin `3185bfb`) y `Ciro_jll` v1.0.0+0
  registrado en General (UUID `8eff2080-dfa5-55ce-9f09-9d8d12b2a0cb`, sólo
  artefactos Linux); `Ciro.jl` depende de `Ciro_jll = "1"`, `Backend` resuelve
  en `__init__` `CIRO_LIB_PATH` > `Ciro_jll.libciro` > `:none` (dlopen/dlsym
  una vez, tabla de function pointers, sin path en precompile), ABI pública
  renumerada a 1 en `lib/ciro.c`/`Backend`, y CI tiene job `jll-linux` sin build
  local más jobs de build fuente con `CIRO_LIB_PATH`.
- **Spike AOT/`--trim`**: documentado en pendiente 2; no habilitado en 0.1.0.
