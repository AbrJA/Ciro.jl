# HTTP Method Constants (bitmask-friendly: each method has a unique bit)

module Methods
    const GET     = UInt8(1)
    const POST    = UInt8(2)
    const PUT     = UInt8(3)
    const DELETE  = UInt8(4)
    const PATCH   = UInt8(5)
    const HEAD    = UInt8(6)
    const OPTIONS = UInt8(7)
    const UNKNOWN = UInt8(0)

    "Convert method id to its bitmask position."
    @inline bitmask(m::UInt8)::UInt8 =
        (m == 0x00 || m > 0x07) ? 0x00 : UInt8(1) << (m - 1)

    @inline function _token_eq(m::AbstractString, token::String)::Bool
        n = ncodeunits(m)
        n == ncodeunits(token) || return false
        @inbounds for i in 1:n
            codeunit(m, i) == codeunit(token, i) || return false
        end
        return true
    end

    @inline function from_string(m::AbstractString)::UInt8
        n = ncodeunits(m)
        n == 3 && return _token_eq(m, "GET") ? GET :
                        _token_eq(m, "PUT") ? PUT : UNKNOWN
        n == 4 && return _token_eq(m, "POST") ? POST :
                        _token_eq(m, "HEAD") ? HEAD : UNKNOWN
        n == 5 && _token_eq(m, "PATCH") && return PATCH
        n == 6 && _token_eq(m, "DELETE") && return DELETE
        n == 7 && _token_eq(m, "OPTIONS") && return OPTIONS
        return UNKNOWN
    end

    const _STRINGS = ("UNKNOWN", "GET", "POST", "PUT", "DELETE", "PATCH", "HEAD", "OPTIONS")

    @inline function to_string(m::UInt8)::String
        idx = Int(m) + 1
        return idx <= length(_STRINGS) ? _STRINGS[idx] : "UNKNOWN"
    end

    const _ALLOW_HEADERS = let
        strings = ntuple(128) do k
            mask = UInt8(k - 1)
            buf = IOBuffer()
            first = true
            for m in UInt8(1):UInt8(7)
                if (mask & bitmask(m)) != 0
                    first || print(buf, ", ")
                    first = false
                    print(buf, _STRINGS[Int(m) + 1])
                end
            end
            String(take!(buf))
        end
        strings
    end

    "Convert a bitmask of methods to a comma-separated Allow header value."
    @inline allow_header(mask::UInt8)::String =
        @inbounds _ALLOW_HEADERS[Int(mask & 0x7f) + 1]
end

export Methods
