using Test

using Symbolics
using SymJit
using OrdinaryDiffEq

@variables x y t
@variables σ ρ β

@testset "compile_func" begin
    f = SymJit.compile_func([x, y], [x+y, x*y])
    @test f([2, 3]) == [5.0, 6.0]
    # parameters
    g = SymJit.compile_func([x, y], [σ * x + y]; params = [σ])
    @test g([2.0, 3.0], [10.0]) == [23.0]
    # vectorized: rows are samples
    X = rand(100, 2)
    Y = f(X)
    @test Y[:, 1] ≈ X[:, 1] .+ X[:, 2]
    @test Y[:, 2] ≈ X[:, 1] .* X[:, 2]
end

@testset "compile_func complex" begin
    f = compile_func([x, y], [x+y, x*y, x^3]; dtype = :complex)
    @test f([4+5im, 5+1im]) == [9.0 + 6.0im, 15.0 + 29.0im, -236.0 + 115.0im]
end

@testset "compile_func of a Julia function" begin
    h(x, y, z) = x + y * z
    f = compile_func(h)
    @test f(3, 4, 5) == 23.0
end

@testset "compile_ode" begin
    f = SymJit.compile_ode(t, [x, y], [y, -x])
    prob = ODEProblem(f, [0.0, 1.0], (0.0, 2*pi), Float64[])
    sol = solve(prob, Tsit5(); reltol = 1e-8, abstol = 1e-10)
    @test all(abs.(sol[1, :] .- sin.(sol.t)) .< 0.0001)  # sol[1,:] should be sin(sol.t)
end

@testset "compile_ode and compile_jac with parameters" begin
    z = only(@variables z)
    eqs = [σ * (y - x), x * (ρ - z) - y, x * y - β * z]
    f = compile_ode(t, [x, y, z], eqs; params = [σ, ρ, β])
    jac = compile_jac(t, [x, y, z], eqs; params = [σ, ρ, β])
    u, p = [1.0, 2.0, 3.0], [10.0, 28.0, 8 / 3]
    du = zeros(3)
    f(du, u, p, 0.0)
    @test du ≈ [10.0, 1.0*(28.0-3.0) - 2.0, 2.0 - 8.0]
    J = zeros(3, 3)
    jac(J, u, p, 0.0)
    @test J ≈ [-10.0 10.0 0.0; 28.0-3.0 -1.0 -1.0; 2.0 1.0 -8/3]
    prob = ODEProblem(ODEFunction(f; jac), u, (0.0, 1.0), p)
    # compiled code takes no dual numbers: FBDF uses the Jacobian only (Rosenbrock methods need
    # autodiff = AutoFiniteDiff() for their time derivative)
    @test solve(prob, FBDF()).retcode == ReturnCode.Success
end

@testset "compile_json" begin
    # symjit's model JSON, as symjit.structure.model_ode writes it (states = [t; u])
    model = """{"iv": {"name": "\$_", "val": 0.0}, "params": [{"name": "a", "val": 0.0}],
        "states": [{"name": "t", "val": 0.0}, {"name": "x", "val": 0.0}, {"name": "y", "val": 0.0}],
        "algs": [], "obs": [],
        "odes": [{"lhs": {"type": "Tree", "op": "Differential", "args": [{"type": "Var", "name": "x"}]},
                  "rhs": {"type": "Var", "name": "y"}},
                 {"lhs": {"type": "Tree", "op": "Differential", "args": [{"type": "Var", "name": "y"}]},
                  "rhs": {"type": "Tree", "op": "times", "args": [{"type": "Const", "val": -1.0},
                          {"type": "Var", "name": "a"}, {"type": "Var", "name": "x"}]}}]}"""
    f = compile_json(model; kind = :ode)
    du = zeros(2)
    f(du, [2.0, 3.0], [5.0], 0.0)
    @test du == [3.0, -10.0]
end

@testset "library from PyPI" begin
    info = SymJit.library_info()
    @test isfile(info.path)
    if !haskey(ENV, "SYMJIT_LIB")
        @test info.version >= SymJit.MIN_VERSION
        @test info.version in SymJit.cached_versions()
    end
    # wheel selection by file name
    names = ["symjit-2.29.4-py3-none-macosx_10_13_x86_64.whl", "symjit-2.29.4-py3-none-macosx_11_0_arm64.whl",
             "symjit-2.29.4-py3-none-manylinux_2_28_aarch64.whl", "symjit-2.29.4-py3-none-manylinux_2_28_x86_64.whl",
             "symjit-2.29.4-py3-none-win_amd64.whl", "symjit-2.29.4.tar.gz"]
    @test count(SymJit.wheel_matches, names) == 1
    @test !SymJit.supported(v"2.28.6") && SymJit.supported(v"2.29.4") && !SymJit.supported(v"3.0.0")
end
