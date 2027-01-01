defmodule Zeroconf.Contract.Fixture do
  @moduledoc """
  Behaviour implemented by each `Zeroconf.Backend` test adapter to execute the
  shared deterministic public API contract suite (`Zeroconf.Contract.FakeSuite`).

  A fixture starts `Zeroconf` backed by its fake transport/daemon (for example
  `FakeDBus` for Avahi or `FakeTransport` + fake responder for Bonjour),
  exposes fault-injection hooks so the shared suite can drive identical
  scenarios through both backends, and reports active backend/daemon handle
  counts for leak assertions.
  """

  alias Zeroconf.{Instance, Record}

  @type ctx :: %{required(:zc) => pid(), optional(atom()) => term()}

  @type capabilities :: %{
          optional(:reconfirm_record) => boolean(),
          optional(:supervision_restart) => boolean(),
          optional(:stall_registration) => boolean(),
          optional(:stall_resolve_address) => boolean()
        }

  @type resource_counts :: %{
          required(:daemon_handles) => non_neg_integer(),
          required(:backend_handles) => non_neg_integer()
        }

  @type resolve_service_response ::
          {:ok,
           %{
             required(:host) => String.t(),
             required(:port) => non_neg_integer(),
             required(:txt) => Zeroconf.txt(),
             optional(:interface_index) => non_neg_integer()
           }}
          | {:error, atom()}
          | :stall

  @type resolve_host_event ::
          {:address_added, :inet.ip_address(), non_neg_integer()}
          | {:address_removed, :inet.ip_address(), non_neg_integer()}
          | {:error, atom()}

  @type query_record_event ::
          {:record_added, Record.t()}
          | {:record_removed, Record.t()}
          | {:error, atom()}

  @type resolve_address_response :: {:ok, String.t()} | {:error, atom()} | :stall

  @type discovery_event ::
          {:service_added, Instance.t()}
          | {:service_removed, Instance.t()}
          | {:service_type_added, String.t(), String.t(), non_neg_integer()}
          | {:service_type_removed, String.t(), String.t(), non_neg_integer()}
          | {:domain_added, String.t(), non_neg_integer()}
          | {:domain_removed, String.t(), non_neg_integer()}
          | {:record_added, Record.t()}
          | {:record_removed, Record.t()}
          | :all_for_now

  @doc """
  Returns backend capability flags and documented platform exceptions.
  """
  @callback capabilities() :: capabilities()

  @doc """
  Starts a `Zeroconf` server backed by a controllable fake transport/daemon.

  Supported `opts`:
    * `:supervised` — when `true`, starts `Zeroconf` under a `Supervisor` and
      includes `:supervisor` in `ctx`.
    * `:auto_establish` — when `false`, registrations stall without daemon
      establishment until timeout (default `true`).
    * `:register_timeout` — override registration timeout in ms.
    * `:call_timeout` — override backend call timeout in ms.
  """
  @callback start_server(opts :: keyword()) :: {:ok, ctx()}

  @doc """
  Stops the `Zeroconf` server, optional supervisor, and fake transport/daemon.
  """
  @callback stop_server(ctx()) :: :ok

  @doc """
  Returns active resource counts in both the backend adapter and the fake
  daemon/transport for leak verification.
  """
  @callback resource_counts(ctx()) :: resource_counts()

  @doc """
  Captures an opaque handle token for an active public `ref` so late replies
  can be injected after `Zeroconf.cancel/2`.
  """
  @callback capture_handle(ctx(), ref :: reference()) :: term()

  @doc """
  Scripts the next service registration for `name` to collide on the daemon side.
  """
  @callback script_service_collision(ctx(), name :: String.t()) :: :ok

  @doc """
  Scripts the next host alias or raw record registration for `name` to collide.
  """
  @callback script_record_collision(ctx(), name :: String.t()) :: :ok

  @doc """
  Scripts the next `resolve_service_meta` lookup response for `instance`.
  """
  @callback script_resolve_service(ctx(), Instance.t(), resolve_service_response()) :: :ok

  @doc """
  Scripts the next `watch_host` / `resolve_host` lookup response for `hostname`.
  """
  @callback script_resolve_host(ctx(), hostname :: String.t(), [resolve_host_event()] | :stall) ::
              :ok

  @doc """
  Scripts the next `query_record` lookup response for `{name, rr_type}`.
  """
  @callback script_query_record(
              ctx(),
              name :: String.t(),
              rr_type :: Zeroconf.rr_type(),
              [query_record_event()] | :stall
            ) :: :ok

  @doc """
  Scripts the next `resolve_address` reverse lookup response for `ip`.
  """
  @callback script_resolve_address(ctx(), :inet.ip_address(), resolve_address_response()) :: :ok

  @doc """
  Emits a discovery event on an active handle `ref` or previously captured token.
  """
  @callback emit_event(ctx(), ref_or_token :: reference() | term(), discovery_event()) :: :ok

  @doc """
  Injects a terminal post-establishment error on an active handle `ref`.
  """
  @callback inject_handle_error(ctx(), ref :: reference(), reason :: :daemon_error | :collision) ::
              :ok

  @doc """
  Simulates a fatal daemon/transport disconnect.
  """
  @callback disconnect(ctx(), reason :: term()) :: :ok
end

defmodule Zeroconf.Contract.LiveFixture do
  @moduledoc """
  Behaviour implemented by each `Zeroconf.Backend` to execute the shared
  live-daemon integration contract suite (`Zeroconf.Contract.LiveSuite`)
  against `avahi-daemon` (Linux) or `mDNSResponder` (macOS).
  """

  @type exception_map :: %{optional(atom()) => String.t()}

  @type capabilities :: %{
          optional(:reconfirm_record) => boolean(),
          optional(:exact_txt_order) => boolean(),
          optional(:browse_domains_emits_local) => boolean(),
          optional(:browse_domains_emits_all_for_now) => boolean(),
          optional(:strip_avahi_cookie_txt) => boolean()
        }

  @doc "Backend module under test (for example `Zeroconf.Avahi` or `Zeroconf.Bonjour`)."
  @callback backend() :: module()

  @doc "Expected `:os.type()` where this live backend runs."
  @callback expected_os() :: {atom(), atom()}

  @doc "Capability flags for live-daemon contract assertions."
  @callback capabilities() :: capabilities()

  @doc """
  Documented intentional platform exceptions (keyed by exception atom with a
  human-readable rationale).
  """
  @callback platform_exceptions() :: exception_map()

  @doc "Starts a live `Zeroconf` server with optional overrides."
  @callback start_server(opts :: keyword()) :: {:ok, pid()}

  @doc "Stops a live `Zeroconf` server cleanly."
  @callback stop_server(pid()) :: :ok
end
