-module(nova_cache_invalidator_pg).
-moduledoc """
`pg`-based distributed invalidation transport for nova_cache.

Each cache subscribes to the process group `{nova_cache, Name}`. Broadcasts
deliver the event message to every member of the group across the cluster.

This transport depends on the standard `pg` module (no extra dependencies).

nova_cache does not start the transport. Add `{nova_cache_invalidator_pg,
start_link, [#{}]}` to your own supervision tree before the caches start; the
argument is ignored. The process registers locally as
`nova_cache_invalidator_pg` and starts the `nova_cache_pg` `pg` scope if it is
not already running.
""".

-behaviour(nova_cache_invalidator).
-behaviour(gen_server).

-export([start_link/1, subscribe/2, broadcast/2]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

-define(SCOPE, nova_cache_pg).

-record(state, {handlers = #{} :: #{atom() => [fun((nova_cache_invalidator:event()) -> any())]}}).

-doc false.
start_link(_Opts) ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

-doc """
Register `Handler` for events about the cache `Name`.

The first subscription for a name makes the transport process join the `pg`
group `{nova_cache, Name}`. Exceptions raised by handlers are caught and
ignored.
""".
-spec subscribe(atom(), fun((nova_cache_invalidator:event()) -> any())) -> ok | {error, term()}.
subscribe(Name, Handler) ->
    gen_server:call(?MODULE, {subscribe, Name, Handler}).

-doc """
Send `Event` to every member of the `pg` group `{nova_cache, Name}`, local
node included.

Uses `noconnect` and `nosuspend`, so messages to unconnected or busy nodes are
dropped. Always returns `ok`.
""".
-spec broadcast(atom(), nova_cache_invalidator:event()) -> ok.
broadcast(Name, Event) ->
    Members = pg:get_members(?SCOPE, {nova_cache, Name}),
    [erlang:send(Pid, {nova_cache_pg_event, Event}, [noconnect, nosuspend]) || Pid <- Members],
    ok.

-doc false.
init([]) ->
    _ = ensure_scope(),
    {ok, #state{}}.

-doc false.
handle_call({subscribe, Name, Handler}, _From, S = #state{handlers = H}) ->
    Existing = maps:get(Name, H, []),
    NewH = H#{Name => [Handler | Existing]},
    case Existing of
        [] -> ok = pg:join(?SCOPE, {nova_cache, Name}, self());
        _ -> ok
    end,
    {reply, ok, S#state{handlers = NewH}};
handle_call(_, _, S) ->
    {reply, {error, unknown_call}, S}.

-doc false.
handle_cast(_, S) ->
    {noreply, S}.

-doc false.
handle_info({nova_cache_pg_event, Event}, S = #state{handlers = H}) ->
    Name = event_name(Event),
    Handlers = maps:get(Name, H, []),
    [safe_apply(F, Event) || F <- Handlers],
    {noreply, S};
handle_info(_, S) ->
    {noreply, S}.

%% Internal

ensure_scope() ->
    case pg:start(?SCOPE) of
        {ok, _Pid} -> ok;
        {error, {already_started, _}} -> ok
    end.

event_name({delete, N, _}) -> N;
event_name({delete_many, N, _}) -> N;
event_name({clear, N}) -> N.

safe_apply(F, E) ->
    try F(E) of
        _ -> ok
    catch
        _:_ -> ok
    end.
