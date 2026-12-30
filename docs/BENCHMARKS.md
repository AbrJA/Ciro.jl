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

Comando de la línea base local (4 threads Julia, pinneo servidor 0-7 y cliente
8-15):

```sh
DURATION=2s CONNECTIONS=64 SERVER_CPUSET=0-7 CLIENT_CPUSET=8-15 ./benchmarks/run_bench.sh
```

| Servidor | Modo | GET / req/s | GET /user/42 req/s | POST /user req/s | p99 keep-alive (ms) |
|---|---|---:|---:|---:|---:|
| Ciro `:uring` | keep-alive | 434 993 | 393 366 | 383 244 | 0.23–0.33 |
| Ciro `:uring` | close | 81 043 | 86 101 | 87 230 | 1.69–2.39 |
| Ciro `:sockets` | keep-alive | 51 745 | 47 579 | 47 343 | 1.62–1.69 |
| Ciro `:sockets` | close | 16 294 | 16 473 | 16 188 | 12.0–13.7 |
| khttp (Rust) | keep-alive | 250 127 | 235 945 | 248 636 | 0.10–0.12 |
| khttp (Rust) | close | 115 355 | 112 033 | 114 900 | 0.74–0.78 |

Lectura local: con cliente externo se ve el headroom real que el cliente libuv
de `e2e_bench.jl` tapaba: `:uring` (~0.39–0.43M req/s) supera ~8× a
`:sockets` (un solo loop `@async`, ~48–52k) y ~1.6× a khttp en keep-alive; en
`Connection: close` uring logra ~81–87k contra ~112–115k de khttp (el costo de
accept/handshake manda) y sockets ~16k. Los números son de una máquina local;
repetir el comando en el mismo host antes/después de cambios.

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

## 6. Cómo registrar cambios

Toda optimización o cambio de hot path debe acompañarse de:

1. salida antes/después de `alloc_bench.jl` (mismo commit base, misma máquina),
2. corrida de `e2e_bench.jl` con los mismos flags (guardar al menos una fila),
3. nota breve en `docs/BENCHMARKS.md` o en el mensaje de commit, incluyendo
   optimizaciones descartadas y por qué.
