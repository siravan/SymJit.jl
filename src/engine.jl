 abstract type FuncType end
abstract type Lambdify <: FuncType end
abstract type FastFunc <: FuncType end
abstract type OdeFunc <: FuncType end
abstract type JacFunc <: FuncType end


# A compiled function: the handle of symjit's CompilerResult and views of its memory (states, params,
# obs, diffs) through the C API's ptr_* functions. Calls write the inputs, run `execute` and read the
# outputs, as the Python package does (symjit >= 2.2x: the generated code needs its runtime, so it is
# no longer copied out of the library and called directly).
mutable struct Func{T}
    handle::Ptr{Cvoid}
    states::Vector
    params::Vector
    obs::Vector
    diffs::Vector
    count_states::Int
    count_params::Int
    count_obs::Int
    count_diffs::Int
end

const USE_SIMD = 0x01
const USE_THREADS = 0x02
const CSE = 0x04
const FASTMATH = 0x08
const COMPLEX = 0x20
const OPT_LEVEL_MASK = 0x0f00
const OPT_LEVEL_SHIFT = 8

function view_of(ptr, n, ::Type{E}) where {E}
    n == 0 && return E[]
    return unsafe_wrap(Array, Ptr{E}(ptr), n; own = false)
end

function compile_model(
    T,
    model;
    ty = "native",
    use_simd = true,
    use_threads = true,
    cse = true,
    fastmath = false,
    opt_level = 2,
    dtype = :real,
)
    @assert dtype in [:real, :complex]
    is_complex = dtype == :complex

    opt = (
        (use_simd ? USE_SIMD : 0) | (use_threads ? USE_THREADS : 0) | (cse ? CSE : 0) |
        (fastmath ? FASTMATH : 0) | (is_complex ? COMPLEX : 0) |
        ((opt_level << OPT_LEVEL_SHIFT) & OPT_LEVEL_MASK)
    )

    df = @ccall $(sym(:create_defuns))()::Ptr{Cvoid}
    handle = @ccall $(sym(:compile))(model::Cstring, ty::Cstring, opt::Cuint, df::Ptr{Cvoid})::Ptr{Cvoid}
    status = unsafe_string(@ccall $(sym(:check_status))(handle::Ptr{Cvoid})::Ptr{Cchar})

    if status != "Success"
        error("compilation error: $status")
    end

    k = is_complex ? 2 : 1
    E = is_complex ? ComplexF64 : Float64

    count_states = (@ccall $(sym(:count_states))(handle::Ptr{Cvoid})::Csize_t) ÷ k
    count_params = (@ccall $(sym(:count_params))(handle::Ptr{Cvoid})::Csize_t) ÷ k
    count_obs = (@ccall $(sym(:count_obs))(handle::Ptr{Cvoid})::Csize_t) ÷ k
    count_diffs = (@ccall $(sym(:count_diffs))(handle::Ptr{Cvoid})::Csize_t) ÷ k

    states = view_of(@ccall($(sym(:ptr_states))(handle::Ptr{Cvoid})::Ptr{Cdouble}), count_states, E)
    params = view_of(@ccall($(sym(:ptr_params))(handle::Ptr{Cvoid})::Ptr{Cdouble}), count_params, E)
    obs = view_of(@ccall($(sym(:ptr_obs))(handle::Ptr{Cvoid})::Ptr{Cdouble}), count_obs, E)
    diffs = view_of(@ccall($(sym(:ptr_diffs))(handle::Ptr{Cvoid})::Ptr{Cdouble}), count_diffs, E)

    func = Func{T}(
        handle,
        states,
        params,
        obs,
        diffs,
        count_states,
        count_params,
        count_obs,
        count_diffs,
    )

    finalizer(func) do f
        @ccall $(sym(:finalize))(f.handle::Ptr{Cvoid})::Cvoid
    end

    return func
end

execute(f::Func) = @ccall $(sym(:execute))(f.handle::Ptr{Cvoid})::Bool

function dumps(handle)
    @ccall $(sym(:dump))(handle::Ptr{Cvoid}, "_dump.bin"::Cstring, "scalar"::Cstring)::Cvoid
    bin = read("_dump.bin")
    rm("_dump.bin")
    return bin
end

function version(f::Func{T}) where T
    msg = unsafe_string(@ccall $(sym(:info))(f.handle::Ptr{Cvoid})::Ptr{Cchar})
    return msg
end

###################### compile_* functions ###############################

