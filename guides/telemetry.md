# Telemetry

`nova_cache` emits OpenTelemetry spans when `opentelemetry_api` is available
at runtime, and counters when `opentelemetry_api_experimental` is available
too (the metrics API is still experimental upstream). Both are optional;
callers without them still build and run, and nothing is emitted.

## Counters

| Name                | Attributes              |
| ------------------- | ----------------------- |
| `nova_cache.hit`    | `cache.name`            |
| `nova_cache.miss`   | `cache.name`            |
| `nova_cache.evict`  | `cache.name`, `reason`  |

`reason` is `ttl` (lazy expiry on get), `sweep` (periodic sweeper), or
`max_size` (size-bound eviction).

## Spans

| Name                  | Attributes                                  |
| --------------------- | ------------------------------------------- |
| `nova_cache.fetch`    | `cache.name`, `cache.key.length`, `result`  |
| `nova_cache.put`      | `cache.name`, `cache.key.length`            |
| `nova_cache.invalidate` | `cache.name`, `cache.invalidate.scope`    |

`result` is `hit` (served from the cache), `loaded` (computed and stored) or
`error` (the load failed, or a negatively cached error was returned).
`cache.invalidate.scope` is `key` for one key and `keys` for a list. The
`nova_cache.put` spans made while a `fetch` stores its value are children of
the `nova_cache.fetch` span. A read that finds an expired row deletes it
before counting the `ttl` eviction.

## Enabling

Add `opentelemetry_api` (and `opentelemetry_api_experimental` for counters)
to your project's `rebar.config`. `nova_cache` detects the modules on its
first span or counter and caches the answer, so a cache read costs one
`persistent_term` lookup when OpenTelemetry is absent. Counters are emitted
only once the metrics SDK is running when that check happens. If you start
the SDK after the first cache call, call `nova_cache:refresh_telemetry/0`
afterwards. No configuration on `nova_cache` itself is required.

Configure the trace/metric pipeline in your application's own
OpenTelemetry setup.
