-module(nova_cache_otel).
-moduledoc false.

-export([start_span/2, end_span/2, count/3]).

-type span() :: {term(), term()} | undefined.

-export_type([span/0]).

-spec start_span(atom(), map()) -> span().
start_span(Name, Attributes) ->
    case loaded(otel_tracer) of
        true ->
            Tracer = apply(opentelemetry, get_application_tracer, [?MODULE]),
            Parent = apply(otel_tracer, current_span_ctx, []),
            SpanCtx = apply(otel_tracer, start_span, [Tracer, Name, #{attributes => Attributes}]),
            _ = apply(otel_tracer, set_current_span, [SpanCtx]),
            {SpanCtx, Parent};
        false ->
            undefined
    end.

-spec end_span(span(), map()) -> ok.
end_span(undefined, _Attributes) ->
    ok;
end_span({SpanCtx, Parent}, Attributes) ->
    _ = apply(otel_span, set_attributes, [SpanCtx, Attributes]),
    _ = apply(otel_span, end_span, [SpanCtx]),
    _ = apply(otel_tracer, set_current_span, [Parent]),
    ok.

-spec count(atom(), non_neg_integer(), map()) -> ok.
count(_Name, 0, _Attributes) ->
    ok;
count(Name, N, Attributes) ->
    case loaded(otel_counter) of
        true ->
            Scope = apply(opentelemetry, get_application_scope, [?MODULE]),
            Meter = apply(opentelemetry_experimental, get_meter, [Scope]),
            _ = counter(Meter, Name),
            Ctx = apply(otel_ctx, get_current, []),
            _ = apply(otel_counter, add, [Ctx, Meter, Name, N, Attributes]),
            ok;
        false ->
            ok
    end.

counter(Meter, Name) ->
    try apply(otel_meter, lookup_instrument, [Meter, Name]) of
        undefined -> create_counter(Meter, Name);
        Instrument -> Instrument
    catch
        error:undef -> create_counter(Meter, Name)
    end.

create_counter(Meter, Name) ->
    apply(otel_meter, create_counter, [Meter, Name, #{}]).

loaded(Module) ->
    code:ensure_loaded(Module) =:= {module, Module}.
