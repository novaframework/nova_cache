-module(nova_cache_otel_SUITE).

-export([all/0, init_per_suite/1, end_per_suite/1, init_per_testcase/2, end_per_testcase/2]).
-export([
    fetch_load_span/1,
    fetch_hit_span/1,
    fetch_error_span/1,
    put_span/1,
    invalidate_spans/1,
    hit_and_miss_counters/1,
    ttl_evict_counter/1,
    sweep_evict_counter/1,
    max_size_evict_counter/1,
    refresh_picks_up_otel/1
]).

-include_lib("stdlib/include/assert.hrl").
-include_lib("opentelemetry/include/otel_span.hrl").
-include_lib("opentelemetry_experimental/include/otel_metrics.hrl").

all() ->
    [
        fetch_load_span,
        fetch_hit_span,
        fetch_error_span,
        put_span,
        invalidate_spans,
        hit_and_miss_counters,
        ttl_evict_counter,
        sweep_evict_counter,
        max_size_evict_counter,
        refresh_picks_up_otel
    ].

init_per_suite(Config) ->
    _ = application:load(opentelemetry),
    Processor = {otel_simple_processor, #{exporter => {otel_exporter_pid, self()}}},
    ok = application:set_env(opentelemetry, processors, [Processor]),
    {ok, _} = application:ensure_all_started(opentelemetry),
    _ = application:load(opentelemetry_experimental),
    ok = application:set_env(opentelemetry_experimental, readers, [
        #{
            module => otel_metric_reader,
            config => #{exporter => {nova_cache_test_metric_exporter, []}}
        }
    ]),
    {ok, _} = application:ensure_all_started(opentelemetry_experimental),
    _ = application:load(nova_cache),
    ok = application:set_env(nova_cache, caches, #{
        otel => #{adapter => nova_cache_ets, ttl_default => 60_000},
        lazy => #{adapter => nova_cache_ets, sweep_interval => 60_000},
        swept => #{adapter => nova_cache_ets, sweep_interval => 50},
        bounded => #{adapter => nova_cache_ets, max_size => 1, sweep_interval => 50}
    }),
    {ok, _} = application:ensure_all_started(nova_cache),
    ok = nova_cache:refresh_telemetry(),
    Config.

end_per_suite(_Config) ->
    ok = application:stop(nova_cache),
    ok = application:unset_env(nova_cache, caches),
    ok = application:stop(opentelemetry_experimental),
    ok = application:stop(opentelemetry).

init_per_testcase(_Case, Config) ->
    otel_simple_processor:set_exporter(otel_exporter_pid, self()),
    persistent_term:put(nova_cache_test_metric_pid, self()),
    Config.

end_per_testcase(_Case, _Config) ->
    _ = persistent_term:erase(nova_cache_test_metric_pid),
    flush(),
    ok.

