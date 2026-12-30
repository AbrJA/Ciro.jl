# Benchmarks y línea base

> Línea base local (2026-12-29). Los números **no son comparables entre
> máquinas**; usar la misma máquina, versión de Julia y flags para comparar
> commits. La latencia/throughput son informativos: los runners compartidos de
> CI son demasiado ruidosos para techos duros. Las **allocations** sí son un
> gate estricto (`benchmarks/alloc_bench.jl`, CI Linux).

## Entorno de la línea base

- CPU: Intel Core i7-9800X @ 3.80 GHz, 8 cores / 16 threads (`nproc=16`).
- OS: Linux 6.18.68 (Manjaro), x86_64.
- Julia: 1.13.5 (LTS 1.10 validado por CI; el margen de budgets cubre ambas).
- Commit base: `ca40021` + cambios de la Fase 0/1 (sin commitear al medir).
- `lib/uring`: `make -C lib` con `CFLAGS_RELEASE=-O3` y flags genéricos
  (`ARCH_FLAGS` vacío; no `-march=native`).
- No se fijó frecuencia ni pinneo de CPU (mediciones orientativas, máquina de
  desarrollo); el cliente de `e2e_bench.jl` corre en un solo hilo libuv y
  satura alrededor de ~45–50k req/s, así que las cifras a 64 conexiones miden
  sobre todo al cliente. Para comparar servidores usar `benchmarks/run_bench.sh`
  con `oha`.

## 1. Allocation budgets (gate estricto)

Comando: `julia --project=. benchmarks/alloc_bench.jl`

| Scenario | Medido | Budget |
|---|---:|---:|
| route static | 32 B | 64 B |
| route param | 144 B | 256 B |
| route! static (scratch) | 0 B | 16 B |
| route! param (scratch) | 0 B | 16 B |
| request build (views) | 272 B | 800 B |
| text response | 0 B | 512 B |
| fail response | 0 B | 512 B |
| **pipeline static** (parse+build+dispatch+serialize) | **320 B** | 512 B |
| **pipeline param** (idem `/users/42`) | **336 B** | 512 B |

`pipeline` usa `HTTPConn` con buffers reutilizados, `SyncExecutor`,
`NullLogger`/`DefaultCatcher` y `NullTelemetry`; mide la ruta síncrona completa
por request sin I/O.

## 2. End-to-end informativo

Comando:
`julia --project=. benchmarks/e2e_bench.jl --backend=<uring|sockets> --threads=N --connections=M --path=/users/42 --duration=2 --warmup=0.5`

Servidor en subproceso (`Server(; backend)` sync executor, ruta `text("User: id")`),
cliente keep-alive Julia/libuv en el proceso del bench. `warmup` se paga antes
de medir y `wait_ready` hace un request real para compilar la ruta.

| Backend | Threads | Conns | Path | req/s | p50 ms | p95 ms | p99 ms | errores |
|---|---:|---:|---|---:|---:|---:|---:|---:|
| uring | 4 | 64 | /users/42 | 47 462 | 1.166 | 1.752 | 2.004 | 0 |
| uring | 4 | 64 | / | 50 989 | 1.132 | 1.732 | 1.955 | 0 |
| uring | 1 | 1 | /users/42 | 38 036 | 0.023 | 0.038 | 0.043 | 0 |
| sockets | 4 | 64 | /users/42 | 46 688 | 1.356 | 1.771 | 2.072 | 0 |
| sockets | 1 | 1 | /users/42 | 33 421 | 0.026 | 0.040 | 0.058 | 0 |

Lectura: a 64 conexiones el cliente libuv es el cuello (~47–51k req/s en ambos
backends); a 1 conexión se ve el costo por request (uring ~38k, sockets ~33k,
p50 ~23–26 µs). El benchmark sirve para comparar commits en la misma máquina y
para detectar colapsos/errores; no para afirmar throughput máximo del servidor.

## 3. Comparación contra otros servidores (cliente externo `oha`)

`benchmarks/run_bench.sh` levanta y limpia procesos separados para Ciro
`:uring`, Ciro `:sockets` y khttp (Rust), y corre `oha` con la misma
configuración sobre las mismas rutas (rutas/payloads alineados con
`benchmarks/khttp/src/main.rs`: `/`, `/user/42`, `POST /user`). Requiere `oha`,
`curl`, `python3` (parseo JSON) y, si se usa, `taskset`. No es gate de CI.

