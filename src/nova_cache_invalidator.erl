-module(nova_cache_invalidator).
-moduledoc """
Behaviour for nova_cache distributed-invalidation transports.

A transport ships invalidation events between nodes so that `delete/2`,
`delete_many/2`, and `clear/1` operations are reflected across the cluster.

## Guarantees

Best-effort eventual delivery. TTL is the correctness backstop. A node that is
netsplit, GC-paused, or just-joined may miss events; the documented model is
`invalidation => best_effort | ttl_only | strict` (configured per cache).

## Event shapes

- `{delete, Name :: atom(), Key :: binary()}`
- `{delete_many, Name :: atom(), [binary()]}`
- `{clear, Name :: atom()}`

Transports must deliver these payloads unchanged to the local handler on every
subscribed node.
""".

-doc "Invalidation event. The atom is the cache name.".
-type event() ::
    {delete, atom(), binary()}
    | {delete_many, atom(), [binary()]}
    | {clear, atom()}.

-export_type([event/0]).

-doc """
Start the transport process.

The transport is selected with the `{nova_cache, [{invalidator, Module}]}`
app env. nova_cache calls `start_link(#{})` under its own supervisor before
starting any cache. If the transport is already running and this returns
`{error, {already_started, Pid}}`, nova_cache uses that process instead.
""".
-callback start_link(Opts :: map()) -> {ok, pid()} | {error, term()}.
-doc """
Register `Handler` for events about the cache `Name` on this node.

Called by an adapter when it starts, if an invalidator is configured.
`Handler` must be applied to every event for `Name` received from any node,
including events broadcast from the local node. A handler that raises must not
take the transport down.
""".
-callback subscribe(Name :: atom(), Handler :: fun((event()) -> any())) -> ok | {error, term()}.
-doc """
Send `Event` to every node subscribed to the cache `Name`.

Called by `nova_cache:invalidate/2` and `nova_cache:clear/1` after the local
change. Its return value becomes theirs. Delivery may be best effort.
""".
-callback broadcast(Name :: atom(), Event :: event()) -> ok | {error, term()}.
