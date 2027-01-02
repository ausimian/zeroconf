defmodule Zeroconf.ServerLawBackend do
  @moduledoc false
  @behaviour Zeroconf.Backend

  use Lynx.Recorder

  alias Zeroconf.{Instance, Record, Service}

  @impl Zeroconf.Backend
  def init(_opts) do
    {:ok,
     %{
       next_id: 1,
       next_token: 1,
       active: [],
       cancelled: [],
       retired: [],
       cancel_count: 0,
       retired_count: 0,
       double_cancel?: false,
       pending_active: [],
       pending_completed: [],
       pending_cancelled: [],
       pending_late_sent: [],
       pending_cancel_count: 0,
       double_pending_cancel?: false
     }}
  end

  @impl Zeroconf.Backend
  def register_service(opts, state) do
    name = get_opt(opts, :name, "svc")
    auto_rename = get_opt(opts, :auto_rename, false)

    if name == "collide" and not auto_rename do
      {:error, :collision, state}
    else
      id = state.next_id

      service = %Service{
        name: name,
        type: get_opt(opts, :type, "_http._tcp"),
        domain: get_opt(opts, :domain, "local"),
        subtypes: get_opt(opts, :subtypes, []),
        host: get_opt(opts, :host, nil),
        port: get_opt(opts, :port, 4000),
        txt: get_opt(opts, :txt, []),
        interface_index: get_opt(opts, :interface_index, 0)
      }

      next_state = %{state | next_id: id + 1, active: [id | state.active]}
      {:ok, id, service, next_state}
    end
  end

  @impl Zeroconf.Backend
  def update_service_txt(_handle, _txt, state), do: {:ok, state}

  @impl Zeroconf.Backend
  def register_alias(_hostname, _ip, _opts, state) do
    id = state.next_id
    {:ok, id, %{state | next_id: id + 1, active: [id | state.active]}}
  end

  @impl Zeroconf.Backend
  def register_record(%Record{}, _opts, state) do
    id = state.next_id
    {:ok, id, %{state | next_id: id + 1, active: [id | state.active]}}
  end

  @impl Zeroconf.Backend
  def update_record(_handle, _rdata, _opts, state), do: {:ok, state}

  @impl Zeroconf.Backend
  def browse_services("_async._tcp", _opts, state) do
    token = state.next_token

    {:pending, token,
     %{state | next_token: token + 1, pending_active: [token | state.pending_active]}}
  end

  def browse_services(_type, _opts, state) do
    id = state.next_id
    {:ok, id, %{state | next_id: id + 1, active: [id | state.active]}}
  end

  @impl Zeroconf.Backend
  def browse_service_types(_opts, state) do
    id = state.next_id
    {:ok, id, %{state | next_id: id + 1, active: [id | state.active]}}
  end

  @impl Zeroconf.Backend
  def browse_domains(_opts, state) do
    id = state.next_id
    {:ok, id, %{state | next_id: id + 1, active: [id | state.active]}}
  end

  @impl Zeroconf.Backend
  def watch_record(_name, _rr_type, _opts, state) do
    id = state.next_id
    {:ok, id, %{state | next_id: id + 1, active: [id | state.active]}}
  end

  @impl Zeroconf.Backend
  def resolve_service_meta(%Instance{} = inst, _opts, state) do
    {:ok, %Service{name: inst.name, type: inst.type, host: "host.local", port: 4000}, state}
  end

  @impl Zeroconf.Backend
  def watch_host(_hostname, _opts, state) do
    id = state.next_id
    {:ok, id, %{state | next_id: id + 1, active: [id | state.active]}}
  end

  @impl Zeroconf.Backend
  def resolve_address(_ip, _opts, state), do: {:ok, "host.local", state}

  @impl Zeroconf.Backend
  def cancel(id, state) do
    if mem?(state.cancelled, id) or not mem?(state.active, id) do
      {:ok, %{state | double_cancel?: true, cancel_count: state.cancel_count + 1}}
    else
      {:ok,
       %{
         state
         | active: remove(state.active, id),
           cancelled: [id | state.cancelled],
           cancel_count: state.cancel_count + 1
       }}
    end
  end

  @impl Zeroconf.Backend
  def cancel_pending(token, state) do
    if mem?(state.pending_cancelled, token) do
      {:ok,
       %{
         state
         | double_pending_cancel?: true,
           pending_cancel_count: state.pending_cancel_count + 1
       }}
    else
      {:ok,
       %{
         state
         | pending_active: remove(state.pending_active, token),
           pending_cancelled: [token | state.pending_cancelled],
           pending_cancel_count: state.pending_cancel_count + 1
       }}
    end
  end

  @impl Zeroconf.Backend
  def handle_info({:fake_backend_event, id, payload}, state) do
    {:ok, [{:event, id, payload}], state}
  end

  def handle_info({:fake_terminal_event, id, payload}, state) do
    if mem?(state.active, id) do
      next_state = %{
        state
        | active: remove(state.active, id),
          retired: [id | state.retired],
          retired_count: state.retired_count + 1
      }

      {:ok, [{:terminal_event, id, payload}], next_state}
    else
      {:ok, [{:terminal_event, id, payload}], state}
    end
  end

  def handle_info({:fake_pending_handle, token, handle}, state) do
    cond do
      mem?(state.pending_active, token) ->
        next_state = %{
          state
          | pending_active: remove(state.pending_active, token),
            pending_completed: [token | state.pending_completed],
            active: [handle | state.active]
        }

        {:ok, [{:pending_reply, token, {:handle, handle}}], next_state}

      mem?(state.pending_completed, token) ->
        # Unconditionally deliver duplicate completion, whether handle is still
        # active OR already explicitly cancelled via Server.cancel/2.
        {:ok, [{:pending_reply, token, {:handle, handle}}], state}

      mem?(state.pending_cancelled, token) and not mem?(state.pending_late_sent, token) ->
        # First late completion arriving after cancel_pending/2 (allocates a handle that
        # Zeroconf.Server must immediately cancel via backend.cancel/2).
        next_state = %{
          state
          | pending_late_sent: [token | state.pending_late_sent],
            active: [handle | state.active]
        }

        {:ok, [{:pending_reply, token, {:handle, handle}}], next_state}

      mem?(state.pending_cancelled, token) ->
        # Second (duplicate) late completion after cancel_pending/2 — must NOT
        # trigger a second backend.cancel/2.
        {:ok, [{:pending_reply, token, {:handle, handle}}], state}

      true ->
        {:ok, [], state}
    end
  end

  def handle_info(_msg, state) do
    {:ok, [], state}
  end

  @impl Zeroconf.Backend
  def terminate(_reason, _state), do: :ok

  def emit(server, id, payload) do
    Kernel.send(server, {:fake_backend_event, id, payload})
    :ok
  end

  def emit_terminal(server, id, payload) do
    Kernel.send(server, {:fake_terminal_event, id, payload})
    :ok
  end

  def emit_pending_handle(server, token, handle) do
    Kernel.send(server, {:fake_pending_handle, token, handle})
    :ok
  end

  defp mem?([], _target), do: false
  defp mem?([head | _rest], target) when head === target, do: true
  defp mem?([_head | rest], target), do: mem?(rest, target)

  defp remove([], _target), do: []
  defp remove([head | rest], target) when head === target, do: remove(rest, target)
  defp remove([head | rest], target), do: [head | remove(rest, target)]

  defp get_opt([], _key, default), do: default
  defp get_opt([{key, val} | _rest], key, _default), do: val
  defp get_opt([_other | rest], key, default), do: get_opt(rest, key, default)