Comando de la línea base local (4 threads Julia, pinneo **disjunto a nivel de
cores físicos**: servidor 0-3, cliente 4-7,12-15; en este i7-9800X los siblings
SMT son `i` y `i+8`):

```sh
DURATION=2s CONNECTIONS=64 SERVER_CPUSET=0-3 CLIENT_CPUSET=4-7,12-15 ./benchmarks/run_bench.sh
```

| Servidor | Modo | GET / req/s | GET /user/42 req/s | POST /user req/s | p99 keep-alive (ms) |
|---|---|---:|---:|---:|---:|
| Ciro `:uring` | keep-alive | 501 701 | 468 852 | 490 278 | 0.20–0.23 |
| Ciro `:uring` | close | 101 147 | 100 701 | 101 279 | 1.55–1.69 |
| Ciro `:sockets` | keep-alive | 51 432 | 49 951 | 50 892 | 1.72–1.80 |
| Ciro `:sockets` | close | 17 007 | 16 686 | 16 901 | 12.0–13.9 |
| khttp (Rust) | keep-alive | 221 026 | 257 653 | 265 170 | 0.074–0.112 |
| khttp (Rust) | close | 101 833 | 100 315 | 99 978 | 0.86–1.38 |

Lectura local: `:uring` supera ~1.8–2.2× a khttp en keep-alive y ~8–9× a
`:sockets`; en `Connection: close` `:uring` empata con khttp (~100–101k,
p99 ~1.6 ms vs ~0.9–1.4 ms) y sockets queda ~16–17k. **Advertencia**: pinear
servidor 0-7 y cliente 8-15 (como en una medición previa) solapa siblings SMT
y además khttp detecta CPUs disponibles y crea más threads (11 con 4 CPUs, 17
con 8), lo que producía un falso “khttp gana close ~112k vs ~85k”. Usar cpusets
disjuntos y el mismo presupuesto de cores para comparar. `oha` en close-mode
satura su propio cliente (~100–102k conn/s con 4 cores físicos); ver §6.

## 4. Resultados post-cambios (Fases 1–3 + auditoría)

- `alloc_bench.jl`: sin cambios en los budgets de pipeline (320 B static /
  336 B param); `route static` 32 B y `route param` 144 B en 1.13, 64 B/232 B
  en 1.10 (dentro de budget).
- `e2e_bench.jl` post-auditoría (64 conexiones, 2 s, `/users/42`, 4 threads):
  uring 47 100 req/s (p50 1.168 ms, p99 2.141 ms, 0 errores); sockets
  47 922 req/s (p50 1.217 ms, p99 2.340 ms, 0 errores). Sin regresión frente
  a la línea base (~47–48k req/s; el cliente libuv sigue siendo el cuello).
- `wait_completion`/`poll_completion`: 0 B por llamada con `Ref` locales; se
  probó guardar los `Ref` en `Engine` y empeoró a 32 B por llamada, por lo que
  se descartó (medido con `@allocated`).
- Suite completa final: **1483/1483** en Julia 1.13.5 y 1.10.14 (incluye
  RST/body parcial, early-413 drain, pinneo/ABI/shards, errores de
  catcher/logger, `Connection: close`, eventfd wake/rearm, write_timeout en
  ambos backends, cleanup fatal y benchmark de deadline de handler).

## 5. Probe de latencia async tras idle y cadencia SSE

Comando:
`julia --project=. benchmarks/async_latency_bench.jl --backend=uring --threads=4 --requests=100 --handler-ms=2 --sse-chunks=8 --sse-delay-ms=2`

Mide el camino **worker → event loop** cuando el loop uring está ocioso
(no hay otro I/O despertándolo). `handler-ms=2` es el trabajo simulado del
handler async; todo lo que exceda ~2 ms es latencia de wake del loop.

Línea base **antes** del wakeup por eventfd (`IORING_OP_READ`):

| Métrica | p50 | p95 | p99 | max |
|---|---:|---:|---:|---:|
| reply async tras idle (ms) | 5.219 | 5.482 | 6.311 | 57.77 |
| gap entre chunks SSE (ms), delay esperado 2 ms | 5.066 | 5.283 | — | 5.283 |

