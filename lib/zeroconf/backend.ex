defmodule Zeroconf.Backend do
  @moduledoc """
  Behaviour seam for platform mDNS / DNS-SD backends injected into Layer 2
  (`Zeroconf.Server`).

  `Zeroconf.Server` owns process monitoring, unified handle `ref` mapping,
  cancellation idempotency, and `{ref, event}` delivery, so backend
  implementations handle only daemon-specific IPC and return structured events
  from `c:handle_info/2`.
  """

  use Zeroconf.Boundary,
    top_level?: true,
    deps: [
      Zeroconf.Error,
      Zeroconf.Instance,
      Zeroconf.Service,
      Zeroconf.Record,
      Zeroconf.Codec,
      Zeroconf.Machine
    ],
    exports: []

  alias Zeroconf.{Error, Instance, Record, Service}

  @typedoc "Opaque backend-managed state threaded through callbacks by `Zeroconf.Server`."
  @type state :: term()

  @typedoc """
  Opaque backend-specific resource handle mapped 1-to-1 with a public
  `reference()`.

  Backends must ensure retired handle identities are not reused while stale
  events could still arrive for them (for example by issuing fresh handle
  identities or using generation-aware routing).
  """
  @type handle :: term()

  @typedoc """
  Opaque token identifying an in-flight asynchronous backend request.

  Backends must generate a fresh, never-reused token per pending request for the
  lifetime of the server (for example `make_ref/0` or a strictly monotonic
  integer counter).
  """
  @type token :: term()

  @typedoc """
  Monotonic millisecond deadline (`System.monotonic_time(:millisecond)`) by
  which a backend operation must complete, or `:infinity` when unbounded.

  `Zeroconf.Server` includes `:deadline` in the normalised `opts` keyword list
  passed to option-taking backend callbacks so asynchronous backends can enforce
  the caller's exact budget across daemon setup and IPC without adding separate
  inner timeouts. Backends that do not need `:deadline` may safely ignore it.
  """
  @type deadline :: integer() | :infinity

  @typedoc "Error returned by publishing callbacks; `:collision` indicates a name/record conflict."
  @type publish_error :: :collision | Error.t()

  @typedoc """
  Internal backend event payloads emitted from `c:handle_info/2`.

  `:service_renamed` is emitted for an established `c:register_service/2`
  handle created with `auto_rename: true` when the daemon resolves a late
  post-establishment mDNS conflict by assigning a new service name. The
  payload carries the updated `%Zeroconf.Service{}` struct while keeping the
  underlying handle active.

  `:all_for_now` and `:done` are used internally for finite host/record
  resolution (`Zeroconf.resolve_host/3`, `Zeroconf.query_record/4`) and are
  suppressed by `Zeroconf.Server` for public continuous discovery
  (`browse_services/3`, `browse_service_types/2`, `browse_domains/2`,
  `watch_record/4`). When a finite `into: pid` discovery `:timeout` expires,
  `Zeroconf.Server` retires the handle and delivers `{ref, :timeout}` to the
  owner directly.
  """
  @type event ::
          {:service_added, Instance.t()}
          | {:service_removed, Instance.t()}
          | {:service_renamed, Service.t()}
          | {:service_type_added, String.t(), String.t(), non_neg_integer()}
          | {:service_type_removed, String.t(), String.t(), non_neg_integer()}
          | {:domain_added, String.t(), non_neg_integer()}
          | {:domain_removed, String.t(), non_neg_integer()}
          | {:record_added, Record.t()}
          | {:record_removed, Record.t()}
          | {:address_added, :inet.ip_address(), non_neg_integer()}
          | {:address_removed, :inet.ip_address(), non_neg_integer()}
          | :all_for_now
          | :done
          | {:error, Error.t()}

  @typedoc """
  Explicitly tagged completion payload emitted in `{:pending_reply, token, result}`
  for an asynchronous request previously started with `{:pending, token, state}`.

  Distinct tags keep handle-carrying completions unambiguous for arbitrary
  `t:handle/0` terms (including binaries):

    * `c:register_service/2` — `{:service_registered, handle(), Service.t()}` or
      `{:error, publish_error()}`
    * `c:register_alias/4`, `c:register_record/3`, `c:browse_services/3`,
      `c:browse_service_types/2`, `c:browse_domains/2`, `c:watch_record/4`,
      `c:watch_host/3` — `{:handle, handle()}` or `{:error, publish_error() | Error.t()}`
    * `c:resolve_service_meta/3` — `{:value, Service.t()}` or `{:error, Error.t()}`
    * `c:resolve_address/3` — `{:value, String.t()}` or `{:error, Error.t()}`
    * `c:update_service_txt/3`, `c:update_record/4`, `c:reconfirm_record/2` —
      `:ok` or `{:error, Error.t()}`
  """
  @type pending_result ::
          {:service_registered, handle(), Service.t()}
          | {:handle, handle()}
          | {:value, Service.t() | String.t()}
          | :ok
          | {:error, publish_error() | Error.t()}

  @typedoc """
  Event emitted by `c:handle_info/2` for active handles or pending requests.

    * `{:event, handle, event}` — non-terminal event delivered to the owning
      process as `{ref, event}` while keeping `handle` active and usable. Use
      `{:event, handle, {:service_renamed, %Zeroconf.Service{}}}` when an
      established service registered with `auto_rename: true` is renamed after
      a late conflict, and `{:event, handle, {:error, %Zeroconf.Error{}}}` for
      recoverable errors (for example an asynchronous `update_record` rejection
      that leaves the underlying registration handle alive).
    * `{:terminal_event, handle, event}` — final event for a handle that the
      backend or daemon has permanently retired (for example a late name
      collision with `auto_rename: false`, where `event` is
      `{:error, %Zeroconf.Error{reason: :collision, ...}}`, or a failed
      browse/watch). `event` must be a terminal payload
      (`{:error, %Zeroconf.Error{}}` for failures, or `:done` for finite host
      and record queries). `Zeroconf.Server` delivers `{ref, event}` at most
      once to the owner (suppressing `:done` on public continuous discovery
      handles), removes `ref` from `Zeroconf.Machine.Registry`, cancels any
      active watch expiry timer, demonitors the owner when its last handle
      retires (keeping the monitor while other handles remain live), and drops
      any subsequent `{:event, handle, _}` or `{:terminal_event, handle, _}`
      for that retired handle. Because the backend has already freed `handle`,
      `Zeroconf.Server` does **not** invoke `c:cancel/2` on terminal retirement
      or on a subsequent `Zeroconf.cancel/2` (which returns
      `{:error, :not_found}`).
    * `{:pending_reply, token, result}` — completion of an in-flight
      asynchronous request started with `{:pending, token, state}`.
    * `{:pending_retired, token}` — notification that a previously cancelled
      pending `token` is fully retired and will never emit a late reply.
  """
  @type backend_event ::
          {:event, handle(), event()}
          | {:terminal_event, handle(), {:error, Error.t()} | :done}
          | {:pending_reply, token(), pending_result()}
          | {:pending_retired, token()}

  @doc """
  Initialises backend state with `opts` passed via `:backend_opts`.
  """
  @callback init(opts :: keyword()) :: {:ok, state()} | {:error, Error.t()}

  @doc """
  Registers a DNS-SD service (PTR + SRV + TXT + optional subtypes).

  `opts` is normalised by `Zeroconf.Server` and includes `:name`, `:type`,
  `:port`, `:txt`, `:subtypes`, `:domain`, `:host`, `:interface_index`,
  `:auto_rename`, and `:deadline` (`t:deadline/0`). May return
  `{:pending, token, state}` and complete asynchronously via
  `{:pending_reply, token, result}` from `c:handle_info/2`.

  ## Conflict and rename semantics

    * `auto_rename: false` (default) — an initial conflict fails registration
      with `{:error, :collision, state}` (or `{:pending_reply, token, {:error, :collision}}`).
      A late post-establishment conflict must retire `handle` and emit
      `{:terminal_event, handle, {:error, %Zeroconf.Error{reason: :collision, ...}}}`.
    * `auto_rename: true` — an initial conflict renames transparently and
      completes with `{:ok, handle, %Zeroconf.Service{name: new_name, ...}, state}`
      (or `{:pending_reply, token, {:service_registered, handle, %Zeroconf.Service{name: new_name, ...}}}`).
      A late post-establishment conflict must keep `handle` active (usable for
      `c:update_service_txt/3`, further late renames, and `c:cancel/2`) and emit
      `{:event, handle, {:service_renamed, %Zeroconf.Service{}}}` carrying the
      updated service struct with the new effective `name`.
  """
  @callback register_service(opts :: keyword(), state()) ::
              {:ok, handle(), Service.t(), state()}
              | {:pending, token(), state()}
              | {:error, publish_error(), state()}

  @doc """
  Updates the TXT record of a previously registered service handle in place.
  """
  @callback update_service_txt(handle(), txt :: Service.txt(), state()) ::
              {:ok, state()} | {:pending, token(), state()} | {:error, Error.t(), state()}

  @doc """
  Publishes an additional `.local` `A` or `AAAA` host alias for an explicit IP.

  `opts` is normalised by `Zeroconf.Server` and includes `:interface_index`,
  `:ttl`, `:shared`, and `:deadline` (`t:deadline/0`). May return
  `{:pending, token, state}` and complete asynchronously via
  `{:pending_reply, token, result}` from `c:handle_info/2`.
  """
  @callback register_alias(
              hostname :: String.t(),
              ip :: :inet.ip_address(),
              opts :: keyword(),
              state()
            ) ::
              {:ok, handle(), state()}
              | {:pending, token(), state()}
              | {:error, publish_error(), state()}

  @doc """
  Publishes an arbitrary DNS resource record.

  `opts` is normalised by `Zeroconf.Server` and includes `:shared` and
  `:deadline` (`t:deadline/0`). May return `{:pending, token, state}` and
  complete asynchronously via `{:pending_reply, token, result}` from
  `c:handle_info/2`.
  """
  @callback register_record(record :: Record.t(), opts :: keyword(), state()) ::
              {:ok, handle(), state()}
              | {:pending, token(), state()}
              | {:error, publish_error(), state()}

  @doc """
  Updates the `rdata` and `:ttl` of a previously registered record handle.

  `opts` is normalised by `Zeroconf.Server` and includes `:ttl` and `:deadline`
  (`t:deadline/0`).
  """
  @callback update_record(handle(), rdata :: binary(), opts :: keyword(), state()) ::
              {:ok, state()} | {:pending, token(), state()} | {:error, Error.t(), state()}

  @doc """
  Starts browsing DNS-SD services of base service `type` (for example
  `"_http._tcp"`).

  `opts` is normalised by `Zeroconf.Server` and includes `:domain`,
  `:interface_index`, `:deadline` (`t:deadline/0`), and optionally `:subtype`
  when the caller requested subtype filtering (omitted when not provided).

  ## Subtype filtering contract

  When `:subtype` is present in `opts`, it is a validated portable single
  DNS-SD subtype label starting with `"_"` (`3..63` bytes, for example
  `"_admin"`, containing no `.`, `,`, `\\`, whitespace, or ASCII control
  bytes). Backends must encode it using their native daemon syntax:

    * Avahi (`zeroconf_avahi`) — `"\#{subtype}._sub.\#{type}"`
    * Bonjour (`zeroconf_bonjour`) — `"\#{type},\#{subtype}"`

  Regardless of the native wire encoding, backends **must** emit
  `%Zeroconf.Instance{type: base_type}` carrying the base service type (NOT the
  subtype-qualified wire string) so callers can pass discovered instances
  directly to `Zeroconf.resolve_service/3` and cancel the browser with
  `Zeroconf.cancel/2`.
  """
  @callback browse_services(type :: String.t(), opts :: keyword(), state()) ::
              {:ok, handle(), state()}
              | {:pending, token(), state()}
              | {:error, Error.t(), state()}

  @doc """
  Starts browsing available DNS-SD service types.

  `opts` is normalised by `Zeroconf.Server` and includes `:domain`,
  `:interface_index`, and `:deadline` (`t:deadline/0`).
  """
  @callback browse_service_types(opts :: keyword(), state()) ::
              {:ok, handle(), state()}
              | {:pending, token(), state()}
              | {:error, Error.t(), state()}

  @doc """
  Starts browsing advertised domains (`type: :browse | :register`).

  `opts` is normalised by `Zeroconf.Server` and includes `:type`,
  `:interface_index`, and `:deadline` (`t:deadline/0`).
  """
  @callback browse_domains(opts :: keyword(), state()) ::
              {:ok, handle(), state()}
              | {:pending, token(), state()}
              | {:error, Error.t(), state()}

  @doc """
  Starts a continuous watch for DNS records matching `name` and `rr_type`.

  `opts` is normalised by `Zeroconf.Server` and includes `:class`,
  `:interface_index`, and `:deadline` (`t:deadline/0`).
  """
  @callback watch_record(
              name :: String.t(),
              rr_type :: Record.rr_type(),
              opts :: keyword(),
              state()
            ) ::
              {:ok, handle(), state()}
              | {:pending, token(), state()}
              | {:error, Error.t(), state()}

  @doc """
  Resolves SRV + TXT metadata for a discovered `%Zeroconf.Instance{}`.

  `opts` is normalised by `Zeroconf.Server` and includes `:timeout`, `:family`,
  and `:deadline` (`t:deadline/0`). `Zeroconf.Stream.resolve_service/3` attaches
  the lazy `addresses` stream on top of the returned `%Zeroconf.Service{}`. May
  return `{:pending, token, state}` and complete asynchronously via
  `{:pending_reply, token, result}` from `c:handle_info/2`.
  """
  @callback resolve_service_meta(instance :: Instance.t(), opts :: keyword(), state()) ::
              {:ok, Service.t(), state()}
              | {:pending, token(), state()}
              | {:error, Error.t(), state()}

  @doc """
  Starts watching resolved `:inet.ip_address()` tuples for `hostname`.

  `opts` is normalised by `Zeroconf.Server` and includes `:family`,
  `:interface_index`, and `:deadline` (`t:deadline/0`).

  Emits `{:address_added, ip, interface_index}` (and optionally
  `{:address_removed, ip, interface_index}`, `:all_for_now`, `:done`, or
  `{:error, %Zeroconf.Error{}}`) via `c:handle_info/2`.
  """
  @callback watch_host(hostname :: String.t(), opts :: keyword(), state()) ::
              {:ok, handle(), state()}
              | {:pending, token(), state()}
              | {:error, Error.t(), state()}

  @doc """
  Performs a reverse lookup (`ip` → hostname).

  `opts` is normalised by `Zeroconf.Server` and includes `:timeout`,
  `:interface_index`, and `:deadline` (`t:deadline/0`). May return
  `{:pending, token, state}` and complete asynchronously via
  `{:pending_reply, token, result}` from `c:handle_info/2`.
  """
  @callback resolve_address(ip :: :inet.ip_address(), opts :: keyword(), state()) ::
              {:ok, String.t(), state()}
              | {:pending, token(), state()}
              | {:error, Error.t(), state()}

  @doc """
  Cancels a previously created backend handle.

  `Zeroconf.Server` guarantees `cancel/2` is invoked at most once per handle
  and is never invoked for handles already retired via
  `{:terminal_event, handle, event}`.
  """
  @callback cancel(handle(), state()) :: {:ok, state()}

  @doc """
  Optional callback cancelling an in-flight asynchronous request previously
  started with `{:pending, token, state}`.

  Invoked by `Zeroconf.Server` when the caller exits or the request deadline
  expires before a `{:pending_reply, token, result}` arrives, and also when
  `Zeroconf.Server` rejects a late `:ok` pending reply (for example, an
  asynchronous update whose deadline expired or whose caller exited before the
  completion was accepted). Adapters that support rollback can use this signal
  to undo the rejected mutation; adapters without rollback continue to treat
  unknown or already-completed tokens as idempotent no-ops.

  Return values:

    * `{:ok, state}` — cancellation was requested, and the backend may still
      emit at most one late `{:pending_reply, token, result}` (which
      `Zeroconf.Server` tracks until that late reply or `{:pending_retired, token}`
      arrives).
    * `{:retired, state}` — the backend guarantees `token` is fully retired and
      will never emit a late handle-bearing `{:pending_reply, token, result}`
      (allowing `Zeroconf.Server` to release tracking immediately).
  """
  @callback cancel_pending(token(), state()) :: {:ok, state()} | {:retired, state()}

  @doc """
  Handles an asynchronous message delivered to `Zeroconf.Server`, returning a
  list of `{:event, handle, event}`, `{:terminal_event, handle, event}`,
  `{:pending_reply, token, result}`, and/or `{:pending_retired, token}` tuples.

  When a single returned event batch contains both a handle-creating
  `{:pending_reply, token, result}` and `{:event, handle, event}` or
  `{:terminal_event, handle, event}` for that same `handle`, backends should
  emit `{:pending_reply, ...}` before the handle events.

  Returning `{:stop, reason, events, state}` flushes `events`, fails any
  remaining pending callers with `{:error, %Zeroconf.Error{reason: :disconnected}}`,
  and then stops `Zeroconf.Server` with `reason` (running `c:terminate/2` and
  allowing supervisor restart on fatal daemon disconnects).
  """
  @callback handle_info(msg :: term(), state()) ::
              {:ok, [backend_event()], state()}
              | {:stop, reason :: term(), [backend_event()], state()}

  @doc """
  Cleans up backend resources when `Zeroconf.Server` terminates.
  """
  @callback terminate(reason :: term(), state()) :: term()

  @doc """
  Optional callback instructing the platform daemon to actively revalidate a
  cached DNS record (supported on macOS `mDNSResponder`; omitted on Avahi).
  """
  @callback reconfirm_record(record :: Record.t(), state()) ::
              {:ok, state()} | {:pending, token(), state()} | {:error, Error.t(), state()}

  @optional_callbacks reconfirm_record: 2, cancel_pending: 2
end
