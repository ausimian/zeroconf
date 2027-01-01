defmodule Zeroconf.Server do
  @moduledoc """
  Layer 2 OTP `GenServer` coordinating resource ownership, process monitors,
  unified idempotent cancellation, message forwarding, and `Zeroconf.Backend`
  dispatch.

  All long-lived registrations, browsers, and watchers are tracked in
  `Zeroconf.Machine.Registry` with one shared `Process.monitor/1` per distinct
  `owner` process. When an owner cancels a handle or exits (`:DOWN`), each
  underlying backend handle is cancelled at most once and any subsequent
  backend events for that handle are dropped.
  """

  use GenServer

  use Zeroconf.Boundary,
    top_level?: true,
    deps: [
      Zeroconf.Error,
      Zeroconf.Instance,
      Zeroconf.Service,
      Zeroconf.Record,
      Zeroconf.Codec,
      Zeroconf.Machine,
      Zeroconf.Backend
    ],
    exports: :all

  alias Zeroconf.{Backend, Error, Instance, Record, Service}
  alias Zeroconf.Codec.{Rdata, Txt}
  alias Zeroconf.Machine.Registry

  @default_call_timeout 5_000
  @default_pending_timeout 5_000
  @default_resolve_timeout 5_000
  @call_timeout_grace 1_000
  @default_ttl 120
  @max_u16 65_535

  @type pending_kind ::
          {:register_service, pid()}
          | {:tracked_handle, pid()}
          | {:value, :resolve_service | :resolve_address}
          | :ok

  @type pending_entry :: %{
          id: reference(),
          token: Backend.token(),
          op: atom(),
          kind: pending_kind(),
          from: GenServer.from(),
          mon_ref: reference(),
          timer_ref: reference() | nil
        }

  @type t :: %__MODULE__{
          backend: module(),
          backend_state: Backend.state(),
          registry: Registry.t(),
          pending: %{optional(Backend.token()) => pending_entry()},
          pending_monitors: %{optional(reference()) => Backend.token()},
          pending_order: [Backend.token()]
        }

  defstruct [
    :backend,
    :backend_state,
    registry: %Registry{},
    pending: %{},
    pending_monitors: %{},
    pending_order: []
  ]

  # ---------------------------------------------------------------------------
  # Client API
  # ---------------------------------------------------------------------------

  @doc """
  Starts a `Zeroconf.Server` process.

  ## Options

    * `:backend` (required) — module implementing `Zeroconf.Backend`.
    * `:backend_opts` (optional, default `[]`) — keyword list passed to
      `backend.init/1`.
    * `:name` (optional) — `GenServer` registration name.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    case validate_keyword_list(opts) do
      :ok ->
        case get_opt(opts, :name, nil) do
          nil -> GenServer.start_link(__MODULE__, opts)
          name -> GenServer.start_link(__MODULE__, opts, name: name)
        end

      {:error, err} ->
        {:error, err}
    end
  end

  @doc """
  Cancels any registration, browser, or watcher identified by `ref`.

  Returns `:ok` on the first cancellation and `{:error, :not_found}` for
  unknown or already-cancelled refs without mutating server state.
  """
  @spec cancel(GenServer.server(), reference(), timeout()) :: :ok | {:error, :not_found}
  def cancel(server, ref, call_timeout \\ @default_call_timeout) do
    GenServer.call(server, {:cancel, ref}, call_timeout)
  end

  @doc """
  Registers a DNS-SD service and monitors its `:owner` (default caller).
  """
  @spec register_service(GenServer.server(), keyword(), timeout()) ::
          {:ok, reference(), Service.t()} | {:error, Backend.publish_error()}
  def register_service(server, opts, call_timeout \\ @default_call_timeout)
      when is_list(opts) do
    call_with_pending_timeout(server, {:register_service, opts}, call_timeout)
  end

  @doc """
  Updates the TXT record of an existing registered service handle in place.
  """
  @spec update_service_txt(GenServer.server(), reference(), Service.txt(), timeout()) ::
          :ok | {:error, :not_found | Error.t()}
  def update_service_txt(server, ref, txt, call_timeout \\ @default_call_timeout) do
    call_with_pending_timeout(server, {:update_service_txt, ref, txt}, call_timeout)
  end

  @doc """
  Registers a `.local` `A` or `AAAA` host alias for an explicit IP address.
  """
  @spec register_alias(
          GenServer.server(),
          String.t(),
          :inet.ip_address(),
          keyword(),
          timeout()
        ) :: {:ok, reference()} | {:error, Backend.publish_error()}
  def register_alias(
        server,
        hostname,
        ip,
        opts \\ [],
        call_timeout \\ @default_call_timeout
      )
      when is_list(opts) do
    call_with_pending_timeout(server, {:register_alias, hostname, ip, opts}, call_timeout)
  end

  @doc """
  Registers an arbitrary DNS resource record.
  """
  @spec register_record(GenServer.server(), Record.t(), keyword(), timeout()) ::
          {:ok, reference()} | {:error, Backend.publish_error()}
  def register_record(
        server,
        %Record{} = record,
        opts \\ [],
        call_timeout \\ @default_call_timeout
      )
      when is_list(opts) do
    call_with_pending_timeout(server, {:register_record, record, opts}, call_timeout)
  end

  @doc """
  Updates `rdata` and `:ttl` of a registered record handle.
  """
  @spec update_record(GenServer.server(), reference(), binary(), keyword(), timeout()) ::
          :ok | {:error, :not_found | Error.t()}
  def update_record(
        server,
        ref,
        rdata,
        opts \\ [],
        call_timeout \\ @default_call_timeout
      )
      when is_list(opts) do
    call_with_pending_timeout(server, {:update_record, ref, rdata, opts}, call_timeout)
  end

  @doc """
  Starts browsing DNS-SD services of `type`.
  """
  @spec browse_services(GenServer.server(), String.t(), keyword(), timeout()) ::
          {:ok, reference()} | {:error, Error.t()}
  def browse_services(server, type, opts \\ [], call_timeout \\ @default_call_timeout)
      when is_list(opts) do
    call_with_pending_timeout(server, {:browse_services, type, opts}, call_timeout)
  end

  @doc """
  Starts browsing DNS-SD service types.
  """
  @spec browse_service_types(GenServer.server(), keyword(), timeout()) ::
          {:ok, reference()} | {:error, Error.t()}
  def browse_service_types(server, opts \\ [], call_timeout \\ @default_call_timeout)
      when is_list(opts) do
    call_with_pending_timeout(server, {:browse_service_types, opts}, call_timeout)
  end

  @doc """
  Starts browsing advertised domains.
  """
  @spec browse_domains(GenServer.server(), keyword(), timeout()) ::
          {:ok, reference()} | {:error, Error.t()}
  def browse_domains(server, opts \\ [], call_timeout \\ @default_call_timeout)
      when is_list(opts) do
    call_with_pending_timeout(server, {:browse_domains, opts}, call_timeout)
  end

  @doc """
  Starts watching DNS records matching `name` and `rr_type`.
  """
  @spec watch_record(GenServer.server(), String.t(), Record.rr_type(), keyword(), timeout()) ::
          {:ok, reference()} | {:error, Error.t()}
  def watch_record(
        server,
        name,
        rr_type,
        opts \\ [],
        call_timeout \\ @default_call_timeout
      )
      when is_list(opts) do
    call_with_pending_timeout(server, {:watch_record, name, rr_type, opts}, call_timeout)
  end

  @doc """
  Starts watching IP addresses for `hostname`.
  """
  @spec watch_host(GenServer.server(), String.t(), keyword(), timeout()) ::
          {:ok, reference()} | {:error, Error.t()}
  def watch_host(server, hostname, opts \\ [], call_timeout \\ @default_call_timeout)
      when is_list(opts) do
    call_with_pending_timeout(server, {:watch_host, hostname, opts}, call_timeout)
  end

  @doc """
  Resolves SRV + TXT metadata for a discovered `%Zeroconf.Instance{}`.
  """
  @spec resolve_service_meta(GenServer.server(), Instance.t(), keyword()) ::
          {:ok, Service.t()} | {:error, Error.t()}
  def resolve_service_meta(server, %Instance{} = instance, opts \\ []) when is_list(opts) do
    call_timeout = call_timeout_from_opts(opts)
    GenServer.call(server, {:resolve_service_meta, instance, opts}, call_timeout)
  end

  @doc """
  Performs a reverse lookup (`ip` → hostname).
  """
  @spec resolve_address(GenServer.server(), :inet.ip_address(), keyword()) ::
          {:ok, String.t()} | {:error, Error.t()}
  def resolve_address(server, ip, opts \\ []) when is_list(opts) do
    call_timeout = call_timeout_from_opts(opts)
    GenServer.call(server, {:resolve_address, ip, opts}, call_timeout)
  end

  @doc """
  Forces active cache revalidation for `record` when supported by the backend.

  Returns `{:error, %Zeroconf.Error{reason: :unsupported}}` when the backend
  does not implement `c:Zeroconf.Backend.reconfirm_record/2`.
  """
  @spec reconfirm_record(GenServer.server(), Record.t(), timeout()) ::
          :ok | {:error, Error.t()}
  def reconfirm_record(server, %Record{} = record, call_timeout \\ @default_call_timeout) do
    call_with_pending_timeout(server, {:reconfirm_record, record}, call_timeout)
  end

  defp call_with_pending_timeout(server, request, :infinity) do
    GenServer.call(server, {:with_timeout, :infinity, request}, :infinity)
  end

  defp call_with_pending_timeout(server, request, ms) when is_integer(ms) and ms >= 0 do
    GenServer.call(server, {:with_timeout, ms, request}, ms + @call_timeout_grace)
  end

  defp call_with_pending_timeout(_server, _request, other) do
    {:error, Error.new(:invalid_option, {:timeout, other})}
  end

  # ---------------------------------------------------------------------------
  # GenServer callbacks
  # ---------------------------------------------------------------------------

  @impl GenServer
  def init(opts) do
    case validate_keyword_list(opts) do
      :ok -> init_with_opts(opts)
      {:error, err} -> {:stop, err}
    end
  end

  defp init_with_opts(opts) do
    backend = get_opt(opts, :backend, nil)
    backend_opts = get_opt(opts, :backend_opts, [])

    cond do
      not is_atom(backend) or backend == nil ->
        {:stop, Error.new(:invalid_option, {:backend, backend})}

      validate_keyword_list(backend_opts) != :ok ->
        {:stop, Error.new(:invalid_option, {:backend_opts, backend_opts})}

      true ->
        Process.flag(:trap_exit, true)

        case backend.init(backend_opts) do
          {:ok, backend_state} ->
            {:ok,
             %__MODULE__{
               backend: backend,
               backend_state: backend_state,
               registry: Registry.new()
             }}

          {:error, reason} ->
            {:stop, reason}
        end
    end
  end

  @impl GenServer
  def handle_call({:cancel, ref}, _from, %__MODULE__{registry: registry} = state) do
    case Registry.cancel(registry, ref) do
      :error ->
        {:reply, {:error, :not_found}, state}

      {:ok, entry, action, next_registry} ->
        if action == :demonitor do
          Process.demonitor(entry.mon_ref, [:flush])
        end

        {:ok, next_backend_state} = state.backend.cancel(entry.backend_ref, state.backend_state)

        {:reply, :ok, %{state | registry: next_registry, backend_state: next_backend_state}}
    end
  end

  def handle_call({:with_timeout, pending_timeout, request}, from, state) do
    case validate_timeout(pending_timeout) do
      :ok -> handle_request(request, from, pending_timeout, state)
      {:error, err} -> {:reply, {:error, err}, state}
    end
  end

  def handle_call(request, from, state) do
    handle_request(request, from, @default_pending_timeout, state)
  end

  defp handle_request(
         {:register_service, opts},
         {caller_pid, _tag} = from,
         pending_timeout,
         state
       )
       when is_list(opts) do
    case parse_register_service_opts(opts, caller_pid) do
      {:ok, owner, backend_opts} ->
        dispatch_service_registration(state, from, owner, backend_opts, pending_timeout)

      {:error, err} ->
        {:reply, {:error, err}, state}
    end
  end

  defp handle_request({:update_service_txt, ref, txt}, from, pending_timeout, state) do
    with {:ok, %{backend_ref: backend_ref}} <- fetch_handle(state.registry, ref),
         {:ok, _encoded} <- Txt.encode_entries(txt) do
      dispatch_plain_ok(
        state,
        from,
        :update_service_txt,
        pending_timeout,
        state.backend.update_service_txt(backend_ref, txt, state.backend_state)
      )
    else
      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  defp handle_request(
         {:register_alias, hostname, ip, opts},
         {caller_pid, _tag} = from,
         pending_timeout,
         state
       )
       when is_list(opts) do
    with :ok <- validate_non_empty_binary(hostname, :hostname),
         {:ok, _type, _rdata} <- Rdata.encode_ip(ip),
         {:ok, owner, backend_opts} <- parse_register_alias_opts(opts, caller_pid) do
      dispatch_tracked_handle(
        state,
        from,
        :register_alias,
        owner,
        pending_timeout,
        state.backend.register_alias(hostname, ip, backend_opts, state.backend_state)
      )
    else
      {:error, err} ->
        {:reply, {:error, err}, state}
    end
  end

  defp handle_request(
         {:register_record, %Record{} = record, opts},
         {caller_pid, _tag} = from,
         pending_timeout,
         state
       )
       when is_list(opts) do
    with :ok <- validate_record(record),
         {:ok, owner, backend_opts} <- parse_register_record_opts(opts, caller_pid) do
      dispatch_tracked_handle(
        state,
        from,
        :register_record,
        owner,
        pending_timeout,
        state.backend.register_record(record, backend_opts, state.backend_state)
      )
    else
      {:error, err} ->
        {:reply, {:error, err}, state}
    end
  end

  defp handle_request({:update_record, ref, rdata, opts}, from, pending_timeout, state)
       when is_list(opts) do
    with {:ok, %{backend_ref: backend_ref}} <- fetch_handle(state.registry, ref),
         :ok <- validate_binary(rdata, :rdata),
         {:ok, backend_opts} <- parse_update_record_opts(opts) do
      dispatch_plain_ok(
        state,
        from,
        :update_record,
        pending_timeout,
        state.backend.update_record(backend_ref, rdata, backend_opts, state.backend_state)
      )
    else
      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  defp handle_request(
         {:browse_services, type, opts},
         {caller_pid, _tag} = from,
         pending_timeout,
         state
       )
       when is_list(opts) do
    with :ok <- validate_non_empty_binary(type, :type),
         {:ok, owner, backend_opts} <- parse_browse_domain_if_opts(opts, caller_pid) do
      dispatch_tracked_handle(
        state,
        from,
        :browse_services,
        owner,
        pending_timeout,
        state.backend.browse_services(type, backend_opts, state.backend_state)
      )
    else
      {:error, err} ->
        {:reply, {:error, err}, state}
    end
  end

  defp handle_request(
         {:browse_service_types, opts},
         {caller_pid, _tag} = from,
         pending_timeout,
         state
       )
       when is_list(opts) do
    case parse_browse_domain_if_opts(opts, caller_pid) do
      {:ok, owner, backend_opts} ->
        dispatch_tracked_handle(
          state,
          from,
          :browse_service_types,
          owner,
          pending_timeout,
          state.backend.browse_service_types(backend_opts, state.backend_state)
        )

      {:error, err} ->
        {:reply, {:error, err}, state}
    end
  end

  defp handle_request(
         {:browse_domains, opts},
         {caller_pid, _tag} = from,
         pending_timeout,
         state
       )
       when is_list(opts) do
    case parse_browse_domains_opts(opts, caller_pid) do
      {:ok, owner, backend_opts} ->
        dispatch_tracked_handle(
          state,
          from,
          :browse_domains,
          owner,
          pending_timeout,
          state.backend.browse_domains(backend_opts, state.backend_state)
        )

      {:error, err} ->
        {:reply, {:error, err}, state}
    end
  end

  defp handle_request(
         {:watch_record, name, rr_type, opts},
         {caller_pid, _tag} = from,
         pending_timeout,
         state
       )
       when is_list(opts) do
    with :ok <- validate_non_empty_binary(name, :name),
         :ok <- validate_rr_type(rr_type),
         {:ok, owner, backend_opts} <- parse_watch_record_opts(opts, caller_pid) do
      dispatch_tracked_handle(
        state,
        from,
        :watch_record,
        owner,
        pending_timeout,
        state.backend.watch_record(name, rr_type, backend_opts, state.backend_state)
      )
    else
      {:error, err} ->
        {:reply, {:error, err}, state}
    end
  end

  defp handle_request(
         {:watch_host, hostname, opts},
         {caller_pid, _tag} = from,
         pending_timeout,
         state
       )
       when is_list(opts) do
    with :ok <- validate_non_empty_binary(hostname, :hostname),
         {:ok, owner, backend_opts} <- parse_watch_host_opts(opts, caller_pid) do
      dispatch_tracked_handle(
        state,
        from,
        :watch_host,
        owner,
        pending_timeout,
        state.backend.watch_host(hostname, backend_opts, state.backend_state)
      )
    else
      {:error, err} ->
        {:reply, {:error, err}, state}
    end
  end

  defp handle_request(
         {:resolve_service_meta, %Instance{} = instance, opts},
         from,
         _pending_timeout,
         state
       )
       when is_list(opts) do
    with :ok <- validate_instance(instance),
         {:ok, backend_opts} <- parse_resolve_service_opts(opts) do
      timeout = get_opt(backend_opts, :timeout, @default_resolve_timeout)

      case state.backend.resolve_service_meta(instance, backend_opts, state.backend_state) do
        {:ok, %Service{} = service, next_bs} ->
          {:reply, {:ok, service}, %{state | backend_state: next_bs}}

        {:pending, token, next_bs} ->
          register_pending(
            %{state | backend_state: next_bs},
            token,
            :resolve_service,
            {:value, :resolve_service},
            from,
            timeout
          )

        {:error, err, next_bs} ->
          {:reply, {:error, err}, %{state | backend_state: next_bs}}
      end
    else
      {:error, err} ->
        {:reply, {:error, err}, state}
    end
  end

  defp handle_request({:resolve_address, ip, opts}, from, _pending_timeout, state)
       when is_list(opts) do
    with {:ok, _type, _rdata} <- Rdata.encode_ip(ip),
         {:ok, backend_opts} <- parse_resolve_address_opts(opts) do
      timeout = get_opt(backend_opts, :timeout, @default_resolve_timeout)

      case state.backend.resolve_address(ip, backend_opts, state.backend_state) do
        {:ok, hostname, next_bs} ->
          {:reply, {:ok, hostname}, %{state | backend_state: next_bs}}

        {:pending, token, next_bs} ->
          register_pending(
            %{state | backend_state: next_bs},
            token,
            :resolve_address,
            {:value, :resolve_address},
            from,
            timeout
          )

        {:error, err, next_bs} ->
          {:reply, {:error, err}, %{state | backend_state: next_bs}}
      end
    else
      {:error, err} ->
        {:reply, {:error, err}, state}
    end
  end

  defp handle_request({:reconfirm_record, %Record{} = record}, from, pending_timeout, state) do
    case validate_record(record) do
      :ok -> dispatch_reconfirm(record, from, pending_timeout, state)
      {:error, err} -> {:reply, {:error, err}, state}
    end
  end

  defp handle_request(request, _from, _pending_timeout, state) do
    {:reply, {:error, Error.new(:invalid_option, {:request, request})}, state}
  end

  @impl GenServer
  def handle_info({:zeroconf_pending_timeout, pending_id, token}, state) do
    case Map.fetch(state.pending, token) do
      {:ok, %{id: ^pending_id}} ->
        {:ok, entry, next_state} = take_pending(state, token)
        Process.demonitor(entry.mon_ref, [:flush])
        next_bs = cancel_pending_backend(next_state.backend, token, next_state.backend_state)
        GenServer.reply(entry.from, {:error, Error.new(:timeout, entry.op)})
        {:noreply, %{next_state | backend_state: next_bs}}

      _other ->
        {:noreply, state}
    end
  end

  def handle_info({:DOWN, mon_ref, :process, _pid, _reason} = msg, state) do
    case Registry.owner_down(state.registry, mon_ref) do
      {[], _unchanged} ->
        handle_pending_caller_down(mon_ref, msg, state)

      {entries, next_registry} ->
        next_backend_state = cancel_entries(entries, state.backend, state.backend_state)
        {:noreply, %{state | registry: next_registry, backend_state: next_backend_state}}
    end
  end

  def handle_info(msg, state) do
    forward_backend_info(msg, state)
  end

  @impl GenServer
  def terminate(reason, %__MODULE__{backend: backend, backend_state: backend_state} = state) do
    cleanup_pending_resources(state.pending_order, state.pending)
    backend.terminate(reason, backend_state)
    :ok
  end

  # ---------------------------------------------------------------------------
  # Ownership & routing helpers (plain recursion; no Enum/Keyword dispatch)
  # ---------------------------------------------------------------------------

  defp dispatch_service_registration(state, from, owner, backend_opts, pending_timeout) do
    case state.backend.register_service(backend_opts, state.backend_state) do
      {:ok, backend_ref, %Service{} = service, next_bs} ->
        next_state = %{state | backend_state: next_bs}

        case track_handle(next_state, backend_ref, owner) do
          {:ok, ref, tracked_state} ->
            {:reply, {:ok, ref, service}, tracked_state}

          {:error, err, unchanged_state} ->
            {:reply, {:error, err}, unchanged_state}
        end

      {:pending, token, next_bs} ->
        register_pending(
          %{state | backend_state: next_bs},
          token,
          :register_service,
          {:register_service, owner},
          from,
          pending_timeout
        )

      {:error, reason, next_bs} ->
        {:reply, {:error, reason}, %{state | backend_state: next_bs}}
    end
  end

  defp dispatch_reconfirm(record, from, pending_timeout, state) do
    if function_exported?(state.backend, :reconfirm_record, 2) do
      dispatch_plain_ok(
        state,
        from,
        :reconfirm_record,
        pending_timeout,
        state.backend.reconfirm_record(record, state.backend_state)
      )
    else
      {:reply, {:error, Error.new(:unsupported)}, state}
    end
  end

  defp dispatch_plain_ok(state, _from, _op, _pending_timeout, {:ok, next_bs}) do
    {:reply, :ok, %{state | backend_state: next_bs}}
  end

  defp dispatch_plain_ok(state, from, op, pending_timeout, {:pending, token, next_bs}) do
    register_pending(
      %{state | backend_state: next_bs},
      token,
      op,
      :ok,
      from,
      pending_timeout
    )
  end

  defp dispatch_plain_ok(state, _from, _op, _pending_timeout, {:error, err, next_bs}) do
    {:reply, {:error, err}, %{state | backend_state: next_bs}}
  end

  defp dispatch_tracked_handle(
         state,
         _from,
         _op,
         owner,
         _pending_timeout,
         {:ok, backend_ref, next_bs}
       ) do
    next_state = %{state | backend_state: next_bs}

    case track_handle(next_state, backend_ref, owner) do
      {:ok, ref, tracked_state} ->
        {:reply, {:ok, ref}, tracked_state}

      {:error, err, unchanged_state} ->
        {:reply, {:error, err}, unchanged_state}
    end
  end

  defp dispatch_tracked_handle(
         state,
         from,
         op,
         owner,
         pending_timeout,
         {:pending, token, next_bs}
       ) do
    register_pending(
      %{state | backend_state: next_bs},
      token,
      op,
      {:tracked_handle, owner},
      from,
      pending_timeout
    )
  end

  defp dispatch_tracked_handle(
         state,
         _from,
         _op,
         _owner,
         _pending_timeout,
         {:error, reason, next_bs}
       ) do
    {:reply, {:error, reason}, %{state | backend_state: next_bs}}
  end

  defp register_pending(state, token, op, kind, {caller_pid, _tag} = from, timeout) do
    if Map.has_key?(state.pending, token) do
      {:reply, {:error, Error.new(:invalid_state, {:duplicate_pending_token, token})}, state}
    else
      pending_id = make_ref()
      mon_ref = Process.monitor(caller_pid)
      timer_ref = start_pending_timer(pending_id, token, timeout)

      entry = %{
        id: pending_id,
        token: token,
        op: op,
        kind: kind,
        from: from,
        mon_ref: mon_ref,
        timer_ref: timer_ref
      }

      next_state = %{
        state
        | pending: Map.put(state.pending, token, entry),
          pending_monitors: Map.put(state.pending_monitors, mon_ref, token),
          pending_order: [token | state.pending_order]
      }

      {:noreply, next_state}
    end
  end

  defp handle_pending_caller_down(mon_ref, msg, state) do
    case :maps.take(mon_ref, state.pending_monitors) do
      :error ->
        forward_backend_info(msg, state)

      {token, next_pending_monitors} ->
        state_no_mon = %{state | pending_monitors: next_pending_monitors}

        case :maps.take(token, state_no_mon.pending) do
          :error ->
            {:noreply, state_no_mon}

          {entry, next_pending} ->
            cancel_timer_safe(entry.timer_ref)
            next_order = delete_token(state_no_mon.pending_order, token)

            next_bs =
              cancel_pending_backend(state_no_mon.backend, token, state_no_mon.backend_state)

            {:noreply,
             %{
               state_no_mon
               | pending: next_pending,
                 pending_order: next_order,
                 backend_state: next_bs
             }}
        end
    end
  end

  defp take_pending(state, token) do
    case :maps.take(token, state.pending) do
      :error ->
        :error

      {entry, next_pending} ->
        next_state = %{
          state
          | pending: next_pending,
            pending_monitors: Map.delete(state.pending_monitors, entry.mon_ref),
            pending_order: delete_token(state.pending_order, token)
        }

        {:ok, entry, next_state}
    end
  end

  defp track_handle(%__MODULE__{registry: registry} = state, backend_ref, owner) do
    {mon_ref, created_mon?} =
      case Registry.monitor_for_owner(registry, owner) do
        {:ok, existing_mon} -> {existing_mon, false}
        :error -> {Process.monitor(owner), true}
      end

    ref = make_ref()

    case Registry.insert(registry, ref, backend_ref, owner, mon_ref) do
      {:ok, next_registry} ->
        {:ok, ref, %{state | registry: next_registry}}

      {:error, reason} ->
        if created_mon? do
          Process.demonitor(mon_ref, [:flush])
        end

        {:error, Error.new(:invalid_state, reason), state}
    end
  end

  defp fetch_handle(registry, ref) do
    case Registry.lookup_by_ref(registry, ref) do
      {:ok, entry} -> {:ok, entry}
      :error -> {:error, :not_found}
    end
  end

  defp forward_backend_info(
         msg,
         %__MODULE__{backend: backend, backend_state: backend_state} = state
       ) do
    case backend.handle_info(msg, backend_state) do
      {:ok, events, next_backend_state} ->
        next_state = process_backend_events(events, %{state | backend_state: next_backend_state})
        {:noreply, next_state}

      {:stop, reason, events, next_backend_state} ->
        after_events =
          process_backend_events(events, %{state | backend_state: next_backend_state})

        final_state = fail_all_pending(after_events, disconnect_error(reason))
        {:stop, reason, final_state}
    end
  end

  defp process_backend_events([], state), do: state

  defp process_backend_events([{:event, backend_ref, payload} | rest], state) do
    case Registry.lookup_by_backend_ref(state.registry, backend_ref) do
      {:ok, %{ref: ref, owner: owner}} ->
        Kernel.send(owner, {:zeroconf, ref, payload})

      :error ->
        :ok
    end

    process_backend_events(rest, state)
  end

  defp process_backend_events([{:pending_reply, token, result} | rest], state) do
    next_state = complete_pending(state, token, result)
    process_backend_events(rest, next_state)
  end

  defp process_backend_events([_other | rest], state) do
    process_backend_events(rest, state)
  end

  defp complete_pending(state, token, result) do
    case take_pending(state, token) do
      :error ->
        next_bs = cancel_late_handle(result, state.registry, state.backend, state.backend_state)
        %{state | backend_state: next_bs}

      {:ok, entry, next_state} ->
        cancel_timer_safe(entry.timer_ref)
        Process.demonitor(entry.mon_ref, [:flush])
        {caller_pid, _tag} = entry.from

        if alive_local?(caller_pid) do
          deliver_pending_reply(next_state, entry, result)
        else
          next_bs =
            cancel_late_handle(
              result,
              next_state.registry,
              next_state.backend,
              next_state.backend_state
            )

          %{next_state | backend_state: next_bs}
        end
    end
  end

  defp deliver_pending_reply(
         state,
         %{kind: {:register_service, owner}, from: from},
         {:service_registered, backend_ref, %Service{} = service}
       ) do
    if alive_local?(owner) do
      case track_handle(state, backend_ref, owner) do
        {:ok, ref, tracked_state} ->
          GenServer.reply(from, {:ok, ref, service})
          tracked_state

        {:error, err, unchanged_state} ->
          GenServer.reply(from, {:error, err})
          unchanged_state
      end
    else
      next_bs =
        cancel_untracked_handle(backend_ref, state.registry, state.backend, state.backend_state)

      GenServer.reply(from, {:error, Error.new(:invalid_state, :owner_down)})
      %{state | backend_state: next_bs}
    end
  end

  defp deliver_pending_reply(
         state,
         %{kind: {:tracked_handle, owner}, from: from},
         {:handle, backend_ref}
       ) do
    if alive_local?(owner) do
      case track_handle(state, backend_ref, owner) do
        {:ok, ref, tracked_state} ->
          GenServer.reply(from, {:ok, ref})
          tracked_state

        {:error, err, unchanged_state} ->
          GenServer.reply(from, {:error, err})
          unchanged_state
      end
    else
      next_bs =
        cancel_untracked_handle(backend_ref, state.registry, state.backend, state.backend_state)

      GenServer.reply(from, {:error, Error.new(:invalid_state, :owner_down)})
      %{state | backend_state: next_bs}
    end
  end

  defp deliver_pending_reply(
         state,
         %{kind: {:value, :resolve_service}, from: from},
         {:value, %Service{} = service}
       ) do
    GenServer.reply(from, {:ok, service})
    state
  end

  defp deliver_pending_reply(
         state,
         %{kind: {:value, :resolve_address}, from: from},
         {:value, hostname}
       )
       when is_binary(hostname) do
    GenServer.reply(from, {:ok, hostname})
    state
  end

  defp deliver_pending_reply(state, %{kind: :ok, from: from}, :ok) do
    GenServer.reply(from, :ok)
    state
  end

  defp deliver_pending_reply(state, %{from: from}, {:error, reason}) do
    GenServer.reply(from, {:error, reason})
    state
  end

  defp deliver_pending_reply(state, %{from: from}, unexpected) do
    next_bs = cancel_late_handle(unexpected, state.registry, state.backend, state.backend_state)

    GenServer.reply(
      from,
      {:error, Error.new(:invalid_state, {:unexpected_pending_reply, unexpected})}
    )

    %{state | backend_state: next_bs}
  end

  defp cancel_late_handle({:service_registered, handle, %Service{}}, registry, backend, bs) do
    cancel_untracked_handle(handle, registry, backend, bs)
  end

  defp cancel_late_handle({:handle, handle}, registry, backend, bs) do
    cancel_untracked_handle(handle, registry, backend, bs)
  end

  defp cancel_late_handle(_other, _registry, _backend, bs), do: bs

  defp cancel_untracked_handle(handle, registry, backend, bs) do
    case Registry.lookup_by_backend_ref(registry, handle) do
      {:ok, _entry} ->
        bs

      :error ->
        {:ok, next_bs} = backend.cancel(handle, bs)
        next_bs
    end
  end

  defp fail_all_pending(state, error) do
    fail_pending_list(reverse_list(state.pending_order, []), state.pending, error)
    %{state | pending: %{}, pending_monitors: %{}, pending_order: []}
  end

  defp fail_pending_list([], _pending, _error), do: :ok

  defp fail_pending_list([token | rest], pending, error) do
    case Map.fetch(pending, token) do
      {:ok, entry} ->
        cancel_timer_safe(entry.timer_ref)
        Process.demonitor(entry.mon_ref, [:flush])
        GenServer.reply(entry.from, {:error, error})

      :error ->
        :ok
    end

    fail_pending_list(rest, pending, error)
  end

  defp cleanup_pending_resources([], _pending), do: :ok

  defp cleanup_pending_resources([token | rest], pending) do
    case Map.fetch(pending, token) do
      {:ok, entry} ->
        cancel_timer_safe(entry.timer_ref)
        Process.demonitor(entry.mon_ref, [:flush])

      :error ->
        :ok
    end

    cleanup_pending_resources(rest, pending)
  end

  defp cancel_pending_backend(backend, token, backend_state) do
    if function_exported?(backend, :cancel_pending, 2) do
      {:ok, next_bs} = backend.cancel_pending(token, backend_state)
      next_bs
    else
      backend_state
    end
  end

  defp disconnect_error({:disconnected, detail}), do: Error.new(:disconnected, detail)
  defp disconnect_error({:shutdown, %Error{reason: :disconnected} = err}), do: err
  defp disconnect_error(%Error{reason: :disconnected} = err), do: err
  defp disconnect_error(reason), do: Error.new(:disconnected, reason)

  defp alive_local?(pid) when is_pid(pid) do
    node(pid) == node() and Process.alive?(pid)
  end

  defp start_pending_timer(_pending_id, _token, :infinity), do: nil

  defp start_pending_timer(pending_id, token, ms) when is_integer(ms) and ms >= 0 do
    Process.send_after(self(), {:zeroconf_pending_timeout, pending_id, token}, ms)
  end

  defp cancel_timer_safe(nil), do: :ok

  defp cancel_timer_safe(timer_ref) do
    _ = Process.cancel_timer(timer_ref, info: false)
    :ok
  end

  defp delete_token([], _target), do: []
  defp delete_token([head | rest], target) when head === target, do: delete_token(rest, target)
  defp delete_token([head | rest], target), do: [head | delete_token(rest, target)]

  defp reverse_list([], acc), do: acc
  defp reverse_list([head | rest], acc), do: reverse_list(rest, [head | acc])

  defp cancel_entries([], _backend, backend_state), do: backend_state

  defp cancel_entries([%{backend_ref: backend_ref} | rest], backend, backend_state) do
    {:ok, next_backend_state} = backend.cancel(backend_ref, backend_state)
    cancel_entries(rest, backend, next_backend_state)
  end

  # ---------------------------------------------------------------------------
  # Option parsing & validation (plain recursion; Lynx-friendly)
  # ---------------------------------------------------------------------------

  defp parse_register_service_opts(opts, caller_pid) do
    with :ok <- validate_keyword_list(opts) do
      parse_register_service_fields(opts, caller_pid)
    end
  end

  defp parse_register_service_fields(opts, caller_pid) do
    name = get_opt(opts, :name, nil)
    type = get_opt(opts, :type, nil)
    port = get_opt(opts, :port, nil)
    txt = get_opt(opts, :txt, [])
    subtypes = get_opt(opts, :subtypes, [])
    domain = get_opt(opts, :domain, "local")
    host = get_opt(opts, :host, nil)
    interface_index = get_opt(opts, :interface_index, 0)
    auto_rename = get_opt(opts, :auto_rename, false)
    owner = get_opt(opts, :owner, caller_pid)

    with :ok <- validate_non_empty_binary(name, :name),
         :ok <- validate_non_empty_binary(type, :type),
         :ok <- validate_port(port),
         {:ok, _encoded} <- Txt.encode_entries(txt),
         :ok <- validate_subtypes(subtypes),
         :ok <- validate_binary(domain, :domain),
         :ok <- validate_optional_binary(host, :host),
         :ok <- validate_non_neg_integer(interface_index, :interface_index),
         :ok <- validate_boolean(auto_rename, :auto_rename),
         :ok <- validate_owner(owner) do
      {:ok, owner,
       [
         name: name,
         type: type,
         port: port,
         txt: txt,
         subtypes: subtypes,
         domain: domain,
         host: host,
         interface_index: interface_index,
         auto_rename: auto_rename
       ]}
    end
  end

  defp parse_register_alias_opts(opts, caller_pid) do
    with :ok <- validate_keyword_list(opts),
         interface_index <- get_opt(opts, :interface_index, 0),
         ttl <- get_opt(opts, :ttl, @default_ttl),
         shared <- get_opt(opts, :shared, false),
         owner <- get_opt(opts, :owner, caller_pid),
         :ok <- validate_non_neg_integer(interface_index, :interface_index),
         :ok <- validate_non_neg_integer(ttl, :ttl),
         :ok <- validate_boolean(shared, :shared),
         :ok <- validate_owner(owner) do
      {:ok, owner, [interface_index: interface_index, ttl: ttl, shared: shared]}
    end
  end

  defp parse_register_record_opts(opts, caller_pid) do
    with :ok <- validate_keyword_list(opts),
         shared <- get_opt(opts, :shared, false),
         owner <- get_opt(opts, :owner, caller_pid),
         :ok <- validate_boolean(shared, :shared),
         :ok <- validate_owner(owner) do
      {:ok, owner, [shared: shared]}
    end
  end

  defp parse_update_record_opts(opts) do
    with :ok <- validate_keyword_list(opts),
         ttl <- get_opt(opts, :ttl, @default_ttl),
         :ok <- validate_non_neg_integer(ttl, :ttl) do
      {:ok, [ttl: ttl]}
    end
  end

  defp parse_browse_domain_if_opts(opts, caller_pid) do
    with :ok <- validate_keyword_list(opts),
         domain <- get_opt(opts, :domain, "local"),
         interface_index <- get_opt(opts, :interface_index, 0),
         owner <- get_opt(opts, :owner, caller_pid),
         :ok <- validate_binary(domain, :domain),
         :ok <- validate_non_neg_integer(interface_index, :interface_index),
         :ok <- validate_owner(owner) do
      {:ok, owner, [domain: domain, interface_index: interface_index]}
    end
  end

  defp parse_browse_domains_opts(opts, caller_pid) do
    with :ok <- validate_keyword_list(opts),
         domain_type <- get_opt(opts, :type, :browse),
         interface_index <- get_opt(opts, :interface_index, 0),
         owner <- get_opt(opts, :owner, caller_pid),
         :ok <- validate_domain_browse_type(domain_type),
         :ok <- validate_non_neg_integer(interface_index, :interface_index),
         :ok <- validate_owner(owner) do
      {:ok, owner, [type: domain_type, interface_index: interface_index]}
    end
  end

  defp parse_watch_record_opts(opts, caller_pid) do
    with :ok <- validate_keyword_list(opts),
         rr_class <- get_opt(opts, :class, :in),
         interface_index <- get_opt(opts, :interface_index, 0),
         owner <- get_opt(opts, :owner, caller_pid),
         :ok <- validate_rr_class(rr_class),
         :ok <- validate_non_neg_integer(interface_index, :interface_index),
         :ok <- validate_owner(owner) do
      {:ok, owner, [class: rr_class, interface_index: interface_index]}
    end
  end

  defp parse_watch_host_opts(opts, caller_pid) do
    with :ok <- validate_keyword_list(opts),
         family <- get_opt(opts, :family, :any),
         interface_index <- get_opt(opts, :interface_index, 0),
         owner <- get_opt(opts, :owner, caller_pid),
         :ok <- validate_family(family),
         :ok <- validate_non_neg_integer(interface_index, :interface_index),
         :ok <- validate_owner(owner) do
      {:ok, owner, [family: family, interface_index: interface_index]}
    end
  end

  defp parse_resolve_service_opts(opts) do
    with :ok <- validate_keyword_list(opts),
         timeout <- get_opt(opts, :timeout, @default_resolve_timeout),
         family <- get_opt(opts, :family, :any),
         :ok <- validate_timeout(timeout),
         :ok <- validate_family(family) do
      {:ok, [timeout: timeout, family: family]}
    end
  end

  defp parse_resolve_address_opts(opts) do
    with :ok <- validate_keyword_list(opts),
         timeout <- get_opt(opts, :timeout, @default_resolve_timeout),
         interface_index <- get_opt(opts, :interface_index, 0),
         :ok <- validate_timeout(timeout),
         :ok <- validate_non_neg_integer(interface_index, :interface_index) do
      {:ok, [timeout: timeout, interface_index: interface_index]}
    end
  end

  defp validate_instance(%Instance{
         name: name,
         type: type,
         domain: domain,
         interface_index: interface_index
       }) do
    with :ok <- validate_non_empty_binary(name, :name),
         :ok <- validate_non_empty_binary(type, :type),
         :ok <- validate_binary(domain, :domain) do
      validate_non_neg_integer(interface_index, :interface_index)
    end
  end

  defp validate_keyword_list(opts), do: do_validate_keyword_list(opts, opts)

  defp do_validate_keyword_list([], _orig), do: :ok

  defp do_validate_keyword_list([{key, _val} | rest], orig) when is_atom(key) do
    do_validate_keyword_list(rest, orig)
  end

  defp do_validate_keyword_list(_invalid, orig) do
    {:error, Error.new(:invalid_option, {:opts, orig})}
  end

  defp validate_record(%Record{
         name: name,
         type: rr_type,
         class: rr_class,
         rdata: rdata,
         ttl: ttl,
         interface_index: interface_index
       }) do
    with :ok <- validate_non_empty_binary(name, :name),
         :ok <- validate_rr_type(rr_type),
         :ok <- validate_rr_class(rr_class),
         :ok <- validate_binary(rdata, :rdata),
         :ok <- validate_non_neg_integer(ttl, :ttl) do
      validate_non_neg_integer(interface_index, :interface_index)
    end
  end

  defp validate_non_empty_binary(val, _key) when is_binary(val) and byte_size(val) > 0, do: :ok
  defp validate_non_empty_binary(val, key), do: {:error, Error.new(:invalid_option, {key, val})}

  defp validate_binary(val, _key) when is_binary(val), do: :ok
  defp validate_binary(val, key), do: {:error, Error.new(:invalid_option, {key, val})}

  defp validate_optional_binary(nil, _key), do: :ok
  defp validate_optional_binary(val, _key) when is_binary(val), do: :ok
  defp validate_optional_binary(val, key), do: {:error, Error.new(:invalid_option, {key, val})}

  defp validate_port(port) when is_integer(port) and port >= 0 and port <= @max_u16, do: :ok
  defp validate_port(port), do: {:error, Error.new(:invalid_option, {:port, port})}

  defp validate_non_neg_integer(val, _key) when is_integer(val) and val >= 0, do: :ok
  defp validate_non_neg_integer(val, key), do: {:error, Error.new(:invalid_option, {key, val})}

  defp validate_boolean(val, _key) when is_boolean(val), do: :ok
  defp validate_boolean(val, key), do: {:error, Error.new(:invalid_option, {key, val})}

  defp validate_owner(pid) when is_pid(pid), do: :ok
  defp validate_owner(other), do: {:error, Error.new(:invalid_option, {:owner, other})}

  defp validate_subtypes([]), do: :ok

  defp validate_subtypes([subtype | rest]) when is_binary(subtype) and byte_size(subtype) > 0 do
    validate_subtypes(rest)
  end

  defp validate_subtypes(other), do: {:error, Error.new(:invalid_option, {:subtypes, other})}

  defp validate_domain_browse_type(:browse), do: :ok
  defp validate_domain_browse_type(:register), do: :ok

  defp validate_domain_browse_type(other),
    do: {:error, Error.new(:invalid_option, {:type, other})}

  defp validate_family(:any), do: :ok
  defp validate_family(:inet), do: :ok
  defp validate_family(:inet6), do: :ok
  defp validate_family(other), do: {:error, Error.new(:invalid_option, {:family, other})}

  defp validate_timeout(:infinity), do: :ok
  defp validate_timeout(ms) when is_integer(ms) and ms >= 0, do: :ok
  defp validate_timeout(other), do: {:error, Error.new(:invalid_option, {:timeout, other})}

  defp validate_rr_type(t) when t in [:a, :aaaa, :txt, :ptr, :srv, :cname], do: :ok
  defp validate_rr_type(t) when is_integer(t) and t >= 0 and t <= @max_u16, do: :ok
  defp validate_rr_type(other), do: {:error, Error.new(:invalid_option, {:type, other})}

  defp validate_rr_class(:in), do: :ok
  defp validate_rr_class(c) when is_integer(c) and c >= 0 and c <= @max_u16, do: :ok
  defp validate_rr_class(other), do: {:error, Error.new(:invalid_option, {:class, other})}

  defp call_timeout_from_opts(opts) do
    case get_opt(opts, :timeout, @default_resolve_timeout) do
      :infinity -> :infinity
      ms when is_integer(ms) and ms >= 0 -> ms + @call_timeout_grace
      _invalid -> @default_call_timeout
    end
  end

  defp get_opt([], _key, default), do: default
  defp get_opt([{key, val} | _rest], key, _default), do: val
  defp get_opt([_other | rest], key, default), do: get_opt(rest, key, default)
  defp get_opt(_improper_tail, _key, default), do: default
end