end

defmodule Zeroconf.ServerLawCollector do
  @moduledoc false
  use Lynx.Recorder
  use Lynx.Collector

  alias Zeroconf.Error

  @impl Lynx.Collector
  def init(_arg) do
    %{
      registered: 0,
      bad_reply?: false
    }
  end

  @impl Lynx.Collector
  def collect(
        {:call, {:with_deadline_token, _deadline, _call_token, inner}, reply, _from},
        history
      ) do
    collect_call(inner, unwrap_handoff_reply(reply), history)
  end

  def collect({:call, {:with_deadline, _deadline, inner}, reply, _from}, history) do
    collect_call(inner, unwrap_handoff_reply(reply), history)
  end

  def collect({:call, {:with_timeout, _timeout, inner}, reply, _from}, history) do
    collect_call(inner, unwrap_handoff_reply(reply), history)
  end

  def collect({:call, inner, reply, _from}, history) do
    collect_call(inner, unwrap_handoff_reply(reply), history)
  end

  def collect(_event, history), do: history

  defp collect_call({:register_service, _opts}, {:ok, _ref, _svc}, history) do
    %{history | registered: history.registered + 1}
  end

  defp collect_call({:register_service, _opts}, {:error, :collision}, history) do
    history
  end

  defp collect_call({:register_alias, _host, _ip, _opts}, {:ok, _ref}, history) do
    %{history | registered: history.registered + 1}
  end

  defp collect_call({:register_record, _rec, _opts}, {:ok, _ref}, history) do
    %{history | registered: history.registered + 1}
  end

  defp collect_call({:browse_services, _type, _opts}, {:ok, _ref}, history) do
    %{history | registered: history.registered + 1}
  end

  defp collect_call({:browse_service_types, _opts}, {:ok, _ref}, history) do
    %{history | registered: history.registered + 1}
  end

  defp collect_call({:browse_domains, _opts}, {:ok, _ref}, history) do
    %{history | registered: history.registered + 1}
  end

  defp collect_call({:watch_record, _name, _rr_type, _opts}, {:ok, _ref}, history) do
    %{history | registered: history.registered + 1}
  end

  defp collect_call({:watch_host, _host, _opts}, {:ok, _ref}, history) do
    %{history | registered: history.registered + 1}
  end

  defp collect_call({:cancel, _ref}, :ok, history), do: history
  defp collect_call({:cancel, _ref}, {:error, :not_found}, history), do: history

  defp collect_call({:cancel, _ref}, _unexpected, history) do
    %{history | bad_reply?: true}
  end

  defp collect_call({:reconfirm_record, _rec}, {:error, %Error{reason: :unsupported}}, history) do
    history
  end

  defp collect_call({:reconfirm_record, _rec}, _unexpected, history) do
    %{history | bad_reply?: true}
  end

  defp collect_call(_call, _reply, history), do: history

  defp unwrap_handoff_reply({:zeroconf_handoff, _token, reply}), do: reply
  defp unwrap_handoff_reply(reply), do: reply
