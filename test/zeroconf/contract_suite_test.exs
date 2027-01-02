Code.require_file("../contract/loader.exs", __DIR__)

defmodule Zeroconf.Contract.MockDaemon do
  @moduledoc false
  use GenServer

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts)

  def state(pid), do: GenServer.call(pid, :state)
  def active_count(pid), do: GenServer.call(pid, :active_count)

  def allocate(pid, kind), do: GenServer.call(pid, {:allocate, kind})
  def free(pid, handle), do: GenServer.call(pid, {:free, handle})

  def put_script(pid, key, value), do: GenServer.call(pid, {:put_script, key, value})
  def pop_script(pid, key), do: GenServer.call(pid, {:pop_script, key})

  @impl GenServer
  def init(opts) do
    {:ok,
     %{
       next_id: 1,
       handles: %{},
       scripts: %{},
       auto_establish: Keyword.get(opts, :auto_establish, true),
       register_timeout: Keyword.get(opts, :register_timeout, 100)
     }}
  end

  @impl GenServer
  def handle_call(:state, _from, state), do: {:reply, state, state}
  def handle_call(:active_count, _from, state), do: {:reply, map_size(state.handles), state}

  def handle_call({:allocate, kind}, _from, state) do
    id = state.next_id
    next = %{state | next_id: id + 1, handles: Map.put(state.handles, id, kind)}
    {:reply, id, next}
  end

  def handle_call({:free, handle}, _from, state) do
    {:reply, :ok, %{state | handles: Map.delete(state.handles, handle)}}
  end

  def handle_call({:put_script, key, value}, _from, state) do
    {:reply, :ok, %{state | scripts: Map.put(state.scripts, key, value)}}
  end

  def handle_call({:pop_script, key}, _from, state) do
    case Map.pop(state.scripts, key) do
      {nil, next_scripts} -> {:reply, :default, %{state | scripts: next_scripts}}
      {value, next_scripts} -> {:reply, {:ok, value}, %{state | scripts: next_scripts}}
    end
  end
end

