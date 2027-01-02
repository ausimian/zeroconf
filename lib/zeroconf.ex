defmodule Zeroconf do
  @moduledoc """
  Core Elixir/OTP mDNS / DNS-SD library defining the public API, data structs,
  pure RFC 6763 TXT and DNS label codecs, `Zeroconf.Backend` behaviour, and
  process-linked ownership supervision.

  ## Supervision

  Consumers supervise `Zeroconf` explicitly in their own supervision tree and
  pass the server handle (`GenServer.server()`) as the first argument to every
  API function:

      children = [
        {Zeroconf, name: MyApp.Zeroconf}
      ]

  When `:backend` is omitted, `Zeroconf` auto-detects the platform backend at
  runtime via `Code.ensure_loaded?/1` (`Zeroconf.Avahi` on Linux,
  `Zeroconf.Bonjour` on macOS).
  """

  use Zeroconf.Boundary,
    deps: [
      Zeroconf.Error,
      Zeroconf.Instance,
      Zeroconf.Service,
      Zeroconf.Record,
      Zeroconf.Codec,
      Zeroconf.Options,
      Zeroconf.Machine,
      Zeroconf.Backend,
      Zeroconf.Server
    ],
    exports: :all

  alias Zeroconf.{Backend, Error, Instance, Options, Record, Server, Service}

  @avahi_backend :"Elixir.Zeroconf.Avahi"
  @bonjour_backend :"Elixir.Zeroconf.Bonjour"

  @type server :: GenServer.server()
  @type ref :: reference()

  @type txt_entry :: Service.txt_entry()
  @type txt :: Service.txt()

  @type rr_type :: Record.rr_type()
  @type rr_class :: Record.rr_class()
  @type family :: :any | :inet | :inet6
  @type address :: Service.address()

  @typedoc """
  Public registration event payloads delivered as `{ref, event}` messages to
  the monitored `:owner` process of an established registration handle returned
  by `register_service/2`, `register_alias/4`, or `register_record/3`.

    * `{:service_renamed, %Zeroconf.Service{}}` — emitted when an established
      service registered with `auto_rename: true` is renamed after a late mDNS
      conflict. The struct carries the updated effective `name` while the
      original `ref` stays active and usable for `update_service_txt/3`,
      further late renames, and `cancel/2`.
    * `{:error, %Zeroconf.Error{}}` — emitted on asynchronous registration
      errors. A late post-establishment conflict with `auto_rename: false`
      delivers `{ref, {:error, %Zeroconf.Error{reason: :collision}}}` once and
      retires the handle (subsequent `update_service_txt/3` and `cancel/2`
      return `{:error, :not_found}`).
  """
  @type registration_event ::
          {:service_renamed, Service.t()}
          | {:error, Error.t()}

  @typedoc """
  Public continuous discovery event payloads delivered by `browse_services/3`,
  `browse_service_types/2`, `browse_domains/2`, and `watch_record/4`.

  In lazy stream mode, events are yielded directly without `:timeout` (finite
  expiry terminates the stream normally) and `{:error, %Zeroconf.Error{}}`
  raises. In `into: pid` message mode, events are delivered to `pid` as
  `{ref, event}`, including `{ref, :timeout}` when a finite `:timeout` expires
  and `{ref, {:error, %Zeroconf.Error{}}}` on runtime errors. Internal daemon
  batch markers (`:all_for_now` and `:done`) are never delivered to callers.
  """
  @type discovery_event ::
          {:service_added, Instance.t()}
          | {:service_removed, Instance.t()}
          | {:service_type_added, String.t(), String.t(), non_neg_integer()}
          | {:service_type_removed, String.t(), String.t(), non_neg_integer()}
          | {:domain_added, String.t(), non_neg_integer()}
          | {:domain_removed, String.t(), non_neg_integer()}
          | {:record_added, Record.t()}
          | {:record_removed, Record.t()}
          | :timeout
          | {:error, Error.t()}

  # ---------------------------------------------------------------------------
  # Lifecycle
  # ---------------------------------------------------------------------------

  @doc """
  Returns a `Supervisor` child specification for `Zeroconf`.
  """
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) when is_list(opts) do
    %{
      id: Keyword.get(opts, :name, __MODULE__),
      start: {__MODULE__, :start_link, [opts]},
      type: :worker,
      restart: :permanent,
      shutdown: 5_000
    }
  end

  @doc """
  Starts a `Zeroconf` server process linked to the caller.

  ## Options

    * `:name` — optional registered `GenServer` name.
    * `:backend` — optional module implementing `Zeroconf.Backend`
      (auto-detected from `:os.type()` when omitted).
    * `:backend_opts` — keyword options forwarded verbatim to `backend.init/1`.

  Unknown or duplicate top-level option keys fail with
  `{:error, %Zeroconf.Error{reason: :invalid_option}}`.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    with {:ok, %{name: name, backend: maybe_backend, backend_opts: backend_opts}} <-
           Options.parse_start_link_opts(opts, false),
         {:ok, backend} <- resolve_backend(maybe_backend) do
      server_opts =
        case name do
          nil -> [backend: backend, backend_opts: backend_opts]
          _ -> [name: name, backend: backend, backend_opts: backend_opts]
        end

      Server.start_link(server_opts)
    end
  end

  @doc """
  Cancels any registration, browser, or watcher handle created on `server`.

  Returns `:ok` on the first cancellation and `{:error, :not_found}` if `ref`
  is unknown, has already been cancelled, or was retired after a terminal
  backend event.
  """
  @spec cancel(server(), ref()) :: :ok | {:error, :not_found}
  def cancel(server, ref) do
    Server.cancel(server, ref)
  end

  # ---------------------------------------------------------------------------
  # Publishing
  # ---------------------------------------------------------------------------

  @doc """
  Registers a DNS-SD service (PTR + SRV + TXT + optional subtypes).

  ## Options

    * `:name` (required) — service instance name.
    * `:type` (required) — service type (for example `"_http._tcp"`).
    * `:port` (required) — TCP/UDP port (`0..65535`).
    * `:txt` — RFC 6763 TXT entry list (default `[]`).
    * `:subtypes` — list of portable single DNS-SD subtype labels starting with
      `"_"` (`3..63` bytes each; default `[]`).
    * `:domain` — domain (default `"local"`).
    * `:host` — optional target hostname (default `nil`).
    * `:interface_index` — network interface index (default `0`).
    * `:auto_rename` — allow daemon conflict renaming (default `false`).
    * `:owner` — monitored owner process (default `self()`).

  ## Conflict and rename semantics

    * With `auto_rename: false` (default): an initial conflict returns
      `{:error, :collision}`. If a late mDNS conflict occurs after registration
      has already been established, the backend retires the registration and
      delivers `{ref, {:error, %Zeroconf.Error{reason: :collision}}}` once to
      `:owner`, after which `update_service_txt/3` and `cancel/2` return
      `{:error, :not_found}`.
    * With `auto_rename: true`: an initial conflict during registration renames
      transparently and returns `{:ok, ref, %Zeroconf.Service{name: new_name, ...}}`.
      If a late mDNS conflict renames the service after establishment, `:owner`
      receives `{ref, {:service_renamed, %Zeroconf.Service{}}}` carrying the
      updated `%Zeroconf.Service{}` with the new effective `name`, while the
      original `ref` stays active and usable for `update_service_txt/3`,
      further late renames, and `cancel/2`.
  """
  @spec register_service(server(), keyword()) ::
          {:ok, ref(), Service.t()} | {:error, Backend.publish_error()}
  def register_service(server, opts) do
    Server.register_service(server, opts)
  end

  @doc """
  Updates the TXT record of an existing registered service handle in place.
  """
  @spec update_service_txt(server(), ref(), txt()) :: :ok | {:error, :not_found | Error.t()}
  def update_service_txt(server, ref, txt) do
    Server.update_service_txt(server, ref, txt)
  end

  @doc """
  Publishes an additional `.local` `A` or `AAAA` host alias for an explicit IP.

  ## Options

    * `:interface_index` — network interface index (`0..0xFFFF_FFFF`, default `0`).
    * `:ttl` — positive record TTL in seconds (`1..0xFFFF_FFFF`, default `120`).
    * `:shared` — `false` for unique record (default), `true` for shared.
    * `:owner` — monitored owner process (default `self()`).
  """
  @spec register_alias(server(), String.t(), :inet.ip_address(), keyword()) ::
          {:ok, ref()} | {:error, Backend.publish_error()}
  def register_alias(server, hostname, ip, opts \\ []) do
    Server.register_alias(server, hostname, ip, opts)
  end

  @doc """
  Publishes an arbitrary DNS resource record.

  `record.ttl` must be a positive integer in `1..0xFFFF_FFFF`.

  ## Options

    * `:shared` — `false` for unique record (default), `true` for shared.
    * `:owner` — monitored owner process (default `self()`).
  """
  @spec register_record(server(), Record.t(), keyword()) ::
          {:ok, ref()} | {:error, Backend.publish_error()}
  def register_record(server, %Record{} = record, opts \\ []) do
    Server.register_record(server, record, opts)
  end

  @doc """
  Updates the `rdata` and `:ttl` of a registered record handle.

  ## Options

    * `:ttl` — updated positive TTL in seconds (`1..0xFFFF_FFFF`, default `120`).
  """
  @spec update_record(server(), ref(), binary(), keyword()) ::
          :ok | {:error, :not_found | Error.t()}
  def update_record(server, ref, rdata, opts \\ []) do
    Server.update_record(server, ref, rdata, opts)
  end

  # ---------------------------------------------------------------------------
  # Browsing & Watching (Lazy Streams by Default; Message Opt-In via `into: pid`)
  # ---------------------------------------------------------------------------

  @doc """
  Browses DNS-SD services of base service `type` (for example `"_http._tcp"`).

  Pass the base service type as `type` and use the portable `:subtype` option
  to filter by DNS-SD subtype (instead of platform-specific Avahi
  `"_admin._sub._http._tcp"` or Bonjour `"_http._tcp,_admin"` syntax). Emitted
  `%Zeroconf.Instance{}` structs always carry the base service `type` so they
  can be passed directly to `resolve_service/3`.

  By default (when `:into` is omitted), returns a lazy `Enumerable.t()` stream
  of event payloads (`{:service_added, %Zeroconf.Instance{}}`,
  `{:service_removed, %Zeroconf.Instance{}}`). Internal daemon batch markers
  (`:all_for_now`, `:done`) are excluded and never end the watch. Options are
  validated eagerly up front (raising `%Zeroconf.Error{reason: :invalid_option}`
  on invalid, unknown, or duplicate options), and no subscription is opened on
  `server` until enumeration begins. Re-enumerating opens a fresh independent
  subscription. With a finite `:timeout`, one monotonic deadline starts when
  enumeration begins, covers both watch setup and consumption (never reset by
  arriving events), ends the stream normally without yielding `:timeout` or
  raising on expiry, and cancels the backend watch promptly even if the consumer
  is paused (`timeout: 0` yields `[]` without opening a watch). Streams clean up
  promptly on early halt (such as `Enum.take/2`), consumer exception, or
  enumerator exit, and raise `%Zeroconf.Error{}` on startup failure (other than
  finite `:timeout` expiry), runtime `{:error, error}` events, or server
  disconnect.

  When `into: pid` is provided, immediately opens a subscription on `server`
  owned by `pid` and returns `{:ok, ref}` or `{:error, %Zeroconf.Error{}}`
  (including `{:error, %Zeroconf.Error{reason: :invalid_option}}` if `:into` is
  not a `pid()` or another option is invalid). With a finite `:timeout`, one
  monotonic deadline starts at the call and covers both setup and active
  subscription lifetime (never reset by arriving events): if setup fails or
  expires before a handle is established (including `timeout: 0`), returns
  `{:error, %Zeroconf.Error{}}` without returning a ref or sending
  `{ref, :timeout}`; once `{:ok, ref}` is returned, expiry cancels the backend
  watch and delivers `{ref, :timeout}` once to `pid` (after which
  `Zeroconf.cancel/2` returns `{:error, :not_found}`). Events are delivered to
  `pid` as `{ref, event}` messages (`{:service_added, instance}`,
  `{:service_removed, instance}`, `:timeout`, `{:error, error}`) until
  `Zeroconf.cancel/2` is called, the deadline expires, a terminal error occurs,
  or `pid` exits.

  ## Options

    * `:domain` — domain to browse (default `"local"`).
    * `:interface_index` — network interface index (`0` for all interfaces),
      default `0`.
    * `:subtype` — optional portable single DNS-SD subtype label starting with
      `"_"` (for example `"_admin"`), `3..63` bytes with no `.`, `,`, `\\`,
      whitespace, or ASCII control bytes.
    * `:timeout` — absolute deadline in milliseconds (`0..0xFFFF_FFFF`) or
      `:infinity` (default `:infinity`).
    * `:into` — optional recipient `pid()` opting into immediate `{ref, event}`
      message delivery instead of a lazy stream. `:owner` is not accepted; use
      `:into` instead.

  ## Examples

      Zeroconf.browse_services(zc, "_http._tcp", timeout: 3_000)
      |> Enum.to_list()

      Zeroconf.browse_services(zc, "_http._tcp", subtype: "_admin", timeout: 3_000)
      |> Enum.to_list()

      {:ok, ref} =
        Zeroconf.browse_services(zc, "_http._tcp",
          subtype: "_admin",
          into: self(),
          timeout: 3_000
        )

      :ok = Zeroconf.cancel(zc, ref)
  """
  @spec browse_services(server(), String.t(), keyword()) ::
          Enumerable.t() | {:ok, ref()} | {:error, Error.t()}
  def browse_services(server, type, opts \\ []) do
    case Options.parse_public_browse_services_opts(opts) do
      {:stream, result} -> browse_services_stream(server, type, result)
      {:into, result} -> browse_services_into(server, type, result)
    end
  end

  defp browse_services_stream(server, type, result) do
    with :ok <- Options.validate_browse_service_type(type),
         {:ok, parsed_opts} <- result,
         :ok <- Options.validate_browse_service_subtype_pair(type, parsed_opts) do
      Zeroconf.Stream.browse_services(server, type, parsed_opts)
    else
      {:error, %Error{} = err} -> raise err
    end
  end

  defp browse_services_into(server, type, result) do
    with :ok <- Options.validate_browse_service_type(type),
         {:ok, pid, parsed_opts} <- result,
         :ok <- Options.validate_browse_service_subtype_pair(type, parsed_opts) do
      subscribe_into(fn ->
        Server.browse_services(server, type, Keyword.put(parsed_opts, :owner, pid))
      end)
    end
  end

  @doc """
  Browses available DNS-SD service types.

  By default (when `:into` is omitted), returns a lazy `Enumerable.t()` stream
  of event payloads (`{:service_type_added, type, domain, interface_index}`,
  `{:service_type_removed, type, domain, interface_index}`). Internal daemon
  batch markers (`:all_for_now`, `:done`) are excluded and never end the watch.
  Options are validated eagerly up front (raising
  `%Zeroconf.Error{reason: :invalid_option}` on invalid options), finite
  `:timeout` ends the stream normally on expiry (`timeout: 0` yields `[]`
  without opening a watch), and other startup or runtime operational failures
  raise `%Zeroconf.Error{}`.

  When `into: pid` is provided, immediately subscribes on `server` with `pid`
  as the monitored owner and returns `{:ok, ref}` or
  `{:error, %Zeroconf.Error{}}`, delivering `{ref, event}` messages (including
  `{ref, :timeout}` once on finite expiry after `{:ok, ref}` is returned) to
  `pid`.

  ## Options

    * `:domain` — domain to browse (default `"local"`).
    * `:interface_index` — network interface index (`0` for all interfaces),
      default `0`.
    * `:timeout` — absolute deadline in milliseconds (`0..0xFFFF_FFFF`) or
      `:infinity` (default `:infinity`).
    * `:into` — optional recipient `pid()` opting into immediate `{ref, event}`
      message delivery instead of a lazy stream. `:owner` is not accepted; use
      `:into` instead.
  """
  @spec browse_service_types(server(), keyword()) ::
          Enumerable.t() | {:ok, ref()} | {:error, Error.t()}
  def browse_service_types(server, opts \\ []) do
    case Options.parse_public_browse_service_types_opts(opts) do
      {:stream, {:ok, parsed_opts}} ->
        Zeroconf.Stream.browse_service_types(server, parsed_opts)

      {:stream, {:error, %Error{} = err}} ->
        raise err

      {:into, {:ok, pid, parsed_opts}} ->
        subscribe_into(fn ->
          Server.browse_service_types(server, Keyword.put(parsed_opts, :owner, pid))
        end)

      {:into, {:error, %Error{} = err}} ->
        {:error, err}
    end
  end

  @doc """
  Browses advertised domains (`type: :browse | :register`).

  By default (when `:into` is omitted), returns a lazy `Enumerable.t()` stream
  of event payloads (`{:domain_added, domain, interface_index}`,
  `{:domain_removed, domain, interface_index}`). Internal daemon batch markers
  (`:all_for_now`, `:done`) are excluded and never end the watch. Options are
  validated eagerly up front (raising
  `%Zeroconf.Error{reason: :invalid_option}` on invalid options), finite
  `:timeout` ends the stream normally on expiry (`timeout: 0` yields `[]`
  without opening a watch), and other startup or runtime operational failures
  raise `%Zeroconf.Error{}`.

  When `into: pid` is provided, immediately subscribes on `server` with `pid`
  as the monitored owner and returns `{:ok, ref}` or
  `{:error, %Zeroconf.Error{}}`, delivering `{ref, event}` messages (including
  `{ref, :timeout}` once on finite expiry after `{:ok, ref}` is returned) to
  `pid`.

  ## Options

    * `:type` — `:browse` (default) or `:register`.
    * `:interface_index` — network interface index (`0` for all interfaces),
      default `0`.
    * `:timeout` — absolute deadline in milliseconds (`0..0xFFFF_FFFF`) or
      `:infinity` (default `:infinity`).
    * `:into` — optional recipient `pid()` opting into immediate `{ref, event}`
      message delivery instead of a lazy stream. `:owner` is not accepted; use
      `:into` instead.
  """
  @spec browse_domains(server(), keyword()) ::
          Enumerable.t() | {:ok, ref()} | {:error, Error.t()}
  def browse_domains(server, opts \\ []) do
    case Options.parse_public_browse_domains_opts(opts) do
      {:stream, {:ok, parsed_opts}} ->
        Zeroconf.Stream.browse_domains(server, parsed_opts)

      {:stream, {:error, %Error{} = err}} ->
        raise err

      {:into, {:ok, pid, parsed_opts}} ->
        subscribe_into(fn ->
          Server.browse_domains(server, Keyword.put(parsed_opts, :owner, pid))
        end)

      {:into, {:error, %Error{} = err}} ->
        {:error, err}
    end
  end

  @doc """
  Continuously watches DNS resource records matching `name` and `rr_type`.

  By default (when `:into` is omitted), returns a lazy `Enumerable.t()` stream
  of event payloads (`{:record_added, %Zeroconf.Record{}}`,
  `{:record_removed, %Zeroconf.Record{}}`). Internal daemon batch markers
  (`:all_for_now`, `:done`) are excluded and never end the watch. Options are
  validated eagerly up front (raising
  `%Zeroconf.Error{reason: :invalid_option}` on invalid options), finite
  `:timeout` ends the stream normally on expiry (`timeout: 0` yields `[]`
  without opening a watch), and other startup or runtime operational failures
  raise `%Zeroconf.Error{}`.

  When `into: pid` is provided, immediately subscribes on `server` with `pid`
  as the monitored owner and returns `{:ok, ref}` or
  `{:error, %Zeroconf.Error{}}`, delivering `{ref, event}` messages (including
  `{ref, :timeout}` once on finite expiry after `{:ok, ref}` is returned) to
  `pid`.

  ## Options

    * `:class` — DNS record class, default `:in`.
    * `:interface_index` — network interface index (`0` for all interfaces),
      default `0`.
    * `:timeout` — absolute deadline in milliseconds (`0..0xFFFF_FFFF`) or
      `:infinity` (default `:infinity`).
    * `:into` — optional recipient `pid()` opting into immediate `{ref, event}`
      message delivery instead of a lazy stream. `:owner` is not accepted; use
      `:into` instead.
  """
  @spec watch_record(server(), String.t(), rr_type(), keyword()) ::
          Enumerable.t() | {:ok, ref()} | {:error, Error.t()}
  def watch_record(server, name, rr_type, opts \\ []) do
    case Options.parse_public_watch_record_opts(opts) do
      {:stream, result} -> watch_record_stream(server, name, rr_type, result)
      {:into, result} -> watch_record_into(server, name, rr_type, result)
    end
  end

  defp watch_record_stream(server, name, rr_type, result) do
    with :ok <- Options.validate_non_empty_binary(name, :name),
         :ok <- Options.validate_rr_type(rr_type),
         {:ok, parsed_opts} <- result do
      Zeroconf.Stream.watch_record(server, name, rr_type, parsed_opts)
    else
      {:error, %Error{} = err} -> raise err
    end
  end

  defp watch_record_into(server, name, rr_type, result) do
    with :ok <- Options.validate_non_empty_binary(name, :name),
         :ok <- Options.validate_rr_type(rr_type),
         {:ok, pid, parsed_opts} <- result do
      subscribe_into(fn ->
        Server.watch_record(server, name, rr_type, Keyword.put(parsed_opts, :owner, pid))
      end)
    end
  end

  # ---------------------------------------------------------------------------
  # Resolution & Querying (Stream-Backed)
  # ---------------------------------------------------------------------------

  @doc """
  Resolves SRV + TXT metadata for `instance` and attaches a lazy `addresses`
  stream bounded by `:timeout` (default `5_000` ms).

  By default (`scoped: false`), `service.addresses` yields bare
  `:inet.ip_address()` tuples deduplicated by IP. Pass `scoped: true` to yield
  `{ip, interface_index}` tuples deduplicated by `{ip, interface_index}` so
  link-local IPv6 addresses reported on multiple interfaces retain their scope
  ID.

  ## Options

    * `:timeout` — deadline in milliseconds (or `:infinity`), default `5_000`.
    * `:family` — `:any` (default), `:inet`, or `:inet6`.
    * `:scoped` — boolean; when `true`, yields `{ip, interface_index}` tuples
      deduplicated by `{ip, interface_index}` instead of bare IP tuples
      (default `false`).

  ## Example (link-local IPv6 with `:socket`)

      {:ok, service} = Zeroconf.resolve_service(zc, instance, family: :inet6, scoped: true)
      [{ip, if_idx}] = Enum.take(service.addresses, 1)

      {:ok, sock} = :socket.open(:inet6, :stream, :tcp)
      :ok = :socket.connect(sock, %{family: :inet6, addr: ip, port: service.port, scope_id: if_idx})

  When using APIs that accept a zone-qualified string (such as `"fe80::1%en0"`),
  map `if_idx` to the interface name via `:net.if_index2name/1`.
  """
  @spec resolve_service(server(), Instance.t(), keyword()) ::
          {:ok, Service.t()} | {:error, Error.t()}
  def resolve_service(server, %Instance{} = instance, opts \\ []) do
    Zeroconf.Stream.resolve_service(server, instance, opts)
  end

  @doc """
  Returns a lazy, deduplicated stream of address results resolved for `hostname`,
  bounded by `:timeout` (default `5_000` ms).

  By default (`scoped: false`), yields bare `:inet.ip_address()` tuples
  deduplicated by IP. Pass `scoped: true` to yield `{ip, interface_index}`
  tuples deduplicated by `{ip, interface_index}`, preserving the interface
  scope ID needed for link-local IPv6 connections.

  ## Options

    * `:timeout` — deadline in milliseconds (or `:infinity`), default `5_000`.
    * `:family` — `:any` (default), `:inet`, or `:inet6`.
    * `:interface_index` — network interface index (`0` for all interfaces),
      default `0`.
    * `:scoped` — boolean; when `true`, yields `{ip, interface_index}` tuples
      deduplicated by `{ip, interface_index}` instead of bare IP tuples
      (default `false`).

  ## Example (link-local IPv6 with `:socket`)

      [{ip, if_idx}] =
        Zeroconf.resolve_host(zc, "printer.local", family: :inet6, scoped: true)
        |> Enum.take(1)

      {:ok, sock} = :socket.open(:inet6, :stream, :tcp)
      :ok = :socket.connect(sock, %{family: :inet6, addr: ip, port: port, scope_id: if_idx})
  """
  @spec resolve_host(server(), String.t(), keyword()) :: Enumerable.t()
  def resolve_host(server, hostname, opts \\ []) do
    Zeroconf.Stream.resolve_host(server, hostname, opts)
  end

  @doc """
  Returns a lazy, deduplicated stream of `%Zeroconf.Record{}` structs matching
  `name` and `rr_type`, bounded by `:timeout` (default `5_000` ms).
  """
  @spec query_record(server(), String.t(), rr_type(), keyword()) :: Enumerable.t()
  def query_record(server, name, rr_type, opts \\ []) do
    Zeroconf.Stream.query_record(server, name, rr_type, opts)
  end

  @doc """
  Performs a reverse lookup (`ip` → hostname).
  """
  @spec resolve_address(server(), :inet.ip_address(), keyword()) ::
          {:ok, String.t()} | {:error, Error.t()}
  def resolve_address(server, ip, opts \\ []) do
    Server.resolve_address(server, ip, opts)
  end

  # ---------------------------------------------------------------------------
  # Optional Platform-Specific Operations
  # ---------------------------------------------------------------------------

  @doc """
  Forces active cache revalidation for `record` when supported by the backend.

  Returns `{:error, %Zeroconf.Error{reason: :unsupported}}` when the backend
  does not implement `c:Zeroconf.Backend.reconfirm_record/2`.
  """
  @spec reconfirm_record(server(), Record.t()) :: :ok | {:error, Error.t()}
  def reconfirm_record(server, %Record{} = record) do
    Server.reconfirm_record(server, record)
  end

  # ---------------------------------------------------------------------------
  # Runtime OS Backend Detection
  # ---------------------------------------------------------------------------

  @doc false
  @spec detect_backend({atom(), atom()}) :: {:ok, module()} | {:error, Error.t()}
  def detect_backend({:unix, :linux}), do: ensure_backend_loaded(@avahi_backend)
  def detect_backend({:unix, :darwin}), do: ensure_backend_loaded(@bonjour_backend)
  def detect_backend(os_type), do: {:error, Error.new(:unsupported, {:os_type, os_type})}

  defp subscribe_into(subscribe_fun) do
    case subscribe_fun.() do
      {:ok, ref} -> {:ok, ref}
      {:error, %Error{} = err} -> {:error, err}
      {:error, reason} -> {:error, Error.new(:daemon_error, reason)}
    end
  catch
    :exit, reason ->
      {:error, Error.new(:disconnected, reason)}
  end

  defp resolve_backend(nil), do: detect_backend(:os.type())
  defp resolve_backend(backend) when is_atom(backend), do: ensure_backend_loaded(backend)

  defp ensure_backend_loaded(backend) do
    if Code.ensure_loaded?(backend) do
      {:ok, backend}
    else
      {:error, Error.new(:backend_not_loaded, backend)}
    end
  end
end
