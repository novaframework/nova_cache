-module(nova_cache).
-moduledoc """
Public API for the nova_cache library.

A general-purpose KV cache with pluggable adapters and distributed invalidation.
All time values are in milliseconds.

## Quick start

```erlang
%% In sys.config / app env:
{nova_cache, [
    {caches, #{
        user_lookup => #{adapter => nova_cache_ets, ttl_default => 60000, max_size => 10000}
    }}
]}.

%% In application code:
ok = nova_cache:put(user_lookup, <<"alice">>, #{role => admin}),
{ok, User} = nova_cache:get(user_lookup, <<"alice">>),
{ok, User} = nova_cache:fetch(user_lookup, <<"alice">>, fun() -> load_user() end).
```

## Failure model

Distributed invalidation is best-effort eventual. TTL is the correctness
backstop. See the Invalidation guide for the `invalidation => best_effort |
ttl_only | strict` knob and netsplit behaviour.

## Stability

`nova_cache` is NOT a dependency of nova core and must never become one.
""".

-include("nova_cache_entry.hrl").
-include("nova_cache_otel.hrl").

-export([
    get/2,
    get/3,
    put/3,
    put/4,
    fetch/3,
    fetch/4,
    delete/2,
    delete_many/2,
    invalidate/2,
    clear/1,
    refresh_telemetry/0
]).

-doc "Name of a cache, as given in the `caches` app env or to the supervisor.".
-type cache_name() :: atom().
-doc "Cache key.".
-type key() :: binary().
-doc "Cached value. Any term.".
-type value() :: term().
-doc """
Options for `fetch/4`.

- `ttl`: lifetime in milliseconds of the stored value. Defaults to the
  adapter's default.
- `single_flight`: deduplicate concurrent loads of the same key on this node.
  Default `true`.
- `cache_errors`: store an `{error, Reason}` result from the load function.
  `true` stores it for 1000 ms; `{true, #{ttl => T}}` stores it for `T` ms.
  A later `fetch/4` with `cache_errors` set returns the stored error; `get/2`
  and a `fetch/4` without it treat the entry as a miss. Default off.
- `timeout`: how long, in milliseconds, a caller waiting on another caller's
  in-flight load waits before giving up. Default 5000.
""".
-type fetch_opts() :: #{
    ttl => non_neg_integer(),
    single_flight => boolean(),
    cache_errors => boolean() | {true, #{ttl => non_neg_integer()}},
    timeout => non_neg_integer()
}.
-doc "Options for `put/4`. `ttl` is the lifetime in milliseconds; when absent the adapter's default applies.".
-type put_opts() :: #{ttl => non_neg_integer()}.

-export_type([cache_name/0, key/0, value/0, fetch_opts/0, put_opts/0]).

-doc """
Look up `Key` in the cache `Name`.

Returns `miss` when the key is absent or expired, when it holds an error
stored by `fetch/4` with `cache_errors`, when the adapter returns an error, or
when no cache called `Name` is running.
""".
-spec get(cache_name(), key()) -> {ok, value()} | miss.
get(Name, Key) ->
    case lookup(Name, Key) of
        {ok, V} -> {ok, V};
        _ -> miss
    end.

-doc "Like `get/2`, but returns the value directly, or `Default` on a miss.".
-spec get(cache_name(), key(), Default :: value()) -> value().
get(Name, Key, Default) ->
    case get(Name, Key) of
        {ok, V} -> V;
        miss -> Default
    end.