end

defmodule Zeroconf.ServerLawReachClient do
  @moduledoc false
  use Lynx.Recorder
  use Lynx.Client

  alias Zeroconf.{Error, Instance, Record, Server, ServerLawBackend}

  @inst %Instance{name: "Web", type: "_http._tcp", domain: "local", interface_index: 0}
  @rec %Record{name: "host.local", type: :a, rdata: <<192, 168, 1, 1>>}

  @impl Lynx.Client
  def init(%{server: server}, _arg) do
    %{server: server, outcome: :none}
  end

  @impl Lynx.Client
  def turn(%{server: server} = state) do
    # 1. Cancelling an unknown ref returns {:error, :not_found}
    {:error, :not_found} = Server.cancel(server, :unknown_ref, :infinity)

    # 2. Colliding registration returns {:error, :collision} without leaking
    {:error, :collision} =
      Server.register_service(
        server,
        [name: "collide", type: "_http._tcp", port: 4000],
        :infinity
      )

    # 3. Unsupported optional reconfirm_record returns {:error, %Error{reason: :unsupported}}
    {:error, %Error{reason: :unsupported}} = Server.reconfirm_record(server, @rec, :infinity)

    # 4. Browse services and verify live event delivery BEFORE cancel
    {:ok, ref} = Server.browse_services(server, "_http._tcp", [], :infinity)
    :ok = ServerLawBackend.emit(server, 1, {:service_added, @inst})

    receive do
      {^ref, {:service_added, %Instance{name: "Web"}}} -> :ok
    end

    # 5. Cancel returns :ok; second cancel returns {:error, :not_found}
    :ok = Server.cancel(server, ref, :infinity)
    {:error, :not_found} = Server.cancel(server, ref, :infinity)

    # 6. Late backend event for backend_ref 1 MUST NOT be routed after cancel
    :ok = ServerLawBackend.emit(server, 1, {:service_removed, @inst})
    # FIFO barrier call so handle_info has definitely been processed
    {:error, :not_found} = Server.cancel(server, :barrier, :infinity)

    outcome =
      receive do
        {^ref, _unexpected} -> :failed
      after
        0 -> :ok
      end

    {:stop, :normal, %{state | outcome: outcome}}
  end
end

defmodule Zeroconf.ServerLawOwnerClient do
  @moduledoc false
  use Lynx.Recorder
  use Lynx.Client

  alias Zeroconf.{Instance, Server}

  @impl Lynx.Client
  def init(%{server: server}, _arg) do
    %{
      server: server,
      phase: :idle,
      active_ref: nil,
      cancelled_ref: nil
    }
  end

  @impl Lynx.Client
  def turn(%{phase: :idle} = state) do
    choices do
      :register ->
        {:ok, ref, _svc} =
          Server.register_service(
            state.server,
            [name: "App", type: "_http._tcp", port: 4000],
            :infinity
          )

        {:ok, %{state | phase: :active, active_ref: ref}}

      :browse ->
        {:ok, ref} = Server.browse_services(state.server, "_http._tcp", [], :infinity)
        {:ok, %{state | phase: :active, active_ref: ref}}

      :cancel_unknown ->
        {:error, :not_found} = Server.cancel(state.server, :unknown, :infinity)
        {:stop, :normal, state}

      :done ->
        {:stop, :normal, state}
    end
  end

  def turn(%{phase: :active, active_ref: ref} = state) do
    drain_active(ref, state.cancelled_ref)

    choices do
      :cancel ->
        :ok = Server.cancel(state.server, ref, :infinity)
        # Erlang preserves point-to-point FIFO ordering from Server to this
        # owner, so any event sent before handle_call({:cancel, ref}) is already
        # queued ahead of the :ok reply. Draining here guarantees any later
        # {^ref, _} is a post-cancel routing violation.
        drain_active(ref, state.cancelled_ref)
        {:error, :not_found} = Server.cancel(state.server, ref, :infinity)
        {:ok, %{state | phase: :post_cancel, active_ref: nil, cancelled_ref: ref}}

      :crash ->
        {:stop, :crashed, state}
    end
  end

  def turn(%{phase: :post_cancel, cancelled_ref: cancelled_ref} = state) do
    # Synchronous FIFO barrier forces any backend events sent after cancel/2
    # through Server.handle_info/2 before checking our mailbox.
    {:error, :not_found} = Server.cancel(state.server, :barrier, :infinity)
    assert_no_post_cancel(cancelled_ref)
    {:stop, :normal, state}
  end

  defp assert_no_post_cancel(cancelled_ref) do
    receive do
      {ref, payload} when is_reference(ref) ->
        if ref === cancelled_ref do
          :erlang.error({:post_cancel_delivery, ref, payload})
        else
          :erlang.error({:unexpected_zeroconf_event, ref, payload})
        end
    after
      0 -> :ok
    end
  end

  defp drain_active(active_ref, cancelled_ref) do
    receive do
      {ref, {:service_added, %Instance{}}} when ref === active_ref ->
        drain_active(active_ref, cancelled_ref)

      {ref, payload} when is_reference(ref) ->
        if ref === cancelled_ref do
          :erlang.error({:post_cancel_delivery, ref, payload})
        else
          :erlang.error({:unexpected_zeroconf_event, ref, payload})
        end
    after
      0 -> :ok
    end
  end