defmodule Zeroconf.Contract.MockBackend do
  @moduledoc false
  @behaviour Zeroconf.Backend

  alias Zeroconf.Contract.MockDaemon
  alias Zeroconf.{Error, Instance, Record, Service}

  @allowed_opts [:daemon]

  @impl Zeroconf.Backend
  def init(opts) do
    with :ok <- validate_init_opts(opts, %{}) do
      daemon = Keyword.fetch!(opts, :daemon)

      {:ok,
       %{
         daemon: daemon,
         active: MapSet.new(),
         services: %{},
         pending: %{}
       }}
    end
  end

  defp validate_init_opts([], _seen), do: :ok

  defp validate_init_opts([{k, _v} | rest], seen) do
    cond do
      k not in @allowed_opts ->
        {:error, Error.new(:invalid_option, {:unknown_option, k})}

      Map.has_key?(seen, k) ->
        {:error, Error.new(:invalid_option, {:duplicate_option, k})}

      true ->
        validate_init_opts(rest, Map.put(seen, k, true))
    end
  end

  @impl Zeroconf.Backend
  def register_service(opts, state) do
    daemon_state = MockDaemon.state(state.daemon)

    if daemon_state.auto_establish do
      do_register_service(opts, state)
    else
      token = make_ref()

      Process.send_after(
        self(),
        {:contract_mock_reg_timeout, token},
        daemon_state.register_timeout
      )

      {:pending, token, %{state | pending: Map.put(state.pending, token, :register_service)}}
    end
  end

  defp do_register_service(opts, state) do
    name = Keyword.fetch!(opts, :name)
    auto_rename = Keyword.get(opts, :auto_rename, false)

    case MockDaemon.pop_script(state.daemon, {:stall_register_service, name}) do
      {:ok, notify_pid} ->
        token = make_ref()
        send(notify_pid, {:stalled_registration, {:mock_reg_stall, self(), token, opts}})

        {:pending, token,
         %{state | pending: Map.put(state.pending, token, {:stalled_register_service, opts})}}

      :default ->
        do_register_service_immediate(opts, name, auto_rename, state)
    end
  end

  defp do_register_service_immediate(opts, name, auto_rename, state) do
    case MockDaemon.pop_script(state.daemon, {:service_collision, name}) do
      {:ok, true} when not auto_rename ->
        {:error, :collision, state}

      {:ok, true} when auto_rename ->
        alloc_service(opts, "#{name} (2)", state)

      :default ->
        alloc_service(opts, name, state)
    end
  end

  defp alloc_service(opts, actual_name, state) do
    id = MockDaemon.allocate(state.daemon, :service)

    service = %Service{
      name: actual_name,
      type: Keyword.fetch!(opts, :type),
      domain: Keyword.get(opts, :domain, "local"),
      subtypes: Keyword.get(opts, :subtypes, []),
      host: Keyword.get(opts, :host),
      port: Keyword.fetch!(opts, :port),
      txt: Keyword.get(opts, :txt, []),
      interface_index: Keyword.get(opts, :interface_index, 0)
    }

    next_state = %{
      state
      | active: MapSet.put(state.active, id),
        services: Map.put(state.services, id, %{service: service, rename_seq: 1})
    }

    {:ok, id, service, next_state}
  end

  @impl Zeroconf.Backend
  def update_service_txt(handle, txt, state) do
    case Map.fetch(state.services, handle) do
      {:ok, entry} ->
        updated = %{entry | service: %{entry.service | txt: txt}}
        {:ok, %{state | services: Map.put(state.services, handle, updated)}}

      :error ->
        {:ok, state}
    end
  end

  @impl Zeroconf.Backend
  def register_alias(hostname, _ip, opts, state) do
    shared = Keyword.get(opts, :shared, false)

    case MockDaemon.pop_script(state.daemon, {:record_collision, hostname}) do
      {:ok, true} when not shared ->
        {:error, :collision, state}

      _other ->
        id = MockDaemon.allocate(state.daemon, :alias)
        {:ok, id, %{state | active: MapSet.put(state.active, id)}}
    end
  end

  @impl Zeroconf.Backend
  def register_record(%Record{name: name}, opts, state) do
    shared = Keyword.get(opts, :shared, false)

    case MockDaemon.pop_script(state.daemon, {:record_collision, name}) do
      {:ok, true} when not shared ->
        {:error, :collision, state}

      _other ->
        id = MockDaemon.allocate(state.daemon, :record)
        {:ok, id, %{state | active: MapSet.put(state.active, id)}}
    end
  end

  @impl Zeroconf.Backend
  def update_record(handle, _rdata, _opts, state) do
    case MockDaemon.pop_script(state.daemon, {:update_record_error, handle}) do
      {:ok, reason} -> {:error, Error.new(reason), state}
      :default -> {:ok, state}
    end
  end

  @impl Zeroconf.Backend
  def browse_services(_type, _opts, state), do: alloc_handle(:browse_services, state)

  @impl Zeroconf.Backend
  def browse_service_types(_opts, state), do: alloc_handle(:browse_service_types, state)

  @impl Zeroconf.Backend
  def browse_domains(_opts, state), do: alloc_handle(:browse_domains, state)

  @impl Zeroconf.Backend
  def watch_record(name, rr_type, _opts, state) do
    {:ok, id, next_state} = alloc_handle(:watch_record, state)

    case MockDaemon.pop_script(state.daemon, {:query_record, name, rr_type}) do
      {:ok, events} when is_list(events) ->
        Enum.each(events, &send(self(), {:contract_mock_event, id, &1}))

      _other ->
        :ok
    end

    {:ok, id, next_state}
  end

  @impl Zeroconf.Backend
  def watch_host(hostname, _opts, state) do
    {:ok, id, next_state} = alloc_handle(:watch_host, state)

    case MockDaemon.pop_script(state.daemon, {:resolve_host, hostname}) do
      {:ok, events} when is_list(events) ->
        Enum.each(events, &send(self(), {:contract_mock_event, id, &1}))

      _other ->
        :ok
    end

    {:ok, id, next_state}
  end

  @impl Zeroconf.Backend
  def resolve_service_meta(%Instance{} = instance, _opts, state) do
    case MockDaemon.pop_script(state.daemon, {:resolve_service, instance.name, instance.type}) do
      {:ok, {:ok, spec}} ->
        {:ok, build_resolved_service(instance, spec), state}

      {:ok, {:error, reason}} ->
        {:error, Error.new(reason), state}

      {:ok, {:stall, notify_pid}} ->
        token = make_ref()
        send(notify_pid, {:stalled_lookup, {:mock_stall, self(), token, instance}})

        {:pending, token,
         %{state | pending: Map.put(state.pending, token, {:resolve_service, instance})}}

      {:ok, :stall} ->
        token = make_ref()
        {:pending, token, %{state | pending: Map.put(state.pending, token, :stalled)}}

      :default ->
        {:error, Error.new(:timeout, :resolve_service), state}
    end
  end

  @impl Zeroconf.Backend
  def resolve_address(ip, _opts, state) do
    case MockDaemon.pop_script(state.daemon, {:resolve_address, ip}) do
      {:ok, {:ok, hostname}} ->
        {:ok, hostname, state}

      {:ok, {:error, reason}} ->
        {:error, Error.new(reason), state}

      {:ok, :stall} ->
        token = make_ref()
        {:pending, token, %{state | pending: Map.put(state.pending, token, :resolve_address)}}

      :default ->
        {:ok, "mock.local", state}
    end
  end

  @impl Zeroconf.Backend
  def cancel(handle, state) do
    MockDaemon.free(state.daemon, handle)

    {:ok,
     %{
       state
       | active: MapSet.delete(state.active, handle),
         services: Map.delete(state.services, handle)
     }}
  end

  @impl Zeroconf.Backend
  def cancel_pending(token, state) do
    case Map.pop(state.pending, token) do
      {{:stalled_register_service, _opts}, next_pending} ->
        # Return {:ok, state} (not :retired) so Zeroconf.Server records `token`
        # in `abandoned_pending` and cancels the late handle-bearing reply via `cancel/2`.
        {:ok, %{state | pending: next_pending}}

      {_other, next_pending} ->
        {:retired, %{state | pending: next_pending}}
    end
  end

  @impl Zeroconf.Backend
  def handle_info({:contract_mock_event, handle, payload}, state) do
    {:ok, [{:event, handle, payload}], state}
  end

  def handle_info({:contract_mock_error, handle, reason}, state) do
    MockDaemon.free(state.daemon, handle)

    next_state = %{
      state
      | active: MapSet.delete(state.active, handle),
        services: Map.delete(state.services, handle)
    }

    {:ok, [{:terminal_event, handle, {:error, Error.new(reason)}}], next_state}
  end

  def handle_info({:contract_mock_late_collision, handle, true}, state) do
    case Map.fetch(state.services, handle) do
      {:ok, %{service: service, rename_seq: seq} = entry} ->
        next_seq = seq + 1
        base = Regex.replace(~r/ \(\d+\)$/, service.name, "")
        renamed = %{service | name: "#{base} (#{next_seq})"}
        updated = %{entry | service: renamed, rename_seq: next_seq}

        {:ok, [{:event, handle, {:service_renamed, renamed}}],
         %{state | services: Map.put(state.services, handle, updated)}}

      :error ->
        {:ok, [], state}
    end
  end

  def handle_info({:contract_mock_late_collision, handle, false}, state) do
    MockDaemon.free(state.daemon, handle)

    next_state = %{
      state
      | active: MapSet.delete(state.active, handle),
        services: Map.delete(state.services, handle)
    }

    {:ok, [{:terminal_event, handle, {:error, Error.new(:collision)}}], next_state}
  end

  def handle_info({:contract_mock_release_stall, token, instance, response}, state) do
    case Map.pop(state.pending, token) do
      {nil, _pending} ->
        {:ok, [], state}

      {_entry, next_pending} ->
        reply =
          case response do
            {:ok, spec} -> {:value, build_resolved_service(instance, spec)}
            {:error, reason} -> {:error, Error.new(reason)}
          end

        {:ok, [{:pending_reply, token, reply}], %{state | pending: next_pending}}
    end
  end

  def handle_info({:contract_mock_release_reg_stall, token, opts}, state) do
    {:ok, id, service, next_state} = alloc_service(opts, Keyword.fetch!(opts, :name), state)

    {:ok, [{:pending_reply, token, {:service_registered, id, service}}],
     %{next_state | pending: Map.delete(next_state.pending, token)}}
  end

  def handle_info({:contract_mock_reg_timeout, token}, state) do
    case Map.pop(state.pending, token) do
      {nil, _pending} ->
        {:ok, [], state}

      {_entry, next_pending} ->
        {:ok, [{:pending_reply, token, {:error, Error.new(:timeout, :register_service)}}],
         %{state | pending: next_pending}}
    end
  end

  def handle_info({:contract_mock_disconnect, reason}, state) do
    err = Error.new(:disconnected, reason)

    events =
      state.active
      |> MapSet.to_list()
      |> Enum.sort()
      |> Enum.map(&{:terminal_event, &1, {:error, err}})

    Enum.each(state.active, &MockDaemon.free(state.daemon, &1))

    {:stop, {:disconnected, reason}, events,
     %{state | active: MapSet.new(), services: %{}, pending: %{}}}
  end

  def handle_info(_msg, state), do: {:ok, [], state}

  @impl Zeroconf.Backend
  def terminate(_reason, state) do
    Enum.each(state.active, fn handle ->
      try do
        MockDaemon.free(state.daemon, handle)
      catch
        :exit, _ -> :ok
      end
    end)

    :ok
  end

  @impl Zeroconf.Backend
  def reconfirm_record(%Record{}, state), do: {:ok, state}

  defp alloc_handle(kind, state) do
    id = MockDaemon.allocate(state.daemon, kind)
    {:ok, id, %{state | active: MapSet.put(state.active, id)}}
  end

  defp build_resolved_service(instance, spec) do
    %Service{
      name: instance.name,
      type: instance.type,
      domain: instance.domain,
      host: spec.host,
      port: spec.port,
      txt: spec.txt,
      interface_index: Map.get(spec, :interface_index, instance.interface_index)
    }
  end
