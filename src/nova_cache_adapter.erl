-module(nova_cache_adapter).
-moduledoc """
Behaviour for nova_cache storage adapters.

Each adapter owns its own process (typically a gen_server) and holds an opaque
`State` that nova_cache passes back to subsequent callbacks verbatim. All time
values are in milliseconds.

## Callback contract

- `start_link/2` is invoked by `nova_cache_sup` to spin up the adapter process
  for a configured cache. It must register `State` with `nova_cache_registry`
  before returning so the public API can route calls.
- Fast-path reads (`get/2`) may execute in the caller's process without going
  through the adapter's gen_server, provided the adapter's data structures
  permit concurrent reads (ETS with `read_concurrency` is the canonical case).
- Writes (`put/4`, `delete/2`, `delete_many/2`, `clear/1`) may be either
  caller-process or gen_server-mediated at the adapter's discretion.

## Optional callbacks

- `get_many/2` and `put_many/2` are batching helpers. If an adapter does not
  implement them, nova_cache falls back to iterating the single-key callbacks.
""".

-doc "Cache spec from the `caches` app env, passed unchanged to `start_link/2`. Includes the `adapter` key and any adapter-specific options.".
-type opts() :: #{atom() => term()}.
-doc "Per-write options. `ttl` is the lifetime in milliseconds; when absent the adapter applies its own default.".
-type put_opts() :: #{ttl => non_neg_integer()}.
-doc "Cache key.".
-type key() :: binary().
-doc "Cached value. Any term.".
-type value() :: term().

-export_type([opts/0, put_opts/0, key/0, value/0]).

-doc """
Start the adapter process for the cache `Name`.

Called by the nova_cache supervisor with the cache's spec from the `caches`
app env. Before returning, the process must register its routing state with
nova_cache's registry (`nova_cache_registry:register(Name, Module, State)`,
an internal module); the public API looks the cache up there and passes
`State` to every other callback. The registry monitors the calling process
and drops the entry when it exits.

Returning `{error, Reason}` fails the supervisor child start.
""".
-callback start_link(Name :: atom(), Opts :: opts()) -> {ok, pid()} | {error, term()}.
-doc """
Look up `Key`.

Return `{ok, Value}` for a live entry and `miss` for an absent or expired one.
`nova_cache:get/2` treats `{error, Reason}` as a miss. May run in the caller's
process.
""".
-callback get(Key :: key(), State :: term()) -> {ok, value()} | miss | {error, term()}.
-doc """
Store `Value` under `Key`, replacing any existing entry.

`Opts` may carry `ttl` in milliseconds. The return value is passed straight
back to the caller of `nova_cache:put/4`. `nova_cache:fetch/4` matches on `ok`
and crashes the caller on anything else.
""".
-callback put(Key :: key(), Value :: value(), Opts :: put_opts(), State :: term()) ->
    ok | {error, term()}.
-doc """
Remove `Key`. Removing an absent key must return `ok`.

`nova_cache:invalidate/2` matches on `ok` and crashes on an error return.
""".
-callback delete(Key :: key(), State :: term()) -> ok | {error, term()}.
-doc """
Remove every key in the list. Absent keys are not an error.

nova_cache checks that this function is exported and, if not, calls
`delete/2` for each key and ignores the individual results.
""".
-callback delete_many([key()], State :: term()) -> ok | {error, term()}.
-doc """
Remove every entry in the cache. The result is returned to the caller of
`nova_cache:clear/1`.
""".
-callback clear(State :: term()) -> ok | {error, term()}.

-doc """
Optional batch lookup. Return a map holding only the keys that were found.

nova_cache does not call this callback yet.
""".
-callback get_many([key()], State :: term()) -> {ok, #{key() => value()}} | {error, term()}.
-doc """
Optional batch write, without per-entry options.

nova_cache does not call this callback yet.
""".
-callback put_many([{key(), value()}], State :: term()) -> ok | {error, term()}.

-optional_callbacks([get_many/2, put_many/2]).