end

defmodule Zeroconf.ServerLawSharedOwnerClient do
  @moduledoc false
  use Lynx.Recorder
  use Lynx.Client

  alias Zeroconf.{Instance, Server}

  @impl Lynx.Client
  def init(%{server: server}, _arg) do
    {:ok, r1, _svc} =
      Server.register_service(server, [name: "App", type: "_http._tcp", port: 4000], :infinity)

    {:ok, r2} = Server.browse_services(server, "_http._tcp", [], :infinity)

    %{
      server: server,
      r1: r1,
      r2: r2,
      cancelled: []
    }
  end

  @impl Lynx.Client
  def turn(state) do
    drain_messages(state.r1, state.r2, state.cancelled)

    choices do
      :cancel_r1 when state.r1 != nil ->
        :ok = Server.cancel(state.server, state.r1, :infinity)
        drain_messages(state.r1, state.r2, state.cancelled)
        {:error, :not_found} = Server.cancel(state.server, state.r1, :infinity)
        {:ok, %{state | r1: nil, cancelled: [state.r1 | state.cancelled]}}

      :cancel_r2 when state.r2 != nil ->
        :ok = Server.cancel(state.server, state.r2, :infinity)
        drain_messages(state.r1, state.r2, state.cancelled)
        {:error, :not_found} = Server.cancel(state.server, state.r2, :infinity)
        {:ok, %{state | r2: nil, cancelled: [state.r2 | state.cancelled]}}

      :crash ->
        {:stop, :crashed, state}

      :exit_normal ->
        if state.cancelled != [] do
          {:error, :not_found} = Server.cancel(state.server, :barrier, :infinity)
          drain_messages(state.r1, state.r2, state.cancelled)
        end

        {:stop, :normal, state}
    end
  end

  defp drain_messages(r1, r2, cancelled) do
    receive do
      {ref, {:service_added, %Instance{}}} when ref === r1 or ref === r2 ->
        drain_messages(r1, r2, cancelled)

      {ref, payload} when is_reference(ref) ->
        if mem?(cancelled, ref) do
          :erlang.error({:post_cancel_delivery, ref, payload})
        else
          :erlang.error({:unexpected_zeroconf_event, ref, payload})
        end
    after
      0 -> :ok
    end
  end

  defp mem?([], _target), do: false
  defp mem?([head | _rest], target) when head === target, do: true
  defp mem?([_head | rest], target), do: mem?(rest, target)
end

defmodule Zeroconf.ServerLawAllOpsClient do
  @moduledoc false
  use Lynx.Recorder
  use Lynx.Client

  alias Zeroconf.{Instance, Record, Server}

  @rec %Record{name: "myalias.local", type: :txt, rdata: <<3, "a=1">>, ttl: 120}

  @impl Lynx.Client
  def init(%{server: server}, _arg) do
    %{server: server, phase: :idle, ref: nil, cancelled_ref: nil}
  end

  @impl Lynx.Client
  def turn(%{phase: :idle} = state) do
    choices do
      :register_alias ->
        {:ok, ref} =
          Server.register_alias(state.server, "myalias.local", {192, 168, 1, 50}, [], :infinity)

        {:ok, %{state | phase: :active, ref: ref}}

      :register_record ->
        {:ok, ref} = Server.register_record(state.server, @rec, [], :infinity)
        {:ok, %{state | phase: :active, ref: ref}}

      :browse_service_types ->
        {:ok, ref} = Server.browse_service_types(state.server, [], :infinity)
        {:ok, %{state | phase: :active, ref: ref}}

      :browse_domains ->
        {:ok, ref} = Server.browse_domains(state.server, [type: :browse], :infinity)
        {:ok, %{state | phase: :active, ref: ref}}

      :watch_record ->
        {:ok, ref} = Server.watch_record(state.server, "myalias.local", :txt, [], :infinity)
        {:ok, %{state | phase: :active, ref: ref}}

      :watch_host ->
        {:ok, ref} = Server.watch_host(state.server, "myalias.local", [], :infinity)
        {:ok, %{state | phase: :active, ref: ref}}
    end
  end

  def turn(%{phase: :active, ref: ref} = state) do
    drain_active(ref)

    choices do
      :cancel ->
        :ok = Server.cancel(state.server, ref, :infinity)
        drain_active(ref)
        {:error, :not_found} = Server.cancel(state.server, ref, :infinity)
        {:ok, %{state | phase: :post_cancel, ref: nil, cancelled_ref: ref}}

      :crash ->
        {:stop, :crashed, state}
    end
  end

  def turn(%{phase: :post_cancel, cancelled_ref: cancelled_ref} = state) do
    {:error, :not_found} = Server.cancel(state.server, :barrier, :infinity)
    assert_no_post_cancel(cancelled_ref)
    {:stop, :normal, state}
  end

  defp drain_active(active_ref) do
    receive do
      {ref, {:service_added, %Instance{}}} when ref === active_ref ->
        drain_active(active_ref)

      {ref, payload} when is_reference(ref) ->
        :erlang.error({:unexpected_zeroconf_event, ref, payload})
    after
      0 -> :ok
    end
  end

  defp assert_no_post_cancel(cancelled_ref) do
    receive do
      {ref, payload} when is_reference(ref) ->
        if ref === cancelled_ref do
          :erlang.error({:post_cancel_delivery, ref, payload})
        else
          :erlang.error({:unexpected_zeroconf_event, ref, payload})
        end
    after
      0 -> :ok
    end
  end
