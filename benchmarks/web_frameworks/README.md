# the-benchmarker/web-frameworks v2 reference app

Six-route v2 scenario app for Ciro.jl (`GET /`, `GET /user/{id}`, `POST /user`,
`GET /serialization`, `POST /deserialization`, `POST /upload`) implementing the
validation and error contract in the-benchmarker/web-frameworks `SCENARIO.md`:

- listens on port `3000` (`PORT` environment variable overrides it locally);
- uses Ciro's default `NullLogger`/`NullTelemetry` (no request/access logs) and
  never adds `Content-Encoding`;
- parses JSON through the `CiroJSONExt` extension (`JSON.jl`) and multipart
  bodies through `parse_multipart` (in-memory, no temporary files);
- checks media types before parsing (`415`), validates IDs/seed/query/items and
  multipart file parts (`400`), and computes SHA-256 with the `SHA` stdlib.

## Run locally

Before Ciro.jl is registered in General, point this project at the checkout
with `Pkg.develop` (works on Julia 1.10 LTS):

```bash
julia --project=benchmarks/web_frameworks -e 'using Pkg; Pkg.develop(path=pwd())'
julia --project=benchmarks/web_frameworks benchmarks/web_frameworks/server.jl
```

After Ciro.jl is registered, `Pkg.develop` is no longer needed:

```bash
julia --project=benchmarks/web_frameworks -e 'using Pkg; Pkg.instantiate()'
julia --project=benchmarks/web_frameworks benchmarks/web_frameworks/server.jl
```

`benchmarks/web_frameworks/Project.toml` lists `Ciro`, `JSON`, and `SHA`; the
`Manifest.toml` created by `Pkg.develop` is git-ignored. On Julia 1.11 and
newer, `Pkg.develop` may also add a local `[sources]` entry to `Project.toml`;
remove it before committing or copying the files to the-benchmarker (the
checked-in `Project.toml` has no `[sources]`).

`main()` warms the six route handlers, JSON, and multipart code paths before
listening, so the first contract request does not pay Julia's JIT compile time
and time out. Startup therefore takes several seconds after the container
starts. The framework `config.yaml` sets
`language.docker_run_options: "--security-opt seccomp=unconfined"` so Docker's
default seccomp profile does not block the io_uring syscalls used by
`Ciro_jll`; use a minimal io_uring-capable profile instead if the harness
policy requires it.

## Submit to the-benchmarker/web-frameworks

Copy `server.jl`, `Project.toml`, `deps.jl`, and `config.yaml` from this
directory into `julia/ciro/` in a checkout of
[the-benchmarker/web-frameworks](https://github.com/the-benchmarker/web-frameworks)
(the Julia language Dockerfile copies `server.jl`, `Project.toml`, and
`deps.jl` and runs `julia -t auto server.jl`). The framework config omits
`specs`, selecting the default v2 contract, and pins `Ciro = "0.1"`; update the
`version` field in `config.yaml` if the registered release differs.
