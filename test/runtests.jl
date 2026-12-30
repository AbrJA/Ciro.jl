using Test
using Ciro

@testset "Ciro.jl" begin
    include("interfaces_test.jl")
    include("request_helpers_test.jl")
    include("readme_test.jl")
    include("json_extension_test.jl")
    include("request_contract_test.jl")
    include("router_test.jl")
    include("runtime_test.jl")
    include("fuzz_test.jl")
    include("stream_test.jl")
    include("telemetry_test.jl")
    include("core_test.jl")
    include("backend_test.jl")
    include("acceptance_test.jl")
    include("scenario_test.jl")
    include("quality_test.jl")
end
