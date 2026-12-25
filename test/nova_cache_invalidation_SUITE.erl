-module(nova_cache_invalidation_SUITE).

-compile(export_all).
-compile(nowarn_export_all).

-include_lib("stdlib/include/assert.hrl").

all() ->
    [caches_subscribe_at_boot, invalidate_reaches_subscribers, ttl_only_does_not_subscribe].

init_per_suite(Config) ->
    _ = application:load(nova_cache),
    ok = application:set_env(nova_cache, invalidator, nova_cache_invalidator_pg),
    ok = application:set_env(nova_cache, caches, #{
        inv => #{adapter => nova_cache_ets},
        ttl => #{adapter => nova_cache_ets, invalidation => ttl_only}
    }),
    {ok, _} = application:ensure_all_started(nova_cache),
    Config.

end_per_suite(_Config) ->
    ok = application:stop(nova_cache),
    ok = application:unset_env(nova_cache, invalidator),
    ok = application:unset_env(nova_cache, caches).

caches_subscribe_at_boot(_) ->
    ?assertMatch([_], pg:get_members(nova_cache_pg, {nova_cache, inv})).

invalidate_reaches_subscribers(_) ->
    ok = nova_cache:put(inv, <<"k">>, 1),
    ok = nova_cache:invalidate(inv, <<"k">>),
    miss = nova_cache:get(inv, <<"k">>).

ttl_only_does_not_subscribe(_) ->
    ?assertEqual([], pg:get_members(nova_cache_pg, {nova_cache, ttl})).
