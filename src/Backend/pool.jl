# Resource Pools — zero-allocation hot paths via pre-allocated flat arrays

# Connection Pool

"""
    ConnectionPool(; max_size=1024)

Thread-local pool of pre-allocated conn_t structs.
Avoids malloc/free on every request in steady state.
"""
struct ConnectionPool
    pool :: Vector{Connection}
    max  :: Int
end

ConnectionPool(; max_size::Int=1024) = ConnectionPool(Vector{Connection}(), max_size)

"""Acquire a connection from the pool (or allocate a new one)."""
@inline function acquire!(pool::ConnectionPool)::Connection
    isempty(pool.pool) && return create_connection()
    return pop!(pool.pool)
end

"""Return a connection to the pool (or free it if pool is full)."""
@inline function release!(pool::ConnectionPool, conn::Connection)
    if length(pool.pool) < pool.max
        push!(pool.pool, conn)
    else
        free_connection!(conn)
    end
    nothing
end

# Buffer Pool

"""
    BufferPool(; max_size=256, buffer_capacity=65536)

Thread-local pool of reusable byte buffers for serialization.
Avoids allocation on every response write.
"""
struct BufferPool
    pool     :: Vector{Vector{UInt8}}
    max      :: Int
    capacity :: Int
end

BufferPool(; max_size::Int=256, buffer_capacity::Int=65536) =
    BufferPool(Vector{Vector{UInt8}}(), max_size, buffer_capacity)

"""Acquire a buffer from the pool (or allocate a new one)."""
@inline function acquire!(pool::BufferPool)::Vector{UInt8}
    if !isempty(pool.pool)
        buf = pop!(pool.pool)
        length(buf) < pool.capacity && resize!(buf, pool.capacity)
        return buf
    end
    return Vector{UInt8}(undef, pool.capacity)
end

"""Return a buffer to the pool. Oversized buffers (grown by a large response)
are dropped instead of being retained forever."""
@inline function release!(pool::BufferPool, buf::Vector{UInt8})
    if length(pool.pool) < pool.max && length(buf) <= 4 * pool.capacity
        push!(pool.pool, buf)
    end
    nothing
end
