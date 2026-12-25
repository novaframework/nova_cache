-module(nova_cache_ets).
-moduledoc """
Single-node ETS adapter for `nova_cache`.

Each cache instance owns one gen_server and one ETS table. Reads execute
directly against ETS from the caller's process (concurrent, lock-free). Writes
also execute directly. The gen_server handles TTL sweeping, max-size
eviction, and invalidation event handlers.

## TTL semantics

Each row is stored as `{Key, Value, ExpiresAtMs}` where `ExpiresAtMs` is
`erlang:monotonic_time(millisecond) + ttl`. A row is considered live when
`ExpiresAtMs > now`. The sweep timer purges expired rows on its interval
(default 60 seconds). Lazy eviction on `get/2` returns `miss` for expired rows
before the sweep runs, so sub-second TTLs are still honoured semantically.

## Max size & eviction

If `max_size` is configured, each sweep deletes rows until the table is back
within the bound. Rows are taken in ETS table order, which for a `set` is
arbitrary: this is not LRU, and recently read rows can be evicted. The bound
is soft between sweeps.

## Options

Read from the cache spec in the `caches` app env:

- `ttl_default`: TTL in milliseconds, or `infinity` (default).
- `max_size`: row bound, or `infinity` (default).
- `sweep_interval`: milliseconds between sweeps. Default 60000.
- `invalidation`: `best_effort` (default), `ttl_only` or `strict`. A
  `ttl_only` cache does not subscribe to the invalidator, so broadcasts from
  other nodes never reach it and only TTL expires its rows.

On start the adapter creates a public ETS table, registers the cache, and
subscribes to the configured invalidator if there is one and `invalidation`
is not `ttl_only`. Start fails with
`{strict_invalidation_requires_ttl_default}` if `invalidation` is `strict`
and `ttl_default` is `infinity`, and with `function_clause` for any other
`invalidation` value.
""".

-behaviour(gen_server).
-behaviour(nova_cache_adapter).