end

defmodule Zeroconf.Contract.MockFixture do
  @moduledoc false
  @behaviour Zeroconf.Contract.Fixture

  alias Zeroconf.Contract.{Helpers, MockBackend, MockDaemon}
  alias Zeroconf.Instance

  @impl Zeroconf.Contract.Fixture
  def capabilities do
    %{
      reconfirm_record: true,
      supervision_restart: true,
      stall_registration: true,
      stall_resolve_address: true,
      supports_stalled_lookup: true,
      supports_stalled_registration_late_reply: true,
      tracks_server_abandoned_pending: true,
      dual_stack_coalescing: false,
      async_update_record_errors: false,
      observed_record_ttl: :integer,
      validate_backend_opts: true,
      conflicting_reverse_ptr: false
    }
  end

  @impl Zeroconf.Contract.Fixture
  def start_server(opts) do
    {:ok, daemon} =
      MockDaemon.start_link(
        auto_establish: Keyword.get(opts, :auto_establish, true),
        register_timeout: Keyword.get(opts, :register_timeout, 100)
      )

    extra_backend_opts = Keyword.get(opts, :extra_backend_opts, [])
    backend_opts = [daemon: daemon] ++ extra_backend_opts

    if Keyword.get(opts, :supervised, false) do
      children = [{Zeroconf, backend: MockBackend, backend_opts: backend_opts}]
      {:ok, sup} = Supervisor.start_link(children, strategy: :one_for_one)
      [{_, zc, :worker, _}] = Supervisor.which_children(sup)
      {:ok, %{zc: zc, supervisor: sup, daemon: daemon}}
    else
      case Zeroconf.start_link(backend: MockBackend, backend_opts: backend_opts) do
        {:ok, zc} ->
          {:ok, %{zc: zc, supervisor: nil, daemon: daemon}}

        {:error, reason} ->
          Helpers.stop_safely(daemon)
          {:error, reason}
      end
    end
  end

  @impl Zeroconf.Contract.Fixture
  def stop_server(%{zc: zc, supervisor: sup, daemon: daemon}) do
    if is_pid(sup), do: Helpers.stop_safely(sup), else: Helpers.stop_safely(zc)
    Helpers.stop_safely(daemon)
  end

  @impl Zeroconf.Contract.Fixture
  def resource_counts(%{zc: zc, daemon: daemon}) do
    %{backend_state: %{active: active, pending: pending}} = :sys.get_state(zc)

    %{
      backend_handles: MapSet.size(active),
      daemon_handles: MockDaemon.active_count(daemon),
      pending_ops: map_size(pending)
    }
  end

  @impl Zeroconf.Contract.Fixture
  def baseline_monitor_pids(_zc), do: []

  @impl Zeroconf.Contract.Fixture
  def capture_handle(%{zc: zc}, ref) do
    {:ok, handle} = Helpers.backend_ref_for(zc, ref)
    {:captured, handle}
  end

  @impl Zeroconf.Contract.Fixture
  def script_service_collision(%{daemon: daemon}, name) do
    MockDaemon.put_script(daemon, {:service_collision, name}, true)
  end

  @impl Zeroconf.Contract.Fixture
  def script_record_collision(%{daemon: daemon}, name) do
    MockDaemon.put_script(daemon, {:record_collision, name}, true)
  end

  @impl Zeroconf.Contract.Fixture
  def script_resolve_service(%{daemon: daemon}, %Instance{name: name, type: type}, response) do
    MockDaemon.put_script(daemon, {:resolve_service, name, type}, response)
  end

  @impl Zeroconf.Contract.Fixture
  def script_resolve_host(%{daemon: daemon}, hostname, events) do
    MockDaemon.put_script(daemon, {:resolve_host, hostname}, events)
  end

  @impl Zeroconf.Contract.Fixture
  def script_query_record(%{daemon: daemon}, name, rr_type, events) do
    MockDaemon.put_script(daemon, {:query_record, name, rr_type}, events)
  end

  @impl Zeroconf.Contract.Fixture
  def script_resolve_address(%{daemon: daemon}, ip, response) do
    MockDaemon.put_script(daemon, {:resolve_address, ip}, response)
  end

  @impl Zeroconf.Contract.Fixture
  def script_conflicting_reverse_address(%{daemon: daemon}, ip, multicast_host, _unicast_host) do
    MockDaemon.put_script(daemon, {:resolve_address, ip}, {:ok, multicast_host})
  end

  @impl Zeroconf.Contract.Fixture
  def script_stalled_resolve_service(
        %{daemon: daemon},
        %Instance{name: name, type: type},
        notify_pid
      ) do
    MockDaemon.put_script(daemon, {:resolve_service, name, type}, {:stall, notify_pid})
  end

  @impl Zeroconf.Contract.Fixture
  def release_stalled_lookup(_ctx, {:mock_stall, zc, token, instance}, response) do
    send(zc, {:contract_mock_release_stall, token, instance, response})
    :ok
  end

  @impl Zeroconf.Contract.Fixture
  def script_stalled_register_service(%{daemon: daemon}, name, notify_pid) do
    MockDaemon.put_script(daemon, {:stall_register_service, name}, notify_pid)
  end

  @impl Zeroconf.Contract.Fixture
  def release_stalled_registration(_ctx, {:mock_reg_stall, zc, token, opts}) do
    send(zc, {:contract_mock_release_reg_stall, token, opts})
    :ok
  end

  @impl Zeroconf.Contract.Fixture
  def script_update_record_error(%{zc: zc, daemon: daemon}, ref, reason) do
    {:ok, handle} = Helpers.backend_ref_for(zc, ref)
    MockDaemon.put_script(daemon, {:update_record_error, handle}, reason)
  end

  @impl Zeroconf.Contract.Fixture
  def emit_event(%{zc: zc}, {:captured, handle}, event) do
    send(zc, {:contract_mock_event, handle, event})
    :ok
  end

  def emit_event(%{zc: zc}, ref, event) when is_reference(ref) do
    {:ok, handle} = Helpers.backend_ref_for(zc, ref)
    send(zc, {:contract_mock_event, handle, event})
    :ok
  end

  @impl Zeroconf.Contract.Fixture
  def emit_subtype_service_event(ctx, ref, direction, _subtype, %Instance{} = inst) do
    event = if direction == :added, do: {:service_added, inst}, else: {:service_removed, inst}
    emit_event(ctx, ref, event)
  end

  @impl Zeroconf.Contract.Fixture
  def emit_dual_stack_service_event(ctx, ref, _protocol, direction, %Instance{} = inst) do
    event = if direction == :added, do: {:service_added, inst}, else: {:service_removed, inst}
    emit_event(ctx, ref, event)
  end

  @impl Zeroconf.Contract.Fixture
  def emit_batch_marker(%{zc: zc}, ref, marker) do
    {:ok, handle} = Helpers.backend_ref_for(zc, ref)
    send(zc, {:contract_mock_event, handle, marker})
    :ok
  end

  @impl Zeroconf.Contract.Fixture
  def inject_handle_error(%{zc: zc}, ref, reason) do
    {:ok, handle} = Helpers.backend_ref_for(zc, ref)
    send(zc, {:contract_mock_error, handle, reason})
    :ok
  end

  @impl Zeroconf.Contract.Fixture
  def inject_service_late_collision(%{zc: zc}, ref, auto_rename) do
    {:ok, handle} = Helpers.backend_ref_for(zc, ref)
    send(zc, {:contract_mock_late_collision, handle, auto_rename})
    :ok
  end

  @impl Zeroconf.Contract.Fixture
  def disconnect(%{zc: zc}, reason) do
    send(zc, {:contract_mock_disconnect, reason})
    :ok
  end
