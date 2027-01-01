# Zeroconf — Implementation Plan

Phased roadmap for building the three sibling Mix packages (`zeroconf`,
`zeroconf_avahi`, `zeroconf_bonjour`) under this monorepo.

---

## Phase 0 — Repository & Design Baseline (Current)

- [x] Initialize bare repository + `main` worktree layout and public GitHub
      upstream (`ausimian/zeroconf`).
- [x] Document public API (`API_DESIGN.md`), Lynx verification strategy
      (`LYNX_PROOF_PLAN.md`), contributor rules (`AGENTS.md`), and roadmap
      (`PLAN.md`).

---

## Phase 1 — Scaffold the Three Sibling Mix Projects

Create three independent Mix projects (`zeroconf/`, `zeroconf_avahi/`,
`zeroconf_bonjour/`), each following Cordial's conventions:

- `mix.exs` with `precommit`, `test.laws`, `laws.ide`, `preferred_envs`,
  `boundary` in `:test`/`:laws`, `lynx` in `:laws`, `credo --strict`,
  `dialyxir`, and `ex_doc`.
- `.formatter.exs` (including Lynx `locals_without_parens`), `.credo.exs`,
  `.gitignore`, `LICENSE.md`, and `laws/test_helper.exs`.
- Local path overrides in dev/test so `zeroconf_avahi` and `zeroconf_bonjour`
  develop seamlessly against `../zeroconf` while declaring Hex version
  requirements for publishing.
- No `RELEASE.md` files until after each package's initial release.

---

## Phase 2 — `zeroconf` (Core Package)

1. **Layer 0 structs & errors**: `Zeroconf.Error`, `Zeroconf.Instance`,
   `Zeroconf.Service`, `Zeroconf.Record`.
2. **Layer 1 pure codecs & state machine**:
   - `Zeroconf.Codec.Txt` (RFC 6763 `[String.t() | {String.t(), binary()}]`
     encode/decode).
   - `Zeroconf.Codec.DnsName` (label escaping/unescaping & validation).
   - `Zeroconf.Codec.Rdata` (`A` / `AAAA` `:inet.ip_address()` codecs).
   - `Zeroconf.Machine.Registry` (pure ref/monitor/owner table).
3. **Layer 2 & 3**:
   - `Zeroconf.Backend` behaviour (with `@optional_callbacks` for
     `reconfirm_record/2`).
   - `Zeroconf.Server` (`GenServer` managing backend lifecycle, process
     monitors, message routing, and unified `cancel/2`).
   - `Zeroconf.Stream` (`Stream.resource/3` wrappers with deduplication and
     timeout bounds for `resolve_host/3`, `resolve_service/3`, and
     `query_record/4`).
   - `Zeroconf` public facade + OS backend auto-detection.
4. **Verification**: ExUnit suite with a mock backend, `mix precommit`, and
   Lynx laws (`codec_laws_test.exs`, `registry_laws_test.exs`,
   `server_laws_test.exs`, `layer_dependencies_laws_test.exs`).

---

## Phase 3 — `zeroconf_bonjour` (`mDNSResponder` Backend)

1. **Early macOS protocol spike**:
   - Verify `IPC_FLAGS_NOERRSD` behavior directly against `/var/run/mDNSResponder`
     on macOS 13+ for `MakeSeparateReturnSocket` operations
     (`update_record_request`, `reg_record_request`, `remove_record_request`,
     and shared-connection sub-operations).
   - Confirm error delivery behavior (inline vs `async_error_op`) and decide
     minimum supported macOS version vs whether an `SCM_RIGHTS` path is needed.
2. **Test-only C wire verification harness (`test/c_verify/`)**:
   - Vendor minimal Apple open-source `dnssd_ipc.h` definitions under `test/`
     (Apache 2.0 licensed, excluded from Hex `package[:files]`, compiled only
     in `Mix.env() == :test`).
   - Verify `sizeof(ipc_msg_hdr)`, field offsets, opcodes, flags, and packet
     round-trips on both Linux and macOS CI runners.
3. **Layer 1 wire & mux**:
   - `Header`, `Frame`, chunk-invariant `Deframer` (handling initial 4-byte
     sync ack + 28-byte framed messages + trailing TLVs), and `Machine.Mux`.
4. **Layer 2 & 3**:
   - `Zeroconf.Bonjour.Server` + `Zeroconf.Bonjour.Transport.Socket` (pure
     `:socket` over `/var/run/mDNSResponder`).
   - Implement `register_service` (`kDNSServiceFlagsNoAutoRename` default),
     `update_service_txt`, `register_alias` (`reg_record_request` `A`/`AAAA`),
     `register_record`/`update_record`, `browse_*`, `watch_record`,
     `resolve_service_meta` + `watch_host` (`addrinfo_request`),
     `resolve_address` (`PTR` query), `cancel`, and `reconfirm_record`.
5. **Verification**: C wire-format tests (Linux + macOS), live macOS
   `mDNSResponder` integration tests, `mix precommit`, and Lynx laws
   (`wire_laws_test.exs`, `mux_laws_test.exs`, `server_laws_test.exs`,
   `layer_dependencies_laws_test.exs`).

---

## Phase 4 — `zeroconf_avahi` (`Avahi` Backend)

1. **Layer 1 codecs & state machine**:
   - Avahi flags/protocols and D-Bus message builders/parsers for
     `org.freedesktop.Avahi.Server2`, `EntryGroup`, `ServiceBrowser`,
     `ServiceTypeBrowser`, `DomainBrowser`, `RecordBrowser`,
     `ServiceResolver`, `HostNameResolver`, and `AddressResolver`.
   - `Machine.EntryGroup` (`UNCOMMITTED → REGISTERING → ESTABLISHED`,
     `COLLISION` error vs `auto_rename: true` retry via
     `GetAlternativeServiceName`, always setting `AVAHI_PUBLISH_NO_REVERSE`
     for aliases).
2. **Layer 2 & 3**:
   - `Zeroconf.Avahi.Server` + `Zeroconf.Avahi.DBus.Rebus` adapter using
     `Server2` `*Prepare` → subscribe → `Start()`.
3. **Verification**: Unit tests with fake D-Bus transport, Linux integration
   tests against `avahi-daemon`, `mix precommit`, and Lynx laws
   (`entry_group_laws_test.exs`, `server_laws_test.exs`,
   `layer_dependencies_laws_test.exs`).

---

## Phase 5 — CI & Release Readiness

- GitHub Actions workflow under `.github/workflows/ci.yml`:
  - Per-package `mix precommit` and `dialyzer` / `docs --warnings-as-errors`
    on Ubuntu (`ubuntu-22.04`).
  - `zeroconf` + `zeroconf_bonjour` (including C wire-format checks and live
    `mDNSResponder` integration tests) on `macos-latest`.
  - `zeroconf_avahi` live `avahi-daemon` integration tests on Linux.
  - Per-package `mix test.laws` jobs in `MIX_ENV=laws` pinned to `ubuntu-22.04`
    and `lean-toolchain`.
- End-to-end release smoke check verifying a macOS `mix release` omits
  `zeroconf_avahi` and `rebus`, and a Linux `mix release` omits
  `zeroconf_bonjour`.
