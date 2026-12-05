# The symjit library, taken from symjit's Python wheels on PyPI.
#
# symjit's wheels (py3-none-<platform>) carry the Rust library as symjit/_lib*.so|.pyd: a plain C shared
# library (no Python inside) that exports the C API this package calls. SymJit.jl downloads the wheel for this
# platform, checks its sha256 against PyPI, extracts the library into a scratch space (one directory per
# version) and loads it on first use. So SymJit.jl follows symjit's releases without artifacts of its own.
#
# Which library:
#   ENV["SYMJIT_LIB"]       a file (a local build of symjit, or the Python package's _lib*.so)
#   ENV["SYMJIT_VERSION"]   a version from PyPI (downloaded if not cached)
#   otherwise               the newest cached version; if none, the newest supported version on PyPI
# SymJit.update() downloads the newest supported version (used after restarting Julia).

using Downloads
using Libdl
using SHA
using Scratch
using p7zip_jll

# the C API this package calls (execute + ptr_*: symjit 2.29); a new major version may change it
const MIN_VERSION = v"2.29.0"
const MAX_VERSION = v"3.0.0"   # exclusive
const PYPI = "https://pypi.org/pypi/symjit"
const LIBNAME = "libsymjit." * Libdl.dlext

const LIB = Ref{Ptr{Cvoid}}(C_NULL)
const LIBPATH = Ref{String}("")
const LIBVERSION = Ref{Union{VersionNumber,Nothing}}(nothing)
const SYMBOLS = Dict{Symbol,Ptr{Cvoid}}()   # filled once when the library is loaded, read-only afterwards
# the C functions this package calls (resolved together, so finalizers never take a lock)
const NAMES = (:compile, :check_status, :count_states, :count_params, :count_obs, :count_diffs, :ptr_states,
               :ptr_params, :ptr_obs, :ptr_diffs, :execute, :execute_matrix, :create_defuns, :finalize_defuns,
               :finalize, :dump, :info, :create_matrix, :finalize_matrix, :add_row)
const LOCK = ReentrantLock()

supported(v::VersionNumber) = MIN_VERSION <= v < MAX_VERSION && isempty(v.prerelease)

"""the wheel for this machine: a predicate on PyPI file names"""
function wheel_matches(filename::AbstractString)
    endswith(filename, ".whl") || return false
    arch = Sys.ARCH
    if Sys.islinux()
        # manylinux = glibc; musl systems (musllinux) are not built by symjit
        occursin("manylinux", filename) || return false
        return arch == :x86_64 ? endswith(filename, "_x86_64.whl") :
               arch == :aarch64 ? endswith(filename, "_aarch64.whl") : false
    elseif Sys.isapple()
        occursin("macosx", filename) || return false
        endswith(filename, "_universal2.whl") && return true
        return arch == :aarch64 ? endswith(filename, "_arm64.whl") :
               arch == :x86_64 ? endswith(filename, "_x86_64.whl") : false
    elseif Sys.iswindows()
        return arch == :x86_64 && endswith(filename, "win_amd64.whl")
    end
    return false
end

function pypi_json(url)
    buf = IOBuffer()
    Downloads.download(url, buf)
    return JSON.parse(String(take!(buf)))
end

"""the wheel of `version` for this machine: (url, sha256, filename), or nothing"""
function pypi_wheel(files)
    for f in files
        if wheel_matches(f["filename"]) && !get(f, "yanked", false)
            return (f["url"], f["digests"]["sha256"], f["filename"])
        end
    end
    return nothing
end

"""the supported versions on PyPI with a wheel for this machine, newest first"""
function available_versions()
    releases = pypi_json("$PYPI/json")["releases"]
    vs = VersionNumber[]
    for (s, files) in releases
        v = tryparse(VersionNumber, s)
        if v !== nothing && supported(v) && pypi_wheel(files) !== nothing
            push!(vs, v)
        end
    end
    return sort!(vs; rev = true)
end

library_root() = get_scratch!(@__MODULE__, "symjit-libraries")

"""the versions already downloaded, newest first"""
function cached_versions()
    root = library_root()
    vs = VersionNumber[]
    for d in readdir(root)
        v = tryparse(VersionNumber, d)
        if v !== nothing && supported(v) && isfile(joinpath(root, d, LIBNAME))
            push!(vs, v)
        end
    end
    return sort!(vs; rev = true)
end

