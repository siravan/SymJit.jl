
mutable struct Mat
    handle::Ptr{Cvoid}
    vecs::Array{Ptr{Cdouble}}
end

function Mat()
    # handle = ccall(sym(:create_matrix), Ptr{Cvoid}, ())
    handle = @ccall $(sym(:create_matrix))()::Ptr{Cvoid}
    mat = Mat(handle, Array{Ptr{Cdouble}}[])

    finalizer(mat) do x
        ccall(sym(:finalize_matrix), Cvoid, (Ptr{Cvoid},), mat.handle)
    end

    return mat
end

function create_matrix(X)
    nrows, ncols = size(X)
    mat = Mat()

    for col = 1:ncols
        ptr = pointer(X, 1 + (col-1)*nrows)
        # ccall(sym(:add_row), Cvoid, (Ptr{Cvoid}, Ptr{Cdouble}, Cint), mat.handle, ptr, nrows)
        @ccall $(sym(:add_row))(
            mat.handle::Ptr{Cvoid},
            ptr::Ptr{Cdouble},
            nrows::Cint,
        )::Cvoid
    end

    return mat
end
