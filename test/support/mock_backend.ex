defmodule Zeroconf.Test.MockBackend do
  @moduledoc false
  @behaviour Zeroconf.Backend

  alias Zeroconf.{Error, Instance, Record, Service}

  @impl Zeroconf.Backend
  def init(opts) do
    case Keyword.get(opts, :init_error) do
      nil ->
        state = %{
          notify: Keyword.get(opts, :notify),
          next_id: 1,
          next_token: 1,
          active: MapSet.new(),
          cancelled: [],
          cancel_counts: %{},
          pending_cancelled: [],
          pending_cancel_counts: %{},
          records: %{},
          services: %{},
          opts: opts
        }

        notify(state, {:backend_init, opts})
        {:ok, state}

      err ->
        {:error, err}
    end
  end

  @impl Zeroconf.Backend
  def register_service(opts, state) do
    notify(state, {:register_service, opts})

    if pending_op?(state, :register_service) do
      start_pending(state, :register_service, opts)
    else
      sync_register_service(opts, state)
    end
  end

  defp sync_register_service(opts, state) do
    maybe_sync_delay(state, :register_service)
    name = Keyword.fetch!(opts, :name)
    auto_rename = Keyword.get(opts, :auto_rename, false)
    collide_names = Keyword.get(state.opts, :collide_names, [])

    cond do
      name in collide_names and not auto_rename ->
        {:error, :collision, state}

      Keyword.get(state.opts, :duplicate_handle, false) and MapSet.size(state.active) > 0 ->
        dup_id = state.active |> MapSet.to_list() |> hd()
        {:ok, dup_id, build_service(opts, name), state}

      true ->
        actual_name = if name in collide_names and auto_rename, do: "#{name} (2)", else: name
        {id, next_state} = alloc_handle(state)
        service = build_service(opts, actual_name)
        next_state = put_in(next_state.services[id], service)
        maybe_schedule_script(state, :register_service_events, id)
        {:ok, id, service, next_state}
    end
  end

  @impl Zeroconf.Backend
  def update_service_txt(handle, txt, state) do
    notify(state, {:update_service_txt, handle, txt})

    if pending_op?(state, :update_service_txt) do
      start_pending(state, :update_service_txt, {handle, txt})
    else
      case Keyword.get(state.opts, :update_error) do
        nil -> {:ok, state}
        err -> {:error, err, state}
      end
    end
  end

  @impl Zeroconf.Backend
  def register_alias(hostname, ip, opts, state) do
    notify(state, {:register_alias, hostname, ip, opts})

    if pending_op?(state, :register_alias) do
      start_pending(state, :register_alias, {hostname, ip, opts})
    else
      collide_hosts = Keyword.get(state.opts, :collide_hosts, [])

      if hostname in collide_hosts and not Keyword.get(opts, :shared, false) do
        {:error, :collision, state}
      else
        {id, next_state} = alloc_handle(state)
        {:ok, id, next_state}
      end
    end
  end

  @impl Zeroconf.Backend
  def register_record(%Record{} = record, opts, state) do
    notify(state, {:register_record, record, opts})

    if pending_op?(state, :register_record) do
      start_pending(state, :register_record, {record, opts})
    else
      collide_records = Keyword.get(state.opts, :collide_records, [])

      if record.name in collide_records and not Keyword.get(opts, :shared, false) do
        {:error, :collision, state}
      else
        {id, next_state} = alloc_handle(state)
        next_state = put_in(next_state.records[id], record)
        {:ok, id, next_state}
      end
    end
  end

  @impl Zeroconf.Backend
  def update_record(handle, rdata, opts, state) do
    notify(state, {:update_record, handle, rdata, opts})

    if pending_op?(state, :update_record) do
      start_pending(state, :update_record, {handle, rdata, opts})
    else
      case Keyword.get(state.opts, :update_error) do
        nil -> {:ok, state}
        err -> {:error, err, state}
      end
    end
  end

  @impl Zeroconf.Backend
  def browse_services(type, opts, state) do
    notify(state, {:browse_services, type, opts})

    if pending_op?(state, :browse_services) do
      start_pending(state, :browse_services, {type, opts})
    else
      case Keyword.get(state.opts, :browse_services_error) do
        nil ->
          {id, next_state} = alloc_handle(state)
          notify(next_state, {:handle_allocated, :browse_services, id})
          maybe_schedule_script(state, :browse_services_events, id)
          {:ok, id, next_state}

        err ->
          {:error, err, state}
      end
    end
  end

  @impl Zeroconf.Backend
  def browse_service_types(opts, state) do
    notify(state, {:browse_service_types, opts})

    if pending_op?(state, :browse_service_types) do
      start_pending(state, :browse_service_types, opts)
    else
      case Keyword.get(state.opts, :browse_service_types_error) do
        nil ->
          {id, next_state} = alloc_handle(state)
          notify(next_state, {:handle_allocated, :browse_service_types, id})
          maybe_schedule_script(state, :browse_service_types_events, id)
          {:ok, id, next_state}

        err ->
          {:error, err, state}
      end
    end
  end

  @impl Zeroconf.Backend
  def browse_domains(opts, state) do
    notify(state, {:browse_domains, opts})

    if pending_op?(state, :browse_domains) do
      start_pending(state, :browse_domains, opts)
    else
      case Keyword.get(state.opts, :browse_domains_error) do
        nil ->
          {id, next_state} = alloc_handle(state)
          notify(next_state, {:handle_allocated, :browse_domains, id})
          maybe_schedule_script(state, :browse_domains_events, id)
          {:ok, id, next_state}

        err ->
          {:error, err, state}
      end
    end
  end

  @impl Zeroconf.Backend
  def watch_record(name, rr_type, opts, state) do
    notify(state, {:watch_record, name, rr_type, opts})

    if pending_op?(state, :watch_record) do
      start_pending(state, :watch_record, {name, rr_type, opts})
    else
      maybe_sync_delay(state, :watch_record)

      case Keyword.get(state.opts, :watch_record_error) do
        nil ->
          {id, next_state} = alloc_handle(state)
          notify(next_state, {:handle_allocated, :watch_record, id, name, rr_type, opts})
          maybe_schedule_script(state, :watch_record_events, id)
          {:ok, id, next_state}

        err ->
          {:error, err, state}
      end
    end
  end

  @impl Zeroconf.Backend
  def resolve_service_meta(%Instance{} = instance, opts, state) do
    notify(state, {:resolve_service_meta, instance, opts})

    if pending_op?(state, :resolve_service_meta) do
      start_pending(state, :resolve_service_meta, {instance, opts})
    else
      sync_resolve_service_meta(instance, state)
    end
  end

  defp sync_resolve_service_meta(instance, state) do
    case Keyword.get(state.opts, :resolve_service_result) do
      {:error, %Error{} = err} ->
        {:error, err, state}

      {:ok, %Service{} = service} ->
        {:ok, service, state}

      nil ->
        service = %Service{
          name: instance.name,
          type: instance.type,
          domain: instance.domain,
          host: "#{instance.name}.local",
          port: 4000,
          txt: [{"version", "1"}],
          interface_index: instance.interface_index
        }

        {:ok, service, state}
    end
  end

  @impl Zeroconf.Backend
  def watch_host(hostname, opts, state) do
    notify(state, {:watch_host, hostname, opts})

    if pending_op?(state, :watch_host) do
      start_pending(state, :watch_host, {hostname, opts})
    else
      maybe_sync_delay(state, :watch_host)

      case Keyword.get(state.opts, :watch_host_error) do
        nil ->
          {id, next_state} = alloc_handle(state)
          notify(next_state, {:handle_allocated, :watch_host, id, hostname, opts})
          maybe_schedule_script(state, :watch_host_events, id)
          {:ok, id, next_state}

        err ->
          {:error, err, state}
      end
    end
  end

  @impl Zeroconf.Backend
  def resolve_address(ip, opts, state) do
    notify(state, {:resolve_address, ip, opts})

    if pending_op?(state, :resolve_address) do
      start_pending(state, :resolve_address, {ip, opts})
    else
      case Keyword.get(state.opts, :resolve_address_result) do
        {:error, %Error{} = err} -> {:error, err, state}
        {:ok, host} -> {:ok, host, state}
        nil -> {:ok, "host.local", state}
      end
    end
  end

  @impl Zeroconf.Backend
  def cancel(handle, state) do
    count = Map.get(state.cancel_counts, handle, 0) + 1

    next_state = %{
      state
      | active: MapSet.delete(state.active, handle),
        cancelled: [handle | state.cancelled],
        cancel_counts: Map.put(state.cancel_counts, handle, count)
    }

    notify(next_state, {:backend_cancel, handle, count})
    {:ok, next_state}
  end

  @impl Zeroconf.Backend
  def cancel_pending(token, state) do
    count = Map.get(state.pending_cancel_counts, token, 0) + 1

    next_state = %{
      state
      | pending_cancelled: [token | state.pending_cancelled],
        pending_cancel_counts: Map.put(state.pending_cancel_counts, token, count)
    }

    notify(next_state, {:backend_cancel_pending, token, count})

    case Keyword.get(state.opts, :cancel_pending_status, :ok) do
      :retired -> {:retired, next_state}
      :ok -> {:ok, next_state}
    end
  end

  @impl Zeroconf.Backend
  def handle_info({:mock_event, handle, payload}, state) do
    {:ok, [{:event, handle, payload}], state}
  end

  def handle_info({:mock_terminal_event, handle, payload}, state) do
    next_state = %{state | active: MapSet.delete(state.active, handle)}
    {:ok, [{:terminal_event, handle, payload}], next_state}
  end

  def handle_info({:mock_pending_reply, token, result}, state) do
    {:ok, [{:pending_reply, token, result}], state}
  end

  def handle_info({:mock_pending_retired, token}, state) do
    {:ok, [{:pending_retired, token}], state}
  end

  def handle_info({:mock_events, events}, state) when is_list(events) do
    {:ok, events, state}
  end

  def handle_info({:mock_stop, reason, events}, state) when is_list(events) do
    {:stop, reason, events, state}
  end

  def handle_info({:DOWN, _mon, :process, _pid, _reason} = down_msg, state) do
    notify(state, {:backend_down_forwarded, down_msg})
    {:ok, [], state}
  end

  def handle_info(other, state) do
    notify(state, {:backend_info, other})
    {:ok, [], state}
  end

  @impl Zeroconf.Backend
  def terminate(reason, state) do
    notify(state, {:backend_terminate, reason})
    :ok
  end

  @impl Zeroconf.Backend
  def reconfirm_record(%Record{} = record, state) do
    notify(state, {:reconfirm_record, record})

    if pending_op?(state, :reconfirm_record) do
      start_pending(state, :reconfirm_record, record)
    else
      case Keyword.get(state.opts, :reconfirm_error) do
        nil -> {:ok, state}
        err -> {:error, err, state}
      end
    end
  end

  defp pending_op?(state, op) do
    op in Keyword.get(state.opts, :pending_ops, [])
  end

  defp maybe_sync_delay(state, op) do
    case Keyword.get(state.opts, :sync_delay_ms) do
      ms when is_integer(ms) and ms > 0 ->
        Process.sleep(ms)

      delays when is_list(delays) ->
        case Keyword.get(delays, op) do
          ms when is_integer(ms) and ms > 0 -> Process.sleep(ms)
          _other -> :ok
        end

      _other ->
        :ok
    end
  end

  defp start_pending(state, op, info) do
    {token, next_state} =
      case Keyword.get(state.opts, :fixed_token) do
        nil ->
          {{:pending_token, state.next_token}, %{state | next_token: state.next_token + 1}}

        fixed ->
          {fixed, state}
      end

    notify(next_state, {:pending_started, op, token, info})
    {:pending, token, next_state}
  end

  defp alloc_handle(state) do
    id = state.next_id

    next_state = %{
      state
      | next_id: id + 1,
        active: MapSet.put(state.active, id)
    }

    {id, next_state}
  end

  defp build_service(opts, name) do
    %Service{
      name: name,
      type: Keyword.fetch!(opts, :type),
      domain: Keyword.get(opts, :domain, "local"),
      subtypes: Keyword.get(opts, :subtypes, []),
      host: Keyword.get(opts, :host),
      port: Keyword.fetch!(opts, :port),
      txt: Keyword.get(opts, :txt, []),
      interface_index: Keyword.get(opts, :interface_index, 0)
    }
  end

  defp maybe_schedule_script(state, key, id) do
    case Keyword.get(state.opts, key) do
      events when is_list(events) ->
        Enum.each(events, fn
          {:delay, ms, payload} ->
            Process.send_after(self(), {:mock_event, id, payload}, ms)

          {:terminal, payload} ->
            send(self(), {:mock_terminal_event, id, payload})

          payload ->
            send(self(), {:mock_event, id, payload})
        end)

      _other ->
        :ok
    end
  end

  defp notify(%{notify: pid}, msg) when is_pid(pid) do
    send(pid, {:mock_backend, msg})
    :ok
  end

  defp notify(_state, _msg), do: :ok
