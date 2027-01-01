# Zeroconf contributor instructions

## Commit attribution

This repository overrides the shared AI co-author rule. Reserve
`Co-Authored-By:` for human co-authors. For AI contributions, use
`Assisted-By:` in the final trailer block, separated from the commit body
by a blank line.

- Record the agent and actual model version, including the tier when known.
  If the model is unknown, use the agent name alone. Omit AI email addresses.
- Include each distinct agent and model once per commit. When amending or
  squashing, preserve human credits and distinct AI credits. Check the final
  message for duplicate trailers and convert any AI co-author lines to
  `Assisted-By:`.

Example commit message:

```text
fix: cancel pending addrinfo lookup on stream halt

Assisted-By: Codex GPT-6
```

## Release notes

This repository overrides the shared release-note convention until the first
release of each package. **Do not create or update `RELEASE.md` for any of
the Mix projects (`zeroconf`, `zeroconf_avahi`, `zeroconf_bonjour`) or at the
repository root until after their initial release.**

- When preparing a package's first release, describe the API that actually
  ships.
- Resume tracking changes in that package's `RELEASE.md` relative to its
  published version afterwards.

## Monorepo structure

This repository contains three independent sibling Mix projects (not a Mix
umbrella):

- `zeroconf/` — core API, structs, pure codecs, `Zeroconf.Backend` behaviour,
  and ownership server (zero runtime deps).
- `zeroconf_avahi/` — Linux Avahi D-Bus backend using `rebus`.
- `zeroconf_bonjour/` — macOS `mDNSResponder` `:socket` backend (with a
  test-only C wire-format verification harness against `dnssd_ipc.h`).

Each Mix project maintains its own `mix.exs`, `mix.lock`, `.formatter.exs`,
`.credo.exs`, `test/`, and `laws/` directories, following the conventions
established in Cordial:

- `mix precommit` runs in `:test` (`compile --warnings-as-errors`,
  `format --check-formatted`, `credo --strict`, `test`).
- Lean 4 proofs via Lynx live under `laws/` and run in a dedicated `:laws`
  Mix environment via `mix test.laws` (and `mix laws.ide` for IDE `.olean`
  generation).
- `boundary` enforces strictly acyclic layer dependencies in `:test` and
  `:laws`.
- Production runtime code must remain pure Elixir/OTP with no NIFs. Any C
  verification helper in `zeroconf_bonjour` must compile strictly under
  `Mix.env() == :test` and be excluded from Hex `package[:files]`.

## Development and verification

- Work on a branch and open a pull request for changes to `main`. Use
  Conventional Commits with an imperative lowercase description and a
  subject of at most 72 characters.
- Keep wire framing, codecs, and state machines pure. Keep dependencies
  acyclic across layers. See [LYNX_PROOF_PLAN.md](LYNX_PROOF_PLAN.md) for
  layer boundaries, [API_DESIGN.md](API_DESIGN.md) for public interfaces, and
  [PLAN.md](PLAN.md) for phased delivery.
- Run `mix precommit` in every affected Mix project before committing. It
  checks formatting without rewriting files and runs ExUnit. Lynx laws run
  separately.
- When changing verified behaviour or layer dependencies, run the affected
  laws or the full suite with `mix test.laws` inside that Mix project.

## Worktree cleanup

After `git worktree remove`, verify that the entire worktree directory is
gone. Expert can keep running and recreate `.expert/` after Git removes
the worktree. When cleaning up merged worktrees, also check the parent
directory for remnants of earlier removals.

If a former worktree directory remains, confirm that `git worktree list`
no longer includes it and inspect all entries, including hidden files.
If only generated `.expert/` files remain, remove them, then use `rmdir`
on the empty worktree directory. Never follow symlinks or delete unrelated
files. Recheck the path and report any leftovers.

## Editing Elixir files with Synapse

Synapse's lint check ignores a project's `.formatter.exs`. It rejects
correctly formatted calls to macros in `locals_without_parens`, such as
`law` and `server_law`, with "File is not formatted" and rolls the write back.

- For `.ex` and `.exs` files, use `synapse_modify_files` with the
  `write_safely` action, `lint: false` and `auto_format: true`. Formatting
  then follows `.formatter.exs`. Do not use the `edit` action, which always
  lints.
- Do not add parentheses to these calls to satisfy the check.
- With `lint: false`, Synapse does not check the result or roll back a bad
  write. Rely on `mix precommit` instead.

## Distributed Erlang and resource ownership

Zeroconf is intentionally a node-local library.

- Registrations, browsers, record watchers, and daemon connections belong to
  the BEAM node and monitored `owner` process that created them.
- Do not implement transparent cross-node resource reuse or serialise live
  handles across nodes.
- Keep resource ownership, process monitors, and lifecycle teardown explicit.
- Test ownership and backend coordination locally without distributed Erlang
  or RPC infrastructure.
