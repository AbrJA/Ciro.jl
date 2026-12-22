using Documenter, Ciro

makedocs(modules = [Ciro],
         sitename = "Ciro.jl",
         format = Documenter.HTML(),
         checkdocs = :exports,
         root = @__DIR__)

deploydocs(repo = "github.com/AbrJA/Ciro.jl.git",
           root = @__DIR__)
