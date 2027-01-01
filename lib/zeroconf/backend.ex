defmodule Zeroconf.Backend do
  @moduledoc """
  Behaviour seam for platform mDNS / DNS-SD backends injected into Layer 2
  (`Zeroconf.Server`).

  `Zeroconf.Server` owns process monitoring, unified handle `ref` mapping,
  cancellation idempotency, and `{:zeroconf, ref, event}` delivery, so backend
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

  @typedoc "Opaque backend-specific resource handle mapped 1-to-1 with a public `reference()`."
  @type handle :: term()

  @typedoc "Error returned by publishing callbacks; `:collision` indicates a name/record conflict."
  @type publish_error :: :collision | Error.t()

  @typedoc "Event payloads routed to the owning process as `{:zeroconf, ref, event}`."
  @type event ::
          {:service_added, Instance.t()}
          | {:service_removed, Instance.t()}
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

  @typedoc "Handle-tagged event emitted by `c:handle_info/2`."
  @type backend_event :: {:event, handle(), event()}

  @doc """
  Initialises backend state with `opts` passed via `:backend_opts`.
  """
  @callback init(opts :: keyword()) :: {:ok, state()} | {:error, Error.t()}

  @doc """
  Registers a DNS-SD service (PTR + SRV + TXT + optional subtypes).

  `opts` is normalised by `Zeroconf.Server` and includes `:name`, `:type`,
  `:port`, `:txt`, `:subtypes`, `:domain`, `:host`, `:interface_index`, and
  `:auto_rename`.
  """
  @callback register_service(opts :: keyword(), state()) ::
              {:ok, handle(), Service.t(), state()} | {:error, publish_error(), state()}

  @doc """
  Updates the TXT record of a previously registered service handle in place.
  """
  @callback update_service_txt(handle(), txt :: Service.txt(), state()) ::
              {:ok, state()} | {:error, Error.t(), state()}

  @doc """
  Publishes an additional `.local` `A` or `AAAA` host alias for an explicit IP.

  `opts` is normalised by `Zeroconf.Server` and includes `:interface_index`,
  `:ttl`, and `:shared`.
  """
  @callback register_alias(
              hostname :: String.t(),
              ip :: :inet.ip_address(),
              opts :: keyword(),
              state()
            ) :: {:ok, handle(), state()} | {:error, publish_error(), state()}

  @doc """
  Publishes an arbitrary DNS resource record.

  `opts` is normalised by `Zeroconf.Server` and includes `:shared`.
  """
  @callback register_record(record :: Record.t(), opts :: keyword(), state()) ::
              {:ok, handle(), state()} | {:error, publish_error(), state()}

  @doc """
  Updates the `rdata` and `:ttl` of a previously registered record handle.
  """
  @callback update_record(handle(), rdata :: binary(), opts :: keyword(), state()) ::
              {:ok, state()} | {:error, Error.t(), state()}

  @doc """
  Starts browsing DNS-SD services of `type` (for example `"_http._tcp"`).

  `opts` is normalised by `Zeroconf.Server` and includes `:domain` and
  `:interface_index`.
  """
  @callback browse_services(type :: String.t(), opts :: keyword(), state()) ::
              {:ok, handle(), state()} | {:error, Error.t(), state()}

  @doc """
  Starts browsing available DNS-SD service types.

  `opts` is normalised by `Zeroconf.Server` and includes `:domain` and
  `:interface_index`.
  """
  @callback browse_service_types(opts :: keyword(), state()) ::
              {:ok, handle(), state()} | {:error, Error.t(), state()}

  @doc """
  Starts browsing advertised domains (`type: :browse | :register`).

  `opts` is normalised by `Zeroconf.Server` and includes `:type` and
  `:interface_index`.
  """
  @callback browse_domains(opts :: keyword(), state()) ::
              {:ok, handle(), state()} | {:error, Error.t(), state()}

  @doc """
  Starts a continuous watch for DNS records matching `name` and `rr_type`.

  `opts` is normalised by `Zeroconf.Server` and includes `:class` and
  `:interface_index`.
  """
  @callback watch_record(
              name :: String.t(),
              rr_type :: Record.rr_type(),
              opts :: keyword(),
              state()
            ) :: {:ok, handle(), state()} | {:error, Error.t(), state()}

  @doc """
  Resolves SRV + TXT metadata for a discovered `%Zeroconf.Instance{}`.

  `opts` is normalised by `Zeroconf.Server` and includes `:timeout` and
  `:family`. `Zeroconf.Stream.resolve_service/3` attaches the lazy `addresses`
  stream on top of the returned `%Zeroconf.Service{}`.
  """
  @callback resolve_service_meta(instance :: Instance.t(), opts :: keyword(), state()) ::
              {:ok, Service.t(), state()} | {:error, Error.t(), state()}

  @doc """
  Starts watching resolved `:inet.ip_address()` tuples for `hostname`.

  Emits `{:address_added, ip, interface_index}` (and optionally
  `{:address_removed, ip, interface_index}`, `:all_for_now`, `:done`, or
  `{:error, %Zeroconf.Error{}}`) via `c:handle_info/2`.
  """
  @callback watch_host(hostname :: String.t(), opts :: keyword(), state()) ::
              {:ok, handle(), state()} | {:error, Error.t(), state()}

  @doc """
  Performs a reverse lookup (`ip` → hostname).

  `opts` is normalised by `Zeroconf.Server` and includes `:timeout` and
  `:interface_index`.
  """
  @callback resolve_address(ip :: :inet.ip_address(), opts :: keyword(), state()) ::
              {:ok, String.t(), state()} | {:error, Error.t(), state()}

  @doc """
  Cancels a previously created backend handle.

  `Zeroconf.Server` guarantees `cancel/2` is invoked at most once per handle.
  """
  @callback cancel(handle(), state()) :: {:ok, state()}

  @doc """
  Handles an asynchronous message delivered to `Zeroconf.Server`, returning a
  list of `{:event, handle, event}` tuples to route to active handle owners.

  Returning `{:stop, reason, events, state}` flushes `events` to active owners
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
              {:ok, state()} | {:error, Error.t(), state()}

  @optional_callbacks reconfirm_record: 2
end
