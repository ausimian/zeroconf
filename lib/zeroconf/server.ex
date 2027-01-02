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
  @max_timeout 0xFFFF_FFFF
  @max_abandoned_pending 4_096

  @type deadline ::
          :infinity
          | {:relative, non_neg_integer()}
          | {:monotonic, integer(), boolean()}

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
          timer_ref: reference() | nil,
          deadline: deadline(),
          use_handoff?: boolean(),
          call_token: reference() | nil
        }

  @type provisional_handoff :: %{
          ref: reference(),
          owner: pid(),
          mon_ref: reference(),
          buffered_events: [Backend.event()]
        }

  @type t :: %__MODULE__{
          backend: module(),
          backend_state: Backend.state(),
          registry: Registry.t(),
          pending: %{optional(Backend.token()) => pending_entry()},
          pending_monitors: %{optional(reference()) => Backend.token()},
          pending_order: [Backend.token()],
          abandoned_pending: %{optional(Backend.token()) => true},
          provisional_handoffs: %{optional(reference()) => provisional_handoff()},
          provisional_monitors: %{optional(reference()) => reference()}
        }

  defstruct [
    :backend,
    :backend_state,
    registry: %Registry{},
    pending: %{},
    pending_monitors: %{},
    pending_order: [],
    abandoned_pending: %{},
    provisional_handoffs: %{},
    provisional_monitors: %{}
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
  unknown, already-cancelled, or terminally retired refs without mutating
  server state.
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

  @doc false
  @spec watch_record_until(
          GenServer.server(),
          String.t(),
          Record.rr_type(),
          keyword(),
          deadline(),
          reference() | nil
        ) :: {:ok, reference()} | {:error, Error.t()}
  def watch_record_until(server, name, rr_type, opts, deadline, call_token \\ nil)
      when is_list(opts) do
    call_with_tight_deadline(server, {:watch_record, name, rr_type, opts}, deadline, call_token)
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

  @doc false
  @spec watch_host_until(
          GenServer.server(),
          String.t(),
          keyword(),
          deadline(),
          reference() | nil
        ) :: {:ok, reference()} | {:error, Error.t()}
  def watch_host_until(server, hostname, opts, deadline, call_token \\ nil) when is_list(opts) do
    call_with_tight_deadline(server, {:watch_host, hostname, opts}, deadline, call_token)
  end

  @doc false
  @spec cancel_async(GenServer.server(), reference()) :: :ok
  def cancel_async(server, ref) when is_reference(ref) do
    GenServer.cast(server, {:cancel_async, ref})
  end

  @doc false
  @spec abandon_call(GenServer.server(), reference()) :: :ok
  def abandon_call(server, call_token) when is_reference(call_token) do
    GenServer.cast(server, {:abandon_call, call_token})
  end

  @doc """
  Resolves SRV + TXT metadata for a discovered `%Zeroconf.Instance{}`.
  """
  @spec resolve_service_meta(GenServer.server(), Instance.t(), keyword()) ::
          {:ok, Service.t()} | {:error, Error.t()}
  def resolve_service_meta(server, %Instance{} = instance, opts \\ []) when is_list(opts) do
    call_resolve_with_opts(server, {:resolve_service_meta, instance, opts}, opts)
  end

  @doc """
  Performs a reverse lookup (`ip` → hostname).
  """
  @spec resolve_address(GenServer.server(), :inet.ip_address(), keyword()) ::
          {:ok, String.t()} | {:error, Error.t()}
  def resolve_address(server, ip, opts \\ []) when is_list(opts) do
    call_resolve_with_opts(server, {:resolve_address, ip, opts}, opts)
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

  defp call_resolve_with_opts(server, request, opts) do
    with :ok <- validate_keyword_list(opts),
         timeout <- get_opt(opts, :timeout, @default_resolve_timeout),
         :ok <- validate_timeout(timeout) do
      call_with_pending_timeout(server, request, timeout)
    end
  end

  defp call_with_pending_timeout(server, request, :infinity) do
    call_with_deadline(server, request, :infinity)
  end

  defp call_with_pending_timeout(server, request, 0) do
    deadline = {:monotonic, :erlang.monotonic_time(:millisecond), true}
    call_with_deadline(server, request, deadline)
  end

  defp call_with_pending_timeout(server, request, ms)
       when is_integer(ms) and ms > 0 and ms <= @max_timeout do
    deadline = {:monotonic, :erlang.monotonic_time(:millisecond) + ms, false}
    call_with_deadline(server, request, deadline)
  end

  defp call_with_pending_timeout(_server, _request, other) do
    {:error, Error.new(:invalid_option, {:timeout, other})}
  end

  defp call_with_deadline(server, request, :infinity) do
    case GenServer.call(server, {:with_deadline, :infinity, request}, :infinity) do
      {:zeroconf_handoff, handoff_token, reply} ->
        GenServer.cast(server, {:ack_handoff, handoff_token})
        reply

      other ->
        other
    end
  end

  defp call_with_deadline(server, request, deadline) do
    call_token = make_ref()
    gen_timeout = gen_call_timeout_for_deadline(deadline)

    try do
      case GenServer.call(
             server,
             {:with_deadline_token, deadline, call_token, request},
             gen_timeout
           ) do
        {:zeroconf_handoff, handoff_token, reply} ->
          GenServer.cast(server, {:ack_handoff, handoff_token})
          reply

        other ->
          other
      end
    catch
      :exit, {:timeout, _reason} ->
        GenServer.cast(server, {:abandon_call, call_token})
        {:error, Error.new(:timeout, request_op(request))}
    end
  end

  defp request_op({:register_service, _opts}), do: :register_service
  defp request_op({:update_service_txt, _ref, _txt}), do: :update_service_txt
  defp request_op({:register_alias, _hostname, _ip, _opts}), do: :register_alias
  defp request_op({:register_record, _record, _opts}), do: :register_record
  defp request_op({:update_record, _ref, _rdata, _opts}), do: :update_record
  defp request_op({:browse_services, _type, _opts}), do: :browse_services
  defp request_op({:browse_service_types, _opts}), do: :browse_service_types
  defp request_op({:browse_domains, _opts}), do: :browse_domains
  defp request_op({:watch_record, _name, _rr_type, _opts}), do: :watch_record
  defp request_op({:watch_host, _hostname, _opts}), do: :watch_host
  defp request_op({:resolve_service_meta, _instance, _opts}), do: :resolve_service
  defp request_op({:resolve_address, _ip, _opts}), do: :resolve_address
  defp request_op({:reconfirm_record, _record}), do: :reconfirm_record

  defp call_with_tight_deadline(server, request, :infinity, _call_token) do
    call_with_deadline(server, request, :infinity)
  end

  defp call_with_tight_deadline(server, request, deadline, call_token) do
    gen_timeout = tight_gen_call_timeout_for_deadline(deadline)

    msg =
      if call_token == nil do
        {:with_deadline, deadline, request}
      else
        {:with_deadline_token, deadline, call_token, request}
      end

    case GenServer.call(server, msg, gen_timeout) do
      {:zeroconf_handoff, handoff_token, reply} ->
        GenServer.cast(server, {:ack_handoff, handoff_token})
        reply

      other ->
        other
    end
  end

  defp gen_call_timeout_for_deadline({:monotonic, deadline_ms, _zero_ok?}) do
    remaining = max(deadline_ms - :erlang.monotonic_time(:millisecond), 0)
    min(remaining + @call_timeout_grace, @max_timeout)
  end

  defp tight_gen_call_timeout_for_deadline({:relative, ms}) when is_integer(ms) and ms >= 0 do
    min(ms, @max_timeout)
  end

  defp tight_gen_call_timeout_for_deadline({:monotonic, deadline_ms, _zero_ok?}) do
    min(max(deadline_ms - :erlang.monotonic_time(:millisecond), 0), @max_timeout)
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

        next_state =
          drop_provisional_handoff_for_ref(
            %{state | registry: next_registry, backend_state: next_backend_state},
            ref
          )

        {:reply, :ok, next_state}
    end
  end

  def handle_call({:with_deadline_token, deadline, call_token, request}, from, state) do
    with :ok <- validate_deadline(deadline),
         :ok <- validate_call_token(call_token) do
      handle_request(request, from, {deadline, true, call_token}, state)
    else
      {:error, err} -> {:reply, {:error, err}, state}
    end
  end

  def handle_call({:with_deadline, deadline, request}, from, state) do
    case validate_deadline(deadline) do
      :ok -> handle_request(request, from, {deadline, true, nil}, state)
      {:error, err} -> {:reply, {:error, err}, state}
    end
  end

  def handle_call({:with_timeout, pending_timeout, request}, from, state) do
    case validate_timeout(pending_timeout) do
      :ok ->
        handle_request(request, from, {relative_deadline(pending_timeout), false, nil}, state)

      {:error, err} ->
        {:reply, {:error, err}, state}
    end
  end

  def handle_call(request, from, state) do
    handle_request(request, from, {{:relative, @default_pending_timeout}, false, nil}, state)
  end

  @impl GenServer
  def handle_cast({:ack_handoff, handoff_token}, state) do
    case :maps.take(handoff_token, state.provisional_handoffs) do
      :error ->
        {:noreply, state}

      {%{ref: ref, owner: owner, mon_ref: mon_ref, buffered_events: buffered_events},
       next_handoffs} ->
        Process.demonitor(mon_ref, [:flush])
        send_buffered_events(owner, ref, reverse_list(buffered_events, []))

        {:noreply,
         %{
           state
           | provisional_handoffs: next_handoffs,
             provisional_monitors: Map.delete(state.provisional_monitors, mon_ref)
         }}
    end
  end

  def handle_cast({:cancel_async, ref}, state) do
    {:noreply, cancel_registered_ref(state, ref)}
  end

  def handle_cast({:abandon_call, call_token}, state) do
    case :maps.take(call_token, state.provisional_handoffs) do
      {%{ref: ref, mon_ref: mon_ref}, next_handoffs} ->
        Process.demonitor(mon_ref, [:flush])

        next_state = %{
          state
          | provisional_handoffs: next_handoffs,
            provisional_monitors: Map.delete(state.provisional_monitors, mon_ref)
        }

        {:noreply, cancel_registered_ref(next_state, ref)}

      :error ->
        {:noreply, abandon_pending_by_call_token(state, call_token)}
    end
  end

  def handle_cast(_msg, state) do
    {:noreply, state}
  end

  defp handle_request(
         {:register_service, opts},
         {caller_pid, _tag} = from,
         {deadline, _use_handoff?, _call_token} = call_ctx,
         state
       )
       when is_list(opts) do
    with {:ok, owner, backend_opts} <- parse_register_service_opts(opts, caller_pid),
         :ok <- check_handle_admission(state, deadline, :register_service) do
      dispatch_service_registration(
        state,
        from,
        owner,
        put_deadline_opt(backend_opts, deadline),
        call_ctx
      )
    else
      {:error, err} ->
        {:reply, {:error, err}, state}
    end
  end

  defp handle_request(
         {:update_service_txt, ref, txt},
         from,
         {deadline, _use_handoff?, _call_token} = call_ctx,
         state
       ) do
    with {:ok, %{backend_ref: backend_ref}} <- fetch_handle(state.registry, ref),
         {:ok, _encoded} <- Txt.encode_entries(txt) do
      if deadline_expired?(deadline) do
        {:reply, {:error, Error.new(:timeout, :update_service_txt)}, state}
      else
        dispatch_plain_ok(
          state,
          from,
          :update_service_txt,
          call_ctx,
          state.backend.update_service_txt(backend_ref, txt, state.backend_state)
        )
      end
    else
      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  defp handle_request(
         {:register_alias, hostname, ip, opts},
         {caller_pid, _tag} = from,
         {deadline, _use_handoff?, _call_token} = call_ctx,
         state
       )
       when is_list(opts) do
    with :ok <- validate_non_empty_binary(hostname, :hostname),
         {:ok, _type, _rdata} <- Rdata.encode_ip(ip),
         {:ok, owner, backend_opts} <- parse_register_alias_opts(opts, caller_pid),
         :ok <- check_handle_admission(state, deadline, :register_alias) do
      dispatch_tracked_handle(
        state,
        from,
        :register_alias,
        owner,
        call_ctx,
        state.backend.register_alias(
          hostname,
          ip,
          put_deadline_opt(backend_opts, deadline),
          state.backend_state
        )
      )
    else
      {:error, err} ->
        {:reply, {:error, err}, state}
    end
  end

  defp handle_request(
         {:register_record, %Record{} = record, opts},
         {caller_pid, _tag} = from,
         {deadline, _use_handoff?, _call_token} = call_ctx,
         state
       )
       when is_list(opts) do
    with :ok <- validate_record(record),
         {:ok, owner, backend_opts} <- parse_register_record_opts(opts, caller_pid),
         :ok <- check_handle_admission(state, deadline, :register_record) do
      dispatch_tracked_handle(
        state,
        from,
        :register_record,
        owner,
        call_ctx,
        state.backend.register_record(
          record,
          put_deadline_opt(backend_opts, deadline),
          state.backend_state
        )
      )
    else
      {:error, err} ->
        {:reply, {:error, err}, state}
    end
  end

  defp handle_request(
         {:update_record, ref, rdata, opts},
         from,
         {deadline, _use_handoff?, _call_token} = call_ctx,
         state
       )
       when is_list(opts) do
    with {:ok, %{backend_ref: backend_ref}} <- fetch_handle(state.registry, ref),
         :ok <- validate_binary(rdata, :rdata),
         {:ok, backend_opts} <- parse_update_record_opts(opts) do
      if deadline_expired?(deadline) do
        {:reply, {:error, Error.new(:timeout, :update_record)}, state}
      else
        dispatch_plain_ok(
          state,
          from,
          :update_record,
          call_ctx,
          state.backend.update_record(
            backend_ref,
            rdata,
            put_deadline_opt(backend_opts, deadline),
            state.backend_state
          )
        )
      end
    else
      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  defp handle_request(
         {:browse_services, type, opts},
         {caller_pid, _tag} = from,
         {deadline, _use_handoff?, _call_token} = call_ctx,
         state
       )
       when is_list(opts) do
    with :ok <- validate_non_empty_binary(type, :type),
         {:ok, owner, backend_opts} <- parse_browse_domain_if_opts(opts, caller_pid),
         :ok <- check_handle_admission(state, deadline, :browse_services) do
      dispatch_tracked_handle(
        state,
        from,
        :browse_services,
        owner,
        call_ctx,
        state.backend.browse_services(
          type,
          put_deadline_opt(backend_opts, deadline),
          state.backend_state
        )
      )
    else
      {:error, err} ->
        {:reply, {:error, err}, state}
    end
  end

  defp handle_request(
         {:browse_service_types, opts},
         {caller_pid, _tag} = from,
         {deadline, _use_handoff?, _call_token} = call_ctx,
         state
       )
       when is_list(opts) do
    with {:ok, owner, backend_opts} <- parse_browse_domain_if_opts(opts, caller_pid),
         :ok <- check_handle_admission(state, deadline, :browse_service_types) do
      dispatch_tracked_handle(
        state,
        from,
        :browse_service_types,
        owner,
        call_ctx,
        state.backend.browse_service_types(
          put_deadline_opt(backend_opts, deadline),
          state.backend_state
        )
      )
    else
      {:error, err} ->
        {:reply, {:error, err}, state}
    end
  end

  defp handle_request(
         {:browse_domains, opts},
         {caller_pid, _tag} = from,
         {deadline, _use_handoff?, _call_token} = call_ctx,
         state
       )
       when is_list(opts) do
    with {:ok, owner, backend_opts} <- parse_browse_domains_opts(opts, caller_pid),
         :ok <- check_handle_admission(state, deadline, :browse_domains) do
      dispatch_tracked_handle(
        state,
        from,
        :browse_domains,
        owner,
        call_ctx,
        state.backend.browse_domains(
          put_deadline_opt(backend_opts, deadline),
          state.backend_state
        )
      )
    else
      {:error, err} ->
        {:reply, {:error, err}, state}
    end
  end

  defp handle_request(
         {:watch_record, name, rr_type, opts},
         {caller_pid, _tag} = from,
         {deadline, _use_handoff?, _call_token} = call_ctx,
         state
       )
       when is_list(opts) do
    with :ok <- validate_non_empty_binary(name, :name),
         :ok <- validate_rr_type(rr_type),
         {:ok, owner, backend_opts} <- parse_watch_record_opts(opts, caller_pid),
         :ok <- check_handle_admission(state, deadline, :watch_record) do
      dispatch_tracked_handle(
        state,
        from,
        :watch_record,
        owner,
        call_ctx,
        state.backend.watch_record(
          name,
          rr_type,
          put_deadline_opt(backend_opts, deadline),
          state.backend_state
        )
      )
    else
      {:error, err} ->
        {:reply, {:error, err}, state}
    end
  end

  defp handle_request(
         {:watch_host, hostname, opts},
         {caller_pid, _tag} = from,
         {deadline, _use_handoff?, _call_token} = call_ctx,
         state
       )
       when is_list(opts) do
    with :ok <- validate_non_empty_binary(hostname, :hostname),
         {:ok, owner, backend_opts} <- parse_watch_host_opts(opts, caller_pid),
         :ok <- check_handle_admission(state, deadline, :watch_host) do
      dispatch_tracked_handle(
        state,
        from,
        :watch_host,
        owner,
        call_ctx,
        state.backend.watch_host(
          hostname,
          put_deadline_opt(backend_opts, deadline),
          state.backend_state
        )
      )
    else
      {:error, err} ->
        {:reply, {:error, err}, state}
    end
  end

  defp handle_request(
         {:resolve_service_meta, %Instance{} = instance, opts},
         from,
         {deadline, use_handoff?, call_token},
         state
       )
       when is_list(opts) do
    with :ok <- validate_instance(instance),
         {:ok, backend_opts} <- parse_resolve_service_opts(opts) do
      effective_deadline =
        resolve_effective_deadline(
          deadline,
          use_handoff?,
          get_opt(backend_opts, :timeout, @default_resolve_timeout)
        )

      if deadline_expired?(effective_deadline) do
        {:reply, {:error, Error.new(:timeout, :resolve_service)}, state}
      else
        dispatch_resolve_service_meta(
          state,
          from,
          {effective_deadline, use_handoff?, call_token},
          state.backend.resolve_service_meta(
            instance,
            put_deadline_opt(backend_opts, effective_deadline),
            state.backend_state
          )
        )
      end
    else
      {:error, err} ->
        {:reply, {:error, err}, state}
    end
  end

  defp handle_request(
         {:resolve_address, ip, opts},
         from,
         {deadline, use_handoff?, call_token},
         state
       )
       when is_list(opts) do
    with {:ok, _type, _rdata} <- Rdata.encode_ip(ip),
         {:ok, backend_opts} <- parse_resolve_address_opts(opts) do
      effective_deadline =
        resolve_effective_deadline(
          deadline,
          use_handoff?,
          get_opt(backend_opts, :timeout, @default_resolve_timeout)
        )

      if deadline_expired?(effective_deadline) do
        {:reply, {:error, Error.new(:timeout, :resolve_address)}, state}
      else
        dispatch_resolve_address(
          state,
          from,
          {effective_deadline, use_handoff?, call_token},
          state.backend.resolve_address(
            ip,
            put_deadline_opt(backend_opts, effective_deadline),
            state.backend_state
          )
        )
      end
    else
      {:error, err} ->
        {:reply, {:error, err}, state}
    end
  end

  defp handle_request(
         {:reconfirm_record, %Record{} = record},
         from,
         {deadline, _use_handoff?, _call_token} = call_ctx,
         state
       ) do
    case validate_record(record) do
      :ok ->
        if deadline_expired?(deadline) do
          {:reply, {:error, Error.new(:timeout, :reconfirm_record)}, state}
        else
          dispatch_reconfirm(record, from, call_ctx, state)
        end

      {:error, err} ->
        {:reply, {:error, err}, state}
    end
  end

  defp handle_request(request, _from, _call_ctx, state) do
    {:reply, {:error, Error.new(:invalid_option, {:request, request})}, state}
  end

  @impl GenServer
  def handle_info({:zeroconf_pending_timeout, pending_id, token}, state) do
    case Map.fetch(state.pending, token) do
      {:ok, %{id: ^pending_id}} ->
        {:ok, entry, next_state} = take_pending(state, token)
        Process.demonitor(entry.mon_ref, [:flush])
        final_state = retire_abandoned_pending(next_state, token, entry.kind)
        GenServer.reply(entry.from, {:error, Error.new(:timeout, entry.op)})
        {:noreply, final_state}

      _other ->
        {:noreply, state}
    end
  end

  def handle_info({:DOWN, mon_ref, :process, _pid, _reason} = msg, state) do
    case Registry.owner_down(state.registry, mon_ref) do
      {[], _unchanged} ->
        handle_non_owner_down(mon_ref, msg, state)

      {entries, next_registry} ->
        next_backend_state = cancel_entries(entries, state.backend, state.backend_state)

        next_state =
          drop_provisional_handoffs_for_entries(
            %{state | registry: next_registry, backend_state: next_backend_state},
            entries
          )

        {:noreply, next_state}
    end
  end

  def handle_info(msg, state) do
    forward_backend_info(msg, state)
  end

  @impl GenServer
  def terminate(reason, %__MODULE__{backend: backend, backend_state: backend_state} = state) do
    cleanup_pending_resources(state.pending_order, state.pending)
    cleanup_provisional_monitors(state.provisional_monitors)
    backend.terminate(reason, backend_state)
    :ok
  end

  # ---------------------------------------------------------------------------
  # Ownership & routing helpers (plain recursion; no Enum/Keyword dispatch)
  # ---------------------------------------------------------------------------

  defp check_handle_admission(state, deadline, op) do
    cond do
      deadline_expired?(deadline) ->
        {:error, Error.new(:timeout, op)}

      map_size(state.abandoned_pending) >= @max_abandoned_pending ->
        {:error, Error.new(:invalid_state, :abandoned_pending_limit)}

      true ->
        :ok
    end
  end

  defp dispatch_service_registration(state, from, owner, backend_opts, call_ctx) do
    case state.backend.register_service(backend_opts, state.backend_state) do
      {:ok, backend_ref, %Service{} = service, next_bs} ->
        finish_sync_handle(
          %{state | backend_state: next_bs},
          from,
          :register_service,
          owner,
          backend_ref,
          call_ctx,
          fn ref -> {:ok, ref, service} end
        )

      {:pending, token, next_bs} ->
        register_pending(
          %{state | backend_state: next_bs},
          token,
          :register_service,
          {:register_service, owner},
          from,
          call_ctx
        )

      {:error, reason, next_bs} ->
        {:reply, {:error, reason}, %{state | backend_state: next_bs}}
    end
  end

  defp dispatch_reconfirm(record, from, call_ctx, state) do
    if function_exported?(state.backend, :reconfirm_record, 2) do
      dispatch_plain_ok(
        state,
        from,
        :reconfirm_record,
        call_ctx,
        state.backend.reconfirm_record(record, state.backend_state)
      )
    else
      {:reply, {:error, Error.new(:unsupported)}, state}
    end
  end

  defp dispatch_resolve_service_meta(
         state,
         _from,
         _call_ctx,
         {:ok, %Service{} = service, next_bs}
       ) do
    {:reply, {:ok, service}, %{state | backend_state: next_bs}}
  end

  defp dispatch_resolve_service_meta(
         state,
         from,
         call_ctx,
         {:pending, token, next_bs}
       ) do
    register_pending(
      %{state | backend_state: next_bs},
      token,
      :resolve_service,
      {:value, :resolve_service},
      from,
      call_ctx
    )
  end

  defp dispatch_resolve_service_meta(
         state,
         _from,
         _call_ctx,
         {:error, err, next_bs}
       ) do
    {:reply, {:error, err}, %{state | backend_state: next_bs}}
  end

  defp dispatch_resolve_address(state, _from, _call_ctx, {:ok, hostname, next_bs}) do
    {:reply, {:ok, hostname}, %{state | backend_state: next_bs}}
  end

  defp dispatch_resolve_address(state, from, call_ctx, {:pending, token, next_bs}) do
    register_pending(
      %{state | backend_state: next_bs},
      token,
      :resolve_address,
      {:value, :resolve_address},
      from,
      call_ctx
    )
  end

  defp dispatch_resolve_address(state, _from, _call_ctx, {:error, err, next_bs}) do
    {:reply, {:error, err}, %{state | backend_state: next_bs}}
  end

  defp dispatch_plain_ok(state, _from, _op, _call_ctx, {:ok, next_bs}) do
    {:reply, :ok, %{state | backend_state: next_bs}}
  end

  defp dispatch_plain_ok(state, from, op, call_ctx, {:pending, token, next_bs}) do
    register_pending(
      %{state | backend_state: next_bs},
      token,
      op,
      :ok,
      from,
      call_ctx
    )
  end

  defp dispatch_plain_ok(state, _from, _op, _call_ctx, {:error, err, next_bs}) do
    {:reply, {:error, err}, %{state | backend_state: next_bs}}
  end

  defp dispatch_tracked_handle(
         state,
         from,
         op,
         owner,
         call_ctx,
         {:ok, backend_ref, next_bs}
       ) do
    finish_sync_handle(
      %{state | backend_state: next_bs},
      from,
      op,
      owner,
      backend_ref,
      call_ctx,
      fn ref -> {:ok, ref} end
    )
  end

  defp dispatch_tracked_handle(
         state,
         from,
         op,
         owner,
         call_ctx,
         {:pending, token, next_bs}
       ) do
    register_pending(
      %{state | backend_state: next_bs},
      token,
      op,
      {:tracked_handle, owner},
      from,
      call_ctx
    )
  end

  defp dispatch_tracked_handle(
         state,
         _from,
         _op,
         _owner,
         _call_ctx,
         {:error, reason, next_bs}
       ) do
    {:reply, {:error, reason}, %{state | backend_state: next_bs}}
  end

  defp finish_sync_handle(
         state,
         {caller_pid, _tag} = from,
         op,
         owner,
         backend_ref,
         {deadline, _use_handoff?, _call_token} = call_ctx,
         reply_fn
       ) do
    cond do
      not alive_local?(caller_pid) ->
        next_bs =
          cancel_untracked_handle(
            backend_ref,
            state.registry,
            state.backend,
            state.backend_state,
            %{}
          )

        {:noreply, %{state | backend_state: next_bs}}

      deadline_expired?(deadline) ->
        next_bs =
          cancel_untracked_handle(
            backend_ref,
            state.registry,
            state.backend,
            state.backend_state,
            %{}
          )

        {:reply, {:error, Error.new(:timeout, op)}, %{state | backend_state: next_bs}}

      true ->
        reply_sync_handle(state, from, owner, backend_ref, call_ctx, reply_fn)
    end
  end

  defp reply_sync_handle(
         state,
         {caller_pid, _tag},
         owner,
         backend_ref,
         {_deadline, use_handoff?, call_token},
         reply_fn
       ) do
    case track_handle(state, backend_ref, owner) do
      {:ok, ref, tracked_state} ->
        public_reply = reply_fn.(ref)

        if use_handoff? and (caller_pid !== owner or call_token != nil) do
          caller_mon = Process.monitor(caller_pid)

          {handoff_token, handoff_state} =
            register_provisional_handoff(tracked_state, ref, owner, caller_mon, call_token)

          {:reply, {:zeroconf_handoff, handoff_token, public_reply}, handoff_state}
        else
          {:reply, public_reply, tracked_state}
        end

      {:error, err, unchanged_state} ->
        {:reply, {:error, err}, unchanged_state}
    end
  end

  defp register_pending(
         state,
         token,
         op,
         kind,
         {caller_pid, _tag} = from,
         {deadline, use_handoff?, call_token}
       ) do
    if Map.has_key?(state.pending, token) do
      {:reply, {:error, Error.new(:invalid_state, {:duplicate_pending_token, token})}, state}
    else
      pending_id = make_ref()
      mon_ref = Process.monitor(caller_pid)
      timer_ref = start_pending_timer(pending_id, token, timer_ms_for_deadline(deadline))

      entry = %{
        id: pending_id,
        token: token,
        op: op,
        kind: kind,
        from: from,
        mon_ref: mon_ref,
        timer_ref: timer_ref,
        deadline: deadline,
        use_handoff?: use_handoff?,
        call_token: call_token
      }

      next_state = %{
        state
        | pending: Map.put(state.pending, token, entry),
          pending_monitors: Map.put(state.pending_monitors, mon_ref, token),
          pending_order: [token | state.pending_order],
          abandoned_pending: Map.delete(state.abandoned_pending, token)
      }

      {:noreply, next_state}
    end
  end

  defp handle_non_owner_down(mon_ref, msg, state) do
    case :maps.take(mon_ref, state.provisional_monitors) do
      {handoff_token, next_prov_monitors} ->
        rollback_provisional_handoff(
          %{state | provisional_monitors: next_prov_monitors},
          handoff_token
        )

      :error ->
        handle_pending_caller_down(mon_ref, msg, state)
    end
  end

  defp rollback_provisional_handoff(state, handoff_token) do
    case :maps.take(handoff_token, state.provisional_handoffs) do
      :error ->
        {:noreply, state}

      {%{ref: ref}, next_handoffs} ->
        next_state = %{state | provisional_handoffs: next_handoffs}
        {:noreply, cancel_registered_ref(next_state, ref)}
    end
  end

  defp cancel_registered_ref(%__MODULE__{registry: registry} = state, ref) do
    case Registry.cancel(registry, ref) do
      :error ->
        state

      {:ok, entry, action, next_registry} ->
        if action == :demonitor do
          Process.demonitor(entry.mon_ref, [:flush])
        end

        {:ok, next_bs} = state.backend.cancel(entry.backend_ref, state.backend_state)

        drop_provisional_handoff_for_ref(
          %{state | registry: next_registry, backend_state: next_bs},
          ref
        )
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

            final_state =
              retire_abandoned_pending(
                %{state_no_mon | pending: next_pending, pending_order: next_order},
                token,
                entry.kind
              )

            {:noreply, final_state}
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

        flushed = flush_all_provisional_handoffs(after_events)
        final_state = fail_all_pending(flushed, disconnect_error(reason))
        {:stop, reason, final_state}
    end
  end

  defp process_backend_events([], state), do: state

  defp process_backend_events(events, state) do
    batch_retired = collect_batch_terminal_handles(events, %{})
    do_process_backend_events(events, batch_retired, %{}, state)
  end

  defp collect_batch_terminal_handles([], acc), do: acc

  defp collect_batch_terminal_handles([{:terminal_event, backend_ref, _payload} | rest], acc) do
    collect_batch_terminal_handles(rest, Map.put(acc, backend_ref, true))
  end

  defp collect_batch_terminal_handles([_other | rest], acc) do
    collect_batch_terminal_handles(rest, acc)
  end

  defp do_process_backend_events([], _batch_retired, _deferred_terminals, state), do: state

  defp do_process_backend_events(
         [{:event, backend_ref, payload} | rest],
         batch_retired,
         deferred_terminals,
         state
       ) do
    next_state =
      case Registry.lookup_by_backend_ref(state.registry, backend_ref) do
        {:ok, %{ref: ref, owner: owner}} ->
          route_or_buffer_event(state, ref, owner, payload)

        :error ->
          state
      end

    do_process_backend_events(rest, batch_retired, deferred_terminals, next_state)
  end

  defp do_process_backend_events(
         [{:terminal_event, backend_ref, payload} | rest],
         batch_retired,
         deferred_terminals,
         state
       ) do
    case Registry.lookup_by_backend_ref(state.registry, backend_ref) do
      {:ok, %{ref: ref, owner: owner}} ->
        next_state = retire_terminal_handle(state, ref, owner, payload)
        do_process_backend_events(rest, batch_retired, deferred_terminals, next_state)

      :error ->
        next_deferred =
          if Map.has_key?(deferred_terminals, backend_ref) do
            deferred_terminals
          else
            Map.put(deferred_terminals, backend_ref, payload)
          end

        do_process_backend_events(rest, batch_retired, next_deferred, state)
    end
  end

  defp do_process_backend_events(
         [{:pending_reply, token, result} | rest],
         batch_retired,
         deferred_terminals,
         state
       ) do
    next_state = complete_pending(state, token, result, batch_retired, deferred_terminals)
    next_deferred = drop_deferred_for_reply(deferred_terminals, result)
    do_process_backend_events(rest, batch_retired, next_deferred, next_state)
  end

  defp do_process_backend_events(
         [{:pending_retired, token} | rest],
         batch_retired,
         deferred_terminals,
         state
       ) do
    next_state = %{state | abandoned_pending: Map.delete(state.abandoned_pending, token)}
    do_process_backend_events(rest, batch_retired, deferred_terminals, next_state)
  end

  defp do_process_backend_events([_other | rest], batch_retired, deferred_terminals, state) do
    do_process_backend_events(rest, batch_retired, deferred_terminals, state)
  end

  defp drop_deferred_for_reply(deferred_terminals, _result)
       when map_size(deferred_terminals) == 0,
       do: deferred_terminals

  defp drop_deferred_for_reply(deferred_terminals, {:handle, backend_ref}),
    do: Map.delete(deferred_terminals, backend_ref)

  defp drop_deferred_for_reply(deferred_terminals, {:service_registered, backend_ref, _svc}),
    do: Map.delete(deferred_terminals, backend_ref)

  defp drop_deferred_for_reply(deferred_terminals, _other), do: deferred_terminals

  defp complete_pending(state, token, result, batch_retired, deferred_terminals) do
    case take_pending(state, token) do
      :error ->
        handle_abandoned_late_reply(state, token, result, batch_retired)

      {:ok, entry, next_state} ->
        cancel_timer_safe(entry.timer_ref)
        {caller_pid, _tag} = entry.from

        cond do
          not alive_local?(caller_pid) ->
            Process.demonitor(entry.mon_ref, [:flush])

            next_bs =
              cancel_late_handle(
                result,
                next_state.registry,
                next_state.backend,
                next_state.backend_state,
                batch_retired
              )

            %{next_state | backend_state: next_bs}

          pending_deadline_expired?(entry.deadline) ->
            Process.demonitor(entry.mon_ref, [:flush])

            next_bs =
              cancel_late_handle(
                result,
                next_state.registry,
                next_state.backend,
                next_state.backend_state,
                batch_retired
              )

            GenServer.reply(entry.from, {:error, Error.new(:timeout, entry.op)})
            %{next_state | backend_state: next_bs}

          true ->
            deliver_pending_reply(next_state, entry, result, batch_retired, deferred_terminals)
        end
    end
  end

  defp handle_abandoned_late_reply(state, token, result, batch_retired) do
    case :maps.take(token, state.abandoned_pending) do
      :error ->
        state

      {true, next_abandoned} ->
        next_bs =
          cancel_late_handle(
            result,
            state.registry,
            state.backend,
            state.backend_state,
            batch_retired
          )

        %{state | abandoned_pending: next_abandoned, backend_state: next_bs}
    end
  end

  defp deliver_pending_reply(
         state,
         %{kind: {:register_service, owner}} = entry,
         {:service_registered, backend_ref, %Service{} = service},
         batch_retired,
         deferred_terminals
       ) do
    deliver_pending_handle(
      state,
      entry,
      owner,
      backend_ref,
      batch_retired,
      deferred_terminals,
      fn ref -> {:ok, ref, service} end
    )
  end

  defp deliver_pending_reply(
         state,
         %{kind: {:tracked_handle, owner}} = entry,
         {:handle, backend_ref},
         batch_retired,
         deferred_terminals
       ) do
    deliver_pending_handle(
      state,
      entry,
      owner,
      backend_ref,
      batch_retired,
      deferred_terminals,
      fn ref -> {:ok, ref} end
    )
  end

  defp deliver_pending_reply(
         state,
         %{kind: {:value, :resolve_service}, from: from, mon_ref: mon_ref},
         {:value, %Service{} = service},
         _batch_retired,
         _deferred_terminals
       ) do
    Process.demonitor(mon_ref, [:flush])
    GenServer.reply(from, {:ok, service})
    state
  end

  defp deliver_pending_reply(
         state,
         %{kind: {:value, :resolve_address}, from: from, mon_ref: mon_ref},
         {:value, hostname},
         _batch_retired,
         _deferred_terminals
       )
       when is_binary(hostname) do
    Process.demonitor(mon_ref, [:flush])
    GenServer.reply(from, {:ok, hostname})
    state
  end

  defp deliver_pending_reply(
         state,
         %{kind: :ok, from: from, mon_ref: mon_ref},
         :ok,
         _batch_retired,
         _deferred_terminals
       ) do
    Process.demonitor(mon_ref, [:flush])
    GenServer.reply(from, :ok)
    state
  end

  defp deliver_pending_reply(
         state,
         %{from: from, mon_ref: mon_ref},
         {:error, reason},
         _batch_retired,
         _deferred_terminals
       ) do
    Process.demonitor(mon_ref, [:flush])
    GenServer.reply(from, {:error, reason})
    state
  end

  defp deliver_pending_reply(
         state,
         %{from: from, mon_ref: mon_ref},
         unexpected,
         batch_retired,
         _deferred_terminals
       ) do
    Process.demonitor(mon_ref, [:flush])

    next_bs =
      cancel_late_handle(
        unexpected,
        state.registry,
        state.backend,
        state.backend_state,
        batch_retired
      )

    GenServer.reply(
      from,
      {:error, Error.new(:invalid_state, {:unexpected_pending_reply, unexpected})}
    )

    %{state | backend_state: next_bs}
  end

  defp deliver_pending_handle(
         state,
         %{from: from, mon_ref: caller_mon} = entry,
         owner,
         backend_ref,
         batch_retired,
         deferred_terminals,
         reply_fn
       ) do
    if alive_local?(owner) do
      finish_pending_handle(state, entry, owner, backend_ref, deferred_terminals, reply_fn)
    else
      Process.demonitor(caller_mon, [:flush])

      next_bs =
        cancel_untracked_handle(
          backend_ref,
          state.registry,
          state.backend,
          state.backend_state,
          batch_retired
        )

      GenServer.reply(from, {:error, Error.new(:invalid_state, :owner_down)})
      %{state | backend_state: next_bs}
    end
  end

  defp finish_pending_handle(
         state,
         %{from: from, mon_ref: caller_mon} = entry,
         owner,
         backend_ref,
         deferred_terminals,
         reply_fn
       ) do
    case track_handle(state, backend_ref, owner) do
      {:ok, ref, tracked_state} ->
        replied_state =
          reply_pending_tracked_handle(tracked_state, entry, owner, ref, reply_fn.(ref))

        case Map.fetch(deferred_terminals, backend_ref) do
          {:ok, payload} -> retire_terminal_handle(replied_state, ref, owner, payload)
          :error -> replied_state
        end

      {:error, err, unchanged_state} ->
        Process.demonitor(caller_mon, [:flush])
        GenServer.reply(from, {:error, err})
        unchanged_state
    end
  end

  defp reply_pending_tracked_handle(
         tracked_state,
         %{
           from: {caller_pid, _tag} = from,
           mon_ref: caller_mon,
           use_handoff?: true,
           call_token: call_token
         },
         owner,
         ref,
         public_reply
       )
       when caller_pid !== owner or call_token != nil do
    {handoff_token, handoff_state} =
      register_provisional_handoff(tracked_state, ref, owner, caller_mon, call_token)

    GenServer.reply(from, {:zeroconf_handoff, handoff_token, public_reply})
    handoff_state
  end

  defp reply_pending_tracked_handle(
         tracked_state,
         %{from: from, mon_ref: caller_mon},
         _owner,
         _ref,
         public_reply
       ) do
    Process.demonitor(caller_mon, [:flush])
    GenServer.reply(from, public_reply)
    tracked_state
  end

  defp register_provisional_handoff(state, ref, owner, caller_mon, call_token) do
    handoff_token = if call_token == nil, do: make_ref(), else: call_token
    entry = %{ref: ref, owner: owner, mon_ref: caller_mon, buffered_events: []}

    next_state = %{
      state
      | provisional_handoffs: Map.put(state.provisional_handoffs, handoff_token, entry),
        provisional_monitors: Map.put(state.provisional_monitors, caller_mon, handoff_token)
    }

    {handoff_token, next_state}
  end

  defp retire_terminal_handle(state, ref, owner, payload) do
    routed_state = route_or_buffer_event(state, ref, owner, payload)

    case Registry.cancel(routed_state.registry, ref) do
      {:ok, entry, action, next_registry} ->
        if action == :demonitor do
          Process.demonitor(entry.mon_ref, [:flush])
        end

        %{routed_state | registry: next_registry}

      :error ->
        routed_state
    end
  end

  defp route_or_buffer_event(
         %__MODULE__{provisional_handoffs: handoffs} = state,
         ref,
         owner,
         payload
       ) do
    if map_size(handoffs) == 0 do
      Kernel.send(owner, {:zeroconf, ref, payload})
      state
    else
      case find_provisional_token_by_ref(:maps.keys(handoffs), handoffs, ref) do
        :error ->
          Kernel.send(owner, {:zeroconf, ref, payload})
          state

        {:ok, handoff_token, entry} ->
          updated = %{entry | buffered_events: [payload | entry.buffered_events]}
          %{state | provisional_handoffs: Map.put(handoffs, handoff_token, updated)}
      end
    end
  end

  defp send_buffered_events(_owner, _ref, []), do: :ok

  defp send_buffered_events(owner, ref, [payload | rest]) do
    Kernel.send(owner, {:zeroconf, ref, payload})
    send_buffered_events(owner, ref, rest)
  end

  defp flush_all_provisional_handoffs(%__MODULE__{provisional_handoffs: handoffs} = state) do
    if map_size(handoffs) == 0 do
      state
    else
      do_flush_all_provisional_handoffs(:maps.keys(handoffs), handoffs)
      %{state | provisional_handoffs: %{}, provisional_monitors: %{}}
    end
  end

  defp do_flush_all_provisional_handoffs([], _handoffs), do: :ok

  defp do_flush_all_provisional_handoffs([token | rest], handoffs) do
    case Map.fetch(handoffs, token) do
      {:ok, %{ref: ref, owner: owner, mon_ref: mon_ref, buffered_events: buffered_events}} ->
        Process.demonitor(mon_ref, [:flush])
        send_buffered_events(owner, ref, reverse_list(buffered_events, []))

      :error ->
        :ok
    end

    do_flush_all_provisional_handoffs(rest, handoffs)
  end

  defp drop_provisional_handoffs_for_entries(state, []), do: state

  defp drop_provisional_handoffs_for_entries(
         %__MODULE__{provisional_handoffs: handoffs} = state,
         [%{ref: ref} | rest]
       ) do
    if map_size(handoffs) == 0 do
      state
    else
      next_state = drop_provisional_handoff_for_ref(state, ref)
      drop_provisional_handoffs_for_entries(next_state, rest)
    end
  end

  defp drop_provisional_handoff_for_ref(%__MODULE__{provisional_handoffs: handoffs} = state, ref) do
    if map_size(handoffs) == 0 do
      state
    else
      case find_provisional_token_by_ref(:maps.keys(handoffs), handoffs, ref) do
        :error ->
          state

        {:ok, handoff_token, %{mon_ref: mon_ref}} ->
          Process.demonitor(mon_ref, [:flush])

          %{
            state
            | provisional_handoffs: Map.delete(handoffs, handoff_token),
              provisional_monitors: Map.delete(state.provisional_monitors, mon_ref)
          }
      end
    end
  end

  defp find_provisional_token_by_ref([], _handoffs, _ref), do: :error

  defp find_provisional_token_by_ref([token | rest], handoffs, ref) do
    case Map.fetch(handoffs, token) do
      {:ok, %{ref: ^ref} = entry} -> {:ok, token, entry}
      _other -> find_provisional_token_by_ref(rest, handoffs, ref)
    end
  end

  defp abandon_pending_by_call_token(state, call_token) do
    case find_pending_token_by_call_token(state.pending_order, state.pending, call_token) do
      :error ->
        state

      {:ok, backend_token} ->
        case take_pending(state, backend_token) do
          :error ->
            state

          {:ok, entry, next_state} ->
            cancel_timer_safe(entry.timer_ref)
            Process.demonitor(entry.mon_ref, [:flush])
            retire_abandoned_pending(next_state, backend_token, entry.kind)
        end
    end
  end

  defp find_pending_token_by_call_token([], _pending, _call_token), do: :error

  defp find_pending_token_by_call_token([token | rest], pending, call_token) do
    case Map.fetch(pending, token) do
      {:ok, %{call_token: ^call_token}} -> {:ok, token}
      _other -> find_pending_token_by_call_token(rest, pending, call_token)
    end
  end

  defp cleanup_provisional_monitors(provisional_monitors) do
    demonitor_keys(:maps.keys(provisional_monitors))
  end

  defp demonitor_keys([]), do: :ok

  defp demonitor_keys([mon_ref | rest]) do
    Process.demonitor(mon_ref, [:flush])
    demonitor_keys(rest)
  end

  defp handle_creating_kind?({:register_service, _owner}), do: true
  defp handle_creating_kind?({:tracked_handle, _owner}), do: true
  defp handle_creating_kind?(_other), do: false

  defp retire_abandoned_pending(state, token, kind) do
    case cancel_pending_backend(state.backend, token, state.backend_state) do
      {:retired, next_bs} ->
        %{state | backend_state: next_bs}

      {:ok, next_bs} ->
        record_abandoned_pending(%{state | backend_state: next_bs}, token, kind)
    end
  end

  defp record_abandoned_pending(%__MODULE__{abandoned_pending: abandoned} = state, token, kind) do
    if handle_creating_kind?(kind) do
      %{state | abandoned_pending: Map.put(abandoned, token, true)}
    else
      state
    end
  end

  defp relative_deadline(:infinity), do: :infinity
  defp relative_deadline(ms) when is_integer(ms) and ms >= 0, do: {:relative, ms}

  defp resolve_effective_deadline(deadline, true, _opts_timeout), do: deadline

  defp resolve_effective_deadline(_deadline, false, opts_timeout),
    do: relative_deadline(opts_timeout)

  defp validate_deadline(:infinity), do: :ok

  defp validate_deadline({:relative, ms})
       when is_integer(ms) and ms >= 0 and ms <= @max_timeout,
       do: :ok

  defp validate_deadline({:monotonic, deadline_ms, zero_ok?})
       when is_integer(deadline_ms) and is_boolean(zero_ok?),
       do: :ok

  defp validate_deadline(other), do: {:error, Error.new(:invalid_option, {:deadline, other})}

  defp validate_call_token(call_token) when is_reference(call_token), do: :ok

  defp validate_call_token(other),
    do: {:error, Error.new(:invalid_option, {:call_token, other})}

  defp put_deadline_opt(opts, :infinity), do: append_opt(opts, :deadline, :infinity)

  defp put_deadline_opt(opts, {:monotonic, deadline_ms, _zero_ok?}) do
    append_opt(opts, :deadline, deadline_ms)
  end

  defp put_deadline_opt(opts, {:relative, _ms}), do: opts

  defp append_opt([], key, value), do: [{key, value}]
  defp append_opt([head | rest], key, value), do: [head | append_opt(rest, key, value)]

  defp deadline_expired?(:infinity), do: false
  defp deadline_expired?({:relative, _ms}), do: false

  defp deadline_expired?({:monotonic, deadline_ms, true}) do
    :erlang.monotonic_time(:millisecond) > deadline_ms
  end

  defp deadline_expired?({:monotonic, deadline_ms, false}) do
    :erlang.monotonic_time(:millisecond) >= deadline_ms
  end

  defp pending_deadline_expired?(:infinity), do: false
  defp pending_deadline_expired?({:relative, _ms}), do: false

  defp pending_deadline_expired?({:monotonic, deadline_ms, _zero_ok?}) do
    :erlang.monotonic_time(:millisecond) >= deadline_ms
  end

  defp timer_ms_for_deadline(:infinity), do: :infinity
  defp timer_ms_for_deadline({:relative, ms}), do: ms

  defp timer_ms_for_deadline({:monotonic, deadline_ms, _zero_ok?}) do
    min(max(deadline_ms - :erlang.monotonic_time(:millisecond), 0), @max_timeout)
  end

  defp cancel_late_handle(
         {:service_registered, handle, %Service{}},
         registry,
         backend,
         bs,
         batch_retired
       ) do
    cancel_untracked_handle(handle, registry, backend, bs, batch_retired)
  end

  defp cancel_late_handle({:handle, handle}, registry, backend, bs, batch_retired) do
    cancel_untracked_handle(handle, registry, backend, bs, batch_retired)
  end

  defp cancel_late_handle(_other, _registry, _backend, bs, _batch_retired), do: bs

  defp cancel_untracked_handle(handle, registry, backend, bs, batch_retired) do
    if Map.has_key?(batch_retired, handle) do
      bs
    else
      case Registry.lookup_by_backend_ref(registry, handle) do
        {:ok, _entry} ->
          bs

        :error ->
          {:ok, next_bs} = backend.cancel(handle, bs)
          next_bs
      end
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
      case backend.cancel_pending(token, backend_state) do
        {:retired, next_bs} -> {:retired, next_bs}
        {:ok, next_bs} -> {:ok, next_bs}
      end
    else
      {:ok, backend_state}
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
  defp validate_timeout(ms) when is_integer(ms) and ms >= 0 and ms <= @max_timeout, do: :ok
  defp validate_timeout(other), do: {:error, Error.new(:invalid_option, {:timeout, other})}

  defp validate_rr_type(t) when t in [:a, :aaaa, :txt, :ptr, :srv, :cname], do: :ok
  defp validate_rr_type(t) when is_integer(t) and t >= 0 and t <= @max_u16, do: :ok
  defp validate_rr_type(other), do: {:error, Error.new(:invalid_option, {:type, other})}

  defp validate_rr_class(:in), do: :ok
  defp validate_rr_class(c) when is_integer(c) and c >= 0 and c <= @max_u16, do: :ok
  defp validate_rr_class(other), do: {:error, Error.new(:invalid_option, {:class, other})}

  defp get_opt([], _key, default), do: default
  defp get_opt([{key, val} | _rest], key, _default), do: val
  defp get_opt([_other | rest], key, default), do: get_opt(rest, key, default)
  defp get_opt(_improper_tail, _key, default), do: default
end
