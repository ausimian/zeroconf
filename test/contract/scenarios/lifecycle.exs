defmodule Zeroconf.Contract.Scenarios.Lifecycle do
  @moduledoc """
  Shared deterministic contract scenarios for resource ownership, concurrent
  stalled lookups (C8/C9/A8), abandoned setup & late reply cleanup, cancellation,
  terminal error handle retirement (C11), deadlines, and fatal disconnect
  supervision recovery.
  """

  import ExUnit.Assertions

  alias Zeroconf.Contract.Helpers
  alias Zeroconf.{Error, Instance, Service}

  defmacro __using__(opts) do
    fixture = Keyword.fetch!(opts, :fixture)

    quote do
      describe "contract: lifecycle, cleanup, and fault injection" do
        test "cancel/2 is idempotent and drops late daemon events arriving after cancellation" do
          unquote(__MODULE__).run_cancel_and_late_reply(unquote(fixture), &on_exit/1)
        end

        test "owner process crash cleans up all shared-monitor handles without affecting other owners" do
          unquote(__MODULE__).run_owner_crash_cleanup(unquote(fixture), &on_exit/1)
        end

        test "terminal handle errors automatically retire ref, clean handle_meta/monitors, and preserve sibling handles" do
          unquote(__MODULE__).run_terminal_handle_retirement(unquote(fixture), &on_exit/1)
        end

        test "server remains responsive during a stalled pending lookup and cleans up abandoned lookups and late replies" do
          unquote(__MODULE__).run_concurrent_stalled_lookup_and_abandonment(
            unquote(fixture),
            &on_exit/1
          )
        end

        test "abandoned handle-creating setup tracks abandonment and cancels late handle-bearing reply cleanly" do
          unquote(__MODULE__).run_abandoned_handle_bearing_late_reply(
            unquote(fixture),
            &on_exit/1
          )
        end

        test "stalled registration times out without leaking registry or backend handles" do
          unquote(__MODULE__).run_stalled_registration(unquote(fixture), &on_exit/1)
        end

        @tag :capture_log
        test "fatal disconnect flushes {ref, {:error, %Zeroconf.Error{reason: :disconnected}}} and recovers under supervision" do
          unquote(__MODULE__).run_disconnect_recovery(unquote(fixture), &on_exit/1)
        end
      end
    end
  end

  def run_cancel_and_late_reply(fixture, on_exit_fun) do
    {:ok, ctx} = fixture.start_server([])
    on_exit_fun.(fn -> fixture.stop_server(ctx) end)

    assert {:ok, ref} = Zeroconf.browse_services(ctx.zc, "_http._tcp", into: self())
    token = fixture.capture_handle(ctx, ref)

    assert :ok = Zeroconf.cancel(ctx.zc, ref)
    assert {:error, :not_found} = Zeroconf.cancel(ctx.zc, ref)
    Helpers.assert_clean_state(fixture, ctx)

    late_inst = %Instance{name: "Late", type: "_http._tcp", domain: "local", interface_index: 2}
    :ok = fixture.emit_event(ctx, token, {:service_added, late_inst})
    refute_receive {^ref, _}, 50
    Helpers.assert_clean_state(fixture, ctx)
  end

  def run_owner_crash_cleanup(fixture, on_exit_fun) do
    {:ok, ctx} = fixture.start_server([])
    on_exit_fun.(fn -> fixture.stop_server(ctx) end)

    assert {:ok, keep_ref} = Zeroconf.browse_services(ctx.zc, "_keep._tcp", into: self())

    parent = self()

    owner =
      spawn(fn ->
        {:ok, b_ref} = Zeroconf.browse_services(ctx.zc, "_http._tcp", into: self())

        {:ok, s_ref, %Service{}} =
          Zeroconf.register_service(ctx.zc, name: "OwnerSvc", type: "_http._tcp", port: 4100)

        send(parent, {:owner_ready, b_ref, s_ref})
        receive do: (:hold -> :ok)
      end)

    mon = Process.monitor(owner)
    assert_receive {:owner_ready, _b_ref, _s_ref}, 2_000

    stats = Helpers.registry_stats(ctx.zc)
    assert stats.handles == 3
    assert stats.handle_meta == 2
    assert stats.owners == 2
    assert stats.monitors == 2

    Process.exit(owner, :kill)
    assert_receive {:DOWN, ^mon, :process, ^owner, :killed}, 1_000

    Helpers.wait_until(fn ->
      reg = Helpers.registry_stats(ctx.zc)
      res = fixture.resource_counts(ctx)

      reg.handles == 1 and reg.handle_meta == 1 and reg.owners == 1 and reg.monitors == 1 and
        res.backend_handles == 1 and res.daemon_handles == 1
    end)

    keep_inst = %Instance{
      name: "Survivor",
      type: "_keep._tcp",
      domain: "local",
      interface_index: 1
    }

    :ok = fixture.emit_event(ctx, keep_ref, {:service_added, keep_inst})
    assert_receive {^keep_ref, {:service_added, ^keep_inst}}, 1_000

    assert :ok = Zeroconf.cancel(ctx.zc, keep_ref)
    Helpers.assert_clean_state(fixture, ctx)
  end

  def run_terminal_handle_retirement(fixture, on_exit_fun) do
    {:ok, ctx} = fixture.start_server([])
    on_exit_fun.(fn -> fixture.stop_server(ctx) end)

    # Hold sibling handles under the same owner to verify monitor stays alive while sibling survives.
    assert {:ok, keep_ref} = Zeroconf.browse_services(ctx.zc, "_keep._tcp", into: self())

    assert {:ok, s_ref, %Service{}} =
             Zeroconf.register_service(ctx.zc, name: "ErrSvc", type: "_http._tcp", port: 4101)

    assert {:ok, b_ref} = Zeroconf.browse_services(ctx.zc, "_fail._tcp", into: self())
    b_token = fixture.capture_handle(ctx, b_ref)

    # C11: terminal error on service retires s_ref automatically (no manual cancel needed).
    :ok = fixture.inject_handle_error(ctx, s_ref, :daemon_error)
    assert_receive {^s_ref, {:error, %Error{reason: :daemon_error}}}, 1_000
    assert {:error, :not_found} = Zeroconf.cancel(ctx.zc, s_ref)
    assert {:error, :not_found} = Zeroconf.update_service_txt(ctx.zc, s_ref, [{"v", "2"}])

    # C11: terminal error on browser retires b_ref, cleans handle_meta, and drops subsequent events.
    :ok = fixture.inject_handle_error(ctx, b_ref, :daemon_error)
    assert_receive {^b_ref, {:error, %Error{reason: :daemon_error}}}, 1_000
    assert {:error, :not_found} = Zeroconf.cancel(ctx.zc, b_ref)

    Helpers.wait_until(fn ->
      reg = Helpers.registry_stats(ctx.zc)
      res = fixture.resource_counts(ctx)

      reg.handles == 1 and reg.handle_meta == 1 and reg.owners == 1 and reg.monitors == 1 and
        res.backend_handles == 1 and res.daemon_handles == 1
    end)

    :ok =
      fixture.emit_event(
        ctx,
        b_token,
        {:service_added, %Instance{name: "Ghost", type: "_fail._tcp"}}
      )

    refute_receive {^b_ref, _}, 40

    # Cancelling the last remaining handle demonitors the owner completely.
    assert :ok = Zeroconf.cancel(ctx.zc, keep_ref)
    Helpers.assert_clean_state(fixture, ctx)
  end

  def run_concurrent_stalled_lookup_and_abandonment(fixture, on_exit_fun) do
    if Map.get(fixture.capabilities(), :supports_stalled_lookup, false) do
      {:ok, ctx} = fixture.start_server([])
      on_exit_fun.(fn -> fixture.stop_server(ctx) end)

      stalled_inst = %Instance{
        name: "SlowSvc",
        type: "_http._tcp",
        domain: "local",
        interface_index: 2
      }

      # 1. Start a stalled resolve_service with timeout: :infinity in a separate caller process.
      :ok = fixture.script_stalled_resolve_service(ctx, stalled_inst, self())

      caller =
        spawn(fn ->
          Zeroconf.resolve_service(ctx.zc, stalled_inst, timeout: :infinity)
        end)

      caller_mon = Process.monitor(caller)
      assert_receive {:stalled_lookup, stall_token}, 2_000

      # 2. Server stays non-blocking and responsive for concurrent operations while stalled_inst is pending.
      assert {:ok, fast_ref} = Zeroconf.browse_services(ctx.zc, "_fast._tcp", into: self())
      assert :ok = Zeroconf.cancel(ctx.zc, fast_ref)

      # 3. Killing the waiting caller abandons the pending lookup and cleans up registry/backend/daemon.
      Process.exit(caller, :kill)
      assert_receive {:DOWN, ^caller_mon, :process, ^caller, :killed}, 1_000
      Helpers.assert_clean_state(fixture, ctx)

      # 4. A late reply arriving after caller abandonment is safely ignored without leaking state.
      :ok =
        fixture.release_stalled_lookup(
          ctx,
          stall_token,
          {:ok, %{host: "slow.local", port: 8080, txt: [], interface_index: 2}}
        )

      Helpers.assert_clean_state(fixture, ctx)

      # 5. Stalled lookup expiring via finite timeout returns {:error, %Error{reason: :timeout}} and cleans up.
      :ok = fixture.script_stalled_resolve_service(ctx, stalled_inst, self())

      assert {:error, %Error{reason: :timeout}} =
               Zeroconf.resolve_service(ctx.zc, stalled_inst, timeout: 40)

      assert_receive {:stalled_lookup, timed_out_token}, 1_000
      Helpers.assert_clean_state(fixture, ctx)

      :ok =
        fixture.release_stalled_lookup(
          ctx,
          timed_out_token,
          {:ok, %{host: "late.local", port: 8080, txt: [], interface_index: 2}}
        )

      Helpers.assert_clean_state(fixture, ctx)
    end
  end

  def run_abandoned_handle_bearing_late_reply(fixture, on_exit_fun) do
    caps = fixture.capabilities()

    if Map.get(caps, :supports_stalled_registration_late_reply, false) do
      do_run_abandoned_handle_bearing_late_reply(fixture, caps, on_exit_fun)
    end
  end

  defp do_run_abandoned_handle_bearing_late_reply(fixture, caps, on_exit_fun) do
    {:ok, ctx} = fixture.start_server([])
    on_exit_fun.(fn -> fixture.stop_server(ctx) end)

    :ok = fixture.script_stalled_register_service(ctx, "AbandonedSvc", self())

    caller =
      spawn(fn ->
        Zeroconf.register_service(ctx.zc,
          name: "AbandonedSvc",
          type: "_http._tcp",
          port: 4120
        )
      end)

    caller_mon = Process.monitor(caller)
    assert_receive {:stalled_registration, stall_token}, 2_000

    # Server remains responsive to concurrent calls while registration is stalled.
    assert {:ok, fast_ref} = Zeroconf.browse_services(ctx.zc, "_fast._tcp", into: self())
    assert :ok = Zeroconf.cancel(ctx.zc, fast_ref)

    # Abandon the pending handle-creating setup by killing its caller.
    Process.exit(caller, :kill)
    assert_receive {:DOWN, ^caller_mon, :process, ^caller, :killed}, 1_000

    await_abandoned_pending(ctx.zc, Map.get(caps, :tracks_server_abandoned_pending, false))

    # Release a late successful handle-bearing reply after abandonment.
    :ok = fixture.release_stalled_registration(ctx, stall_token)

    # Synchronize on Zeroconf.Server processing the late reply and verify full cleanup.
    _ = :sys.get_state(ctx.zc)
    Helpers.assert_clean_state(fixture, ctx)
  end

  defp await_abandoned_pending(zc, true) do
    Helpers.wait_until(fn ->
      stats = Helpers.registry_stats(zc)
      stats.pending == 0 and stats.abandoned_pending == 1
    end)
  end

  defp await_abandoned_pending(zc, false) do
    Helpers.wait_until(fn -> Helpers.registry_stats(zc).pending == 0 end)
  end

  def run_stalled_registration(fixture, on_exit_fun) do
    if Map.get(fixture.capabilities(), :stall_registration, true) do
      {:ok, ctx} =
        fixture.start_server(auto_establish: false, register_timeout: 40, call_timeout: 40)

      on_exit_fun.(fn -> fixture.stop_server(ctx) end)

      assert {:error, %Error{reason: :timeout}} =
               Zeroconf.register_service(ctx.zc,
                 name: "Stalled",
                 type: "_http._tcp",
                 port: 4102
               )

      Helpers.assert_clean_state(fixture, ctx)
    end
  end

  def run_disconnect_recovery(fixture, on_exit_fun) do
    if Map.get(fixture.capabilities(), :supervision_restart, true) do
      {:ok, ctx} = fixture.start_server(supervised: true)
      on_exit_fun.(fn -> fixture.stop_server(ctx) end)

      zc1 = ctx.zc
      sup = ctx.supervisor
      mon = Process.monitor(zc1)

      assert {:ok, ref} = Zeroconf.browse_services(zc1, "_http._tcp", into: self())

      :ok = fixture.disconnect(ctx, :connection_lost)

      assert_receive {^ref, {:error, %Error{reason: :disconnected}}}, 1_000
      assert_receive {:DOWN, ^mon, :process, ^zc1, _reason}, 1_000

      zc2 = await_restarted_child(sup, zc1)
      assert {:ok, ref2} = Zeroconf.browse_services(zc2, "_http._tcp", into: self())
      assert :ok = Zeroconf.cancel(zc2, ref2)
    end
  end

  defp await_restarted_child(sup, previous_pid) do
    Helpers.wait_until(fn ->
      match?(
        [{_, pid, :worker, _}] when is_pid(pid) and pid != previous_pid,
        Supervisor.which_children(sup)
      )
    end)

    [{_, new_pid, :worker, _}] = Supervisor.which_children(sup)
    new_pid
  end
end
