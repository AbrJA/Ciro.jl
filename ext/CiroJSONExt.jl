module CiroJSONExt

using Ciro, JSON
import Ciro.Interface: json, json_body

json(value; status::Int=200) = json(JSON.json(value); status=status)

json_body(ctx::Ciro.RequestContext) = JSON.parse(ctx.request.body)
json_body(ctx::Ciro.RequestContext, ::Type{T}) where {T} =
    JSON.parse(ctx.request.body, T)

end
