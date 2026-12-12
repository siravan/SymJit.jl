using JSON
using ModelingToolkit

function trim_full(s)
    s = string(s)
    s = last(split(s, '₊'))
    s = first(split(s, '('))
    return s
end

function trim_partial(s)
    s = string(s)
    s = first(split(s, '('))
    return s
end

const cellml_ops::Dict{String,String} = Dict(
    "+" => "plus",
    "-" => "minus",
    "*" => "times",
    "/" => "divide",
    "%" => "rem",
    "^" => "power",
    "sqrt" => "root",
    "==" => "eq",
    "!=" => "neq",
    ">" => "gt",
    ">=" => "geq",
    "<" => "lt",
    "<=" => "leq",
    "&" => "and",
    "|" => "or",
    "⊻" => "xor",
    "asin" => "arcsin",
    "acos" => "arccos",
    "atan" => "arctan",
    "acsc" => "arccsc",
    "asec" => "arcsec",
    "acot" => "arccot",
    "asinh" => "arcsinh",
    "acosh" => "arccosh",
    "atanh" => "arctanh",
    "acsch" => "arccsch",
    "asech" => "arcsech",
    "acoth" => "arccoth",
    "log" => "ln",
    "log10" => "log",
    "ceil" => "ceiling",
    "imag" => "imaginary",
)

function opify(op)
    if haskey(cellml_ops, op)
        return cellml_ops[op]
    else
        return op
    end
end

name_indexed(v) = replace(string(v), "[" => "_", "]" => "", "," => "_", " " => "")

var_dict(var, val, stringify) = Dict("name" => name_indexed(stringify(var)), "val" => val)

expr(n::Num, stringify) = expr(n.val, stringify)

function expr(n, stringify)
    if istree(n)
        op = operation(n)
        if op isa SymbolicUtils.BasicSymbolic
            d = expr(op, stringify)
        elseif op == getindex
            d = Dict("type" => "Var", "name" => name_indexed(n))
        else
            d = Dict(
                "type" => "Tree",
                "op" => opify(stringify(operation(n))),
                "args" => [expr(c, stringify) for c in arguments(n)],
            )
        end
    elseif ModelingToolkit.unwrap_const(n) isa Number
        d = Dict("type" => "Const", "val" => float(ModelingToolkit.unwrap_const(n)))
    elseif n isa SymbolicUtils.BasicSymbolic || n isa Symbol
        d = Dict("type" => "Var", "name" => stringify(n))
    else
        error("unrecongnized node: $n")
    end

    return d
end

function equation(eq, stringify)
    return Dict("lhs" => expr(eq.lhs, stringify), "rhs" => expr(eq.rhs, stringify))
end

function equation(lhs, rhs, stringify)
    return Dict("lhs" => expr(lhs, stringify), "rhs" => expr(rhs, stringify))
end

function dictify(
    states,
    eqs,
    t=nothing;
    params=[],
    trim=false,
)
    states = unwrap_states(states)
    eqs = unwrap_eqs(eqs)

    stringify = trim ? trim_full : trim_partial
    obs = []
    for i = 0:(length(eqs)-1)
        s = Symbol("\$$i")
        push!(obs, s)
    end

    d = Dict()

    d["iv"] = var_dict(t == nothing ? "\$_" : t, 0.0, stringify)
    d["params"] = [var_dict(v, 0.0, stringify) for v in params]
    d["states"] = [var_dict(v, 0.0, stringify) for v in states]
    d["algs"] = []
    d["odes"] = []
    d["obs"] = balance([equation(lhs, rhs, stringify) for (lhs, rhs) in zip(obs, eqs)])

    return d
end

function unwrap_states(states)
    v = []

    for var in states
        if var isa Complex && isequal(var.im, 0)
            push!(v, real(var))
        else
            push!(v, var)
        end
    end

    return v
end

function unwrap_eqs(eqs)
    v = []

    for eq in eqs
        if eq isa Num
            push!(v, eq)
        else
            push!(v, Num(SymbolicUtils.unwrap(eq)))
        end
    end

    return v
end

function dictify_ode(states::Vector{Num}, eqs::Vector{Num}, t; params=[], trim=false)
    stringify = trim ? trim_full : trim_partial
    obs = []
    @assert length(states) == length(eqs)

    d = Dict()
    D = Differential(t)

    # as symjit's Python model_ode: the independent variable is the first state (t has no slot of its own
    # in the C API since symjit 2.2x; Func{OdeFunc} writes states = [t; u])
    d["iv"] = var_dict("\$_", 0.0, stringify)
    d["params"] = [var_dict(v, 0.0, stringify) for v in params]
    d["states"] = [var_dict(v, 0.0, stringify) for v in [t; states]]
    d["algs"] = []
    d["odes"] = balance([equation(D(lhs), rhs, stringify) for (lhs, rhs) in zip(states, eqs)])
    d["obs"] = []

    return d
end

function dictify_ode(sys::System; trim=false)
    stringify = trim ? trim_full : trim_partial

    d = Dict()

    iv = ModelingToolkit.get_iv(sys)
    d["iv"] = var_dict("\$_", 0.0, stringify)
    d["params"] =
        unique([var_dict(v, 0.0, stringify) for v in ModelingToolkit.parameters(sys)])
    d["states"] = [var_dict(v, 0.0, stringify) for v in [iv; ModelingToolkit.unknowns(sys)]]
    d["algs"] = balance([equation(eq, stringify) for eq in ModelingToolkit.get_alg_eqs(sys)])
    d["odes"] = balance([equation(eq, stringify) for eq in ModelingToolkit.get_diff_eqs(sys)])
    d["obs"] = balance([equation(eq, stringify) for eq in ModelingToolkit.observed(sys)])

    return d
end

#######################################################

function balance(eqs, node)
    if node["type"] == "Tree"
        args = []
        h = 0
        for arg in node["args"]
            (child, height) = balance(eqs, arg)
            push!(args, child)
            h = max(h, height) + 1
        end

        new_node = Dict(
            "type" => "Tree",
            "op" => node["op"],
            "args" => args,
        )

        if h < 50
            return (new_node, h)
        else
            k = length(eqs)
            temp = Dict("type" => "Var", "name" => "__Temp$k")
            push!(eqs, Dict("lhs" => temp, "rhs" => new_node))
            return (temp, 1)
        end
    else
        return (node, 1)
    end
end

function balance(equations)
    eqs = []
    for eq in equations
        (rhs, _) = balance(eqs, eq["rhs"])
        push!(
            eqs,
            Dict("lhs" => eq["lhs"], "rhs" => rhs)
        )
    end
    return eqs
end