end

defmodule Zeroconf.Contract.DualStackRegressionBackend do
  @moduledoc false
  @behaviour Zeroconf.Backend

  alias Zeroconf.{Error, Instance, Service}

  @impl Zeroconf.Backend
  def init(opts) do
    {:ok,
     %{
       mode: Keyword.get(opts, :mode, :clean),
       next_id: 1,
       active: MapSet.new(),
       registered: %{},
       browsers: %{}
     }}
  end

  @impl Zeroconf.Backend
  def register_service(opts, state) do
    id = state.next_id
    name = Keyword.fetch!(opts, :name)
    type = Keyword.fetch!(opts, :type)
    port = Keyword.fetch!(opts, :port)

    service = %Service{
      name: name,
      type: type,
      domain: "local",
      host: "dual.local",
      port: port,
      txt: [],
      interface_index: 2
    }

    inst = %Instance{name: name, type: type, domain: "local", interface_index: 2}

    next_state = %{
      state
      | next_id: id + 1,
        active: MapSet.put(state.active, id),
        registered: Map.put(state.registered, id, inst)
    }

    {:ok, id, service, next_state}
  end

  @impl Zeroconf.Backend
  def update_service_txt(_handle, _txt, state), do: {:ok, state}

  @impl Zeroconf.Backend
  def register_alias(_hostname, _ip, _opts, state),
    do: {:error, Error.new(:unsupported), state}

  @impl Zeroconf.Backend
  def register_record(_record, _opts, state), do: {:error, Error.new(:unsupported), state}

  @impl Zeroconf.Backend
  def update_record(_handle, _rdata, _opts, state), do: {:ok, state}

  @impl Zeroconf.Backend
  def browse_services(type, _opts, state) do
    id = state.next_id

    for {_reg_id, %Instance{type: ^type} = inst} <- state.registered do
      send(self(), {:dual_stack_event, id, {:service_added, inst}})

      if state.mode == :early_remove do
        send(self(), {:dual_stack_event, id, {:service_removed, inst}})
      end
    end

    next_state = %{
      state
      | next_id: id + 1,
        active: MapSet.put(state.active, id),
        browsers: Map.put(state.browsers, id, type)
    }

    {:ok, id, next_state}
  end

  @impl Zeroconf.Backend
  def browse_service_types(_opts, state), do: {:error, Error.new(:unsupported), state}

  @impl Zeroconf.Backend
  def browse_domains(_opts, state), do: {:error, Error.new(:unsupported), state}

  @impl Zeroconf.Backend
  def watch_record(_name, _rr_type, _opts, state), do: {:error, Error.new(:unsupported), state}

  @impl Zeroconf.Backend
  def resolve_service_meta(%Instance{} = inst, _opts, state) do
    service = %Service{
      name: inst.name,
      type: inst.type,
      domain: inst.domain,
      host: "dual.local",
      port: 42_105,
      txt: [],
      interface_index: inst.interface_index
    }

    {:ok, service, state}
  end

  @impl Zeroconf.Backend
  def watch_host(_hostname, _opts, state) do
    id = state.next_id
    send(self(), {:dual_stack_event, id, {:address_added, {192, 0, 2, 10}, 2}})
    send(self(), {:dual_stack_event, id, :done})

    next_state = %{state | next_id: id + 1, active: MapSet.put(state.active, id)}
    {:ok, id, next_state}
  end

  @impl Zeroconf.Backend
  def resolve_address(_ip, _opts, state), do: {:error, Error.new(:unsupported), state}

  @impl Zeroconf.Backend
  def cancel(handle, state) do
    case Map.pop(state.registered, handle) do
      {%Instance{} = inst, next_registered} ->
        emit_removal_events(state.browsers, inst, state.mode)

        {:ok,
         %{
           state
           | active: MapSet.delete(state.active, handle),
             registered: next_registered
         }}

      {nil, _registered} ->
        {:ok,
         %{
           state
           | active: MapSet.delete(state.active, handle),
             browsers: Map.delete(state.browsers, handle)
         }}
    end
  end

  defp emit_removal_events(browsers, %Instance{type: type} = inst, mode) do
    for {browse_id, ^type} <- browsers do
      send(self(), {:dual_stack_event, browse_id, {:service_removed, inst}})

      if mode == :late_add do
        send(self(), {:dual_stack_event, browse_id, {:service_added, inst}})
      end
    end
  end

  @impl Zeroconf.Backend
  def handle_info({:dual_stack_event, handle, payload}, state) do
    {:ok, [{:event, handle, payload}], state}
  end

  def handle_info(_msg, state), do: {:ok, [], state}

  @impl Zeroconf.Backend
  def terminate(_reason, _state), do: :ok