El p50 de ~5 ms coincide con el timeout de `wait_completion(; timeout_ms=5)`;
este probe es el que valida la mejora del wakeup (no el throughput continuo,
que despierta el loop con I/O de red).

**Después** del wakeup por `eventfd` + `IORING_OP_READ` (mismos flags):

| Métrica | p50 | p95 | p99 | max |
|---|---:|---:|---:|---:|
| reply async tras idle (ms) | 3.602 | 4.043 | 4.083 | 55.33 |
| gap entre chunks SSE (ms), delay esperado 2 ms | 3.542 | 3.706 | — | 3.706 |

En esta máquina `sleep(0.002)` mide ~3.09 ms p50 (p95 ~3.32 ms), así que el
overhead de wake del loop bajó de ~2.1 ms a ~0.4–0.5 ms. El spike en kernel
6.18 confirmó que `eventfd(0, EFD_NONBLOCK|EFD_CLOEXEC)` + `IORING_OP_READ`
queda pendiente sin `-EAGAIN` espurio, sin hilos `io-wq`, y completa con
`res=8` al escribir el worker; el rearme es explícito por SQE.
`timeout_ms=5` se mantiene para sweeps/deadlines.

## 6. Perfil de `Connection: close` (2026-12-30)

Objetivo: atribuir el costo por conexión de uring. No hay `perf` instalado en
este host; se usó `oha` + `/proc/<pid>/stat` (user/sys) y ablaciones
temporales con un generador Rust mínimo de connect/send/read-EOF
(`benchmarks/http_loadgen.rs`, compilar con `rustc -O`), porque el cliente de
`oha` satura a ~100–102k conn/s con 4 cores físicos y tapa diferencias del
servidor. Pinneo: servidor CPUs 0-3, cliente 4-7,12-15; Julia `--threads=4`,
`CIRO_WORKERS=1/2/4`.

### Escalado close-mode (Rust loadgen, 256 threads, 3 s)

| Engines | req/s | CPU servidor (cores) | µs CPU/conn (user+sys) |
|---:|---:|---:|---:|
| 1 | 59 416 | 0.67 | 11.21 |
| 2 | 102 241 | 1.18 | 11.50 |
| 4 | 143 555 | 2.05 | 14.26 |

El cliente Rust sigue limitando en 4 engines (~145–150k); el servidor usa
~2.1 de 4 cores. Escala 1→2 casi 1.7× y 2→4 ~1.4×.

### Atribución (4 engines, close, mismos flags)

| Variante | req/s (loadgen/oha) | µs CPU/conn | Lectura |
|---|---:|---:|---|
| Ciro baseline (nodelay por accept) | 142.7–150.0k | 14.4–15.1 | referencia |
| Sin `TCP_NODELAY` | 145.6–149.7k | 13.8–14.3 | ~4–6% menos CPU servidor |
| `TCP_NODELAY` perezoso (implementado) | 143.5–149.7k | 14.3–14.6 | mismo ahorro, conserva keep-alive |
| Sin `conn_count` atómico | 147.4–149.1k | 14.5–14.8 | ≤1–2%, dentro del ruido |
| Sin `_shrink_buffers!` en release | 140.8–142.6k | 14.8–15.1 | sin efecto |
| Sin telemetría de conexión | 137.7–144.0k | 15.0–15.4 | sin efecto |
| khttp (Rust, 4 cores) | 145.9–149.9k | 12.5–13.0 | paridad de throughput; ~1.5–2 µs menos CPU/conn |

Conclusiones:
- El “gap” khttp close era un artefacto de pinneo/SMT + distinto número de
  threads; a igual presupuesto de cores el throughput es paridad (~100–102k
  con oha, ~145–150k con el loadgen Rust).
- ~75–80% del CPU del servidor es sistema/kernel (accept + TCP handshake/close +
  io_uring); no es C2 ni pools/release. `conn_count` exacto se mantiene y
  `_shrink_buffers!`/telemetría no justifican cambios.
- `TCP_NODELAY` por accept costaba ~0.5–0.8 µs CPU/conexión. Se implementó
  activación perezosa en el primer request keep-alive (`io_keepalive!`):
  ahorra el `setsockopt` en conexiones `Connection: close`; en keep-alive
  `oha` no muestra regresión (rps ~488k, p50 0.124 ms, p99 0.20 ms).
