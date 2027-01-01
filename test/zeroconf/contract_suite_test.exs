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

  @impl Zeroconf.Backend
  def init(opts) do
    daemon = Keyword.fetch!(opts, :daemon)
    {:ok, %{daemon: daemon, active: MapSet.new()}}
  end

  @impl Zeroconf.Backend
  def register_service(opts, state) do
    daemon_state = MockDaemon.state(state.daemon)

    if daemon_state.auto_establish do
      do_register_service(opts, state)
    else
      Process.sleep(daemon_state.register_timeout)
      {:error, Error.new(:timeout, :register_service), state}
    end
  end

  defp do_register_service(opts, state) do
    name = Keyword.fetch!(opts, :name)
    auto_rename = Keyword.get(opts, :auto_rename, false)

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

    {:ok, id, service, %{state | active: MapSet.put(state.active, id)}}
  end

  @impl Zeroconf.Backend
  def update_service_txt(_handle, _txt, state), do: {:ok, state}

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
  def update_record(_handle, _rdata, _opts, state), do: {:ok, state}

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
  def resolve_service_meta(%Instance{} = instance, opts, state) do
    timeout = Keyword.get(opts, :timeout, 5_000)

    case MockDaemon.pop_script(state.daemon, {:resolve_service, instance.name, instance.type}) do
      {:ok, {:ok, spec}} ->
        service = %Service{
          name: instance.name,
          type: instance.type,
          domain: instance.domain,
          host: spec.host,
          port: spec.port,
          txt: spec.txt,
          interface_index: Map.get(spec, :interface_index, instance.interface_index)
        }

        {:ok, service, state}

      {:ok, {:error, reason}} ->
        {:error, Error.new(reason), state}

      {:ok, :stall} ->
        Process.sleep(timeout)
        {:error, Error.new(:timeout, :resolve_service), state}

      :default ->
        {:error, Error.new(:timeout, :resolve_service), state}
    end
  end

  @impl Zeroconf.Backend
  def resolve_address(ip, opts, state) do
    timeout = Keyword.get(opts, :timeout, 5_000)

    case MockDaemon.pop_script(state.daemon, {:resolve_address, ip}) do
      {:ok, {:ok, hostname}} ->
        {:ok, hostname, state}

      {:ok, {:error, reason}} ->
        {:error, Error.new(reason), state}

      {:ok, :stall} ->
        Process.sleep(timeout)
        {:error, Error.new(:timeout, :resolve_address), state}

      :default ->
        {:ok, "mock.local", state}
    end
  end

  @impl Zeroconf.Backend
  def cancel(handle, state) do
    MockDaemon.free(state.daemon, handle)
    {:ok, %{state | active: MapSet.delete(state.active, handle)}}
  end

  @impl Zeroconf.Backend
  def handle_info({:contract_mock_event, handle, payload}, state) do
    {:ok, [{:event, handle, payload}], state}
  end

  def handle_info({:contract_mock_error, handle, reason}, state) do
    MockDaemon.free(state.daemon, handle)

    {:ok, [{:event, handle, {:error, Error.new(reason)}}],
     %{state | active: MapSet.delete(state.active, handle)}}
  end

  def handle_info({:contract_mock_disconnect, reason}, state) do
    err = Error.new(:disconnected, reason)

    events =
      state.active
      |> MapSet.to_list()
      |> Enum.sort()
      |> Enum.map(&{:event, &1, {:error, err}})

    Enum.each(state.active, &MockDaemon.free(state.daemon, &1))
    {:stop, {:disconnected, reason}, events, %{state | active: MapSet.new()}}
  end

  def handle_info(_msg, state), do: {:ok, [], state}

  @impl Zeroconf.Backend
  def terminate(_reason, state) do
    Enum.each(state.active, &MockDaemon.free(state.daemon, &1))
    :ok
  end

  @impl Zeroconf.Backend
  def reconfirm_record(%Record{}, state), do: {:ok, state}

  defp alloc_handle(kind, state) do
    id = MockDaemon.allocate(state.daemon, kind)
    {:ok, id, %{state | active: MapSet.put(state.active, id)}}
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
      stall_resolve_address: true
    }
  end

  @impl Zeroconf.Contract.Fixture
  def start_server(opts) do
    {:ok, daemon} =
      MockDaemon.start_link(
        auto_establish: Keyword.get(opts, :auto_establish, true),
        register_timeout: Keyword.get(opts, :register_timeout, 100)
      )

    if Keyword.get(opts, :supervised, false) do
      children = [{Zeroconf, backend: MockBackend, backend_opts: [daemon: daemon]}]
      {:ok, sup} = Supervisor.start_link(children, strategy: :one_for_one)
      [{_, zc, :worker, _}] = Supervisor.which_children(sup)
      {:ok, %{zc: zc, supervisor: sup, daemon: daemon}}
    else
      {:ok, zc} = Zeroconf.start_link(backend: MockBackend, backend_opts: [daemon: daemon])
      {:ok, %{zc: zc, supervisor: nil, daemon: daemon}}
    end
  end

  @impl Zeroconf.Contract.Fixture
  def stop_server(%{zc: zc, supervisor: sup, daemon: daemon}) do
    if is_pid(sup), do: Helpers.stop_safely(sup), else: Helpers.stop_safely(zc)
    Helpers.stop_safely(daemon)
  end

  @impl Zeroconf.Contract.Fixture
  def resource_counts(%{zc: zc, daemon: daemon}) do
    %{backend_state: %{active: active}} = :sys.get_state(zc)

    %{
      backend_handles: MapSet.size(active),
      daemon_handles: MockDaemon.active_count(daemon)
    }
  end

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
  def inject_handle_error(%{zc: zc}, ref, reason) do
    {:ok, handle} = Helpers.backend_ref_for(zc, ref)
    send(zc, {:contract_mock_error, handle, reason})
    :ok
  end

  @impl Zeroconf.Contract.Fixture
  def disconnect(%{zc: zc}, reason) do
    send(zc, {:contract_mock_disconnect, reason})
    :ok
  end
end

defmodule Zeroconf.ContractSuiteTest do
  use ExUnit.Case, async: true

  use Zeroconf.Contract.FakeSuite, fixture: Zeroconf.Contract.MockFixture
end