end

defmodule Zeroconf.Contract.DualStackRegressionLiveFixture do
  @moduledoc false
  @behaviour Zeroconf.Contract.LiveFixture

  alias Zeroconf.Contract.{DualStackRegressionBackend, Helpers}

  @impl Zeroconf.Contract.LiveFixture
  def backend, do: DualStackRegressionBackend

  @impl Zeroconf.Contract.LiveFixture
  def expected_os, do: :os.type()

  @impl Zeroconf.Contract.LiveFixture
  def capabilities, do: %{check_avahi_dual_stack_env: false}

  @impl Zeroconf.Contract.LiveFixture
  def platform_exceptions, do: %{}

  @impl Zeroconf.Contract.LiveFixture
  def start_server(opts) do
    mode = Process.get(:dual_stack_regression_mode, :clean)

    Zeroconf.start_link(
      opts
      |> Keyword.put_new(:backend, DualStackRegressionBackend)
      |> Keyword.put_new(:backend_opts, mode: mode)
    )
  end

  @impl Zeroconf.Contract.LiveFixture
  def stop_server(zc), do: Helpers.stop_safely(zc)

  @impl Zeroconf.Contract.LiveFixture
  def live_handle_count(zc) do
    %{backend_state: %{active: active}} = :sys.get_state(zc)
    MapSet.size(active)
  end

  @impl Zeroconf.Contract.LiveFixture
  def baseline_monitor_pids(_zc), do: []
