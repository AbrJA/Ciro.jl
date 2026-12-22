module CiroJSONExt

using Ciro, JSON
import Ciro.Interface: json, json_body

json(value; status::Int=200) = json(JSON.json(value); status=status)

json_body(ctx::Ciro.RequestContext) = JSON.parse(Ciro.raw_body(ctx))
json_body(ctx::Ciro.RequestContext, ::Type{T}) where {T} =
    JSON.parse(Ciro.raw_body(ctx), T)

end
