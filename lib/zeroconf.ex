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
      Zeroconf.Machine,
      Zeroconf.Backend,
      Zeroconf.Server
    ],
    exports: :all

  alias Zeroconf.{Backend, Error, Instance, Record, Server, Service}

  @avahi_backend :"Elixir.Zeroconf.Avahi"
  @bonjour_backend :"Elixir.Zeroconf.Bonjour"

  @type server :: GenServer.server()
  @type ref :: reference()

  @type txt_entry :: Service.txt_entry()
  @type txt :: Service.txt()

  @type rr_type :: Record.rr_type()
  @type rr_class :: Record.rr_class()
  @type family :: :any | :inet | :inet6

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
    * `:backend_opts` — keyword options forwarded to `backend.init/1`.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    if Keyword.keyword?(opts) do
      case resolve_backend(opts) do
        {:ok, backend} ->
          server_opts = Keyword.put(opts, :backend, backend)
          Server.start_link(server_opts)

        {:error, %Error{} = err} ->
          {:error, err}
      end
    else
      {:error, Error.new(:invalid_option, opts)}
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
    * `:subtypes` — list of subtype labels (default `[]`).
    * `:domain` — domain (default `"local"`).
    * `:host` — optional target hostname (default `nil`).
    * `:interface_index` — network interface index (default `0`).
    * `:auto_rename` — allow daemon conflict renaming (default `false`;
      collisions return `{:error, :collision}`).
    * `:owner` — monitored owner process (default `self()`).
  """
  @spec register_service(server(), keyword()) ::
          {:ok, ref(), Service.t()} | {:error, Backend.publish_error()}
  def register_service(server, opts) when is_list(opts) do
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

    * `:interface_index` — network interface index (default `0`).
    * `:ttl` — record TTL in seconds (default `120`).
    * `:shared` — `false` for unique record (default), `true` for shared.
    * `:owner` — monitored owner process (default `self()`).
  """
  @spec register_alias(server(), String.t(), :inet.ip_address(), keyword()) ::
          {:ok, ref()} | {:error, Backend.publish_error()}
  def register_alias(server, hostname, ip, opts \\ []) when is_list(opts) do
    Server.register_alias(server, hostname, ip, opts)
  end

  @doc """
  Publishes an arbitrary DNS resource record.

  ## Options

    * `:shared` — `false` for unique record (default), `true` for shared.
    * `:owner` — monitored owner process (default `self()`).
  """
  @spec register_record(server(), Record.t(), keyword()) ::
          {:ok, ref()} | {:error, Backend.publish_error()}
  def register_record(server, %Record{} = record, opts \\ []) when is_list(opts) do
    Server.register_record(server, record, opts)
  end

  @doc """
  Updates the `rdata` and `:ttl` of a registered record handle.

  ## Options

    * `:ttl` — updated TTL in seconds (default `120`).
  """
  @spec update_record(server(), ref(), binary(), keyword()) ::
          :ok | {:error, :not_found | Error.t()}
  def update_record(server, ref, rdata, opts \\ []) when is_list(opts) do
    Server.update_record(server, ref, rdata, opts)
  end

  # ---------------------------------------------------------------------------
  # Browsing & Watching (Continuous, Message-Based)
  # ---------------------------------------------------------------------------

  @doc """
  Starts browsing DNS-SD services of `type`.

  Delivers `{:zeroconf, ref, event}` messages to `:owner` (default `self()`).
  """
  @spec browse_services(server(), String.t(), keyword()) :: {:ok, ref()} | {:error, Error.t()}
  def browse_services(server, type, opts \\ []) when is_list(opts) do
    Server.browse_services(server, type, opts)
  end

  @doc """
  Starts browsing available DNS-SD service types.

  Delivers `{:zeroconf, ref, event}` messages to `:owner` (default `self()`).
  """
  @spec browse_service_types(server(), keyword()) :: {:ok, ref()} | {:error, Error.t()}
  def browse_service_types(server, opts \\ []) when is_list(opts) do
    Server.browse_service_types(server, opts)
  end

  @doc """
  Starts browsing advertised domains (`type: :browse | :register`).

  Delivers `{:zeroconf, ref, event}` messages to `:owner` (default `self()`).
  """
  @spec browse_domains(server(), keyword()) :: {:ok, ref()} | {:error, Error.t()}
  def browse_domains(server, opts \\ []) when is_list(opts) do
    Server.browse_domains(server, opts)
  end

  @doc """
  Starts a continuous watch for DNS resource records matching `name` and
  `rr_type`.

  Delivers `{:zeroconf, ref, event}` messages to `:owner` (default `self()`).
  """
  @spec watch_record(server(), String.t(), rr_type(), keyword()) ::
          {:ok, ref()} | {:error, Error.t()}
  def watch_record(server, name, rr_type, opts \\ []) when is_list(opts) do
    Server.watch_record(server, name, rr_type, opts)
  end

  # ---------------------------------------------------------------------------
  # Resolution & Querying (Stream-Backed)
  # ---------------------------------------------------------------------------

  @doc """
  Resolves SRV + TXT metadata for `instance` and attaches a lazy `addresses`
  stream of `:inet.ip_address()` tuples bounded by `:timeout` (default `5_000`
  ms).
  """
  @spec resolve_service(server(), Instance.t(), keyword()) ::
          {:ok, Service.t()} | {:error, Error.t()}
  def resolve_service(server, %Instance{} = instance, opts \\ []) do
    Zeroconf.Stream.resolve_service(server, instance, opts)
  end

  @doc """
  Returns a lazy, deduplicated stream of `:inet.ip_address()` tuples resolved
  for `hostname`, bounded by `:timeout` (default `5_000` ms).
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
  def resolve_address(server, ip, opts \\ []) when is_list(opts) do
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

  defp resolve_backend(opts) do
    case Keyword.get(opts, :backend) do
      nil ->
        detect_backend(:os.type())

      backend when is_atom(backend) ->
        ensure_backend_loaded(backend)

      other ->
        {:error, Error.new(:invalid_option, {:backend, other})}
    end
  end

  defp ensure_backend_loaded(backend) do
    if Code.ensure_loaded?(backend) do
      {:ok, backend}
    else
      {:error, Error.new(:backend_not_loaded, backend)}
    end
  end
end
