# Zeroconf — Public API Design

This document defines the public Elixir/OTP API for the **Zeroconf** package
family (`zeroconf`, `zeroconf_avahi`, `zeroconf_bonjour`) and how it maps onto
the Lynx-verified layered architecture in
[LYNX_PROOF_PLAN.md](./LYNX_PROOF_PLAN.md).

---

## 1. Package Split & Dependency Hygiene

| Package | Role | Runtime Dependencies |
| --- | --- | --- |
| `zeroconf` | Public API, structs, RFC 6763 TXT & DNS label codecs, `Zeroconf.Backend` behaviour, ownership server, and stream wrappers | None (pure OTP) |
| `zeroconf_avahi` | Linux backend for `avahi-daemon` over System D-Bus (`org.freedesktop.Avahi.Server2`) | `zeroconf`, `rebus` |
| `zeroconf_bonjour` | macOS backend for `mDNSResponder` over `/var/run/mDNSResponder` via `:socket` | `zeroconf` |

Cross-platform applications keep a single stable `mix.lock` across macOS and
Linux while omitting the unused platform backend (and its transitive
dependencies such as `rebus`) from native CI releases:

```elixir
defp deps do
  [
    {:zeroconf, "~> 0.1"},
    {:zeroconf_avahi, "~> 0.1", runtime: match?({:unix, :linux}, :os.type())},
    {:zeroconf_bonjour, "~> 0.1", runtime: match?({:unix, :darwin}, :os.type())}
  ]
end
```

---

## 2. Design Principles

1. **Explicit Supervision (No Global Singleton)**
   Consumers supervise `{Zeroconf, name: MyApp.Zeroconf}` in their own
   supervision tree (or call `Zeroconf.start_link/1` in scripts and tests) and
   pass the `GenServer.server()` handle `zc` explicitly as the first argument
   to every API call.
2. **Automatic OS Backend Selection with Explicit Override**
   When `:backend` is omitted, `Zeroconf` selects `Zeroconf.Avahi` on
   `{:unix, :linux}` and `Zeroconf.Bonjour` on `{:unix, :darwin}`, verifying
   availability via `Code.ensure_loaded?/1` and returning a clear error if the
   platform backend package is not loaded. Tests and custom setups pass
   `backend: MyBackend`.
3. **Process-Linked Ownership**
   Every long-lived handle monitors an owning process and cancels the
   underlying backend resource automatically when that process exits:
   publishing calls (`register_service/2`, `register_alias/3`,
   `register_record/3`) default to `owner: self()` (overridable via
   `owner: pid`), lazy discovery streams are owned by the enumerating process,
   and message-mode discovery subscriptions (`into: pid`) are owned by the
   recipient `pid`.
4. **Collision by Default; Auto-Rename Opt-In**
   Service and record registrations default to `auto_rename: false`, returning
   `{:error, :collision}` on an initial conflict and retiring the handle with a
   terminal `{ref, {:error, %Zeroconf.Error{reason: :collision}}}` owner event
   on a late post-establishment conflict. Setting `auto_rename: true` lets the
   backend resolve conflicts (native auto-rename on `mDNSResponder`;
   `GetAlternativeServiceName` + retry loop on Avahi), returning the assigned
   name in `%Zeroconf.Service{}` on initial registration and notifying `:owner`
   via `{ref, {:service_renamed, %Zeroconf.Service{}}}` on late
   post-establishment renames while keeping the original `ref` active.
5. **Directly Usable IP Addresses**
   Service and host resolution yield `:inet.ip_address()` tuples
   (`{a, b, c, d}` / `{a, b, c, d, e, f, g, h}`) directly usable by `:gen_tcp`
   and `:socket` by default (`scoped: false`). Opting into `scoped: true`
   yields `{ip, interface_index}` tuples deduplicated by `{ip, interface_index}`
   so link-local IPv6 addresses across multiple interfaces preserve their
   `scope_id`.
