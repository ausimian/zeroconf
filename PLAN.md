# Zeroconf — Implementation Plan

Phased roadmap for **`zeroconf`** (and coordination across the companion
backend repositories [`zeroconf_bonjour`](https://github.com/ausimian/zeroconf_bonjour)
and [`zeroconf_avahi`](https://github.com/ausimian/zeroconf_avahi)).

---

## Phase 0 — Repository & Design Baseline (Complete)

- [x] Initialize bare repository + `main` worktree layout and public GitHub
      upstream (`ausimian/zeroconf`).
- [x] Document public API (`API_DESIGN.md`), Lynx verification plan
      (`LYNX_PROOF_PLAN.md`), contributor rules (`AGENTS.md`), and roadmap
      (`PLAN.md`).
- [x] Initialize companion repositories `ausimian/zeroconf_avahi` and
      `ausimian/zeroconf_bonjour`.

---

## Phase 1 — Mix Project Scaffold (Complete)

- [x] Create the Mix project at repository root following Cordial conventions:
  - `mix.exs` with `precommit`, `test.laws`, `laws.ide`, `preferred_envs`,
    `boundary` (`only: [:test, :laws]`), `lynx` (`only: :laws`),
    `credo --strict`, `dialyxir`, and `ex_doc`.
  - `.formatter.exs` (with Lynx `locals_without_parens`), `.credo.exs`, and
    `laws/test_helper.exs`.
- [x] Do not create `RELEASE.md` until after the initial release.

---

## Phase 2 — Layer 0 & Layer 1 (Structs, Codecs & Registry Machine) (Complete)

- [x] **Layer 0**: `Zeroconf.Error`, `Zeroconf.Instance`, `Zeroconf.Service`,
      `Zeroconf.Record`.
- [x] **Layer 1**:
  - `Zeroconf.Codec.Txt` — RFC 6763 `[String.t() | {String.t(), binary()}]`
    encode/decode.
  - `Zeroconf.Codec.DnsName` — label escaping/unescaping (`.`, `\`, `\DDD`)
    and validation.
  - `Zeroconf.Codec.Rdata` — `A` / `AAAA` `:inet.ip_address()` ↔ 4/16-byte
    binary codecs.
  - `Zeroconf.Machine.Registry` — pure ref/backend_ref/owner/monitor state
    machine.
- [x] Unit tests + Lynx `pure` laws (`codec_laws_test.exs`,
      `registry_laws_test.exs`).

---

## Phase 3 — Layer 2 & Layer 3 (`Backend`, `Server`, Streams & Public API) (Complete)

- [x] `Zeroconf.Backend` behaviour (including `@optional_callbacks` for
      `reconfirm_record/2`).
- [x] `Zeroconf.Server` (`GenServer` coordinating process monitors, unified
      `cancel/2`, message forwarding, and backend dispatch).
- [x] `Zeroconf.Stream` (`Stream.resource/3` wrappers with deduplication and
      timeout bounds for `resolve_host/3`, `resolve_service/3`, and
      `query_record/4`).
- [x] `Zeroconf` public facade + runtime OS backend auto-detection.
- [x] ExUnit suite with mock backend + Lynx `server_law` suite
      (`server_laws_test.exs`, `layer_dependencies_laws_test.exs`).

---

## Phase 4 — CI & Companion Backend Integration

- [x] GitHub Actions workflow (`.github/workflows/ci.yml`): `mix precommit` on
      Linux and macOS, `dialyzer` + `docs --warnings-as-errors`, and
      `mix test.laws` on `ubuntu-22.04` with `lean-toolchain`.
- [ ] Validate `zeroconf_bonjour` and `zeroconf_avahi` against `zeroconf` via
      `github: "ausimian/zeroconf"` during pre-0.1 development, then publish
      `zeroconf` first to Hex and switch backends to `{:zeroconf, "~> 0.1"}`.