end

defmodule Zeroconf.ServerLawEventDriver do
  @moduledoc false
  use Lynx.Recorder
  use Lynx.Client

  alias Zeroconf.{Instance, ServerLawBackend}

  @inst %Instance{name: "Discovered", type: "_http._tcp", domain: "local", interface_index: 0}

  @impl Lynx.Client
  def init(%{server: server}, max_id) do
    %{server: server, max_id: max_id}
  end

  @impl Lynx.Client
  def turn(%{server: server, max_id: max_id} = state) do
    choices do
      :emit_1 ->
        :ok = ServerLawBackend.emit(server, 1, {:service_added, @inst})
        {:stop, :normal, state}

      :emit_2 when max_id >= 2 ->
        :ok = ServerLawBackend.emit(server, 2, {:service_added, @inst})
        {:stop, :normal, state}

      :done ->
        {:stop, :normal, state}
    end
  end
end

defmodule Zeroconf.ServerLawPendingClient do
  @moduledoc false
  use Lynx.Recorder
  use Lynx.Client

  alias Zeroconf.{Error, Server}

  @impl Lynx.Client
  def init(%{server: server}, mode) do
    %{server: server, mode: mode, outcome: :none}
  end

  @impl Lynx.Client
  def turn(%{server: server, mode: :timeout_or_complete} = state) do
    # Call with `:infinity` on the client side so Lynx isolates the server-side
    # `10` ms pending timer (Lynx models finite call timeouts abstractly without
    # wall-clock ordering between 10 ms and 1010 ms).
    outcome =
      case GenServer.call(
             server,
             {:with_timeout, 10, {:browse_services, "_async._tcp", []}},
             :infinity
           ) do
        {:ok, ref} ->
          :ok = Server.cancel(server, ref, :infinity)
          {:error, :not_found} = Server.cancel(server, ref, :infinity)
          :ok

        {:error, %Error{reason: :timeout, detail: :browse_services}} ->
          :ok
      end

    {:stop, :normal, %{state | outcome: outcome}}
  end

  def turn(%{server: server, mode: :caller_crash} = state) do
    tag = make_ref()

    Kernel.send(
      server,
      {:"$gen_call", {self(), tag},
       {:with_timeout, :infinity, {:browse_services, "_async._tcp", []}}}
    )

    {:stop, :crashed, %{state | outcome: :crashed}}
  end
end

defmodule Zeroconf.ServerLawPendingDriver do
  @moduledoc false
  use Lynx.Recorder
  use Lynx.Client

  alias Zeroconf.ServerLawBackend

  @impl Lynx.Client
  def init(%{server: server}, _arg) do
    %{server: server, sent: 0}
  end

  @impl Lynx.Client
  def turn(%{server: server, sent: sent} = state) do
    choices do
      :deliver_once when sent < 2 ->
        :ok = ServerLawBackend.emit_pending_handle(server, 1, "/async/1")
        {:ok, %{state | sent: sent + 1}}

      :done ->
        {:stop, :normal, state}
    end
  end
end

defmodule Zeroconf.ServerLawTerminalOwnerClient do
  @moduledoc false
  use Lynx.Recorder
  use Lynx.Client

  alias Zeroconf.{Error, Instance, Server}

  @impl Lynx.Client
  def init(%{server: server}, _arg) do
    {:ok, r1} = Server.browse_services(server, "_http._tcp", [], :infinity)
    {:ok, r2} = Server.browse_services(server, "_ssh._tcp", [], :infinity)

    %{
      server: server,
      r1: r1,
      r2: r2,
      done_refs: []
    }
  end

  @impl Lynx.Client
  def turn(state) do
    done_refs = drain_messages(state.r1, state.r2, state.done_refs)
    state = %{state | done_refs: done_refs}

    choices do
      :cancel_r1 when state.r1 != nil ->
        case Server.cancel(state.server, state.r1, :infinity) do
          :ok -> :ok
          {:error, :not_found} -> :ok
        end

        done_after = drain_messages(state.r1, state.r2, state.done_refs)
        {:error, :not_found} = Server.cancel(state.server, state.r1, :infinity)
        {:ok, %{state | r1: nil, done_refs: add_unique(done_after, state.r1)}}

      :cancel_r2 when state.r2 != nil ->
        case Server.cancel(state.server, state.r2, :infinity) do
          :ok -> :ok
          {:error, :not_found} -> :ok
        end

        done_after = drain_messages(state.r1, state.r2, state.done_refs)
        {:error, :not_found} = Server.cancel(state.server, state.r2, :infinity)
        {:ok, %{state | r2: nil, done_refs: add_unique(done_after, state.r2)}}

      :crash ->
        {:stop, :crashed, state}

      :exit_normal ->
        {:error, :not_found} = Server.cancel(state.server, :barrier, :infinity)
        _ = drain_messages(state.r1, state.r2, state.done_refs)
        {:stop, :normal, state}
    end
  end

  defp drain_messages(r1, r2, done_refs) do
    receive do
      {ref, {:error, %Error{detail: :terminal}}} when is_reference(ref) ->
        if mem?(done_refs, ref) do
          :erlang.error({:duplicate_or_post_terminal_delivery, ref})
        else
          drain_messages(r1, r2, [ref | done_refs])
        end

      {ref, {:error, %Error{detail: :recoverable}}} when ref === r1 or ref === r2 ->
        if mem?(done_refs, ref) do
          :erlang.error({:post_terminal_delivery, ref, :recoverable})
        else
          drain_messages(r1, r2, done_refs)
        end

      {ref, {:service_added, %Instance{}}} when ref === r1 or ref === r2 ->
        if mem?(done_refs, ref) do
          :erlang.error({:post_terminal_delivery, ref, :service_added})
        else
          drain_messages(r1, r2, done_refs)
        end

      {ref, payload} when is_reference(ref) ->
        :erlang.error({:unexpected_zeroconf_event, ref, payload})
    after
      0 -> done_refs
    end
  end

  defp add_unique(list, item) do
    if mem?(list, item), do: list, else: [item | list]
  end

  defp mem?([], _target), do: false
  defp mem?([head | _rest], target) when head === target, do: true
  defp mem?([_head | rest], target), do: mem?(rest, target)
