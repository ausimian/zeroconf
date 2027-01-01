# Zeroconf — Architecture & Lynx Verification Plan

Architecture and formal verification plan for the **Zeroconf** monorepo
(`zeroconf`, `zeroconf_avahi`, `zeroconf_bonjour`), following the Cordial
conventions: strictly acyclic layers enforced by `boundary`, separate `:laws`
Mix environments per package, and Lean 4 formal proofs via **Lynx**
(`~> 0.3.0`, Lean `leanprover/lean4:v4.36.0`).

---

## 1. Guiding Principles (Following Cordial)

1. **Strictly Acyclic Layer DAG**
   Every Mix project enforces strict downward dependencies via `boundary` in
   `:test` and `:laws` (and a dedicated `laws/layer_dependencies_laws_test.exs`):
   `Types/Error (Layer 0)` → `Wire / Codec (Layer 1)` → `Machine (Layer 1)` →
   `Server (Layer 2)` → `Transport / Public API (Layer 3)`.
2. **Pure Sans-I/O Cores**
   All binary framing, stream deframing, RFC 6763 TXT / DNS label codecs, and
   protocol state machines live in pure Layer 1 modules with zero `:socket` or
   `Rebus` calls so Lynx can verify them at the `pure` embedding level.
3. **Dependency Injection at Layer 2 (`server_law`)**
   Layer 2 `GenServer` modules accept an injected transport / backend behaviour
   registered with `dynamic` in Lynx laws—never `cutoff` for live I/O seams.
4. **Separate Verification Roles**
   - **Lynx (Lean 4)** proves pure codec round-trips/totality, chunk-invariant
     stream deframing, and concurrent `GenServer` ownership/lifecycle
     invariants across all interleavings.
   - **Test-only C harness (`zeroconf_bonjour`)** compiles against Apple's
     open-source `dnssd_ipc.h` in `Mix.env() == :test` on both Linux and macOS
     to anchor the Elixir wire encoder/decoder to Apple's exact C struct layout
     and constants.
   - **Live daemon integration tests** validate real OS behavior
     (`IPC_FLAGS_NOERRSD` vs `SCM_RIGHTS`, macOS TCC Local Network privacy,
     Avahi D-Bus policies, and live multicast discovery).
5. **Zero Production Footprint**
   `lynx` is `only: :laws`, `boundary` is `only: [:test, :laws], runtime: false`,
   and the `zeroconf_bonjour` C test harness compiles only in `:test` and is
   excluded from Hex `package[:files]`.

---

## 2. Package-by-Package Layers & Proof Targets

### Package 1: `zeroconf` (Core)

```text
zeroconf/lib/zeroconf/
├── error.ex                 # Layer 0: %Zeroconf.Error{reason, detail}
├── instance.ex              # Layer 0: %Zeroconf.Instance{}
├── service.ex               # Layer 0: %Zeroconf.Service{}
├── record.ex                # Layer 0: %Zeroconf.Record{}
│
├── codec/                   # Layer 1: Pure codecs (Lynx `law`)
│   ├── txt.ex               # RFC 6763 TXT list <-> wire binary
│   ├── dns_name.ex          # Label escaping/unescaping (., \, \DDD) & validation
│   └── rdata.ex             # A / AAAA :inet.ip_address() <-> 4/16-byte rdata
│
├── machine/                 # Layer 1: Pure state machines (Lynx `law`)
│   └── registry.ex          # Pure ownership table: {ref, backend_ref, owner, mon_ref}
│
├── backend.ex               # Behaviour seam injected into Layer 2 (`dynamic`)
│
├── server.ex                # Layer 2: GenServer coordinating ownership, monitors & routing (Lynx `server_law`)
│
└── stream.ex                # Layer 3: Stream.resource wrappers for resolve_host / query_record
```

#### Lynx Laws (`zeroconf/laws/`)
- **`codec_laws_test.exs` (`pure`)**:
  - TXT encode/decode round-trip for all valid `[String.t() | {String.t(), binary()}]`
    lists, including values containing `=` and empty values (`{"k", ""}`).
  - TXT decode totality: never raises on arbitrary malformed/truncated binaries.
  - DNS label escape/unescape round-trip for names containing `.`, `\`, and
    escaped bytes.
  - `A` (4-byte) and `AAAA` (16-byte) IP tuple ↔ binary round-trip.
- **`registry_laws_test.exs` (`pure`)**:
  - Adding, cancelling, and owner-exiting maintain bijection invariants between
    `refs`, `backend_refs`, and `monitors`.
- **`server_laws_test.exs` (`server_law`)**:
  - Under all interleavings of `register_*`, `browse_*`, `cancel`, owner
    `:DOWN`, and backend events:
    - No leaked refs or monitors after all owners exit or cancel.
    - `backend.cancel/2` is invoked **at most once** per registration/watcher
      (no double-cancel race between `cancel/2` and `:DOWN`).
    - No `{:zeroconf, ref, ...}` message is delivered after `cancel/2` returns
      `:ok`.
    - Idempotent cancellation of unknown or already-cancelled refs returns
      `{:error, :not_found}` without mutating state.
- **`layer_dependencies_laws_test.exs`**: Enforces acyclic `boundary` rules.

---

### Package 2: `zeroconf_bonjour` (`mDNSResponder` Backend)

```text
zeroconf_bonjour/lib/zeroconf/bonjour/
├── wire/                    # Layer 1: Pure binary framing & codecs (Lynx `law`)
│   ├── header.ex            # 28-byte ipc_msg_hdr encode/decode (opaque 8-byte client_context)
│   ├── frame.ex             # Request/reply payload codecs (reg_service, browse, resolve, addrinfo, query, reg_record, update, remove, reconfirm, cancel)
│   └── deframer.ex          # Incremental SOCK_STREAM buffer: initial 4-byte sync ack -> framed 28B + datalen (skips trailing TLVs)
│
├── machine/                 # Layer 1: Pure connection/multiplexer state machine (Lynx `law`)
│   └── mux.ex               # client_context & reg_index allocation, in-flight sync acks, EOF fan-out
│
├── transport.ex             # Behaviour seam for Unix socket I/O
│
├── server.ex                # Layer 2: GenServer driving Machine.Mux with injected Transport (Lynx `server_law`)
│
└── transport/               # Layer 3: Thin :socket shell (`/var/run/mDNSResponder`)
    └── socket.ex
