using Test
using Ciro

@testset "README examples" begin
    readme = read(joinpath(@__DIR__, "..", "README.md"), String)
    blocks = [m.captures[1] for m in eachmatch(r"```julia\r?\n(.*?)```"s, readme)]
    @test !isempty(blocks)

    # Each block is self-contained; skip installation and blocks that block on
    # start! (they are exercised by the server tests).
    mod = Module(:ReadmeExamples)
    Core.eval(mod, :(using Ciro))
    executed = 0
    for code in blocks
        (occursin("start!(", code) || occursin("Pkg.add(", code)) && continue
        Core.eval(mod, Meta.parseall(code))
        executed += 1
    end
    @test executed >= 1
end