"""
    compile_json(model::AbstractString; kind = :ode, kw...)

Compile a model already written in symjit's model JSON (the input of the C API's `compile`, as made by the
Python package's `symjit.structure.model`, `model_ode` and `model_jac`). `kind` is `:ode` (a callable
`f(du, u, p, t)`), `:jac` (`jac(J, u, p, t)`) or `:func` (`f(u)` or `f(u, p)`, returning the outputs).
"""
function compile_json(model::AbstractString; kind = :ode, kw...)
    T = kind == :ode ? OdeFunc : kind == :jac ? JacFunc : kind == :func ? Lambdify :
        error("kind should be :ode, :jac or :func")
    return compile_model(T, model; kw...)
end

function compile_ode(sys::ODESystem; kw...)
    model = JSON.json(dictify_ode(sys))
    return compile_model(OdeFunc, model; kw...)
end

function compile_ode(sys::System; kw...)
    model = JSON.json(dictify_ode(sys))
    return compile_model(OdeFunc, model; kw...)
end

function compile_ode(t, states, eqs; params = [], kw...)
    model = JSON.json(dictify_ode(states, eqs, t; params))
    return compile_model(OdeFunc, model; kw...)
end

function symbolize_ode_func(f::Function, t)
    u = Inspector("u")
    du = Inspector("du")
    p = Inspector("p")

    f(du, u, p, t)

    states, _ = linearize(u)
    _, eqs = linearize(du)
    @assert length(states) == length(eqs)
    params, _ = linearize(p)

    return states, eqs, params
end

function compile_ode(f::Function; kw...)
    @variables t
    states, eqs, params = symbolize_ode_func(f, t)
    return compile_ode(t, states, eqs; params, kw...)
end

function compile_jac(t, states, eqs; params = [], kw...)
    n = length(states)
    @assert n == length(eqs)

    J = Num[]
    for eq in eqs
        for x in states
            deq_x = expand_derivatives(Differential(x)(eq))
            push!(J, deq_x)
        end
    end

    model = JSON.json(dictify([t; states], J; params))   # states = [t; u], as symjit's model_jac
    return compile_model(JacFunc, model; kw...)
end

function compile_jac(f::Function; kw...)
    @variables t
    states, eqs, params = symbolize_ode_func(f, t)
    return compile_jac(t, states, eqs; params, kw...)
end

function compile_func(f::Function; kw...)
    F = methods(f)[1]
    v = Inspector("v")
    states = [v[i] for i = 1:(F.nargs-1)]
    obs = f(states...)
    model = JSON.json(dictify(states, [obs]))
    return compile_model(FastFunc, model; kw...)
end

function compile_func(states, model; params = [], kw...)
    model = JSON.json(dictify(states, model; params))
    return compile_model(Lambdify, model; kw...)
end

######################### Calls #############################

function (func::Func{Lambdify})(u::AbstractVector{T}) where {T<:Number}
    func.states .= u
    execute(func)
    return copy(func.obs)
end

function (func::Func{Lambdify})(u::AbstractVector{T}, p) where {T<:Number}
    func.params .= p
    func.states .= u
    execute(func)
    return copy(func.obs)
end

function (func::Func{Lambdify})(
    u::Matrix{T},
    p = nothing;
    copy_matrix = true,
) where {T<:Number}
    if p != nothing
        func.params .= p
    end

    if copy_matrix
        states = zeros(size(u, 1), func.count_states)
        states .= u
        states_mat = create_matrix(states)
    else
        states_mat = create_matrix(u)
    end

    obs = zeros(size(u, 1), func.count_obs)
    obs_mat = create_matrix(obs)

    @ccall $(sym(:execute_matrix))(
        func.handle::Ptr{Cvoid},
        states_mat.handle::Ptr{Cvoid},
        obs_mat.handle::Ptr{Cvoid},
    )::Cvoid

    return obs
end

function (func::Func{FastFunc})(args...)
    @assert func.count_obs == 1
    func.states .= args
    execute(func)
    return func.obs[1]
end

# models from compile_ode (Symbolics) and symjit.structure.model_ode: states = [t; u]
function (f::Func{OdeFunc})(du, u, p, t)
    f.states[1] = t
    f.states[2:end] .= u
    if f.count_params > 0
        f.params .= p
    end
    execute(f)
    du .= f.diffs
    return nothing
end

# models from compile_jac and symjit.structure.model_jac: states = [t; u], obs = J row by row
function (f::Func{JacFunc})(J, u, p, t)
    n = length(u)
    f.states[1] = t
    f.states[2:end] .= u
    if f.count_params > 0
        f.params .= p
    end
    execute(f)
    J .= transpose(reshape(f.obs, (n, n)))
    return nothing
end
