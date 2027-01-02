defmodule Zeroconf.Contract.Fixture do
  @moduledoc """
  Behaviour implemented by each `Zeroconf.Backend` test adapter to execute the
  shared deterministic public API contract suite (`Zeroconf.Contract.FakeSuite`).

  A fixture starts `Zeroconf` backed by its fake transport/daemon (for example
  `FakeDBus` for Avahi or `FakeTransport` + `FakeDaemon` for Bonjour), exposes
  fault-injection hooks so the shared suite drives identical scenarios through
  all backends, and reports active backend/daemon handle counts for leak
  assertions.
  """

  alias Zeroconf.{Instance, Record}

  @type ctx :: %{required(:zc) => pid(), optional(atom()) => term()}

  @type capabilities :: %{
          optional(:reconfirm_record) => boolean(),
          optional(:supervision_restart) => boolean(),
          optional(:stall_registration) => boolean(),
          optional(:stall_resolve_address) => boolean(),
          optional(:supports_stalled_lookup) => boolean(),
          optional(:supports_stalled_registration_late_reply) => boolean(),
          optional(:tracks_server_abandoned_pending) => boolean(),
          optional(:dual_stack_coalescing) => boolean(),
          optional(:async_update_record_errors) => boolean(),
          optional(:observed_record_ttl) => :integer | nil,
          optional(:validate_backend_opts) => boolean(),
          optional(:conflicting_reverse_ptr) => boolean()
        }

  @type resource_counts :: %{
          required(:daemon_handles) => non_neg_integer(),
          required(:backend_handles) => non_neg_integer(),
          optional(:pending_ops) => non_neg_integer()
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

  @doc "Returns backend capability flags and documented platform exceptions."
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
    * `:extra_backend_opts` — additional keyword options merged into `:backend_opts`.
  """
  @callback start_server(opts :: keyword()) :: {:ok, ctx()} | {:error, Zeroconf.Error.t()}

  @doc "Stops the `Zeroconf` server, optional supervisor, and fake transport/daemon."
  @callback stop_server(ctx()) :: :ok

  @doc """
  Returns active resource counts in both the backend adapter and the fake
  daemon/transport for leak verification.
  """
  @callback resource_counts(ctx()) :: resource_counts()

  @doc """
  Returns the PIDs monitored internally by the backend itself when idle (for
  example Bonjour's internal `Zeroconf.Bonjour.Server` monitor), so
  `Zeroconf.Contract.Helpers.assert_clean_state/3` can verify real BEAM process
  monitors via `Process.info(zc, :monitors)`.
  """
  @callback baseline_monitor_pids(zc :: pid()) :: [pid()]

  @doc """
  Captures an opaque handle token for an active public `ref` so late replies
  can be injected after `Zeroconf.cancel/2`.
  """
  @callback capture_handle(ctx(), ref :: reference()) :: term()

  @doc "Scripts the next service registration for `name` to collide on the daemon side."
  @callback script_service_collision(ctx(), name :: String.t()) :: :ok

  @doc "Scripts the next host alias or raw record registration for `name` to collide."
  @callback script_record_collision(ctx(), name :: String.t()) :: :ok

  @doc "Scripts the next `resolve_service_meta` lookup response for `instance`."
  @callback script_resolve_service(ctx(), Instance.t(), resolve_service_response()) :: :ok

  @doc "Scripts the next `watch_host` / `resolve_host` lookup response for `hostname`."
  @callback script_resolve_host(ctx(), hostname :: String.t(), [resolve_host_event()] | :stall) ::
              :ok

  @doc "Scripts the next `query_record` lookup response for `{name, rr_type}`."
  @callback script_query_record(
              ctx(),
              name :: String.t(),
              rr_type :: Zeroconf.rr_type(),
              [query_record_event()] | :stall
            ) :: :ok

  @doc "Scripts the next `resolve_address` reverse lookup response for `ip`."
  @callback script_resolve_address(ctx(), :inet.ip_address(), resolve_address_response()) :: :ok

  @doc """
  Scripts a conflicting unicast vs multicast reverse PTR answer for `ip`.

  Backends whose reverse lookup forces multicast for LAN/global addresses
  (`AVAHI_LOOKUP_USE_MULTICAST` on Avahi, `kDNSServiceFlagsForceMulticast` on
  Bonjour) must return `multicast_host` and ignore `unicast_host`.
  """
  @callback script_conflicting_reverse_address(
              ctx(),
              ip :: :inet.ip_address(),
              multicast_host :: String.t(),
              unicast_host :: String.t()
            ) :: :ok

  @doc """
  Scripts the next `resolve_service` lookup for `instance` to stall until
  explicitly released via `release_stalled_lookup/3`, notifying `notify_pid`
  with `{:stalled_lookup, stall_token}` once the daemon receives the request.
  """
  @callback script_stalled_resolve_service(ctx(), Instance.t(), notify_pid :: pid()) :: :ok

  @doc """
  Releases a previously stalled `resolve_service` lookup with `response` (used
  to test concurrent completion or late replies arriving after caller timeout /
  exit).
  """
  @callback release_stalled_lookup(ctx(), stall_token :: term(), resolve_service_response()) ::
              :ok

  @doc """
  Scripts the next `register_service/2` for `name` to stall before establishment
  and notify `notify_pid` with `{:stalled_registration, stall_token}` so the
  test can abandon the caller and release a late handle-bearing reply.
  """
  @callback script_stalled_register_service(ctx(), name :: String.t(), notify_pid :: pid()) :: :ok

  @doc """
  Releases a previously stalled `register_service/2` with a late successful
  handle-bearing completion after caller abandonment to verify late-handle
  cancellation and `abandoned_pending` cleanup.
  """
  @callback release_stalled_registration(ctx(), stall_token :: term()) :: :ok

  @doc """
  Scripts the next `update_record/4` on active `ref` to fail with a recoverable
  error (synchronous error with rollback on Avahi; delayed async error on Bonjour)
  without retiring `ref`.
  """
  @callback script_update_record_error(ctx(), ref :: reference(), reason :: atom()) :: :ok

  @doc "Emits a discovery event on an active handle `ref` or previously captured token."
  @callback emit_event(ctx(), ref_or_token :: reference() | term(), discovery_event()) :: :ok

  @doc """
  Emits a service discovery event using the backend's native subtype-qualified
  wire representation (for example `_admin._sub._http._tcp` on Avahi or
  `_http._tcp,_admin.` on Bonjour) to verify normalization back to `base_type`.
  """
  @callback emit_subtype_service_event(
              ctx(),
              ref :: reference(),
              direction :: :added | :removed,
              subtype :: String.t(),
              instance :: Instance.t()
            ) :: :ok

  @doc """
  Emits an IPv4 + IPv6 dual-stack discovery signal for `instance` on `ref`
  (`protocol: :inet | :inet6`, `direction: :added | :removed`).
  """
  @callback emit_dual_stack_service_event(
              ctx(),
              ref :: reference(),
              protocol :: :inet | :inet6,
              direction :: :added | :removed,
              instance :: Instance.t()
            ) :: :ok

  @doc """
  Emits an internal daemon batch marker (`:all_for_now` or `:done`) on an
  active continuous discovery handle `ref` to verify public suppression.
  """
  @callback emit_batch_marker(ctx(), ref :: reference(), marker :: :all_for_now | :done) :: :ok

  @doc """
  Injects a terminal post-establishment error on an active handle `ref`
  (retiring `ref` from registry, monitors, backend, and daemon).
  """
  @callback inject_handle_error(ctx(), ref :: reference(), reason :: :daemon_error | :collision) ::
              :ok

  @doc """
  Injects a late post-establishment mDNS collision on an active registered
  service `ref` (triggering `{ref, {:service_renamed, %Service{}}}` when
  `auto_rename: true` or terminal `{ref, {:error, %Error{reason: :collision}}}`
  when `auto_rename: false`).
  """
  @callback inject_service_late_collision(ctx(), ref :: reference(), auto_rename :: boolean()) ::
              :ok

  @doc "Simulates a fatal daemon/transport disconnect."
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
          optional(:observed_record_ttl) => :integer | nil,
          optional(:strip_avahi_cookie_txt) => boolean(),
          optional(:check_avahi_dual_stack_env) => boolean(),
          optional(:strict_local_host_reverse_match) => boolean(),
          optional(:supports_multicast_ptr_registration) => boolean(),
          optional(:alias_update_goodbye_wait) => boolean()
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

  @doc "Returns live backend handle count for leak verification."
  @callback live_handle_count(pid()) :: non_neg_integer()

  @doc """
  Returns the PIDs monitored internally by the backend itself when idle so live
  cleanup assertions can verify real BEAM monitors via `Process.info(zc, :monitors)`.
  """
  @callback baseline_monitor_pids(pid()) :: [pid()]

  @doc """
  Optional callback returning the `MapSet` of interface indices where the live
  backend currently tracks both IPv4 and IPv6 protocols for `{svc_name, svc_type}`
  (used when `check_avahi_dual_stack_env` is enabled to assert dual-stack
  coalescing on those exact interfaces).
  """
  @callback dual_stack_tracked_interfaces(
              pid(),
              svc_name :: String.t(),
              svc_type :: String.t()
            ) :: MapSet.t(non_neg_integer())

  @optional_callbacks [dual_stack_tracked_interfaces: 3]
end