- Overhead residual de Ciro sobre khttp: ~1.5–2 µs CPU/conn (≈1 µs user Julia
  + sys extra), acotado; el siguiente paso de mayor retorno es medir el request
  path sync/async (`_build_request`, `AsyncJob`, `invokelatest`), no más
  micro-optimizaciones de accept/close.

## 7. Request path sync vs async (2026-12-30)

Comando (mismo pinneo; `http_loadgen.rs --mode keepalive --threads 128`;
server `CIRO_WORKERS=2|4`, `CIRO_EXECUTOR=sync|async`, `CIRO_ASYNC_WORKERS=2`,
Julia `--threads=4`):

```sh
CIRO_PORT=18500 CIRO_BACKEND=uring CIRO_WORKERS=2 CIRO_EXECUTOR=async \
  CIRO_ASYNC_WORKERS=2 taskset -c 0-3 julia --threads=4 --project=. benchmarks/ciro_bench.jl
taskset -c 4-7,12-15 /tmp/http_loadgen --port 18500 --mode keepalive \
  --threads 128 --duration 3
```

| Config | req/s | CPU servidor (µs/req) |
|---|---:|---:|
| sync, 2 engines | 298–305k | 4.33–4.44 |
| sync, 4 engines | 472–483k | 4.58–4.64 |
| async, 2 engines, baseline | 174–176k | 16.2–16.35 |
| async, 2 engines, compact snapshot | 219–227k | 13.1–13.37 |
| async, 3 engines (`workers=4`→3), baseline | 300.7k | 10.18 |
| async, 3 engines, compact snapshot | 333–338k | 8.58–8.75 |
| async, 2/3 engines, no-copy ablation (upper bound) | 223.9k / 351.7k | 13.06 / 8.25 |

Ablaciones y costos (2/3 engines):
- `copy(RequestContext)` completo: ~2.0 µs y ~1.2 KB por request; con el
  snapshot compacto (`_async_request_context`: una copia de bytes + vistas +
  params como rangos) baja a ~0.22 µs. El snapshot recupera ~80% del techo
  no-copy: +25–30% throughput en 2 engines, +11–12% en 3 engines, ~15–20%
  menos CPU/request.
- Quitar `Base.invokelatest` (ablación temporal): ~4–6% CPU async (83 ns por
  llamada, 2 por request), sin ganancia grande; **no se removió** por el
  contrato de world-age/hot-reload.
- Microbench sync: `_build_request` ~257 ns / 272 B, `dispatch` ~188 ns,
  handler directo ~38 ns, `serialize_response!` ~86 ns. Tipar `RouteResult`
  no ataca el mayor costo (`_build_request`/syscall/io_uring) y el dispatch
  dinámico pesa ~4% del CPU de request; se deja para una pasada posterior con
  números de un routing compilado real.
- En async el costo residual dominante es el handoff worker↔loop (`Channel`,
  wake eventfd, scheduler/GC), no `AsyncJob`/`invokelatest` puntuales.

## 8. Referencia the-benchmarker/web-frameworks v2

`benchmarks/web_frameworks/` contiene la app de referencia v2 de seis rutas
(`/`, `/user/{id}`, `POST /user`, `/serialization`, `/deserialization`,
`/upload`) con validación estricta, JSON vía `CiroJSONExt`, multipart en
memoria y SHA-256; el mismo directorio incluye `config.yaml`, `deps.jl` y
`Project.toml` listos para copiar a `julia/ciro/` en the-benchmarker tras el
registro (antes del registro, `Pkg.develop(path=pwd())` según su README). El
contrato completo se verifica con `test/scenario_test.jl` sobre `:sockets` y
`:uring`.

## 9. Cómo registrar cambios

Toda optimización o cambio de hot path debe acompañarse de:

1. salida antes/después de `alloc_bench.jl` (mismo commit base, misma máquina),
2. corrida de `e2e_bench.jl` con los mismos flags (guardar al menos una fila),
3. nota breve en `docs/BENCHMARKS.md` o en el mensaje de commit, incluyendo
   optimizaciones descartadas y por qué.