6. **Single `cancel/2` Teardown**
   Every registration and every `into: pid` discovery subscription returns an
   opaque `reference()` cancelled uniformly via `Zeroconf.cancel(zc, ref)`.
   Lazy discovery and resolution streams cancel automatically when enumeration
   halts, raises, expires, or the enumerating process exits.
7. **Per-Service & Per-Record Publishing Model**
   Because `mDNSResponder` has no atomic transaction/group facility equivalent
   to Avahi's `EntryGroup`, the public API models independent services, host
   aliases, and raw records. `zeroconf_avahi` maps each registration to its own
   `EntryGroup` so independent services never disrupt each other.

---

## 3. Core Types & Structs

```elixir
@type server :: GenServer.server()
@type ref :: reference()

@type txt_entry :: String.t() | {String.t(), binary()}
@type txt :: [txt_entry()]

@type rr_type :: :a | :aaaa | :txt | :ptr | :srv | :cname | 1..65_535
@type rr_class :: :in | 1..65_535
@type family :: :any | :inet | :inet6

@type registration_event ::
        {:service_renamed, Zeroconf.Service.t()}
        | {:error, Zeroconf.Error.t()}
```

### TXT Record Representation (RFC 6763)

TXT records are ordered lists of entries, not maps, preserving key order and
case while supporting both key/value pairs and valueless boolean flags:

- **Wire decode**:
  - `"key=value"` → `{"key", "value"}` (splits on the first `=`; binary values
    are preserved verbatim)
  - `"key="` → `{"key", ""}`
  - `"flag"` (no `=`) → `"flag"`
- **Wire encode**:
  - `{"key", value}` → length-prefixed `key <> "=" <> value` (rejects keys
    containing `=` or entries exceeding 255 bytes)
  - `"flag"` → length-prefixed `"flag"` (rejects entries exceeding 255 bytes)
- Empty TXT record encodes as the RFC 6763 canonical single zero byte (`<<0>>`)
  on `mDNSResponder` and `[]` on Avahi.

### Structs

```elixir
# Returned by service browsing (before resolution)
%Zeroconf.Instance{
  name: String.t(),
  type: String.t(),
  domain: String.t(),
  interface_index: non_neg_integer()
}

# Returned by resolve_service/3 and register_service/2
%Zeroconf.Service{
  name: String.t(),
  type: String.t(),
  domain: String.t(),
  subtypes: [String.t()],
  host: String.t() | nil,
  port: :inet.port_number(),
  txt: Zeroconf.txt(),
  addresses: Enumerable.t(),          # Stream of :inet.ip_address(), or {ip, interface_index} with scoped: true
  interface_index: non_neg_integer()
}

# Raw DNS resource record
%Zeroconf.Record{
  name: String.t(),
  type: Zeroconf.rr_type(),
  class: Zeroconf.rr_class(),
  rdata: binary(),
  ttl: non_neg_integer() | nil,
  interface_index: non_neg_integer()
}

# Structured error
%Zeroconf.Error{
  reason: atom(),
  detail: term()
}
```

---

## 4. Public Functions (`Zeroconf`)

### Lifecycle

```elixir
@spec start_link(keyword()) :: GenServer.on_start()
@spec child_spec(keyword()) :: Supervisor.child_spec()
@spec cancel(server(), ref()) :: :ok | {:error, :not_found}
```

Options for `start_link/1`:
- `:name` — optional registered `GenServer` name
- `:backend` — optional module implementing `Zeroconf.Backend` (auto-detected
  from `:os.type()` when omitted)
- `:backend_opts` — keyword options forwarded to `backend.init/1`

### Publishing

All publishing functions monitor `:owner` (default `self()`) and withdraw the
registration automatically if `:owner` exits.

Post-registration conflict and rename events are delivered to `:owner` as
`{ref, event}` (`t:Zeroconf.registration_event/0`):