fetch_load_span(_Config) ->
    {ok, 1} = nova_cache:fetch(otel, ~"load", fun() -> {ok, 1} end),
    Fetch = span('nova_cache.fetch'),
    ?assertEqual(
        #{'cache.name' => ~"otel", 'cache.key.length' => 4, result => ~"loaded"},
        attributes(Fetch)
    ),
    Put = span('nova_cache.put'),
    ?assertEqual(Fetch#span.span_id, Put#span.parent_span_id).

fetch_hit_span(_Config) ->
    ok = nova_cache:put(otel, ~"hit", 1),
    {ok, 1} = nova_cache:fetch(otel, ~"hit", fun() -> {ok, 2} end),
    ?assertMatch(#{result := ~"hit"}, attributes(span('nova_cache.fetch'))).

fetch_error_span(_Config) ->
    {error, nope} = nova_cache:fetch(otel, ~"err", fun() -> {error, nope} end),
    ?assertMatch(#{result := ~"error"}, attributes(span('nova_cache.fetch'))).

put_span(_Config) ->
    ok = nova_cache:put(otel, ~"abc", 1),
    ?assertEqual(
        #{'cache.name' => ~"otel", 'cache.key.length' => 3},
        attributes(span('nova_cache.put'))
    ).

invalidate_spans(_Config) ->
    ok = nova_cache:invalidate(otel, ~"k"),
    ?assertEqual(
        #{'cache.name' => ~"otel", 'cache.invalidate.scope' => ~"key"},
        attributes(span('nova_cache.invalidate'))
    ),
    ok = nova_cache:invalidate(otel, [~"a", ~"b"]),
    ?assertMatch(
        #{'cache.invalidate.scope' := ~"keys"}, attributes(span('nova_cache.invalidate'))
    ).

hit_and_miss_counters(_Config) ->
    ok = nova_cache:put(otel, ~"counted", 1),
    {ok, 1} = nova_cache:get(otel, ~"counted"),
    miss = nova_cache:get(otel, ~"absent"),
    Metrics = metrics(),
    ?assert(value('nova_cache.hit', #{'cache.name' => ~"otel"}, Metrics) >= 1),
    ?assert(value('nova_cache.miss', #{'cache.name' => ~"otel"}, Metrics) >= 1).

ttl_evict_counter(_Config) ->
    ok = nova_cache:put(lazy, ~"k", 1, #{ttl => 1}),
    timer:sleep(5),
    miss = nova_cache:get(lazy, ~"k"),
    Attrs = #{'cache.name' => ~"lazy", reason => ~"ttl"},
    ?assertEqual(1, value('nova_cache.evict', Attrs, metrics())).

sweep_evict_counter(_Config) ->
    ok = nova_cache:put(swept, ~"k", 1, #{ttl => 1}),
    timer:sleep(200),
    Attrs = #{'cache.name' => ~"swept", reason => ~"sweep"},
    ?assertEqual(1, value('nova_cache.evict', Attrs, metrics())).

max_size_evict_counter(_Config) ->
    [ok = nova_cache:put(bounded, K, 1) || K <- [~"a", ~"b", ~"c"]],
    timer:sleep(200),
    Attrs = #{'cache.name' => ~"bounded", reason => ~"max_size"},
    ?assertEqual(2, value('nova_cache.evict', Attrs, metrics())).

refresh_picks_up_otel(_Config) ->
    persistent_term:put(nova_cache_otel_tracing, false),
    persistent_term:put(nova_cache_otel_meter, none),
    ok = nova_cache:put(otel, ~"stale", 1),
    receive
        {span, _} -> ct:fail(span_from_cached_disabled_state)
    after 200 -> ok
    end,
    ok = nova_cache:refresh_telemetry(),
    ok = nova_cache:put(otel, ~"fresh", 1),
    _ = span('nova_cache.put'),
    {ok, 1} = nova_cache:get(otel, ~"fresh"),
    ?assert(value('nova_cache.hit', #{'cache.name' => ~"otel"}, metrics()) >= 1).

span(Name) ->
    receive
        {span, #span{name = Name} = Span} -> Span
    after 2000 -> ct:fail({no_span, Name})
    end.

attributes(#span{attributes = Attributes}) ->
    otel_attributes:map(Attributes).

metrics() ->
    flush_metrics(),
    otel_meter_server:force_flush(),
    collect([]).

collect(Acc) ->
    receive
        {otel_metric, M} -> collect([M | Acc])
    after 500 -> Acc
    end.

value(Name, Attributes, Metrics) ->
    lists:sum([
        V
     || #metric{name = N, data = #sum{datapoints = Points}} <- Metrics,
        N =:= Name,
        #datapoint{attributes = A, value = V} <- Points,
        A =:= Attributes
    ]).

flush() ->
    receive
        {span, _} -> flush();
        {otel_metric, _} -> flush()
    after 0 -> ok
    end.

flush_metrics() ->
    receive
        {otel_metric, _} -> flush_metrics()
    after 0 -> ok
    end.
