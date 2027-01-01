# Zeroconf

Cross-platform mDNS / DNS-SD client libraries for Elixir/OTP wrapping the native
OS daemons directly—no NIFs required in production:

- **`zeroconf/`** (`zeroconf`) — Core public API, data structs, RFC 6763 TXT and
  DNS label codecs, `Zeroconf.Backend` behaviour, and process-linked ownership
  supervision. Zero external runtime dependencies.
- **`zeroconf_avahi/`** (`zeroconf_avahi`) — Linux backend speaking D-Bus
  (`org.freedesktop.Avahi.Server2`) to `avahi-daemon` via
  [`rebus`](https://hex.pm/packages/rebus).
- **`zeroconf_bonjour/`** (`zeroconf_bonjour`) — macOS backend speaking the
  `mDNSResponder` binary IPC protocol over `/var/run/mDNSResponder` using
  Erlang's `:socket`.

## Why Three Packages?

Splitting the backends into sibling Mix packages lets cross-platform
applications share one `mix.lock` during macOS and Linux development while
ensuring native CI releases only bundle their target platform's backend and
dependencies (for example, macOS releases never pull in `rebus`):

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
  model, and backend contract.
- [Implementation Plan](PLAN.md) — Phased roadmap for scaffolding,
  implementation, C wire-format checks, and CI.
- [Lynx Verification Plan](LYNX_PROOF_PLAN.md) — Acyclic layer boundaries and
  Lean 4 formal verification targets via Lynx.
- [Contributor & Agent Instructions](AGENTS.md) — Workflow, commit attribution,
  verification commands, and repository conventions.

## License

MIT — see [LICENSE.md](LICENSE.md).