```

#### Lynx Laws (`zeroconf_bonjour/laws/`)
- **`wire_laws_test.exs` (`pure`)**:
  - `header.ex`: `decode(encode(hdr)) == {:ok, hdr}`, exact 28-byte length,
    `client_context` preserved verbatim.
  - `frame.ex`: `datalen == byte_size(payload)` and encode/decode round-trip
    for all supported opcodes.
  - `deframer.ex`:
    - **Chunk invariance**: `feed(feed(s, a), b)` emits the exact same
      acks/frames as `feed(s, a <> b)` across arbitrary byte splits.
    - **Trailing TLV resilience**: extra bytes within `hdr.datalen` are skipped
      cleanly without desynchronising subsequent frames.
- **`mux_laws_test.exs` (`pure`) & `server_laws_test.exs` (`server_law`)**:
  - Concurrent shared-connection operations never collide on `client_context`
    or `reg_index`.
  - Non-`A`/`AAAA` intermediate `addrinfo_reply_op` frames are filtered cleanly
    without aborting active address resolution.
  - Daemon EOF (`:closed`) cleanly notifies and releases all pending callers
    and watchers with no hung `GenServer.call`s.
- **`layer_dependencies_laws_test.exs`**: Enforces acyclic `boundary` rules.

#### Complementary Test-Only C Wire Harness (`zeroconf_bonjour/test/c_verify/`)
- Compiled strictly in `Mix.env() == :test` on both Linux and macOS against
  Apple's open-source `dnssd_ipc.h`.
- Asserts `sizeof(ipc_msg_hdr) == 28`, field offsets, enum opcode values
  (`request_op_t`, `reply_op_t`), flag bitmasks (`IPC_FLAGS_*`,
  `kDNSServiceFlags*`), and decodes real binary packets emitted by
  `Zeroconf.Bonjour.Wire.Frame` using Apple's header definitions.

---

### Package 3: `zeroconf_avahi` (`Avahi` Backend)

```text
zeroconf_avahi/lib/zeroconf/avahi/
├── codec/                   # Layer 1: Pure D-Bus payload & flag encoders/decoders (Lynx `law`)
│   ├── flags.ex             # AVAHI_PUBLISH_*, AVAHI_LOOKUP_*, AVAHI_PROTO_*
│   └── messages.ex          # D-Bus method argument builders & signal parsers for Server2 / EntryGroup / Browsers / Resolvers
│
├── machine/                 # Layer 1: Pure state machines (Lynx `law`)
│   └── entry_group.ex       # UNCOMMITTED -> REGISTERING -> ESTABLISHED / COLLISION -> auto_rename retry cap
│
├── dbus.ex                  # Behaviour seam wrapping Rebus
│
├── server.ex                # Layer 2: GenServer coordinating Server2 Prepare/Start, EntryGroups & signals (Lynx `server_law`)
│
└── dbus/                    # Layer 3: Thin Rebus adapter (`Rebus.connect(:system)`)
    └── rebus.ex
```

#### Lynx Laws (`zeroconf_avahi/laws/`)
- **`entry_group_laws_test.exs` (`pure`)**:
  - Never emits `AddService` / `AddAddress` / `AddRecord` on a committed group.
  - `register_alias` always sets `AVAHI_PUBLISH_NO_REVERSE`.
  - When `auto_rename: false`, `COLLISION` transitions immediately to failure
    (`{:error, :collision}`) and frees the group.
  - When `auto_rename: true`, `COLLISION` resets, requests an alternative name,
    re-adds, and re-commits, terminating cleanly under a bounded retry cap.
  - Cancellation during `REGISTERING` or mid-collision-retry transitions
    cleanly to `:freed` with no further D-Bus mutations.
- **`server_laws_test.exs` (`server_law`)**:
  - `Server2` `*Prepare` → signal match → `Start()` ordering guarantees no
    dropped initial signals and clean `Free()` on cancellation.
- **`layer_dependencies_laws_test.exs`**: Enforces acyclic `boundary` rules.

---

## 3. Mix Tooling Conventions (Per Package)

Each Mix project defines the same Cordial-style verification aliases and
preferred environments:

```elixir
def cli do
  [
    preferred_envs: [
      precommit: :test,
      "test.laws": :laws,
      "laws.ide": :laws
    ]
  ]
end

defp aliases do
  [
    precommit: [
      "compile --warnings-as-errors",
      "format --check-formatted",
      "credo --strict",
      "test"
    ],
    "test.laws": [&run_laws/1],
    "laws.ide": [&laws_ide/1]
  ]
end
```
