-module(nova_cache_otel).
-moduledoc false.

-include("nova_cache_otel.hrl").

-define(OTEL_TRACING, nova_cache_otel_tracing).

-export([start_span/2, end_span/2, count/3, read/2, refresh/0]).

-define(COUNTERS, ['nova_cache.hit', 'nova_cache.miss', 'nova_cache.evict']).

-type span() :: {term(), term()} | undefined.

-export_type([span/0]).

-spec refresh() -> ok.
refresh() ->
    persistent_term:put(?OTEL_TRACING, loaded(otel_tracer)),
    persistent_term:put(?OTEL_METER, meter()).

-spec start_span(atom(), map()) -> span().
start_span(Name, Attributes) ->
    case tracing() of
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

-spec read(atom(), term()) -> ok.
read(Cache, Result) ->
    Counter =
        case Result of
            {ok, _} -> 'nova_cache.hit';
            _ -> 'nova_cache.miss'
        end,
    case meter_or_none() of
        none -> ok;
        Meter -> add(Meter, Counter, 1, #{'cache.name' => atom_to_binary(Cache)})
    end.

-spec count(atom(), non_neg_integer(), map()) -> ok.
count(_Name, 0, _Attributes) ->
    ok;
count(Name, N, Attributes) ->
    case meter_or_none() of
        none -> ok;
        Meter -> add(Meter, Name, N, Attributes)
    end.

add(Meter, Name, N, Attributes) ->
    Ctx = apply(otel_ctx, get_current, []),
    _ = apply(otel_counter, add, [Ctx, Meter, Name, N, Attributes]),
    ok.

tracing() ->
    case persistent_term:get(?OTEL_TRACING, undefined) of
        undefined ->
            ok = refresh(),
            persistent_term:get(?OTEL_TRACING);
        Tracing ->
            Tracing
    end.

meter_or_none() ->
    case persistent_term:get(?OTEL_METER, undefined) of
        undefined ->
            ok = refresh(),
            persistent_term:get(?OTEL_METER);
        Meter ->
            Meter
    end.

meter() ->
    case loaded(otel_counter) andalso loaded(opentelemetry_experimental) of
        true ->
            Scope = apply(opentelemetry, get_application_scope, [?MODULE]),
            case apply(opentelemetry_experimental, get_meter, [Scope]) of
                {otel_meter_noop, _} ->
                    none;
                Meter ->
                    _ = [apply(otel_meter, create_counter, [Meter, C, #{}]) || C <- ?COUNTERS],
                    Meter
            end;
        false ->
            none
    end.

loaded(Module) ->
    code:ensure_loaded(Module) =:= {module, Module}.