- **`auto_rename: false` (default)** — an initial conflict returns
  `{:error, :collision}`. A late post-establishment conflict is a terminal
  error: `:owner` receives `{ref, {:error, %Zeroconf.Error{reason: :collision}}}`
  once, the handle and monitor are retired automatically, and subsequent
  `update_service_txt/3` or `cancel/2` calls return `{:error, :not_found}`.
- **`auto_rename: true`** — an initial conflict renames transparently and
  returns `{:ok, ref, %Zeroconf.Service{name: new_name, ...}}`. A late
  post-establishment conflict renames the established service and delivers
  `{ref, {:service_renamed, %Zeroconf.Service{}}}` (carrying the updated
  effective `name`) to `:owner` while keeping the original `ref` active and
  usable for `update_service_txt/3`, further late renames, and `cancel/2`.

```elixir
# Register a DNS-SD service (PTR + SRV + TXT + optional subtypes)
{:ok, ref, %Zeroconf.Service{name: actual_name}} =
  Zeroconf.register_service(zc,
    name: "My App",
    type: "_http._tcp",
    port: 4000,
    txt: [{"version", "1"}, "tls"],
    subtypes: ["_admin"],      # default: []
    domain: "local",           # default: "local"
    host: nil,                 # default: nil (daemon's default hostname)
    interface_index: 0,        # default: 0 (all interfaces)
    auto_rename: false,        # default: false -> {:error, :collision} / terminal collision error
    owner: self()
  )
# Post-establishment messages delivered to `:owner`:
#   {ref, {:service_renamed, %Zeroconf.Service{}}}             # auto_rename: true; ref stays active
#   {ref, {:error, %Zeroconf.Error{reason: :collision}}}       # auto_rename: false; ref is retired

# Update the TXT record of an existing registered service in place
:ok = Zeroconf.update_service_txt(zc, ref, [{"version", "2"}, "tls"])

# Publish an additional .local A or AAAA host alias for an explicit IP
# (Avahi: AddAddress with AVAHI_PUBLISH_NO_REVERSE;
#  Bonjour: DNSServiceRegisterRecord with A/AAAA on a shared connection)
{:ok, ref} =
  Zeroconf.register_alias(zc, "myalias.local", {192, 168, 1, 50},
    interface_index: 4,        # recommended: scope to the IP's interface
    ttl: 120,
    shared: false,             # false -> Unique / collision; true -> Shared / ALLOW_MULTIPLE
    owner: self()
  )

# Publish an arbitrary DNS resource record
{:ok, ref} =
  Zeroconf.register_record(zc, %Zeroconf.Record{...},
    shared: false,
    owner: self()
  )

# Update rdata and TTL of a registered record
:ok = Zeroconf.update_record(zc, ref, new_rdata, ttl: 120)
```

*Note on `.local` aliases*: Neither Avahi nor `mDNSResponder` automatically
tracks dynamic host IPs for alias records. Callers supply explicit IP addresses
(for example via `:net.getifaddrs/0`) and should scope each record to its
`interface_index` on multi-homed hosts to avoid advertising an IP across
unrelated subnets.

### Browsing & Watching (Lazy Streams by Default; Message Opt-In via `into: pid`)

All four continuous discovery functions (`browse_services/3`,
`browse_service_types/2`, `browse_domains/2`, and `watch_record/4`) share the
same two delivery modes, accept an optional absolute `timeout:` (`:infinity` by
default, or `0..0xFFFF_FFFF` milliseconds), and exclude internal daemon batch
markers (`:all_for_now` and `:done`) from public events (which never end a
continuous discovery watch):

1. **Default lazy stream (`:into` omitted)** — validates options eagerly up
   front (raising `%Zeroconf.Error{reason: :invalid_option}` on invalid,
   unknown, or duplicate options) and returns a lazy `Stream.resource/3` of
   event payloads (not `{ref, event}` tuples). No subscription is opened until
   enumeration starts; re-enumerating opens a fresh independent subscription.
   With a finite `:timeout`, one monotonic deadline starts on enumeration and
   covers both watch setup and consumption (never reset by arriving events):
   `timeout: 0` yields `[]` immediately without opening a watch, and expiry
   ends the stream normally without yielding `:timeout` or raising while
   cancelling the backend watch promptly even if the consumer is paused.
   Streams clean up promptly on early halt (`Enum.take/2`), consumer exception,
   or enumerator exit without disturbing unrelated mailbox messages, and raise
   `%Zeroconf.Error{}` on startup failure (other than finite `:timeout`
   expiry), runtime `{:error, %Zeroconf.Error{}}` events, or server disconnect.