-export([start_link/2]).
-export([get/2, put/4, delete/2, delete_many/2, clear/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).

-record(state, {
    name :: atom(),
    table :: ets:table(),
    ttl_default :: non_neg_integer() | infinity,
    max_size :: non_neg_integer() | infinity,
    sweep_interval :: non_neg_integer(),
    invalidation_mode :: best_effort | ttl_only | strict
}).

-record(handle, {
    name :: atom(),
    table :: ets:table(),
    server :: pid(),
    ttl_default :: non_neg_integer() | infinity
}).

-doc false.
start_link(Name, Opts) ->
    gen_server:start_link(?MODULE, {Name, Opts}, []).

-doc "Read `Key` directly from the table. Returns `miss` for an absent key or one whose expiry has passed; an expired row is deleted.".
-spec get(nova_cache_adapter:key(), #handle{}) -> {ok, nova_cache_adapter:value()} | miss.
get(Key, #handle{name = Name, table = T}) ->
    Now = erlang:monotonic_time(millisecond),
    case ets:lookup(T, Key) of
        [{Key, Value, ExpiresAt}] when ExpiresAt =:= infinity orelse ExpiresAt > Now ->
            {ok, Value};
        [{Key, _, _} = Expired] ->
            true = ets:delete_object(T, Expired),
            evicted(Name, ~"ttl", 1),
            miss;
        [] ->
            miss
    end.

-doc "Write directly to the table. The expiry is now plus `ttl` from `Opts`, or `ttl_default` when absent; `infinity` never expires.".
-spec put(
    nova_cache_adapter:key(), nova_cache_adapter:value(), nova_cache_adapter:put_opts(), #handle{}
) ->
    ok.
put(Key, Value, Opts, #handle{table = T, ttl_default = Default}) ->
    Now = erlang:monotonic_time(millisecond),
    Ttl = maps:get(ttl, Opts, Default),
    ExpiresAt =
        case Ttl of
            infinity -> infinity;
            N when is_integer(N) -> Now + N
        end,
    true = ets:insert(T, {Key, Value, ExpiresAt}),
    ok.

-doc "Delete `Key` from the table.".
-spec delete(nova_cache_adapter:key(), #handle{}) -> ok.
delete(Key, #handle{table = T}) ->
    true = ets:delete(T, Key),
    ok.

-doc "Delete each key in `Keys` from the table.".
-spec delete_many([nova_cache_adapter:key()], #handle{}) -> ok.
delete_many(Keys, #handle{table = T}) ->
    [ets:delete(T, K) || K <- Keys],
    ok.

-doc "Delete every row in the table.".
-spec clear(#handle{}) -> ok.
clear(#handle{table = T}) ->
    true = ets:delete_all_objects(T),
    ok.

-doc false.
init({Name, Opts}) ->
    TtlDefault = maps:get(ttl_default, Opts, infinity),
    MaxSize = maps:get(max_size, Opts, infinity),
    Sweep = maps:get(sweep_interval, Opts, 60_000),
    Mode = validate_invalidation_mode(maps:get(invalidation, Opts, best_effort), TtlDefault),
    Table = ets:new(table_name(Name), [
        set,
        public,
        {read_concurrency, true},
        {write_concurrency, true}
    ]),
    Handle = #handle{
        name = Name,
        table = Table,
        server = self(),
        ttl_default = TtlDefault
    },
    ok = nova_cache_registry:register(Name, ?MODULE, Handle),
    _ = maybe_subscribe(Name, Mode),
    _ = schedule_sweep(Sweep),
    {ok, #state{
        name = Name,
        table = Table,
        ttl_default = TtlDefault,
        max_size = MaxSize,
        sweep_interval = Sweep,
        invalidation_mode = Mode
    }}.

-doc false.
handle_call(_, _, S) ->
    {reply, {error, unknown_call}, S}.

-doc false.
handle_cast(_, S) ->
    {noreply, S}.

-doc false.
handle_info(sweep, S = #state{name = Name, table = T, sweep_interval = I, max_size = Max}) ->
    evicted(Name, ~"sweep", sweep_expired(T)),
    evicted(Name, ~"max_size", enforce_max_size(T, Max)),
    _ = schedule_sweep(I),
    {noreply, S};
handle_info({nova_cache_invalidation, Event}, S) ->
    apply_invalidation(Event, S),
    {noreply, S};
handle_info(_, S) ->
    {noreply, S}.

-doc false.
terminate(_, #state{name = Name}) ->
    nova_cache_registry:unregister(Name),
    ok.

%% Internal

table_name(Name) ->
    list_to_atom("nova_cache_ets_" ++ atom_to_list(Name)).

schedule_sweep(infinity) ->
    ok;
schedule_sweep(I) when is_integer(I) ->
    erlang:send_after(I, self(), sweep).

sweep_expired(T) ->
    Now = erlang:monotonic_time(millisecond),
    MatchSpec = [
        {
            {'$1', '$2', '$3'},
            [{'andalso', {'=/=', '$3', infinity}, {'<', '$3', Now}}],
            [true]
        }
    ],
    ets:select_delete(T, MatchSpec).

enforce_max_size(_T, infinity) ->
    0;
enforce_max_size(T, Max) when is_integer(Max) ->
    case ets:info(T, size) of
        N when N =< Max ->
            0;
        N ->
            ok = evict_oldest(T, N - Max),
            N - Max
    end.

evict_oldest(_T, N) when N =< 0 ->
    ok;
evict_oldest(T, N) ->
    case ets:first(T) of
        '$end_of_table' ->
            ok;
        Key ->
            ets:delete(T, Key),
            evict_oldest(T, N - 1)
    end.

evicted(Name, Reason, N) ->
    ok = nova_cache_otel:count('nova_cache.evict', N, #{
        'cache.name' => atom_to_binary(Name), reason => Reason
    }).

validate_invalidation_mode(strict, infinity) ->
    error({strict_invalidation_requires_ttl_default});
validate_invalidation_mode(Mode, _) when Mode =:= best_effort; Mode =:= ttl_only; Mode =:= strict ->
    Mode.

maybe_subscribe(_Name, ttl_only) ->
    ok;
maybe_subscribe(Name, _Mode) ->
    case application:get_env(nova_cache, invalidator, undefined) of
        undefined ->
            ok;
        Mod ->
            Self = self(),
            Mod:subscribe(Name, fun(Event) ->
                Self ! {nova_cache_invalidation, Event}
            end),
            ok
    end.

apply_invalidation({delete, Name, Key}, #state{name = Name, table = T}) ->
    ets:delete(T, Key);
apply_invalidation({delete_many, Name, Keys}, #state{name = Name, table = T}) ->
    [ets:delete(T, K) || K <- Keys],
    ok;
apply_invalidation({clear, Name}, #state{name = Name, table = T}) ->
    ets:delete_all_objects(T);
apply_invalidation(_, _) ->
    ok.