end

defmodule Zeroconf.Test.MinimalBackend do
  @moduledoc false
  @behaviour Zeroconf.Backend

  alias Zeroconf.{Instance, Record, Service}

  @impl Zeroconf.Backend
  def init(_opts), do: {:ok, %{next_id: 1}}

  @impl Zeroconf.Backend
  def register_service(opts, state) do
    id = state.next_id

    service = %Service{
      name: Keyword.fetch!(opts, :name),
      type: Keyword.fetch!(opts, :type),
      port: Keyword.fetch!(opts, :port)
    }

    {:ok, id, service, %{state | next_id: id + 1}}
  end

  @impl Zeroconf.Backend
  def update_service_txt(_handle, _txt, state), do: {:ok, state}

  @impl Zeroconf.Backend
  def register_alias(_hostname, _ip, _opts, state) do
    id = state.next_id
    {:ok, id, %{state | next_id: id + 1}}
  end

  @impl Zeroconf.Backend
  def register_record(%Record{}, _opts, state) do
    id = state.next_id
    {:ok, id, %{state | next_id: id + 1}}
  end

  @impl Zeroconf.Backend
  def update_record(_handle, _rdata, _opts, state), do: {:ok, state}

  @impl Zeroconf.Backend
  def browse_services(_type, _opts, state) do
    id = state.next_id
    {:ok, id, %{state | next_id: id + 1}}
  end

  @impl Zeroconf.Backend
  def browse_service_types(_opts, state) do
    id = state.next_id
    {:ok, id, %{state | next_id: id + 1}}
  end

  @impl Zeroconf.Backend
  def browse_domains(_opts, state) do
    id = state.next_id
    {:ok, id, %{state | next_id: id + 1}}
  end

  @impl Zeroconf.Backend
  def watch_record(_name, _rr_type, _opts, state) do
    id = state.next_id
    {:ok, id, %{state | next_id: id + 1}}
  end

  @impl Zeroconf.Backend
  def resolve_service_meta(%Instance{} = instance, _opts, state) do
    {:ok, %Service{name: instance.name, type: instance.type, host: "minimal.local", port: 80},
     state}
  end

  @impl Zeroconf.Backend
  def watch_host(_hostname, _opts, state) do
    id = state.next_id
    {:ok, id, %{state | next_id: id + 1}}
  end

  @impl Zeroconf.Backend
  def resolve_address(_ip, _opts, state), do: {:ok, "minimal.local", state}

  @impl Zeroconf.Backend
  def cancel(_handle, state), do: {:ok, state}

  @impl Zeroconf.Backend
  def handle_info(_msg, state), do: {:ok, [], state}

  @impl Zeroconf.Backend
  def terminate(_reason, _state), do: :ok
end
