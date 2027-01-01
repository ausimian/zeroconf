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
   Every long-lived handle (registration, browser, or record watcher) monitors
   an `owner` process (defaulting to `self()`, overridable via `owner: pid`).
   When `owner` exits, `Zeroconf` automatically cancels the underlying backend
   resource.
4. **Collision by Default; Auto-Rename Opt-In**
   Service and record registrations default to `auto_rename: false`, returning
   `{:error, :collision}` on conflict. Setting `auto_rename: true` lets the
   backend resolve conflicts (native auto-rename on `mDNSResponder`;
   `GetAlternativeServiceName` + retry loop on Avahi) and return the final
   assigned name.
5. **Directly Usable IP Addresses**
   Service and host resolution always yield `:inet.ip_address()` tuples
   (`{a, b, c, d}` / `{a, b, c, d, e, f, g, h}`) directly usable by `:gen_tcp`
   and `:socket`, alongside `interface_index` (usable as `scope_id` for IPv6
   link-local addresses).
6. **Single `cancel/2` Teardown**
   Every registration, browser, and watcher returns an opaque `reference()`
   cancelled uniformly via `Zeroconf.cancel(zc, ref)`.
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

@type rr_type :: :a | :aaaa | :txt | :ptr | :srv | :cname | non_neg_integer()
@type rr_class :: :in | non_neg_integer()
@type family :: :any | :inet | :inet6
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
  addresses: Enumerable.t(),          # Stream of :inet.ip_address() tuples
  interface_index: non_neg_integer()
}

# Raw DNS resource record
%Zeroconf.Record{
  name: String.t(),
  type: Zeroconf.rr_type(),
  class: Zeroconf.rr_class(),
  rdata: binary(),
  ttl: non_neg_integer(),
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
    auto_rename: false,        # default: false -> {:error, :collision}
    owner: self()
  )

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

### Browsing & Watching (Continuous, Message-Based)

All watchers monitor `:owner` (default `self()`), deliver messages to `:owner`,
and stop automatically when `:owner` exits or `Zeroconf.cancel(zc, ref)` is
called.

```elixir
{:ok, ref} = Zeroconf.browse_services(zc, "_http._tcp", domain: "local", interface_index: 0, owner: self())
# Messages delivered to owner:
#   {:zeroconf, ref, {:service_added, %Zeroconf.Instance{}}}
#   {:zeroconf, ref, {:service_removed, %Zeroconf.Instance{}}}
#   {:zeroconf, ref, :all_for_now}
#   {:zeroconf, ref, {:error, %Zeroconf.Error{}}}

{:ok, ref} = Zeroconf.browse_service_types(zc, domain: "local", interface_index: 0, owner: self())
#   {:zeroconf, ref, {:service_type_added | :service_type_removed, type, domain, interface_index}}

{:ok, ref} = Zeroconf.browse_domains(zc, type: :browse | :register, interface_index: 0, owner: self())
#   {:zeroconf, ref, {:domain_added | :domain_removed, domain, interface_index}}

{:ok, ref} = Zeroconf.watch_record(zc, "myalias.local", :txt, interface_index: 0, owner: self())
#   {:zeroconf, ref, {:record_added | :record_removed, %Zeroconf.Record{}}}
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

# Standalone host & record streams (lazy Stream.resource, deduplicated, empty on timeout)
ips     = Zeroconf.resolve_host(zc, "myalias.local", timeout: 5_000, family: :any) |> Enum.to_list()
records = Zeroconf.query_record(zc, "myalias.local", :txt, timeout: 5_000) |> Enum.to_list()

# Reverse lookup (IP -> hostname)
{:ok, hostname} = Zeroconf.resolve_address(zc, {192, 168, 1, 50}, timeout: 5_000)
```

Stream guarantees:
- Backed by `Stream.resource/3`: the underlying query starts on enumeration and
  cancels in `after_fun` as soon as enumeration halts or `timeout` expires.
- Addresses are deduplicated as they arrive.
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