end

defmodule Zeroconf.ServerLawTerminalDriver do
  @moduledoc false
  use Lynx.Recorder
  use Lynx.Client

  alias Zeroconf.{Error, Instance, ServerLawBackend}

  @inst %Instance{name: "Late", type: "_http._tcp", domain: "local", interface_index: 0}
  @term_err %Error{reason: :collision, detail: :terminal}
  @recov_err %Error{reason: :daemon_error, detail: :recoverable}

  @impl Lynx.Client
  def init(%{server: server}, _arg) do
    %{server: server, step: 0}
  end

  @impl Lynx.Client
  def turn(%{server: server, step: step} = state) do
    choices do
      :terminal_1_twice when step < 2 ->
        :ok = ServerLawBackend.emit_terminal(server, 1, {:error, @term_err})
        :ok = ServerLawBackend.emit_terminal(server, 1, {:error, @term_err})
        :ok = ServerLawBackend.emit(server, 1, {:service_added, @inst})
        {:ok, %{state | step: step + 1}}

      :recoverable_2 when step < 2 ->
        :ok = ServerLawBackend.emit(server, 2, {:error, @recov_err})
        {:ok, %{state | step: step + 1}}

      :terminal_2 when step < 2 ->
        :ok = ServerLawBackend.emit_terminal(server, 2, {:error, @term_err})
        {:ok, %{state | step: step + 1}}

      :done ->
        {:stop, :normal, state}
    end
  end
end