2. **Immediate message subscription (`into: pid`)** — validates `:into` is a
   `pid()` (returning `{:error, %Zeroconf.Error{reason: :invalid_option}}` if
   `:into` or another option is invalid), subscribes immediately on
   `Zeroconf.Server` with `pid` as the monitored owner, and returns
   `{:ok, ref}` or `{:error, %Zeroconf.Error{}}`. With a finite `:timeout`, one
   monotonic deadline starts at the call and covers both setup and active
   subscription lifetime (never reset by arriving events): setup failures
   (including `timeout: 0` or setup deadline expiry) return
   `{:error, %Zeroconf.Error{}}` without returning a `ref` or sending
   `{ref, :timeout}`; once `{:ok, ref}` is returned, expiry cancels the backend
   watch, releases ownership tracking, and delivers `{ref, :timeout}` once to
   `pid` (after which `Zeroconf.cancel(zc, ref)` returns `{:error, :not_found}`).
   The recipient `pid` receives `{ref, event}` messages until
   `Zeroconf.cancel(zc, ref)` is called, the deadline expires, a terminal error
   occurs, or `pid` exits. Passing `:owner` on public discovery functions is
   rejected; use `:into` instead (`:owner` remains for publishing and low-level
   `Zeroconf.Server` calls).

`browse_services/3` accepts the base service type (such as `"_http._tcp"`) and
an optional portable `subtype:` filter carrying a single DNS-SD subtype label
starting with `"_"` (`3..63` bytes with no `.`, `,`, `\`, whitespace, or ASCII
control bytes, such as `"_admin"`, validated with the same single-label rules as
`register_service/2` `:subtypes`; native Avahi `"_admin._sub._http._tcp"` and
Bonjour `"_http._tcp,_admin"` wire syntax is rejected up front). Backends
encode `:subtype` using their native daemon syntax and always emit
`%Zeroconf.Instance{type: base_type}` (the base service type, never the
subtype-qualified wire string) so discovered instances pass directly to
`resolve_service/3`.

```elixir
# Default lazy streams (yield event payloads directly; never yield :all_for_now or :done)
Zeroconf.browse_services(zc, "_http._tcp",
  domain: "local",
  interface_index: 0,
  subtype: "_admin",         # optional single DNS-SD subtype label
  timeout: 3_000
)
|> Enum.to_list()
# Yields:
#   {:service_added, %Zeroconf.Instance{type: "_http._tcp", ...}}
#   {:service_removed, %Zeroconf.Instance{type: "_http._tcp", ...}}

Zeroconf.browse_service_types(zc, domain: "local", interface_index: 0, timeout: :infinity)
# Yields {:service_type_added | :service_type_removed, type, domain, interface_index}

Zeroconf.browse_domains(zc, type: :browse, interface_index: 0) # or type: :register
# Yields {:domain_added | :domain_removed, domain, interface_index}

Zeroconf.watch_record(zc, "myalias.local", :txt, class: :in, interface_index: 0)
# Yields {:record_added | :record_removed, %Zeroconf.Record{}}

# Immediate message subscriptions (for GenServer handle_info/2)
{:ok, ref} =
  Zeroconf.browse_services(zc, "_http._tcp",
    domain: "local",
    interface_index: 0,
    subtype: "_admin",
    timeout: 3_000,
    into: self()
  )
# Messages delivered to recipient pid:
#   {ref, {:service_added, %Zeroconf.Instance{}}}
#   {ref, {:service_removed, %Zeroconf.Instance{}}}
#   {ref, :timeout}
#   {ref, {:error, %Zeroconf.Error{}}}
:ok = Zeroconf.cancel(zc, ref)

{:ok, ref} = Zeroconf.browse_service_types(zc, domain: "local", interface_index: 0, into: self())
{:ok, ref} = Zeroconf.browse_domains(zc, type: :browse, interface_index: 0, into: self())
{:ok, ref} = Zeroconf.watch_record(zc, "myalias.local", :txt, interface_index: 0, into: self())
```

### Resolution & Querying (Stream-Backed)

```elixir
# Resolves SRV + TXT and attaches a lazy Stream of :inet.ip_address() tuples
# bounded by `timeout:` (default 5_000 ms).
{:ok, %Zeroconf.Service{} = service} =
  Zeroconf.resolve_service(zc, instance, timeout: 5_000, family: :any)

# Grab the first IP immediately (cancelling the lookup right away):
[ip] = Enum.take(service.addresses, 1)
:gen_tcp.connect(ip, service.port, [])

# Or collect all IPs arriving before timeout (returns [] on timeout):
ips = Enum.to_list(service.addresses)

# Opt into scoped {ip, interface_index} tuples for link-local IPv6 across interfaces:
{:ok, %Zeroconf.Service{} = scoped_service} =
  Zeroconf.resolve_service(zc, instance, timeout: 5_000, family: :inet6, scoped: true)

[{ip6, if_idx}] = Enum.take(scoped_service.addresses, 1)
{:ok, sock} = :socket.open(:inet6, :stream, :tcp)
:ok = :socket.connect(sock, %{family: :inet6, addr: ip6, port: scoped_service.port, scope_id: if_idx})
# (If a client requires a zone-qualified string like "fe80::1%en0", resolve the
# interface name from `if_idx` via `:net.if_index2name/1`.)

# Standalone host & record streams (lazy Stream.resource, deduplicated, empty on timeout)
ips     = Zeroconf.resolve_host(zc, "myalias.local", timeout: 5_000, family: :any) |> Enum.to_list()
scoped  = Zeroconf.resolve_host(zc, "myalias.local", timeout: 5_000, family: :inet6, scoped: true) |> Enum.to_list()
records = Zeroconf.query_record(zc, "myalias.local", :txt, timeout: 5_000) |> Enum.to_list()

# Reverse lookup (IP -> hostname)
{:ok, hostname} = Zeroconf.resolve_address(zc, {192, 168, 1, 50}, timeout: 5_000)
```

Stream guarantees:
- Backed by `Stream.resource/3`: the underlying query starts on enumeration and
  cancels in `after_fun` as soon as enumeration halts or `timeout` expires.
- Addresses are deduplicated as they arrive: by `ip` when `scoped: false`
  (default), or by `{ip, interface_index}` when `scoped: true`.
- A timeout with no results yields an empty stream (`[]`) rather than raising.

### Optional Platform-Specific Operations

```elixir
# Forces active cache revalidation on macOS mDNSResponder.
# Returns {:error, %Zeroconf.Error{reason: :unsupported}} on Avahi.
:ok = Zeroconf.reconfirm_record(zc, %Zeroconf.Record{...})
```

---

## 5. `Zeroconf.Backend` Behaviour

`Zeroconf.Server` owns the process-monitor table, unified `ref` mapping,
cancellation idempotency, and `Stream.resource` wrappers so backend packages
implement only daemon-specific IPC:

- Required callbacks: `init/1`, `register_service/2`, `update_service_txt/3`,
  `register_alias/4`, `register_record/3`, `update_record/4`,
  `browse_services/3`, `browse_service_types/2`, `browse_domains/2`,
  `watch_record/4`, `resolve_service_meta/3`, `watch_host/3`,
  `resolve_address/3`, `cancel/2`, `handle_info/2`, `terminate/2`.
- Optional callbacks (`@optional_callbacks`): `reconfirm_record/2`.
