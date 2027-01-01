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