"""download symjit `version`'s wheel for this machine and extract its library; returns the library's path"""
function download_library(version::VersionNumber)
    supported(version) ||
        error("symjit $version is not supported by this SymJit.jl (needs $MIN_VERSION ≤ version < $MAX_VERSION)")
    target = joinpath(library_root(), string(version))
    isfile(joinpath(target, LIBNAME)) && return joinpath(target, LIBNAME)
    w = pypi_wheel(pypi_json("$PYPI/$version/json")["urls"])
    w === nothing && error("symjit $version has no wheel for this machine ($(Sys.MACHINE)) on PyPI")
    url, sha, filename = w
    mktempdir(library_root()) do tmp
        wheel = joinpath(tmp, filename)
        @info "SymJit: downloading symjit $version from PyPI ($filename)"
        Downloads.download(url, wheel)
        digest = open(io -> bytes2hex(sha256(io)), wheel)
        digest == sha || error("sha256 of $filename is $digest, PyPI says $sha")
        out = joinpath(tmp, "lib")
        run(pipeline(`$(p7zip_jll.p7zip()) e $wheel -o$out -y "symjit/_lib*"`; stdout = devnull))
        libs = filter(f -> startswith(f, "_lib"), readdir(out))
        length(libs) == 1 || error("expected one symjit/_lib* in $filename, found $(libs)")
        lib = joinpath(out, LIBNAME)
        mv(joinpath(out, only(libs)), lib)
        Sys.iswindows() || chmod(lib, 0o755)
        mv(out, target; force = true)   # the version's directory appears complete or not at all
    end
    return joinpath(target, LIBNAME)
end

"""(path, version or nothing) of the library to load"""
function resolve_library()
    if haskey(ENV, "SYMJIT_LIB")
        return ENV["SYMJIT_LIB"], nothing
    end
    if haskey(ENV, "SYMJIT_VERSION")
        v = VersionNumber(ENV["SYMJIT_VERSION"])
        return download_library(v), v
    end
    cached = cached_versions()
    if !isempty(cached)
        v = first(cached)
        return joinpath(library_root(), string(v), LIBNAME), v
    end
    vs = try
        available_versions()
    catch e
        error("SymJit: no symjit library cached and PyPI is not reachable ($e). " *
              "Set ENV[\"SYMJIT_LIB\"] to a symjit library file.")
    end
    isempty(vs) && error("SymJit: PyPI has no symjit $MIN_VERSION..<$MAX_VERSION wheel for $(Sys.MACHINE)")
    return download_library(first(vs)), first(vs)
end

"""load the library (once); returns its handle"""
function library()
    LIB[] != C_NULL && return LIB[]
    lock(LOCK) do
        if LIB[] == C_NULL
            path, v = resolve_library()
            h = Libdl.dlopen(path)
            for name in NAMES
                SYMBOLS[name] = Libdl.dlsym(h, name)
            end
            LIBPATH[] = path
            LIBVERSION[] = v
            LIB[] = h
        end
    end
    return LIB[]
end

"""the address of the C function `name` (one of NAMES) in the library"""
function sym(name::Symbol)
    LIB[] == C_NULL && library()
    return SYMBOLS[name]
end

"""
    SymJit.library_info()

The loaded symjit library: its path and version (`nothing` when given by `SYMJIT_LIB`).
"""
library_info() = (library(); (path = LIBPATH[], version = LIBVERSION[]))

"""
    SymJit.update()

Download the newest symjit on PyPI that this package supports, if it is not cached yet. A running session keeps
the library it loaded; the new one is used after restarting Julia (unless `SYMJIT_VERSION` or `SYMJIT_LIB` says
otherwise). Returns the newest version.
"""
function update()
    vs = available_versions()
    isempty(vs) && error("SymJit: PyPI has no symjit $MIN_VERSION..<$MAX_VERSION wheel for $(Sys.MACHINE)")
    v = first(vs)
    download_library(v)
    loaded = LIBVERSION[]
    if loaded !== nothing && loaded != v
        @info "SymJit: symjit $v downloaded; restart Julia to use it (this session uses $loaded)"
    end
    return v
end

"""
    SymJit.clean(; keep = 1)

Delete cached libraries except the newest `keep` versions.
"""
function clean(; keep::Integer = 1)
    for v in cached_versions()[(keep + 1):end]
        v == LIBVERSION[] && continue
        rm(joinpath(library_root(), string(v)); recursive = true, force = true)
    end
end
