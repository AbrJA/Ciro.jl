using Pkg

Pkg.activate(@__DIR__)
Pkg.Registry.add(RegistrySpec(url = "https://github.com/JuliaRegistries/General"))
Pkg.update()
Pkg.resolve()
Pkg.precompile()
