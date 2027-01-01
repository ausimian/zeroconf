# Zeroconf — Architecture & Lynx Verification Plan

Architecture and formal verification plan for **`zeroconf`** (core package of
the three-repository family `zeroconf`, `zeroconf_avahi`, `zeroconf_bonjour`),
following the Cordial conventions: strictly acyclic layers enforced by
`boundary`, a dedicated `:laws` Mix environment, and Lean 4 formal proofs via
**Lynx** (`~> 0.3.0`, Lean `leanprover/lean4:v4.36.0`).

---

## 1. Guiding Principles (Following Cordial)

1. **Strictly Acyclic Layer DAG**
   Dependencies flow strictly downward and are enforced by `boundary` in
   `:test` and `:laws` (plus `laws/layer_dependencies_laws_test.exs`):
   `Types/Error (Layer 0)` → `Codec / Machine (Layer 1)` → `Server (Layer 2)` →
   `Public API & Streams (Layer 3)`.
2. **Pure Sans-I/O Core**
   RFC 6763 TXT encoding/decoding, DNS label escaping/unescaping, `A`/`AAAA`
   rdata codecs, and the ownership registry state machine live in pure Layer 1
   modules so Lynx verifies them at the `pure` embedding level.
3. **Dependency Injection at Layer 2 (`server_law`)**
   `Zeroconf.Server` accepts an injected `Zeroconf.Backend` module registered
   via `dynamic` in Lynx laws—never `cutoff` for live seams.
4. **Zero Production Footprint**
   `lynx` is `only: :laws`, and `boundary` is `only: [:test, :laws], runtime: false`.

---

## 2. Layered Module Layout

```text
lib/zeroconf/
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

---

## 3. Lynx Laws (`laws/`)

- **`laws/codec_laws_test.exs` (`pure`)**:
  - TXT encode/decode round-trip for all valid `[String.t() | {String.t(), binary()}]`
    lists, including values containing `=` and empty values (`{"k", ""}`).
  - TXT decode totality: never raises on arbitrary malformed or truncated
    binaries.
  - DNS label escape/unescape round-trip for names containing `.`, `\`, and
    decimal escapes (`\DDD`).
  - `A` (4-byte) and `AAAA` (16-byte) IP tuple ↔ binary round-trip.
- **`laws/registry_laws_test.exs` (`pure`)**:
  - Inserting, cancelling, and owner-exiting preserve bijection invariants
    between `refs`, `backend_refs`, and `monitors`.
- **`laws/server_laws_test.exs` (`server_law`)**:
  - Across all interleavings of `register_*`, `browse_*`, `cancel`, owner
    `:DOWN`, and backend events:
    - No leaked refs or monitors after all owners exit or cancel.
    - `backend.cancel/2` is invoked **at most once** per handle (no
      double-cancel race between `cancel/2` and `:DOWN`).
    - No `{:zeroconf, ref, ...}` message is routed after `cancel/2` returns
      `:ok`.
    - Cancelling an unknown or already-cancelled ref returns
      `{:error, :not_found}` without mutating state.
- **`laws/layer_dependencies_laws_test.exs`**: Enforces acyclic `boundary`
  rules.

---

## 4. Mix Tooling Conventions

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