end

defmodule Zeroconf.ContractSuiteTest do
  use ExUnit.Case, async: true

  use Zeroconf.Contract.FakeSuite, fixture: Zeroconf.Contract.MockFixture

  alias Zeroconf.Contract.DualStackRegressionLiveFixture
  alias Zeroconf.Contract.Scenarios.LiveIntegration

  describe "live dual-stack phase event collector regressions" do
    test "passes when add and remove phases contain only their expected events" do
      Process.put(:dual_stack_regression_mode, :clean)
      LiveIntegration.run_dual_stack_browse_identity(DualStackRegressionLiveFixture, &on_exit/1)
    end

    test "fails if an early :service_removed arrives during the addition phase" do
      Process.put(:dual_stack_regression_mode, :early_remove)

      err =
        assert_raise ExUnit.AssertionError, fn ->
          LiveIntegration.run_dual_stack_browse_identity(
            DualStackRegressionLiveFixture,
            &on_exit/1
          )
        end

      assert err.message =~ ":service_removed during addition phase"
    end

    test "fails if a late :service_added arrives during the removal phase" do
      Process.put(:dual_stack_regression_mode, :late_add)

      err =
        assert_raise ExUnit.AssertionError, fn ->
          LiveIntegration.run_dual_stack_browse_identity(
            DualStackRegressionLiveFixture,
            &on_exit/1
          )
        end

      assert err.message =~ ":service_added during removal phase"
    end
  end
end