-doc "Store `Value` under `Key` with the adapter's default TTL. Same as `put/4` with empty options.".
-spec put(cache_name(), key(), value()) -> ok | {error, term()}.
put(Name, Key, Value) ->
    put(Name, Key, Value, #{}).

-doc """
Store `Value` under `Key` in the cache `Name`, replacing any existing entry.

Returns the adapter's result, or `{error, not_found}` when no cache called
`Name` is running. Does not broadcast to other nodes.
""".
-spec put(cache_name(), key(), value(), put_opts()) -> ok | {error, term()}.
put(Name, Key, Value, Opts) ->
    Span = nova_cache_otel:start_span('nova_cache.put', key_attributes(Name, Key)),
    try
        case nova_cache_registry:lookup(Name) of
            {ok, Adapter, State} -> Adapter:put(Key, Value, Opts, State);
            {error, _} = E -> E
        end
    after
        nova_cache_otel:end_span(Span, #{})
    end.

-doc "Get-or-compute with default options. Same as `fetch/4` with empty options.".
-spec fetch(cache_name(), key(), fun(() -> {ok, value()} | {error, term()})) ->
    {ok, value()} | {error, term()}.
fetch(Name, Key, Fun) ->
    fetch(Name, Key, Fun, #{}).

-doc """
Return the cached value for `Key`, or compute and store it on a miss.

On a miss `Fun` is called. `{ok, Value}` is stored (with `ttl` from `Opts` if
given) and returned. `{error, Reason}` is returned and, if `cache_errors` is
set, also stored. A stored error is returned as `{error, Reason}` while
`cache_errors` is set in `Opts`; without it the entry counts as a miss and
`Fun` is called again. An exception in `Fun` is returned as
`{error, {Class, Reason, Stacktrace}}` and any other return as
`{error, {bad_fun_return, Other}}`; neither is stored.

With `single_flight` (the default), concurrent callers for the same key on
this node wait for the first caller's result instead of calling `Fun`
themselves. A waiter gets `{error, single_flight_timeout}` after `timeout` ms,
or `{error, single_flight_lost_leader}` if the in-flight entry is gone by the
time it registers as a waiter.

Raises `badmatch` if storing the computed value fails, for example when no
cache called `Name` is running.
""".
-spec fetch(cache_name(), key(), fun(() -> {ok, value()} | {error, term()}), fetch_opts()) ->
    {ok, value()} | {error, term()}.
fetch(Name, Key, Fun, Opts) ->
    Span = nova_cache_otel:start_span('nova_cache.fetch', key_attributes(Name, Key)),
    try fetched(Name, Key, Fun, Opts) of
        {Source, Result} ->
            nova_cache_otel:end_span(Span, #{result => fetch_result(Source, Result)}),
            Result
    catch
        Class:Reason:Stack ->
            nova_cache_otel:end_span(Span, #{result => ~"error"}),
            erlang:raise(Class, Reason, Stack)
    end.

-doc """
Remove `Key` from the cache `Name` on this node only.

Also drops any in-flight single-flight entry for the key. Returns the
adapter's result, or `{error, not_found}` when no cache called `Name` is
running. Use `invalidate/2` to remove the key on every node.
""".
-spec delete(cache_name(), key()) -> ok | {error, term()}.
delete(Name, Key) ->
    case nova_cache_registry:lookup(Name) of
        {ok, Adapter, State} ->
            R = Adapter:delete(Key, State),
            nova_cache_single_flight:invalidate_local(Name, Key),
            R;
        {error, _} = E ->
            E
    end.

-doc """
Remove several keys from the cache `Name` on this node only.

Uses the adapter's `delete_many/2` if exported, otherwise deletes the keys one
at a time and returns `ok` regardless of individual results. Returns
`{error, not_found}` when no cache called `Name` is running.
""".
-spec delete_many(cache_name(), [key()]) -> ok | {error, term()}.
delete_many(Name, Keys) ->
    case nova_cache_registry:lookup(Name) of
        {ok, Adapter, State} ->
            R =
                case erlang:function_exported(Adapter, delete_many, 2) of
                    true -> Adapter:delete_many(Keys, State);
                    false -> delete_each(Adapter, State, Keys)
                end,
            [nova_cache_single_flight:invalidate_local(Name, K) || K <- Keys],
            R;
        {error, _} = E ->
            E
    end.

-doc """
Remove one key or a list of keys locally, then broadcast the removal to other
nodes through the configured invalidator.

Returns the invalidator's `broadcast/2` result, or `ok` when no invalidator is
configured. If the local delete fails, for example with `{error, not_found}`
when no cache called `Name` is running, that error is returned and nothing is
broadcast.
""".
-spec invalidate(cache_name(), key() | [key()]) -> ok | {error, term()}.
invalidate(Name, Key) when is_binary(Key) ->
    invalidated(Name, ~"key", fun() ->
        then_broadcast(delete(Name, Key), Name, {delete, Name, Key})
    end);
invalidate(Name, Keys) when is_list(Keys) ->
    invalidated(Name, ~"keys", fun() ->
        then_broadcast(delete_many(Name, Keys), Name, {delete_many, Name, Keys})
    end).

-doc """
Remove every entry from the cache `Name` and broadcast a `clear` event through
the configured invalidator.

Logs the clear at `info` level. Returns the adapter's result (the broadcast
result is ignored), or `{error, not_found}` when no cache called `Name` is
running.
""".
-spec clear(cache_name()) -> ok | {error, term()}.
clear(Name) ->
    logger:info(#{event => nova_cache_clear, name => Name}),
    case nova_cache_registry:lookup(Name) of
        {ok, Adapter, State} ->
            R = Adapter:clear(State),
            broadcast_invalidation(Name, {clear, Name}),
            R;
        {error, _} = E ->
            E
    end.

-doc """
Re-check which OpenTelemetry modules are available and which meter to use.

nova_cache decides this once, on its first span or counter, and caches the
answer. Call this after starting the OpenTelemetry SDK, or after adding
`opentelemetry_api` to a running node, if that happens after the first cache
call; until then spans and counters follow the cached answer.
""".
-spec refresh_telemetry() -> ok.
refresh_telemetry() ->
    nova_cache_otel:refresh().

%% Internal

fetched(Name, Key, Fun, Opts) ->
    case {lookup(Name, Key), caches_errors(Opts)} of
        {{ok, V}, _} ->
            {cache, {ok, V}};
        {{cached_error, Reason}, true} ->
            {cache, {error, Reason}};
        _ ->
            case maps:get(single_flight, Opts, true) of
                true -> {load, nova_cache_single_flight:load(Name, Key, Fun, Opts)};
                false -> {load, compute_and_store(Name, Key, Fun, Opts)}
            end
    end.

fetch_result(_, {error, _}) -> ~"error";
fetch_result(cache, {ok, _}) -> ~"hit";
fetch_result(load, {ok, _}) -> ~"loaded".

invalidated(Name, Scope, Fun) ->
    Attributes = #{'cache.name' => atom_to_binary(Name), 'cache.invalidate.scope' => Scope},
    Span = nova_cache_otel:start_span('nova_cache.invalidate', Attributes),
    try
        Fun()
    after
        nova_cache_otel:end_span(Span, #{})
    end.

key_attributes(Name, Key) ->
    #{'cache.name' => atom_to_binary(Name), 'cache.key.length' => byte_size(Key)}.

lookup(Name, Key) ->
    Result =
        case nova_cache_registry:lookup(Name) of
            {ok, Adapter, State} ->
                case Adapter:get(Key, State) of
                    {ok, ?CACHED_ERROR(Reason)} -> {cached_error, Reason};
                    {ok, V} -> {ok, V};
                    _ -> miss
                end;
            {error, not_found} ->
                miss
        end,
    case persistent_term:get(?OTEL_METER, undefined) of
        none -> ok;
        _ -> nova_cache_otel:read(Name, Result)
    end,
    Result.

caches_errors(#{cache_errors := true}) -> true;
caches_errors(#{cache_errors := {true, _}}) -> true;
caches_errors(_) -> false.

compute_and_store(Name, Key, Fun, Opts) ->
    case safe_apply(Fun) of
        {ok, V} = OK ->
            ok = put(Name, Key, V, ttl_opts(Opts)),
            OK;
        {error, _Reason} = Err ->
            _ = maybe_cache_error(Name, Key, Err, Opts),
            Err;
        Other ->
            {error, {bad_fun_return, Other}}
    end.

safe_apply(Fun) ->
    try Fun() of
        R -> R
    catch
        Class:Reason:Stack -> {error, {Class, Reason, Stack}}
    end.

ttl_opts(#{ttl := T}) -> #{ttl => T};
ttl_opts(_) -> #{}.

maybe_cache_error(Name, Key, {error, R}, #{cache_errors := true}) ->
    put(Name, Key, ?CACHED_ERROR(R), #{ttl => 1000});
maybe_cache_error(Name, Key, {error, R}, #{cache_errors := {true, #{ttl := T}}}) ->
    put(Name, Key, ?CACHED_ERROR(R), #{ttl => T});
maybe_cache_error(_, _, _, _) ->
    ok.

delete_each(_Adapter, _State, []) ->
    ok;
delete_each(Adapter, State, [K | Rest]) ->
    _ = Adapter:delete(K, State),
    delete_each(Adapter, State, Rest).

then_broadcast(ok, Name, Event) ->
    broadcast_invalidation(Name, Event);
then_broadcast({error, _} = Err, _Name, _Event) ->
    Err.

broadcast_invalidation(Name, Event) ->
    case application:get_env(nova_cache, invalidator, undefined) of
        undefined -> ok;
        Mod -> Mod:broadcast(Name, Event)
    end.
