# Runtime dispatch on a drawable's material that compiles only the materials a
# scene draws and allocates nothing per draw.
#
# A static `if mat isa A ... elseif mat isa B ...` chain makes the compiler infer
# every branch (every material type, times every argument combination below it)
# the first time the caller compiles, whatever the scene contains. A plain
# dynamic call instead boxes each isbits argument (matrices, vectors, floats) on
# every draw. Here the arguments travel in a reusable mutable slot whose field
# holds them inline, and the dynamic call passes only the kernel (a singleton),
# the slot and the references it dispatches on (the material, or its texture
# maps: heap references already, being loaded from abstractly typed fields), so
# it allocates nothing and returns `nothing`.
#
# Slots live in a table installed in task-local storage for the duration of a
# frame (`_install_material_calls!`): the table of the `RenderCache` when there is
# one, so repeated cached frames reuse their slots, and a fresh table otherwise.
# A slot keeps its last arguments (the frame's own objects, which the cache's
# draw lists also hold until the next frame); at the end of each frame
# `_end_material_frame!` drops the slots that frame did not use, so a cache never
# keeps an earlier scene alive. A draw outside any frame gets a fresh slot.

mutable struct _MaterialCall{A<:Tuple}
    args::A
    ret::Int    # result of an `Int`-returning kernel (`_dispatch_material_int`)
    _MaterialCall{A}() where {A<:Tuple} = new{A}()
end

# Slot types of a table, searched linearly: a frame uses a handful of argument
# shapes, and comparing a few `DataType`s per draw costs less than hashing.
mutable struct _MaterialCallTable
    types::Vector{DataType}
    slots::Vector{Any}
    used::Vector{Int}        # generation in which each slot was last used
    generation::Int
end

_MaterialCallTable() = _MaterialCallTable(DataType[], Any[], Int[], 0)

const _MATERIAL_CALLS_KEY = :__diff3d_material_calls

@inline function _material_call_slot(::Type{A}) where {A<:Tuple}
    table = get(task_local_storage(), _MATERIAL_CALLS_KEY, nothing)
    table === nothing && return _MaterialCall{A}()
    table = table::_MaterialCallTable
    types = table.types
    @inbounds for i in eachindex(types)
        if types[i] === _MaterialCall{A}
            table.used[i] = table.generation
            return table.slots[i]::_MaterialCall{A}
        end
    end
    slot = _MaterialCall{A}()
    push!(types, _MaterialCall{A})
    push!(table.slots, slot)
    push!(table.used, table.generation)
    return slot
end

# Start a frame on `table`: slots not used before `_end_material_frame!` are
# dropped then.
function _begin_material_frame!(table::_MaterialCallTable)
    table.generation += 1
    return table
end

function _end_material_frame!(table::_MaterialCallTable)
    types, slots, used = table.types, table.slots, table.used
    kept = 0
    @inbounds for i in eachindex(types)
        used[i] == table.generation || continue
        kept += 1
        types[kept], slots[kept], used[kept] = types[i], slots[i], used[i]
    end
    resize!(types, kept)
    resize!(slots, kept)
    resize!(used, kept)
    return table
end

# `f(refs..., args)`, specialized on the runtime types of `refs` only when a
# draw reaches it. `refs` must be values already held as heap references (a
# material, or a map loaded from an untyped field) or singletons such as
# `nothing`, and `f` a function without captured state, so the dynamic call
# boxes nothing; everything else travels in `args`. The body copies the
# arguments out of the slot before calling `f`, so a nested draw that reuses the
# slot cannot change them.
@inline function _dispatch_refs(f::F, args::A,
                                refs::Vararg{Any,N}) where {F<:Function,A<:Tuple,N}
    slot = _material_call_slot(A)
    slot.args = args
    Base.inferencebarrier(_refs_call_body)(f, slot, refs...)
    return nothing
end

function _refs_call_body(f::F, slot::_MaterialCall{A}, refs::Vararg{Any,N}) where {F,A,N}
    # `args` goes as one tuple: splatting it would exceed inference's splat
    # limit (32 arguments) for the larger kernels and box every argument.
    f(refs..., slot.args)
    return nothing
end

# `f(mat, args)` for the material `mat` of a drawable (see `_dispatch_refs`).
@inline _dispatch_material(f::F, @nospecialize(mat),
                           args::A) where {F<:Function,A<:Tuple} =
    _dispatch_refs(f, args, mat)

# `_dispatch_material` for a kernel returning an `Int`, passed back through the
# slot because a dynamically dispatched call would box it.
@inline function _dispatch_material_int(f::F, @nospecialize(mat),
                                        args::A) where {F<:Function,A<:Tuple}
    slot = _material_call_slot(A)
    slot.args = args
    Base.inferencebarrier(_material_call_body_int)(f, slot, mat)
    return slot.ret
end

function _material_call_body_int(f::F, slot::_MaterialCall{A}, mat::M) where {F,A,M}
    slot.ret = f(mat, slot.args)::Int
    return nothing
end

# Make `table` the current task's slot table and return the previous one, which
# `_restore_material_calls!` puts back (in a `finally`). Worker tasks of a frame
# install their cache's table this way; a frame entry uses
# `_begin_material_calls!`/`_end_material_calls!`, which also start and end the
# table's frame.
function _install_material_calls!(table::_MaterialCallTable)
    tls = task_local_storage()
    previous = get(tls, _MATERIAL_CALLS_KEY, nothing)
    tls[_MATERIAL_CALLS_KEY] = table
    return previous
end

# The key is overwritten, never deleted: each `delete!` leaves a tombstone in the
# task's `IdDict`, which then rehashes (and allocates) every few dozen frames.
function _restore_material_calls!(previous)
    task_local_storage()[_MATERIAL_CALLS_KEY] = previous
    return nothing
end

function _begin_material_calls!(table::_MaterialCallTable)
    _begin_material_frame!(table)
    return _install_material_calls!(table)
end

function _end_material_calls!(table::_MaterialCallTable, previous)
    _restore_material_calls!(previous)
    _end_material_frame!(table)
    return nothing
end
