# Zeroconf

Core Elixir/OTP mDNS / DNS-SD library defining the public API, data structs,
RFC 6763 TXT and DNS label codecs, `Zeroconf.Backend` behaviour, and
process-linked ownership supervision—with zero external runtime dependencies.

Platform backends live in separate companion packages so native OS releases
only bundle their target platform's backend and dependencies (for example,
macOS releases never pull in `rebus`):

- [`zeroconf`](https://github.com/ausimian/zeroconf) — Core public API, pure
  codecs, backend behaviour, and supervision (this repository).
- [`zeroconf_avahi`](https://github.com/ausimian/zeroconf_avahi) — Linux
  backend speaking D-Bus (`org.freedesktop.Avahi.Server2`) to `avahi-daemon`
  via [`rebus`](https://hex.pm/packages/rebus).
- [`zeroconf_bonjour`](https://github.com/ausimian/zeroconf_bonjour) — macOS
  backend speaking the `mDNSResponder` binary IPC protocol over
  `/var/run/mDNSResponder` using Erlang's `:socket`.

## Installation

Cross-platform applications can share one `mix.lock` across macOS and Linux
development while omitting the unused platform backend from native CI releases:

```elixir
defp deps do
  [
    {:zeroconf, "~> 0.1"},
    {:zeroconf_avahi, "~> 0.1", runtime: match?({:unix, :linux}, :os.type())},
    {:zeroconf_bonjour, "~> 0.1", runtime: match?({:unix, :darwin}, :os.type())}
  ]
end
```

## Usage

Supervise `Zeroconf` in your application's supervision tree and pass the server
handle as the first argument to every API function:

```elixir
children = [
  {Zeroconf, name: MyApp.Zeroconf}
]
```

Service registrations default to `auto_rename: false` (initial conflicts return
`{:error, :collision}`; late post-establishment conflicts deliver a terminal
`{ref, {:error, %Zeroconf.Error{reason: :collision}}}` and retire `ref`).
With `auto_rename: true`, initial conflicts rename transparently in the
returned `%Zeroconf.Service{}` and late post-establishment renames notify the
`:owner` process via `{ref, {:service_renamed, %Zeroconf.Service{}}}` while
keeping the original `ref` active for `update_service_txt/3` and `cancel/2`:

```elixir
{:ok, ref, %Zeroconf.Service{name: active_name}} =
  Zeroconf.register_service(MyApp.Zeroconf,
    name: "My App",
    type: "_http._tcp",
    port: 4000,
    auto_rename: true
  )

# Handle late post-establishment renames in the owner GenServer:
#   def handle_info({ref, {:service_renamed, %Zeroconf.Service{name: new_name}}}, %{service_ref: ref} = state)
```

Continuous discovery functions (`browse_services/3`, `browse_service_types/2`,
`browse_domains/2`, and `watch_record/4`) return lazy `Enumerable` streams of
event payloads by default, opt into immediate `{ref, event}` message delivery
with `into: pid`, and support an absolute `timeout:` option (defaulting to
`:infinity`) in both modes. Internal daemon batch markers (`:all_for_now` and
`:done`) are excluded from public continuous discovery. `browse_services/3`
also accepts a portable `subtype:` single-label filter starting with `"_"`
(`3..63` bytes, encoded natively for Avahi or Bonjour while always emitting
`%Zeroconf.Instance{}` structs with the base service `type`):

```elixir
# Bounded lazy stream of event payloads (ends normally on expiry; raises Zeroconf.Error on failure)
events =
  try do
    Zeroconf.browse_services(MyApp.Zeroconf, "_http._tcp", subtype: "_admin", timeout: 3_000)
    |> Enum.to_list()
  rescue
    e in Zeroconf.Error -> {:error, e}
  end

# Opt into immediate {ref, event} messages for GenServer handle_info/2
# (delivers {ref, :timeout} once when a finite timeout expires;
#  delivers {ref, {:error, %Zeroconf.Error{}}} on runtime errors)
{:ok, ref} =
  Zeroconf.browse_services(MyApp.Zeroconf, "_http._tcp",
    subtype: "_admin",
    into: self(),
    timeout: 3_000
  )

:ok = Zeroconf.cancel(MyApp.Zeroconf, ref)
```

A `ref` returned by publishing or `into: pid` discovery ceases to be valid (so
subsequent `cancel/2`, `update_service_txt/3`, and `update_record/4` on a
running or restarted server return `{:error, :not_found}`) when cancelled
explicitly, when its owner exits, when a finite `into: pid` discovery `:timeout`
expires, when the backend emits a terminal event (such as a late `:collision`
with `auto_rename: false`), or when the server terminates/restarts. Calling an
unavailable server raises an uncaught `:noproc` / `GenServer.call` exit.

For link-local IPv6 resolution across multiple interfaces, pass `scoped: true`
to `resolve_service/3` or `resolve_host/3` so results include the
`interface_index` (`{ip, interface_index}`, deduplicated per interface). Note
that on `resolve_host/3` and `query_record/4`, eager option errors and backend
startup `:invalid_option` raise `%Zeroconf.Error{}`, while other startup
failures and all runtime errors, timeouts, or server exits halt cleanly with
empty or partial results; use `watch_record/4` when you need to distinguish
empty timeouts from operational errors:

```elixir
{:ok, service} =
  Zeroconf.resolve_service(MyApp.Zeroconf, instance, family: :inet6, scoped: true)

[{ip, if_idx}] = Enum.take(service.addresses, 1)

{:ok, sock} = :socket.open(:inet6, :stream, :tcp)
:ok = :socket.connect(sock, %{family: :inet6, addr: ip, port: service.port, scope_id: if_idx})
```

### Migrating from earlier pre-release drafts

- `{:zeroconf, ref, event}` messages are now `{ref, event}`.
- Continuous discovery defaults to lazy streams of event payloads; pass
  `into: self()` for immediate `{ref, event}` messages.
- `:all_for_now` and `:done` are internal to finite queries and are no longer
  emitted by continuous discovery; use an explicit `timeout:` instead.
- Replace platform-specific subtype strings (`"_admin._sub._http._tcp"` /
  `"_http._tcp,_admin"`) with the base service type plus `subtype: "_admin"`.
- Pass `scoped: true` to `resolve_service/3` or `resolve_host/3` when you need
  `{ip, interface_index}` tuples for link-local IPv6.

## Documentation

- [API Design](API_DESIGN.md) — Public Elixir/OTP API, data types, ownership
  model, and `Zeroconf.Backend` contract.
- [Implementation Plan](https://github.com/ausimian/zeroconf/blob/main/PLAN.md)
  — Phased roadmap for `zeroconf` and its companion backend repositories.
- [Lynx Verification Plan](LYNX_PROOF_PLAN.md) — Strictly acyclic layer
  boundaries and Lean 4 formal verification targets via Lynx.
- [Contributor & Agent Instructions](https://github.com/ausimian/zeroconf/blob/main/AGENTS.md)
  — Workflow, commit attribution, verification commands, and repository
  conventions.

## License

MIT — see [LICENSE.md](LICENSE.md).
