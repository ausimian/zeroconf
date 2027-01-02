defmodule Zeroconf.Contract.Scenarios.Browsing do
  @moduledoc """
  Shared deterministic contract scenarios for continuous discovery
  (`browse_services/3`, `browse_service_types/2`, `browse_domains/2`,
  `watch_record/4`) covering:

    * C19 — lazy event-payload streams by default, re-enumeration, early halt /
      exception / enumerator-exit cleanup, mailbox isolation, error raising,
      `into: pid` opt-in, and `:owner` rejection.
    * C20 — `{ref, event}` delivery, pinned `^ref` selective receives,
      concurrent interleaved subscriptions, independent cancellation.
    * C21 — `timeout: :infinity` and finite `timeout: ms` (including `0`) in
      both modes, suppression of `:all_for_now` / `:done` in public discovery,
      and `:timeout` suppression on cancel/owner-death/terminal-error.
    * C12 — portable `subtype:` filtering, base `%Instance{type: base_type}`
      normalization, and invalid/native/reserved subtype rejection.
    * A12 — dual-stack IPv4 + IPv6 browse coalescing.
  """

  import ExUnit.Assertions

  alias Zeroconf.Contract.Helpers
  alias Zeroconf.{Error, Instance, Record, Service}

  defmacro __using__(opts) do
    fixture = Keyword.fetch!(opts, :fixture)

    quote do
      describe "contract: browsing and watching" do
        test "into: pid delivers {ref, event}, suppresses batch markers, and supports concurrent interleaved subscriptions" do
          unquote(__MODULE__).run_into_concurrent_subscriptions(unquote(fixture), &on_exit/1)
        end

        test "lazy streams default on all discovery APIs, re-enumerate, preserve unrelated mailbox, and clean up on halt/exception/exit" do
          unquote(__MODULE__).run_lazy_stream_lifecycle(unquote(fixture), &on_exit/1)
        end

        @tag :capture_log
        test "continuous discovery streams raise %Zeroconf.Error{} on runtime error and disconnect" do
          unquote(__MODULE__).run_stream_error_and_disconnect(unquote(fixture), &on_exit/1)
        end

        test "finite :timeout bounds streams (no sentinel) and into: pid ({ref, :timeout}), handles timeout: 0, and suppresses timeout after cancel/error" do
          unquote(__MODULE__).run_discovery_timeouts(unquote(fixture), &on_exit/1)
        end

        test "watch_record delivers standard and numeric RR types, honours observed TTL, and routes to distinct :into recipient" do
          unquote(__MODULE__).run_watch_record_and_recipient_cleanup(unquote(fixture), &on_exit/1)
        end

        test "portable subtype: browsing normalizes Instance.type to base_type, resolves, cancels, and rejects invalid/native/reserved syntax" do
          unquote(__MODULE__).run_portable_subtype_browsing(unquote(fixture), &on_exit/1)
        end

        test "dual-stack browse events coalesce IPv4 and IPv6 on the same interface" do
          unquote(__MODULE__).run_dual_stack_coalescing(unquote(fixture), &on_exit/1)
        end
      end
    end
  end

  def run_into_concurrent_subscriptions(fixture, on_exit_fun) do
    {:ok, ctx} = fixture.start_server([])
    on_exit_fun.(fn -> fixture.stop_server(ctx) end)

    assert {:ok, s_ref} = Zeroconf.browse_services(ctx.zc, "_http._tcp", into: self())
    assert {:ok, t_ref} = Zeroconf.browse_service_types(ctx.zc, domain: "local", into: self())
    assert {:ok, d_ref} = Zeroconf.browse_domains(ctx.zc, type: :browse, into: self())

    inst = %Instance{name: "Printer", type: "_http._tcp", domain: "local", interface_index: 2}

    # Interleave events and internal daemon batch markers across all three subscriptions.
    :ok = fixture.emit_event(ctx, s_ref, {:service_added, inst})
    :ok = fixture.emit_batch_marker(ctx, s_ref, :all_for_now)
    :ok = fixture.emit_event(ctx, t_ref, {:service_type_added, "_ssh._tcp", "local", 2})
    :ok = fixture.emit_batch_marker(ctx, t_ref, :all_for_now)
    :ok = fixture.emit_event(ctx, d_ref, {:domain_added, "local", 3})
    :ok = fixture.emit_batch_marker(ctx, d_ref, :done)
    :ok = fixture.emit_event(ctx, s_ref, {:service_removed, inst})
    :ok = fixture.emit_event(ctx, t_ref, {:service_type_removed, "_ssh._tcp", "local", 2})
    :ok = fixture.emit_event(ctx, d_ref, {:domain_removed, "local", 3})

    # Pinned ^ref selective receives in non-arrival order (C20).
    assert_receive {^d_ref, {:domain_added, "local", 3}}, 1_000
    assert_receive {^t_ref, {:service_type_added, "_ssh._tcp", "local", 2}}, 1_000
    assert_receive {^s_ref, {:service_added, ^inst}}, 1_000
    assert_receive {^s_ref, {:service_removed, ^inst}}, 1_000
    assert_receive {^t_ref, {:service_type_removed, "_ssh._tcp", "local", 2}}, 1_000
    assert_receive {^d_ref, {:domain_removed, "local", 3}}, 1_000

    # Batch markers and legacy {:zeroconf, ref, event} envelope must never arrive.
    refute_receive {^s_ref, :all_for_now}, 30
    refute_receive {^t_ref, :all_for_now}, 30
    refute_receive {^d_ref, :done}, 30
    refute_receive {:zeroconf, _, _}, 30

    # Cancelling one subscription leaves the others intact.
    assert :ok = Zeroconf.cancel(ctx.zc, t_ref)
    assert {:error, :not_found} = Zeroconf.cancel(ctx.zc, t_ref)

    inst2 = %Instance{name: "Scanner", type: "_http._tcp", domain: "local", interface_index: 2}
    :ok = fixture.emit_event(ctx, s_ref, {:service_added, inst2})
    assert_receive {^s_ref, {:service_added, ^inst2}}, 1_000

    assert :ok = Zeroconf.cancel(ctx.zc, s_ref)
    assert :ok = Zeroconf.cancel(ctx.zc, d_ref)
    Helpers.assert_clean_state(fixture, ctx)
  end

  def run_lazy_stream_lifecycle(fixture, on_exit_fun) do
    {:ok, ctx} = fixture.start_server([])
    on_exit_fun.(fn -> fixture.stop_server(ctx) end)

    # 1. Lazy creation opens zero backend or daemon handles on all 4 APIs.
    s_stream = Zeroconf.browse_services(ctx.zc, "_http._tcp")
    _t_stream = Zeroconf.browse_service_types(ctx.zc)
    _d_stream = Zeroconf.browse_domains(ctx.zc, type: :browse)
    _w_stream = Zeroconf.watch_record(ctx.zc, "host.local", :txt)
    Helpers.assert_clean_state(fixture, ctx)

    # Place an unrelated message in the enumerator mailbox to assert isolation.
    send(self(), {:unrelated_msg, :keep_me})

    inst = %Instance{name: "StreamSvc", type: "_http._tcp", domain: "local", interface_index: 2}

    # 2. Re-enumeration opens fresh independent subscriptions and cleans up on Enum.take(1).
    for _round <- 1..2 do
      emitter =
        Task.async(fn ->
          ref = await_single_active_ref(ctx.zc)
          :ok = fixture.emit_batch_marker(ctx, ref, :all_for_now)
          :ok = fixture.emit_event(ctx, ref, {:service_added, inst})
        end)

      assert [{:service_added, ^inst}] = Enum.take(s_stream, 1)
      :ok = Task.await(emitter, 2_000)
      Helpers.assert_clean_state(fixture, ctx)
    end

    assert_receive {:unrelated_msg, :keep_me}, 100

    # 3. Consumer exception during enumeration cleans up watch cleanly.
    emitter_boom =
      Task.async(fn ->
        ref = await_single_active_ref(ctx.zc)
        :ok = fixture.emit_event(ctx, ref, {:service_added, inst})
      end)

    assert_raise RuntimeError, "consumer boom", fn ->
      Enum.each(s_stream, fn {:service_added, ^inst} -> raise "consumer boom" end)
    end

    :ok = Task.await(emitter_boom, 2_000)
    Helpers.assert_clean_state(fixture, ctx)

    # 4. Enumerator process death cleans up watch cleanly.
    parent = self()

    enumerator =
      spawn(fn ->
        send(parent, :enumerating)
        Enum.to_list(s_stream)
      end)

    mon = Process.monitor(enumerator)
    assert_receive :enumerating, 1_000
    _ref = await_single_active_ref(ctx.zc)

    Process.exit(enumerator, :kill)
    assert_receive {:DOWN, ^mon, :process, ^enumerator, :killed}, 1_000
    Helpers.assert_clean_state(fixture, ctx)
  end

  def run_stream_error_and_disconnect(fixture, on_exit_fun) do
    {:ok, ctx} = fixture.start_server([])
    on_exit_fun.(fn -> fixture.stop_server(ctx) end)

    # 1. Runtime handle error raises %Zeroconf.Error{} in stream mode.
    s_stream = Zeroconf.browse_services(ctx.zc, "_http._tcp")

    injector =
      Task.async(fn ->
        ref = await_single_active_ref(ctx.zc)
        :ok = fixture.inject_handle_error(ctx, ref, :daemon_error)
      end)

    err =
      assert_raise Error, fn ->
        Enum.to_list(s_stream)
      end

    assert err.reason == :daemon_error
    :ok = Task.await(injector, 2_000)
    Helpers.assert_clean_state(fixture, ctx)

    # 2. Server disconnect raises %Zeroconf.Error{reason: :disconnected} in stream mode.
    {:ok, ctx2} = fixture.start_server([])
    on_exit_fun.(fn -> fixture.stop_server(ctx2) end)

    Process.flag(:trap_exit, true)
    disc_stream = Zeroconf.browse_services(ctx2.zc, "_http._tcp")

    disconnector =
      Task.async(fn ->
        _ref = await_single_active_ref(ctx2.zc)
        :ok = fixture.disconnect(ctx2, :connection_lost)
      end)

    disc_err =
      assert_raise Error, fn ->
        Enum.to_list(disc_stream)
      end

    assert disc_err.reason == :disconnected
    :ok = Task.await(disconnector, 2_000)
    flush_exits(ctx2.zc)
  end

  def run_discovery_timeouts(fixture, on_exit_fun) do
    {:ok, ctx} = fixture.start_server([])
    on_exit_fun.(fn -> fixture.stop_server(ctx) end)

    # 1. timeout: 0 in stream mode yields [] without opening a backend watch.
    assert [] = Zeroconf.browse_services(ctx.zc, "_http._tcp", timeout: 0) |> Enum.to_list()
    assert [] = Zeroconf.browse_service_types(ctx.zc, timeout: 0) |> Enum.to_list()
    assert [] = Zeroconf.browse_domains(ctx.zc, timeout: 0) |> Enum.to_list()
    assert [] = Zeroconf.watch_record(ctx.zc, "host.local", :txt, timeout: 0) |> Enum.to_list()
    Helpers.assert_clean_state(fixture, ctx)

    # 2. timeout: 0 in into: pid mode returns {:error, %Error{reason: :timeout}} without messaging.
    assert {:error, %Error{reason: :timeout}} =
             Zeroconf.browse_services(ctx.zc, "_http._tcp", into: self(), timeout: 0)

    refute_receive {_, :timeout}, 30
    Helpers.assert_clean_state(fixture, ctx)

    # 3. Finite stream timeout is an absolute deadline (not reset by sustained traffic),
    #    ends normally without yielding :timeout sentinel, and retires resources cleanly.
    stream_feeder =
      spawn_link(fn ->
        ref = await_single_active_ref(ctx.zc)
        token = fixture.capture_handle(ctx, ref)
        :ok = fixture.emit_batch_marker(ctx, ref, :all_for_now)
        feed_periodic_services(fixture, ctx, token, "StreamTick", 20, 20)
      end)

    t0 = System.monotonic_time(:millisecond)
    events = Zeroconf.browse_services(ctx.zc, "_http._tcp", timeout: 100) |> Enum.to_list()
    stream_elapsed = System.monotonic_time(:millisecond) - t0
    Process.unlink(stream_feeder)
    Process.exit(stream_feeder, :kill)

    assert events != []
    assert stream_elapsed >= 90 and stream_elapsed < 350
    refute :timeout in events
    refute :all_for_now in events
    refute :done in events
    Helpers.assert_clean_state(fixture, ctx)

    # 3b. Paused lazy stream consumer: backend watch retires on expiry even while consumer sleeps.
    inst1 = %Instance{name: "Paused-1", type: "_http._tcp", domain: "local", interface_index: 2}
    inst2 = %Instance{name: "Paused-2", type: "_http._tcp", domain: "local", interface_index: 2}

    paused_emitter =
      Task.async(fn ->
        ref = await_single_active_ref(ctx.zc)
        :ok = fixture.emit_event(ctx, ref, {:service_added, inst1})
        :ok = fixture.emit_event(ctx, ref, {:service_added, inst2})
      end)

    paused_events =
      ctx.zc
      |> Zeroconf.browse_services("_http._tcp", timeout: 80)
      |> Stream.each(fn _ev ->
        Process.sleep(110)
        Helpers.assert_clean_state(fixture, ctx, 500)
      end)
      |> Enum.to_list()

    :ok = Task.await(paused_emitter, 2_000)
    assert paused_events == [{:service_added, inst1}]
    Helpers.assert_clean_state(fixture, ctx)

    # 4. Finite into: pid timeout is an absolute deadline (not reset by sustained traffic),
    #    delivers {ref, :timeout} once, ignores post-expiry events, and retires handle.
    assert_busy_into_timeout(fixture, ctx)

    # 4b. Silent finite into: pid timeout fires via server timer with zero traffic,
    #     delivers {ref, :timeout} once within bounds, and cleans up automatically.
    assert_silent_into_timeout(fixture, ctx)

    # 5. Explicit cancel suppresses later :timeout.
    assert {:ok, c_ref} =
             Zeroconf.browse_services(ctx.zc, "_http._tcp", into: self(), timeout: 50)

    assert :ok = Zeroconf.cancel(ctx.zc, c_ref)
    refute_receive {^c_ref, :timeout}, 100
    Helpers.assert_clean_state(fixture, ctx)

    # 6. Terminal error suppresses later :timeout.
    assert {:ok, e_ref} =
             Zeroconf.browse_services(ctx.zc, "_http._tcp", into: self(), timeout: 80)

    :ok = fixture.inject_handle_error(ctx, e_ref, :daemon_error)
    assert_receive {^e_ref, {:error, %Error{reason: :daemon_error}}}, 1_000
    refute_receive {^e_ref, :timeout}, 120
    assert {:error, :not_found} = Zeroconf.cancel(ctx.zc, e_ref)
    Helpers.assert_clean_state(fixture, ctx)
  end

  defp assert_busy_into_timeout(fixture, ctx) do
    t1 = System.monotonic_time(:millisecond)

    assert {:ok, ref} =
             Zeroconf.browse_services(ctx.zc, "_http._tcp", into: self(), timeout: 100)

    token = fixture.capture_handle(ctx, ref)
    :ok = fixture.emit_batch_marker(ctx, ref, :all_for_now)

    into_feeder =
      spawn_link(fn ->
        feed_periodic_services(fixture, ctx, token, "IntoTick", 20, 20)
      end)

    received = Helpers.collect_until_timeout!(ref, 600)
    into_elapsed = System.monotonic_time(:millisecond) - t1

    assert received != []
    assert into_elapsed >= 90 and into_elapsed < 350
    refute :all_for_now in received
    refute :done in received
    assert {:error, :not_found} = Zeroconf.cancel(ctx.zc, ref)

    # Events emitted after expiry must not be delivered and no second :timeout arrives.
    late_inst = %Instance{
      name: "AfterExp",
      type: "_http._tcp",
      domain: "local",
      interface_index: 2
    }

    :ok = fixture.emit_event(ctx, token, {:service_added, late_inst})
    refute_receive {^ref, _}, 80

    Process.unlink(into_feeder)
    Process.exit(into_feeder, :kill)
    Helpers.assert_clean_state(fixture, ctx)
  end

  defp assert_silent_into_timeout(fixture, ctx) do
    t0 = System.monotonic_time(:millisecond)

    assert {:ok, silent_ref} =
             Zeroconf.browse_services(ctx.zc, "_http._tcp", into: self(), timeout: 100)

    assert_receive {^silent_ref, :timeout}, 500
    elapsed = System.monotonic_time(:millisecond) - t0

    assert elapsed >= 90 and elapsed < 350
    refute_receive {^silent_ref, _}, 80
    assert {:error, :not_found} = Zeroconf.cancel(ctx.zc, silent_ref)
    Helpers.assert_clean_state(fixture, ctx)
  end

  def run_watch_record_and_recipient_cleanup(fixture, on_exit_fun) do
    {:ok, ctx} = fixture.start_server([])
    on_exit_fun.(fn -> fixture.stop_server(ctx) end)

    parent = self()
    recipient = spawn_link(fn -> recipient_watch_loop(parent) end)

    # caller != recipient; recipient receives {ref, event} and owns lifecycle.
    assert {:ok, ref} = Zeroconf.watch_record(ctx.zc, "host.local", 13, into: recipient)
    send(recipient, {:watch_ref, ref})

    rec = %Record{
      name: "host.local",
      type: 13,
      class: :in,
      rdata: <<3, "CPU", 2, "OS">>,
      ttl: 120,
      interface_index: 2
    }

    :ok = fixture.emit_event(ctx, ref, {:record_added, rec})

    assert_receive {:recipient_received,
                    %Record{
                      name: "host.local",
                      type: 13,
                      class: :in,
                      rdata: <<3, "CPU", 2, "OS">>,
                      ttl: observed_ttl,
                      interface_index: 2
                    }},
                   1_000

    Helpers.assert_observed_ttl(observed_ttl, fixture.capabilities())
    refute_receive {^ref, _}, 40

    assert :ok = Zeroconf.cancel(ctx.zc, ref)
    send(recipient, :stop)
    Helpers.assert_clean_state(fixture, ctx)

    # Recipient death cleans up handle automatically and suppresses timeout.
    ephemeral = spawn(fn -> receive do: (:die -> :ok) end)
    mon = Process.monitor(ephemeral)

    assert {:ok, _ephemeral_ref} =
             Zeroconf.watch_record(ctx.zc, "host.local", :txt, into: ephemeral, timeout: 100)

    send(ephemeral, :die)
    assert_receive {:DOWN, ^mon, :process, ^ephemeral, :normal}, 1_000
    Helpers.assert_clean_state(fixture, ctx)
  end

  def run_portable_subtype_browsing(fixture, on_exit_fun) do
    {:ok, ctx} = fixture.start_server([])
    on_exit_fun.(fn -> fixture.stop_server(ctx) end)

    base_type = "_http._tcp"
    inst = %Instance{name: "AdminWeb", type: base_type, domain: "local", interface_index: 2}

    # 1. into: self() mode with portable subtype: "_admin" normalizes native wire type back to base_type.
    assert {:ok, ref} =
             Zeroconf.browse_services(ctx.zc, base_type,
               domain: "local",
               subtype: "_admin",
               into: self()
             )

    :ok = fixture.emit_subtype_service_event(ctx, ref, :added, "_admin", inst)

    assert_receive {^ref, {:service_added, %Instance{name: "AdminWeb", type: ^base_type} = got}},
                   1_000

    # Discovered instance passes directly to resolve_service/3.
    :ok =
      fixture.script_resolve_service(
        ctx,
        got,
        {:ok, %{host: "admin.local", port: 8443, txt: [{"role", "admin"}], interface_index: 2}}
      )

    assert {:ok, %Service{name: "AdminWeb", type: ^base_type, host: "admin.local", port: 8443}} =
             Zeroconf.resolve_service(ctx.zc, got, timeout: 1_000)

    assert :ok = Zeroconf.cancel(ctx.zc, ref)
    Helpers.assert_clean_state(fixture, ctx)

    # 2. Lazy stream mode with portable subtype: "_admin".
    stream = Zeroconf.browse_services(ctx.zc, base_type, domain: "local", subtype: "_admin")

    emitter =
      Task.async(fn ->
        s_ref = await_single_active_ref(ctx.zc)
        :ok = fixture.emit_subtype_service_event(ctx, s_ref, :added, "_admin", inst)
      end)

    assert [{:service_added, %Instance{name: "AdminWeb", type: ^base_type}}] =
             Enum.take(stream, 1)

    :ok = Task.await(emitter, 2_000)
    Helpers.assert_clean_state(fixture, ctx)

    # 3. Invalid subtypes, native embedded syntax, and reserved ("_dns-sd._udp", subtype: "_services") rejected.
    for {type, opts} <- [
          {"_admin._sub._http._tcp", [into: self()]},
          {"_http._tcp,_admin", [into: self()]},
          {"_http._tcp", [subtype: "admin", into: self()]},
          {"_http._tcp", [subtype: "_a", into: self()]},
          {"_http._tcp", [subtype: "_bad.label", into: self()]},
          {"_dns-sd._udp", [subtype: "_services", into: self()]},
          {"_DNS-SD._UDP.", [subtype: "_SERVICES", into: self()]}
        ] do
      assert {:error, %Error{reason: :invalid_option}} =
               Zeroconf.browse_services(ctx.zc, type, opts)
    end

    assert_raise Error, fn ->
      Zeroconf.browse_services(ctx.zc, "_admin._sub._http._tcp")
    end

    assert_raise Error, fn ->
      Zeroconf.browse_services(ctx.zc, "_dns-sd._udp", subtype: "_services")
    end

    Helpers.assert_clean_state(fixture, ctx)
  end

  def run_dual_stack_coalescing(fixture, on_exit_fun) do
    if Map.get(fixture.capabilities(), :dual_stack_coalescing, false) do
      {:ok, ctx} = fixture.start_server([])
      on_exit_fun.(fn -> fixture.stop_server(ctx) end)

      assert {:ok, ref} = Zeroconf.browse_services(ctx.zc, "_http._tcp", into: self())

      inst = %Instance{name: "DualWeb", type: "_http._tcp", domain: "local", interface_index: 2}

      # Both IPv4 and IPv6 ItemNew on same interface -> exactly ONE :service_added.
      :ok = fixture.emit_dual_stack_service_event(ctx, ref, :inet, :added, inst)
      :ok = fixture.emit_dual_stack_service_event(ctx, ref, :inet6, :added, inst)

      assert_receive {^ref, {:service_added, ^inst}}, 1_000
      refute_receive {^ref, {:service_added, ^inst}}, 40

      # Removing IPv4 alone does NOT emit :service_removed while IPv6 remains.
      :ok = fixture.emit_dual_stack_service_event(ctx, ref, :inet, :removed, inst)
      refute_receive {^ref, {:service_removed, ^inst}}, 40

      # Removing IPv6 (last protocol) emits ONE :service_removed.
      :ok = fixture.emit_dual_stack_service_event(ctx, ref, :inet6, :removed, inst)
      assert_receive {^ref, {:service_removed, ^inst}}, 1_000
      refute_receive {^ref, {:service_removed, ^inst}}, 40

      assert :ok = Zeroconf.cancel(ctx.zc, ref)
      Helpers.assert_clean_state(fixture, ctx)
    end
  end

  defp feed_periodic_services(_fixture, _ctx, _token, _prefix, _interval_ms, 0), do: :ok

  defp feed_periodic_services(fixture, ctx, token, prefix, interval_ms, remaining) do
    inst = %Instance{
      name: "#{prefix}-#{remaining}",
      type: "_http._tcp",
      domain: "local",
      interface_index: 2
    }

    _ = fixture.emit_event(ctx, token, {:service_added, inst})
    Process.sleep(interval_ms)
    feed_periodic_services(fixture, ctx, token, prefix, interval_ms, remaining - 1)
  end

  defp await_single_active_ref(zc) do
    Helpers.eventually_value(fn ->
      case Map.keys(:sys.get_state(zc).registry.refs) do
        [ref] -> {:ok, ref}
        _other -> :retry
      end
    end)
  end

  defp recipient_watch_loop(parent) do
    receive do
      {:watch_ref, ref} ->
        await_recipient_record(parent, ref)
        receive do: (:stop -> :ok)
    end
  end

  defp await_recipient_record(parent, ref) do
    receive do
      {^ref, {:record_added, rec}} ->
        send(parent, {:recipient_received, rec})
    after
      2_000 ->
        send(parent, :recipient_timeout)
    end
  end

  defp flush_exits(pid) do
    receive do
      {:EXIT, ^pid, _reason} -> flush_exits(pid)
    after
      0 -> :ok
    end
  end
end