defmodule Zeroconf.ServerLawsTest do
  use ExUnit.Case, async: false
  use Lynx.Case

  @moduletag timeout: 300_000

  alias Zeroconf.{
    Server,
    ServerLawAllOpsClient,
    ServerLawBackend,
    ServerLawCollector,
    ServerLawEventDriver,
    ServerLawOwnerClient,
    ServerLawPendingClient,
    ServerLawPendingDriver,
    ServerLawReachClient,
    ServerLawSharedOwnerClient,
    ServerLawTerminalDriver,
    ServerLawTerminalOwnerClient
  }

  alias Zeroconf.Machine.Registry

  @server_opts [backend: ServerLawBackend, backend_opts: []]

  @doc false
  def server_invariant?(state, history) do
    reg = state.registry
    bs = state.backend_state

    not bs.double_cancel? and
      not bs.double_pending_cancel? and
      not history.bad_reply? and
      map_size(reg.refs) == map_size(reg.backend_refs) and
      map_size(reg.owners) == map_size(reg.monitors) and
      map_size(state.handle_meta) <= map_size(reg.refs) and
      map_size(state.pending) == map_size(state.pending_monitors) and
      map_size(state.pending) == list_length(state.pending_order, 0) and
      map_size(state.provisional_handoffs) == map_size(state.provisional_monitors) and
      map_size(reg.refs) == list_length(bs.active, 0) and
      bs.cancel_count + bs.retired_count <= history.registered
  end

  @doc false
  def pending_invariant?(state, history) do
    reg = state.registry
    bs = state.backend_state

    not bs.double_cancel? and
      not bs.double_pending_cancel? and
      not history.bad_reply? and
      map_size(reg.refs) == map_size(reg.backend_refs) and
      map_size(reg.owners) == map_size(reg.monitors) and
      map_size(state.handle_meta) <= map_size(reg.refs) and
      map_size(state.pending) == map_size(state.pending_monitors) and
      map_size(state.pending) == list_length(state.pending_order, 0) and
      map_size(state.provisional_handoffs) == map_size(state.provisional_monitors) and
      bs.cancel_count <= 1
  end

  @doc false
  def settled_cleanly?(servers) do
    case servers do
      [%{state: state, history: history}] ->
        reg = state.registry
        bs = state.backend_state

        map_size(reg.refs) == 0 and
          map_size(reg.backend_refs) == 0 and
          map_size(reg.owners) == 0 and
          map_size(reg.monitors) == 0 and
          map_size(state.handle_meta) == 0 and
          map_size(state.pending) == 0 and
          map_size(state.pending_monitors) == 0 and
          state.pending_order == [] and
          map_size(state.provisional_handoffs) == 0 and
          map_size(state.provisional_monitors) == 0 and
          bs.active == [] and
          bs.pending_active == [] and
          not bs.double_cancel? and
          not bs.double_pending_cancel? and
          not history.bad_reply? and
          bs.cancel_count + bs.retired_count == history.registered

      _other ->
        false
    end
  end

  @doc false
  def pending_settled_cleanly?(servers) do
    case servers do
      [%{state: state, history: history}] ->
        reg = state.registry
        bs = state.backend_state

        map_size(reg.refs) == 0 and
          map_size(reg.backend_refs) == 0 and
          map_size(reg.owners) == 0 and
          map_size(reg.monitors) == 0 and
          map_size(state.handle_meta) == 0 and
          map_size(state.pending) == 0 and
          map_size(state.pending_monitors) == 0 and
          state.pending_order == [] and
          map_size(state.provisional_handoffs) == 0 and
          map_size(state.provisional_monitors) == 0 and
          bs.active == [] and
          bs.pending_active == [] and
          not bs.double_cancel? and
          not bs.double_pending_cancel? and
          not history.bad_reply? and
          bs.cancel_count <= 1

      _other ->
        false
    end
  end

  @doc false
  def list_length([], acc), do: acc
  def list_length([_head | rest], acc), do: list_length(rest, acc + 1)

  laws "Server" do
    postlude "postlude/server"

    cutoff &:erlang.monotonic_time/1
    cutoff &Server.resolve_server_within/2

    dynamic &ServerLawBackend.init/1
    dynamic &ServerLawBackend.register_service/2
    dynamic &ServerLawBackend.update_service_txt/3
    dynamic &ServerLawBackend.register_alias/4
    dynamic &ServerLawBackend.register_record/3
    dynamic &ServerLawBackend.update_record/4
    dynamic &ServerLawBackend.browse_services/3
    dynamic &ServerLawBackend.browse_service_types/2
    dynamic &ServerLawBackend.browse_domains/2
    dynamic &ServerLawBackend.watch_record/4
    dynamic &ServerLawBackend.resolve_service_meta/3
    dynamic &ServerLawBackend.watch_host/3
    dynamic &ServerLawBackend.resolve_address/3
    dynamic &ServerLawBackend.cancel/2
    dynamic &ServerLawBackend.cancel_pending/2
    dynamic &ServerLawBackend.handle_info/2
    dynamic &ServerLawBackend.terminate/2

    # Universally quantified Lean-kernel theorem (no `trust: :native`):
    # Cancelling any unknown ref on any server state (with arbitrary pending
    # state) returns `{:reply, {:error, :not_found}, state}` with exact state
    # preservation and zero side effects.
    law cancel_unknown_returns_not_found_without_mutating_state(
          backend,
          backend_state,
          refs,
          backend_refs,
          monitors,
          owners,
          handle_meta,
          pending,
          pending_monitors,
          pending_order,
          abandoned_pending,
          provisional_handoffs,
          provisional_monitors,
          caller,
          ref
        ),
        requires:
          is_map(refs) and is_map(backend_refs) and is_map(monitors) and is_map(owners) and
            not Map.has_key?(refs, ref),
        ensures:
          (
            reg = %Registry{
              backend_refs: backend_refs,
              monitors: monitors,
              owners: owners,
              refs: refs
            }

            state = %Server{
              backend: backend,
              backend_state: backend_state,
              registry: reg,
              handle_meta: handle_meta,
              pending: pending,
              pending_monitors: pending_monitors,
              pending_order: pending_order,
              abandoned_pending: abandoned_pending,
              provisional_handoffs: provisional_handoffs,
              provisional_monitors: provisional_monitors
            }

            Server.handle_call({:cancel, ref}, caller, state) ===
              {:reply, {:error, :not_found}, state}
          ),
        proof: ~LEAN"""
        exact ServerProofs.cancel_unknown_law backend backend_state refs backend_refs monitors owners handle_meta pending pending_monitors pending_order abandoned_pending provisional_handoffs provisional_monitors caller ref requires
        """

    # Reachability, post-cancel suppression, unknown/duplicate cancel idempotency,
    # collision non-leak, and optional reconfirm_record :unsupported verification.
    server_law server_reach_delivery_and_post_cancel_suppression,
      servers: [
        server: {Server, @server_opts}
      ],
      clients: [
        client: {ServerLawReachClient, nil}
      ],
      bound: [turns: 1, instances: 1],
      history: {ServerLawCollector, nil},
      invariants: [
        server: server_invariant?(state, history)
      ],
      ensures:
        match?([%{state: %{outcome: :ok}}], clients.client) and
          settled_cleanly?(servers.server),
      trust: :native,
      proof: ~LEAN"""
      zeroconf_server_check
      """

    # Shared-owner multi-handle cancel vs :DOWN race:
    # A single owner holds 2 handles sharing 1 monitor while a concurrent
    # backend event driver emits events for both handles. Explores every
    # interleaving of partial cancel (:keep_monitor) + crash (:DOWN),
    # full cancel (:demonitor) + crash (:DOWN race), and immediate crash.
    # Proves backend.cancel/2 is called at most once per handle (exact count == 2),
    # zero post-cancel {ref, _} messages are routed, and zero refs or
    # monitors leak.
    server_law server_shared_owner_cancel_and_down_race,
      servers: [
        server: {Server, @server_opts}
      ],
      clients: [
        owner: {ServerLawSharedOwnerClient, nil},
        events: {ServerLawEventDriver, 2}
      ],
      bound: [turns: 3, instances: 1],
      history: {ServerLawCollector, nil},
      invariants: [
        server: server_invariant?(state, history)
      ],
      ensures:
        settled_cleanly?(servers.server) and
          match?([%{state: %{backend_state: %{cancel_count: 2}}}], servers.server),
      trust: :native,
      proof: ~LEAN"""
      zeroconf_server_check
      """

    # Exercises register_alias, register_record, browse_service_types,
    # browse_domains, watch_record, and watch_host across cancel, duplicate
    # cancel, post-cancel FIFO barrier, owner crash, and backend events.
    server_law server_alias_record_and_watch_lifecycle,
      servers: [
        server: {Server, @server_opts}
      ],
      clients: [
        actor: {ServerLawAllOpsClient, nil},
        events: {ServerLawEventDriver, 1}
      ],
      bound: [turns: 3, instances: 1],
      history: {ServerLawCollector, nil},
      invariants: [
        server: server_invariant?(state, history)
      ],
      ensures: settled_cleanly?(servers.server),
      trust: :native,
      proof: ~LEAN"""
      zeroconf_server_check
      """

    # Concurrent multi-owner interleavings of register_service, browse_services,
    # unknown cancel, duplicate cancel, post-cancel FIFO barrier, owner crashes,
    # and concurrent backend events.
    # Proves across every interleaving:
    #   - no leaked refs or monitors after all owners exit or cancel
    #   - backend.cancel/2 invoked at most once per handle (exact match to registered)
    #   - no {ref, ...} routed after cancel/2 returns :ok
    #   - unknown or already-cancelled cancel/2 returns {:error, :not_found}
    server_law server_concurrent_owners_interleavings_and_cleanup,
      servers: [
        server: {Server, @server_opts}
      ],
      clients: [
        owner1: {ServerLawOwnerClient, nil},
        owner2: {ServerLawOwnerClient, nil},
        events: {ServerLawEventDriver, 2}
      ],
      bound: [turns: 3, instances: 1],
      history: {ServerLawCollector, nil},
      invariants: [
        server: server_invariant?(state, history)
      ],
      ensures: settled_cleanly?(servers.server),
      trust: :native,
      proof: ~LEAN"""
      zeroconf_server_check
      """

    # Asynchronous pending lifecycle across completion, duplicate completion on
    # a live or already-cancelled binary handle, finite deadline expiry, and
    # duplicate late reply races.
    server_law server_async_pending_timeout_and_duplicate_completion,
      servers: [
        server: {Server, @server_opts}
      ],
      clients: [
        client: {ServerLawPendingClient, :timeout_or_complete},
        driver: {ServerLawPendingDriver, nil}
      ],
      bound: [turns: 3, instances: 1],
      history: {ServerLawCollector, nil},
      invariants: [
        server: pending_invariant?(state, history)
      ],
      ensures:
        match?([%{state: %{outcome: :ok}}], clients.client) and
          pending_settled_cleanly?(servers.server),
      trust: :native,
      proof: ~LEAN"""
      zeroconf_server_check
      """

    # Caller crash racing with asynchronous pending handle completion and
    # duplicate late delivery. Proves dead callers never leak pending entries,
    # monitors, or orphaned binary handles, and never double-cancel.
    server_law server_async_pending_caller_crash_and_late_handle,
      servers: [
        server: {Server, @server_opts}
      ],
      clients: [
        client: {ServerLawPendingClient, :caller_crash},
        driver: {ServerLawPendingDriver, nil}
      ],
      bound: [turns: 3, instances: 1],
      history: {ServerLawCollector, nil},
      invariants: [
        server: pending_invariant?(state, history)
      ],
      ensures: pending_settled_cleanly?(servers.server),
      trust: :native,
      proof: ~LEAN"""
      zeroconf_server_check
      """

    # Terminal backend events vs recoverable errors, explicit cancel, and owner
    # crash races under a shared owner holding 2 handles. Proves:
    #   - terminal events deliver at most once and drop duplicate/late events
    #   - terminal retirement removes ref and releases owner monitor only when
    #     the last handle retires (retaining it while live handles remain)
    #   - backend.cancel/2 is never invoked for terminally retired handles
    #   - recoverable {:event, handle, {:error, _}} leaves handles live
    server_law server_terminal_event_retirement_and_owner_monitor_cleanup,
      servers: [
        server: {Server, @server_opts}
      ],
      clients: [
        owner: {ServerLawTerminalOwnerClient, nil},
        driver: {ServerLawTerminalDriver, nil}
      ],
      bound: [turns: 3, instances: 1],
      history: {ServerLawCollector, nil},
      invariants: [
        server: server_invariant?(state, history)
      ],
      ensures: settled_cleanly?(servers.server),
      trust: :native,
      proof: ~LEAN"""
      zeroconf_server_check
      """
  end
end
