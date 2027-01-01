defmodule Zeroconf.Contract.Scenarios.Lifecycle do
  @moduledoc """
  Shared deterministic contract scenarios for resource ownership, concurrent
  owner cleanup, cancellation, late reply suppression, deadlines, terminal
  errors, and fatal disconnect recovery.

  Phase 2 extension points:
    * C8  — concurrent stalled lookup + owner cleanup + infinite lookup caller death.
    * C9/A8 — setup deadlines, abandoned watches, and stalled default registration.
    * C11 — terminal error handle retirement and monitor cleanup vs recoverable update error.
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

        test "post-establishment terminal handle errors deliver {:error, %Zeroconf.Error{}} to owner" do
          unquote(__MODULE__).run_terminal_handle_error(unquote(fixture), &on_exit/1)
        end

        test "stalled registration times out without leaking registry or backend handles" do
          unquote(__MODULE__).run_stalled_registration(unquote(fixture), &on_exit/1)
        end

        @tag :capture_log
        test "fatal disconnect flushes {:error, %Zeroconf.Error{reason: :disconnected}} and recovers under supervision" do
          unquote(__MODULE__).run_disconnect_recovery(unquote(fixture), &on_exit/1)
        end
      end
    end
  end

  def run_cancel_and_late_reply(fixture, on_exit_fun) do
    {:ok, ctx} = fixture.start_server([])
    on_exit_fun.(fn -> fixture.stop_server(ctx) end)

    assert {:ok, ref} = Zeroconf.browse_services(ctx.zc, "_http._tcp")
    token = fixture.capture_handle(ctx, ref)

    assert :ok = Zeroconf.cancel(ctx.zc, ref)
    assert {:error, :not_found} = Zeroconf.cancel(ctx.zc, ref)
    Helpers.assert_clean_state(fixture, ctx)

    late_inst = %Instance{
      name: "Late",
      type: "_http._tcp",
      domain: "local",
      interface_index: 2
    }

    :ok = fixture.emit_event(ctx, token, {:service_added, late_inst})
    refute_receive {:zeroconf, ^ref, _}, 50
    Helpers.assert_clean_state(fixture, ctx)
  end

  def run_owner_crash_cleanup(fixture, on_exit_fun) do
    {:ok, ctx} = fixture.start_server([])
    on_exit_fun.(fn -> fixture.stop_server(ctx) end)

    assert {:ok, keep_ref} = Zeroconf.browse_services(ctx.zc, "_keep._tcp")

    parent = self()

    owner =
      spawn(fn ->
        {:ok, b_ref} = Zeroconf.browse_services(ctx.zc, "_http._tcp")

        {:ok, s_ref, %Service{}} =
          Zeroconf.register_service(ctx.zc, name: "OwnerSvc", type: "_http._tcp", port: 4100)

        send(parent, {:owner_ready, b_ref, s_ref})
        receive do: (:hold -> :ok)
      end)

    mon = Process.monitor(owner)
    assert_receive {:owner_ready, _b_ref, _s_ref}, 2_000

    stats = Helpers.registry_stats(ctx.zc)
    assert stats.handles == 3
    assert stats.owners == 2
    assert stats.monitors == 2

    Process.exit(owner, :kill)
    assert_receive {:DOWN, ^mon, :process, ^owner, :killed}, 1_000

    Helpers.wait_until(fn ->
      reg = Helpers.registry_stats(ctx.zc)
      res = fixture.resource_counts(ctx)

      reg.handles == 1 and reg.owners == 1 and reg.monitors == 1 and
        res.backend_handles == 1 and res.daemon_handles == 1
    end)

    keep_inst = %Instance{
      name: "Survivor",
      type: "_keep._tcp",
      domain: "local",
      interface_index: 1
    }

    :ok = fixture.emit_event(ctx, keep_ref, {:service_added, keep_inst})
    assert_receive {:zeroconf, ^keep_ref, {:service_added, ^keep_inst}}, 1_000

    assert :ok = Zeroconf.cancel(ctx.zc, keep_ref)
    Helpers.assert_clean_state(fixture, ctx)
  end

  def run_terminal_handle_error(fixture, on_exit_fun) do
    {:ok, ctx} = fixture.start_server([])
    on_exit_fun.(fn -> fixture.stop_server(ctx) end)

    assert {:ok, s_ref, %Service{}} =
             Zeroconf.register_service(ctx.zc, name: "ErrSvc", type: "_http._tcp", port: 4101)

    :ok = fixture.inject_handle_error(ctx, s_ref, :daemon_error)
    assert_receive {:zeroconf, ^s_ref, {:error, %Error{reason: :daemon_error}}}, 1_000

    # Phase 2 / C11 will automatically retire terminal handles from the registry.
    _ = Zeroconf.cancel(ctx.zc, s_ref)
    Helpers.assert_clean_state(fixture, ctx)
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

      assert {:ok, ref} = Zeroconf.browse_services(zc1, "_http._tcp")

      :ok = fixture.disconnect(ctx, :connection_lost)

      assert_receive {:zeroconf, ^ref, {:error, %Error{reason: :disconnected}}}, 1_000
      assert_receive {:DOWN, ^mon, :process, ^zc1, _reason}, 1_000

      zc2 = await_restarted_child(sup, zc1)
      assert {:ok, ref2} = Zeroconf.browse_services(zc2, "_http._tcp")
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
