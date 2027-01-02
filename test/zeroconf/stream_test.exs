defmodule Zeroconf.StreamTest do
  use ExUnit.Case, async: true

  alias Zeroconf.{Error, Instance, Record, Server, Service}
  alias Zeroconf.Stream, as: ZStream
  alias Zeroconf.Test.MockBackend

  defp start_server(backend_opts \\ [], extra_opts \\ []) do
    opts =
      Keyword.merge(
        [
          backend: MockBackend,
          backend_opts: Keyword.put_new(backend_opts, :notify, self())
        ],
        extra_opts
      )

    {:ok, pid} = Server.start_link(opts)
    assert_receive {:mock_backend, {:backend_init, _}}
    pid
  end

  defp refute_event(timeout \\ 100) do
    receive do
      {ref, _event} = msg when is_reference(ref) ->
        flunk("Unexpected event message: #{inspect(msg)}")
    after
      timeout -> :ok
    end
  end

  describe "resolve_host/3" do
    test "is lazy and only calls watch_host when enumerated" do
      server = start_server()
      stream = ZStream.resolve_host(server, "myalias.local", timeout: 20)
      refute_receive {:mock_backend, {:watch_host, _, _}}

      assert [] == Enum.to_list(stream)
      assert_receive {:mock_backend, {:watch_host, "myalias.local", _}}
      assert_receive {:mock_backend, {:backend_cancel, 1, 1}}
    end

    test "deduplicates addresses, filters by family, and cancels on :done" do
      ip4_a = {192, 168, 1, 50}
      ip4_b = {192, 168, 1, 51}
      ip6 = {0xFE80, 0, 0, 0, 0, 0, 0, 1}

      server =
        start_server(
          watch_host_events: [
            {:address_added, ip4_a, 4},
            {:address_added, ip4_a, 4},
            {:address_added, ip6, 4},
            :all_for_now,
            {:address_removed, ip4_a, 4},
            {:address_added, ip4_b, 4},
            :done
          ]
        )

      assert [ip4_a, ip6, ip4_b] ==
               ZStream.resolve_host(server, "myalias.local", timeout: 500, family: :any)
               |> Enum.to_list()

      assert_receive {:mock_backend, {:backend_cancel, 1, 1}}

      assert [ip4_a, ip4_b] ==
               ZStream.resolve_host(server, "myalias.local", timeout: 500, family: :inet)
               |> Enum.to_list()

      assert_receive {:mock_backend, {:backend_cancel, 2, 1}}

      assert [ip6] ==
               ZStream.resolve_host(server, "myalias.local", timeout: 500, family: :inet6)
               |> Enum.to_list()

      assert_receive {:mock_backend, {:backend_cancel, 3, 1}}
    end

    test "cancels immediately on early halt (Enum.take/2) and flushes queued messages" do
      ip1 = {192, 168, 1, 10}
      ip2 = {192, 168, 1, 11}
      ip3 = {192, 168, 1, 12}

      server =
        start_server(
          watch_host_events: [
            {:address_added, ip1, 0},
            {:address_added, ip2, 0},
            {:address_added, ip3, 0}
          ]
        )

      assert [^ip1] =
               ZStream.resolve_host(server, "fast.local", timeout: 5_000)
               |> Enum.take(1)

      assert_receive {:mock_backend, {:backend_cancel, 1, 1}}
      refute_event()
    end

    test "yields empty list on timeout without raising and cleans up server state" do
      server = start_server()

      assert [] ==
               ZStream.resolve_host(server, "silent.local", timeout: 25)
               |> Enum.to_list()

      assert_receive {:mock_backend, {:backend_cancel, 1, 1}}

      state = :sys.get_state(server)
      assert map_size(state.registry.refs) == 0
      assert map_size(state.registry.monitors) == 0
    end

    test "halts cleanly on backend error or server exit" do
      server = start_server(watch_host_events: [{:error, Error.new(:disconnected)}])

      assert [] ==
               ZStream.resolve_host(server, "err.local", timeout: 5_000)
               |> Enum.to_list()

      assert_receive {:mock_backend, {:backend_cancel, 1, 1}}

      # Server stopping while stream is waiting halts promptly without waiting 5s
      server2 = start_server()

      task =
        Task.async(fn ->
          ZStream.resolve_host(server2, "slow.local", timeout: 5_000) |> Enum.to_list()
        end)

      assert_receive {:mock_backend, {:watch_host, "slow.local", _}}
      assert :ok = GenServer.stop(server2, :normal)
      assert [] == Task.await(task, 500)
    end

    test "resolves via registered server name and returns [] when name is not running" do
      name = :"zeroconf_stream_named_#{System.unique_integer([:positive])}"
      ip = {192, 168, 1, 77}
      _pid = start_server([watch_host_events: [{:address_added, ip, 2}, :done]], name: name)

      assert [^ip] =
               ZStream.resolve_host(name, "named.local", timeout: 500)
               |> Enum.to_list()

      assert_receive {:mock_backend, {:backend_cancel, 1, 1}}

      unregistered = :"zeroconf_stream_missing_#{System.unique_integer([:positive])}"

      assert [] ==
               ZStream.resolve_host(unregistered, "named.local", timeout: 500) |> Enum.to_list()
    end

    test "raises %Zeroconf.Error{reason: :invalid_option} on invalid options without calling backend" do
      server = start_server()

      assert_raise Error, ~r/invalid option/, fn ->
        ZStream.resolve_host(server, "host.local", timeout: -1)
      end

      assert_raise Error, ~r/invalid option/, fn ->
        ZStream.resolve_host(server, "host.local", timeout: 5_000_000_000)
      end

      assert_raise Error, ~r/invalid option/, fn ->
        ZStream.resolve_host(server, "host.local", timeout: "5000")
      end

      assert_raise Error, ~r/invalid option/, fn ->
        ZStream.resolve_host(server, "host.local", family: :ipv4)
      end

      assert_raise Error, ~r/invalid option/, fn ->
        ZStream.resolve_host(server, "", timeout: 100)
      end

      assert_raise Error, ~r/invalid option/, fn ->
        ZStream.resolve_host(server, "host.local", interface_index: -1)
      end

      assert_raise Error, ~r/invalid option/, fn ->
        ZStream.resolve_host(server, "host.local", [{:timeout, 100} | :bad])
      end

      refute_receive {:mock_backend, {:watch_host, _, _}}
      refute_receive {:mock_backend, {:backend_cancel, _, _}}
    end
  end

  describe "resolve_service/3" do
    test "resolves SRV/TXT metadata and attaches lazy addresses stream" do
      ip = {10, 0, 0, 42}

      server =
        start_server(
          resolve_service_result:
            {:ok,
             %Service{
               name: "My App",
               type: "_http._tcp",
               domain: "local",
               host: "myapp.local",
               port: 4000,
               txt: [{"version", "1"}],
               interface_index: 3
             }},
          watch_host_events: [{:address_added, ip, 3}, :done]
        )

      inst = %Instance{name: "My App", type: "_http._tcp", domain: "local", interface_index: 3}

      assert {:ok, %Service{host: "myapp.local", port: 4000} = service} =
               ZStream.resolve_service(server, inst, timeout: 500, family: :inet)

      # Host watch has not started until service.addresses is enumerated
      refute_receive {:mock_backend, {:watch_host, _, _}}

      assert [^ip] = Enum.take(service.addresses, 1)

      assert_receive {:mock_backend, {:watch_host, "myapp.local", watch_opts}}
      assert watch_opts[:family] == :inet
      assert watch_opts[:interface_index] == 3
      assert is_integer(watch_opts[:deadline])

      assert_receive {:mock_backend, {:backend_cancel, 1, 1}}
    end

    test "returns empty addresses list when resolved host is nil" do
      server =
        start_server(
          resolve_service_result:
            {:ok, %Service{name: "NoHost", type: "_http._tcp", host: nil, port: 4000}}
        )

      inst = %Instance{name: "NoHost", type: "_http._tcp"}
      assert {:ok, %Service{addresses: []}} = ZStream.resolve_service(server, inst)
    end

    test "propagates resolve_service_meta errors" do
      err = Error.new(:timeout)
      server = start_server(resolve_service_result: {:error, err})
      inst = %Instance{name: "Slow", type: "_http._tcp"}
      assert {:error, ^err} = ZStream.resolve_service(server, inst, timeout: 50)
    end

    test "supports named servers and multiple re-enumerations of service.addresses" do
      name = :"zeroconf_service_named_#{System.unique_integer([:positive])}"
      ip = {10, 0, 0, 88}

      _pid =
        start_server(
          [
            resolve_service_result:
              {:ok,
               %Service{
                 name: "Named App",
                 type: "_http._tcp",
                 domain: "local",
                 host: "named-app.local",
                 port: 8080,
                 interface_index: 2
               }},
            watch_host_events: [{:address_added, ip, 2}, :done]
          ],
          name: name
        )

      inst = %Instance{name: "Named App", type: "_http._tcp", domain: "local", interface_index: 2}
      assert {:ok, %Service{} = service} = ZStream.resolve_service(name, inst, timeout: 500)

      assert [^ip] = Enum.to_list(service.addresses)
      assert_receive {:mock_backend, {:backend_cancel, 1, 1}}

      assert [^ip] = Enum.to_list(service.addresses)
      assert_receive {:mock_backend, {:backend_cancel, 2, 1}}
    end

    test "returns {:error, %Zeroconf.Error{reason: :invalid_option}} on non-keyword opts" do
      server = start_server()
      inst = %Instance{name: "Web", type: "_http._tcp"}

      assert {:error, %Error{reason: :invalid_option, detail: {:opts, _}}} =
               ZStream.resolve_service(server, inst, [{:timeout, 100} | :bad])
    end
  end

  describe "query_record/4" do
    test "deduplicates records across TTL refreshes, respects timeout, and cancels on halt" do
      rec1 = %Record{name: "myalias.local", type: :txt, rdata: <<3, "a=1">>, ttl: 120}
      rec1_refreshed = %Record{name: "myalias.local", type: :txt, rdata: <<3, "a=1">>, ttl: 115}
      rec2 = %Record{name: "myalias.local", type: :txt, rdata: <<3, "b=2">>, ttl: 120}

      server =
        start_server(
          watch_record_events: [
            {:record_added, rec1},
            {:record_added, rec1_refreshed},
            {:record_removed, rec1},
            {:record_added, rec2},
            :done
          ]
        )

      assert [^rec1, ^rec2] =
               ZStream.query_record(server, "myalias.local", :txt, timeout: 500)
               |> Enum.to_list()

      assert_receive {:mock_backend, {:backend_cancel, 1, 1}}

      # Timeout yields [] without raising
      silent = start_server()

      assert [] ==
               ZStream.query_record(silent, "missing.local", :txt, timeout: 25)
               |> Enum.to_list()

      assert_receive {:mock_backend, {:backend_cancel, 1, 1}}
    end

    test "raises %Zeroconf.Error{reason: :invalid_option} on invalid options without calling backend" do
      server = start_server()

      assert_raise Error, ~r/invalid option/, fn ->
        ZStream.query_record(server, "host.local", :bogus)
      end

      assert_raise Error, ~r/invalid option/, fn ->
        ZStream.query_record(server, "host.local", :txt, timeout: -5)
      end

      assert_raise Error, ~r/invalid option/, fn ->
        ZStream.query_record(server, "host.local", :txt, timeout: 5_000_000_000)
      end

      assert_raise Error, ~r/invalid option/, fn ->
        ZStream.query_record(server, "host.local", :txt, class: :bad)
      end

      assert_raise Error, ~r/invalid option/, fn ->
        ZStream.query_record(server, "", :txt)
      end

      assert_raise Error, ~r/invalid option/, fn ->
        ZStream.query_record(server, "host.local", :txt, [{:timeout, 100} | :bad])
      end

      refute_receive {:mock_backend, {:watch_record, _, _, _}}
      refute_receive {:mock_backend, {:backend_cancel, _, _}}
    end

    test "constrains stalled async watch_host and watch_record setup to the stream timeout" do
      server = start_server(pending_ops: [:watch_host, :watch_record])

      t0 = System.monotonic_time(:millisecond)
      assert [] == ZStream.resolve_host(server, "stalled.local", timeout: 20) |> Enum.to_list()
      elapsed_host = System.monotonic_time(:millisecond) - t0
      assert elapsed_host < 500
      assert_receive {:mock_backend, {:pending_started, :watch_host, tok1, _}}
      assert_receive {:mock_backend, {:backend_cancel_pending, ^tok1, 1}}

      t1 = System.monotonic_time(:millisecond)

      assert [] ==
               ZStream.query_record(server, "stalled.local", :txt, timeout: 20) |> Enum.to_list()

      elapsed_rec = System.monotonic_time(:millisecond) - t1
      assert elapsed_rec < 500
      assert_receive {:mock_backend, {:pending_started, :watch_record, tok2, _}}
      assert_receive {:mock_backend, {:backend_cancel_pending, ^tok2, 1}}
    end

    test "delayed dispatch while server is suspended returns promptly within timeout and leaves no stray events or orphaned watches" do
      ip = {192, 168, 1, 77}
      rec = %Record{name: "host.local", type: :txt, rdata: <<3, "k=v">>}

      server =
        start_server(
          watch_host_events: [{:address_added, ip, 0}],
          watch_record_events: [{:record_added, rec}]
        )

      # Suspend the server and enumerate from this living process with timeout: 10.
      # Both streams must return [] within ~10 ms (well under 200 ms, NOT 1,000+ ms).
      :sys.suspend(server)

      t0 = System.monotonic_time(:millisecond)
      assert [] == ZStream.resolve_host(server, "host.local", timeout: 10) |> Enum.to_list()
      elapsed_host = System.monotonic_time(:millisecond) - t0
      assert elapsed_host < 200

      t1 = System.monotonic_time(:millisecond)
      assert [] == ZStream.query_record(server, "host.local", :txt, timeout: 10) |> Enum.to_list()
      elapsed_rec = System.monotonic_time(:millisecond) - t1
      assert elapsed_rec < 200

      # Resume while this enumerator process is still alive.
      :sys.resume(server)

      # Sync with server and verify no backend watch started, no stray events arrived,
      # and neither core nor backend registry retained a watch.
      state = :sys.get_state(server)
      assert state.registry.refs == %{}
      assert state.registry.monitors == %{}
      assert state.pending == %{}
      assert state.pending_monitors == %{}
      assert state.provisional_handoffs == %{}
      assert state.provisional_monitors == %{}
      assert MapSet.size(state.backend_state.active) == 0

      refute_receive {:mock_backend, {:watch_host, _, _}}
      refute_receive {:mock_backend, {:watch_record, _, _, _}}
      refute_receive {:mock_backend, {:handle_allocated, _, _}}
      refute_event()
    end

    test "suspended async backend watch_host and watch_record return promptly and leave no orphaned watches" do
      server = start_server(pending_ops: [:watch_host, :watch_record])

      :sys.suspend(server)

      t0 = System.monotonic_time(:millisecond)
      assert [] == ZStream.resolve_host(server, "host.local", timeout: 10) |> Enum.to_list()
      assert System.monotonic_time(:millisecond) - t0 < 200

      t1 = System.monotonic_time(:millisecond)
      assert [] == ZStream.query_record(server, "host.local", :txt, timeout: 10) |> Enum.to_list()
      assert System.monotonic_time(:millisecond) - t1 < 200

      :sys.resume(server)

      state = :sys.get_state(server)
      assert state.registry.refs == %{}
      assert state.registry.monitors == %{}
      assert state.pending == %{}
      assert state.pending_monitors == %{}
      assert state.provisional_handoffs == %{}
      assert state.provisional_monitors == %{}
      assert MapSet.size(state.backend_state.active) == 0

      refute_receive {:mock_backend, {:pending_started, _, _, _}}
      refute_event()
    end

    test "tight timeout racing with immediate watch_host and watch_record setup never leaks watches or delivers stray events" do
      ip = {192, 168, 1, 88}
      rec = %Record{name: "race.local", type: :txt, rdata: <<3, "r=1">>}

      server =
        start_server(
          watch_host_events: [{:address_added, ip, 0}],
          watch_record_events: [{:record_added, rec}]
        )

      for _ <- 1..30 do
        _ = ZStream.resolve_host(server, "race.local", timeout: 1) |> Enum.to_list()
        _ = ZStream.query_record(server, "race.local", :txt, timeout: 1) |> Enum.to_list()
      end

      state = :sys.get_state(server)
      assert state.registry.refs == %{}
      assert state.registry.monitors == %{}
      assert state.pending == %{}
      assert state.pending_monitors == %{}
      assert state.provisional_handoffs == %{}
      assert state.provisional_monitors == %{}
      assert MapSet.size(state.backend_state.active) == 0
      refute_event()
    end

    test "slow synchronous watch_host and watch_record exceeding stream timeout return promptly, cancel once, and leave registry empty" do
      server = start_server(sync_delay_ms: [watch_host: 120, watch_record: 120])

      t0 = System.monotonic_time(:millisecond)

      assert [] ==
               ZStream.resolve_host(server, "slow-sync.local", timeout: 20) |> Enum.to_list()

      assert System.monotonic_time(:millisecond) - t0 < 100
      assert_receive {:mock_backend, {:handle_allocated, :watch_host, host_id, _, _}}, 500
      assert_receive {:mock_backend, {:backend_cancel, ^host_id, 1}}, 500

      t1 = System.monotonic_time(:millisecond)

      assert [] ==
               ZStream.query_record(server, "slow-sync.local", :txt, timeout: 20)
               |> Enum.to_list()

      assert System.monotonic_time(:millisecond) - t1 < 100
      assert_receive {:mock_backend, {:handle_allocated, :watch_record, rec_id, _, _, _}}, 500
      assert_receive {:mock_backend, {:backend_cancel, ^rec_id, 1}}, 500

      state = :sys.get_state(server)
      assert state.registry.refs == %{}
      assert state.registry.monitors == %{}
      assert state.provisional_handoffs == %{}
      assert state.provisional_monitors == %{}
      assert MapSet.size(state.backend_state.active) == 0
      refute_event()
    end

    test "delayed ack with blocked server during cleanup returns within deadline and delivers zero stray events for resolve_host and query_record" do
      ip = {192, 168, 1, 91}
      rec = %Record{name: "delayed-ack.local", type: :txt, rdata: <<3, "d=1">>}

      # 1. resolve_host delayed-ack / suspended-server cleanup scenario
      test_pid = self()

      host_suspender =
        spawn_link(fn ->
          receive do
            {:mock_backend, {:watch_host, "delayed-ack.local", _}} ->
              send(test_pid, :host_suspending)

              receive do
                {:suspend_target, target} ->
                  :sys.suspend(target)
                  send(test_pid, :host_suspended)
              end
          end
        end)

      {:ok, host_server} =
        Server.start_link(
          backend: MockBackend,
          backend_opts: [
            notify: host_suspender,
            sync_delay_ms: [watch_host: 30],
            watch_host_events: [{:address_added, ip, 0}]
          ]
        )

      send(host_suspender, {:suspend_target, host_server})

      t0 = System.monotonic_time(:millisecond)

      assert [] ==
               ZStream.resolve_host(host_server, "delayed-ack.local", timeout: 150)
               |> Enum.to_list()

      elapsed_host = System.monotonic_time(:millisecond) - t0
      assert elapsed_host < 500
      assert_receive :host_suspending, 500
      assert_receive :host_suspended, 500

      # Resume after enumeration returned; living enumerator must receive zero stray events
      # and neither core nor backend registry may retain a watch.
      :sys.resume(host_server)

      host_state = :sys.get_state(host_server)
      assert host_state.registry.refs == %{}
      assert host_state.registry.monitors == %{}
      assert host_state.provisional_handoffs == %{}
      assert host_state.provisional_monitors == %{}
      assert MapSet.size(host_state.backend_state.active) == 0
      assert host_state.backend_state.cancel_counts[1] == 1

      receive do
        msg -> flunk("unexpected stray message after resolve_host: #{inspect(msg)}")
      after
        50 -> :ok
      end

      # 2. query_record delayed-ack / suspended-server cleanup scenario
      rec_suspender =
        spawn_link(fn ->
          receive do
            {:mock_backend, {:watch_record, "delayed-ack.local", :txt, _}} ->
              send(test_pid, :rec_suspending)

              receive do
                {:suspend_target, target} ->
                  :sys.suspend(target)
                  send(test_pid, :rec_suspended)
              end
          end
        end)

      {:ok, rec_server} =
        Server.start_link(
          backend: MockBackend,
          backend_opts: [
            notify: rec_suspender,
            sync_delay_ms: [watch_record: 30],
            watch_record_events: [{:record_added, rec}]
          ]
        )

      send(rec_suspender, {:suspend_target, rec_server})

      t1 = System.monotonic_time(:millisecond)

      assert [] ==
               ZStream.query_record(rec_server, "delayed-ack.local", :txt, timeout: 150)
               |> Enum.to_list()

      elapsed_rec = System.monotonic_time(:millisecond) - t1
      assert elapsed_rec < 500
      assert_receive :rec_suspending, 500
      assert_receive :rec_suspended, 500

      :sys.resume(rec_server)

      rec_state = :sys.get_state(rec_server)
      assert rec_state.registry.refs == %{}
      assert rec_state.registry.monitors == %{}
      assert rec_state.provisional_handoffs == %{}
      assert rec_state.provisional_monitors == %{}
      assert MapSet.size(rec_state.backend_state.active) == 0
      assert rec_state.backend_state.cancel_counts[1] == 1

      receive do
        msg -> flunk("unexpected stray message after query_record: #{inspect(msg)}")
      after
        50 -> :ok
      end
    end

    @tag :capture_log
    test "delivers final results before server disconnect without loss for resolve_host and query_record" do
      Process.flag(:trap_exit, true)
      ip = {192, 168, 1, 95}
      rec = %Record{name: "final.local", type: :txt, rdata: <<3, "f=1">>}
      disconnect_err = Error.new(:disconnected, :eof)

      for _ <- 1..30 do
        server = start_server()

        task =
          Task.async(fn ->
            ZStream.resolve_host(server, "final.local", timeout: 5_000) |> Enum.to_list()
          end)

        assert_receive {:mock_backend, {:handle_allocated, :watch_host, id, _, _}}

        send(
          server,
          {:mock_stop, {:shutdown, disconnect_err}, [{:event, id, {:address_added, ip, 0}}]}
        )

        assert [^ip] = Task.await(task, 1_000)
        assert_receive {:EXIT, ^server, {:shutdown, ^disconnect_err}}
      end

      for _ <- 1..30 do
        server = start_server()

        task =
          Task.async(fn ->
            ZStream.query_record(server, "final.local", :txt, timeout: 5_000) |> Enum.to_list()
          end)

        assert_receive {:mock_backend, {:handle_allocated, :watch_record, id, _, _, _}}

        send(
          server,
          {:mock_stop, {:shutdown, disconnect_err}, [{:event, id, {:record_added, rec}}]}
        )

        assert [^rec] = Task.await(task, 1_000)
        assert_receive {:EXIT, ^server, {:shutdown, ^disconnect_err}}
      end
    end

    @tag :capture_log
    test "halting a suspended stream after consuming relay :DOWN on server disconnect does not hang" do
      Process.flag(:trap_exit, true)
      ip = {192, 168, 1, 96}
      rec = %Record{name: "suspend.local", type: :txt, rdata: <<3, "s=1">>}
      disconnect_err = Error.new(:disconnected, :eof)

      # 1. resolve_host suspended enumeration in the same process that owns relay_mon
      host_server = start_server(watch_host_events: [{:address_added, ip, 0}])

      host_task =
        Task.async(fn ->
          {:suspended, [^ip], host_cont} =
            Enumerable.reduce(
              ZStream.resolve_host(host_server, "suspend.local", timeout: 5_000),
              {:cont, []},
              fn elem, acc -> {:suspend, [elem | acc]} end
            )

          send(host_server, {:mock_stop, {:shutdown, disconnect_err}, []})
          assert_receive {:DOWN, _relay_mon, :process, _relay_pid, :normal}, 1_000

          host_cont.({:halt, []})
        end)

      assert {:halted, []} = Task.await(host_task, 1_000)
      assert_receive {:EXIT, ^host_server, {:shutdown, ^disconnect_err}}

      # 2. query_record suspended enumeration in the same process that owns relay_mon
      rec_server = start_server(watch_record_events: [{:record_added, rec}])

      rec_task =
        Task.async(fn ->
          {:suspended, [^rec], rec_cont} =
            Enumerable.reduce(
              ZStream.query_record(rec_server, "suspend.local", :txt, timeout: 5_000),
              {:cont, []},
              fn elem, acc -> {:suspend, [elem | acc]} end
            )

          send(rec_server, {:mock_stop, {:shutdown, disconnect_err}, []})
          assert_receive {:DOWN, _relay_mon, :process, _relay_pid, :normal}, 1_000

          rec_cont.({:halt, []})
        end)

      assert {:halted, []} = Task.await(rec_task, 1_000)
      assert_receive {:EXIT, ^rec_server, {:shutdown, ^disconnect_err}}
    end
  end

  describe "deadline expiry and cleanup" do
    defp assert_clean_server!(server) do
      state = :sys.get_state(server)
      assert state.registry.refs == %{}
      assert state.registry.monitors == %{}
      assert state.pending == %{}
      assert state.pending_monitors == %{}
      assert state.provisional_handoffs == %{}
      assert state.provisional_monitors == %{}
      assert MapSet.size(state.backend_state.active) == 0
    end

    defp run_clean_enumerator(fun) do
      Task.async(fn ->
        sentinel = {:keep_me, make_ref()}
        send(self(), sentinel)
        result = fun.()
        assert_receive ^sentinel, 100

        receive do
          stray -> flunk("unexpected stray message in enumerator mailbox: #{inspect(stray)}")
        after
          50 -> :ok
        end

        result
      end)
    end

    defp start_continuous_feeder(server, handle, event_fun) do
      spawn_link(fn ->
        Stream.iterate(1, &(&1 + 1))
        |> Enum.each(fn n ->
          send(server, {:mock_event, handle, event_fun.(n)})
          Process.sleep(1)
        end)
      end)
    end

    defp wait_until(pred, attempts \\ 200)

    defp wait_until(pred, attempts) when attempts > 0 do
      if pred.() do
        :ok
      else
        Process.sleep(1)
        wait_until(pred, attempts - 1)
      end
    end

    defp wait_until(_pred, 0), do: flunk("condition not met before timeout")

    test "slow consumer never receives late events produced after deadline for resolve_host and query_record" do
      ip1 = {192, 168, 10, 1}
      ip2 = {192, 168, 10, 2}

      host_server =
        start_server(
          watch_host_events: [
            {:address_added, ip1, 0},
            {:delay, 200, {:address_added, ip2, 0}}
          ]
        )

      t0 = System.monotonic_time(:millisecond)

      host_task =
        run_clean_enumerator(fn ->
          ZStream.resolve_host(host_server, "slow.local", timeout: 80)
          |> Enum.map(fn ip ->
            Process.sleep(260)
            ip
          end)
        end)

      assert_receive {:mock_backend, {:backend_cancel, 1, 1}}, 220
      cancel_elapsed = System.monotonic_time(:millisecond) - t0
      assert cancel_elapsed < 220

      assert [^ip1] = Task.await(host_task, 1_500)
      assert_clean_server!(host_server)

      rec1 = %Record{name: "slow.local", type: :txt, rdata: <<3, "a=1">>}
      rec2 = %Record{name: "slow.local", type: :txt, rdata: <<3, "b=2">>}

      rec_server =
        start_server(
          watch_record_events: [
            {:record_added, rec1},
            {:delay, 200, {:record_added, rec2}}
          ]
        )

      t1 = System.monotonic_time(:millisecond)

      rec_task =
        run_clean_enumerator(fn ->
          ZStream.query_record(rec_server, "slow.local", :txt, timeout: 80)
          |> Enum.map(fn rec ->
            Process.sleep(260)
            rec
          end)
        end)

      assert_receive {:mock_backend, {:backend_cancel, 1, 1}}, 220
      rec_cancel_elapsed = System.monotonic_time(:millisecond) - t1
      assert rec_cancel_elapsed < 220

      assert [^rec1] = Task.await(rec_task, 1_500)
      assert_clean_server!(rec_server)
    end

    test "slow consumer discards buffered pre-deadline events once deadline expires" do
      ip1 = {192, 168, 11, 1}
      ip2 = {192, 168, 11, 2}

      host_server =
        start_server(
          watch_host_events: [
            {:address_added, ip1, 0},
            {:address_added, ip2, 0}
          ]
        )

      host_task =
        run_clean_enumerator(fn ->
          ZStream.resolve_host(host_server, "buffered.local", timeout: 80)
          |> Enum.map(fn ip ->
            Process.sleep(150)
            ip
          end)
        end)

      assert [^ip1] = Task.await(host_task, 1_500)
      assert_receive {:mock_backend, {:backend_cancel, 1, 1}}, 500
      assert_clean_server!(host_server)

      rec1 = %Record{name: "buffered.local", type: :txt, rdata: <<3, "a=1">>}
      rec2 = %Record{name: "buffered.local", type: :txt, rdata: <<3, "b=2">>}

      rec_server =
        start_server(
          watch_record_events: [
            {:record_added, rec1},
            {:record_added, rec2}
          ]
        )

      rec_task =
        run_clean_enumerator(fn ->
          ZStream.query_record(rec_server, "buffered.local", :txt, timeout: 80)
          |> Enum.map(fn rec ->
            Process.sleep(150)
            rec
          end)
        end)

      assert [^rec1] = Task.await(rec_task, 1_500)
      assert_receive {:mock_backend, {:backend_cancel, 1, 1}}, 500
      assert_clean_server!(rec_server)
    end

    test "continuous traffic cannot keep resolve_host or query_record alive past deadline" do
      # 1. Continuous unique addresses
      host_server = start_server()

      t0 = System.monotonic_time(:millisecond)

      host_task =
        run_clean_enumerator(fn ->
          ZStream.resolve_host(host_server, "busy.local", timeout: 120)
          |> Enum.to_list()
        end)

      assert_receive {:mock_backend, {:handle_allocated, :watch_host, host_id, _, _}}, 500

      host_feeder =
        start_continuous_feeder(host_server, host_id, fn n ->
          {:address_added, {10, 0, div(n, 256), rem(n, 256)}, 0}
        end)

      host_results = Task.await(host_task, 1_000)
      host_elapsed = System.monotonic_time(:millisecond) - t0
      Process.unlink(host_feeder)
      Process.exit(host_feeder, :kill)

      assert host_elapsed < 500
      assert host_results != []
      assert_receive {:mock_backend, {:backend_cancel, ^host_id, 1}}, 500
      assert_clean_server!(host_server)

      # 2. Continuous unique records
      rec_server = start_server()

      t1 = System.monotonic_time(:millisecond)

      rec_task =
        run_clean_enumerator(fn ->
          ZStream.query_record(rec_server, "busy.local", :txt, timeout: 120)
          |> Enum.to_list()
        end)

      assert_receive {:mock_backend, {:handle_allocated, :watch_record, rec_id, _, _, _}}, 500

      rec_feeder =
        start_continuous_feeder(rec_server, rec_id, fn n ->
          payload = "k=#{n}"

          {:record_added,
           %Record{name: "busy.local", type: :txt, rdata: <<byte_size(payload), payload::binary>>}}
        end)

      rec_results = Task.await(rec_task, 1_000)
      rec_elapsed = System.monotonic_time(:millisecond) - t1
      Process.unlink(rec_feeder)
      Process.exit(rec_feeder, :kill)

      assert rec_elapsed < 500
      assert rec_results != []
      assert_receive {:mock_backend, {:backend_cancel, ^rec_id, 1}}, 500
      assert_clean_server!(rec_server)

      # 3. Continuous non-yielding traffic (:all_for_now / duplicates)
      dup_server = start_server()

      t2 = System.monotonic_time(:millisecond)

      dup_task =
        run_clean_enumerator(fn ->
          ZStream.resolve_host(dup_server, "noisy.local", timeout: 120)
          |> Enum.to_list()
        end)

      assert_receive {:mock_backend, {:handle_allocated, :watch_host, dup_id, _, _}}, 500

      dup_feeder =
        start_continuous_feeder(dup_server, dup_id, fn _n -> :all_for_now end)

      assert [] == Task.await(dup_task, 1_000)
      dup_elapsed = System.monotonic_time(:millisecond) - t2
      Process.unlink(dup_feeder)
      Process.exit(dup_feeder, :kill)

      assert dup_elapsed < 500
      assert_receive {:mock_backend, {:backend_cancel, ^dup_id, 1}}, 500
      assert_clean_server!(dup_server)
    end

    test "timeout: 0 halts immediately with [] without starting a watch" do
      ip = {192, 168, 12, 1}
      rec = %Record{name: "zero.local", type: :txt, rdata: <<3, "z=0">>}

      server =
        start_server(
          watch_host_events: [{:address_added, ip, 0}],
          watch_record_events: [{:record_added, rec}]
        )

      host_task =
        run_clean_enumerator(fn ->
          ZStream.resolve_host(server, "zero.local", timeout: 0) |> Enum.to_list()
        end)

      rec_task =
        run_clean_enumerator(fn ->
          ZStream.query_record(server, "zero.local", :txt, timeout: 0) |> Enum.to_list()
        end)

      assert [] == Task.await(host_task, 500)
      assert [] == Task.await(rec_task, 500)

      refute_receive {:mock_backend, {:watch_host, _, _}}
      refute_receive {:mock_backend, {:watch_record, _, _, _}}
      assert_clean_server!(server)

      # Invalid options still raise up front even when timeout: 0
      assert_raise Error, ~r/invalid option/, fn ->
        ZStream.resolve_host(server, "zero.local", timeout: 0, family: :bogus)
      end

      assert_raise Error, ~r/invalid option/, fn ->
        ZStream.query_record(server, "zero.local", :txt, timeout: 0, class: :bogus)
      end
    end

    test "finite timeout yields in-window events and excludes post-deadline events" do
      ip1 = {192, 168, 13, 1}
      ip2 = {192, 168, 13, 2}
      ip3 = {192, 168, 13, 3}

      host_server =
        start_server(
          watch_host_events: [
            {:address_added, ip1, 0},
            {:delay, 25, {:address_added, ip2, 0}},
            {:delay, 450, {:address_added, ip3, 0}}
          ]
        )

      host_task =
        run_clean_enumerator(fn ->
          ZStream.resolve_host(host_server, "finite.local", timeout: 200) |> Enum.to_list()
        end)

      assert [^ip1, ^ip2] = Task.await(host_task, 1_500)
      assert_receive {:mock_backend, {:backend_cancel, 1, 1}}, 500
      assert_clean_server!(host_server)

      rec1 = %Record{name: "finite.local", type: :txt, rdata: <<3, "a=1">>}
      rec2 = %Record{name: "finite.local", type: :txt, rdata: <<3, "b=2">>}
      rec3 = %Record{name: "finite.local", type: :txt, rdata: <<3, "c=3">>}

      rec_server =
        start_server(
          watch_record_events: [
            {:record_added, rec1},
            {:delay, 25, {:record_added, rec2}},
            {:delay, 450, {:record_added, rec3}}
          ]
        )

      rec_task =
        run_clean_enumerator(fn ->
          ZStream.query_record(rec_server, "finite.local", :txt, timeout: 200) |> Enum.to_list()
        end)

      assert [^rec1, ^rec2] = Task.await(rec_task, 1_500)
      assert_receive {:mock_backend, {:backend_cancel, 1, 1}}, 500
      assert_clean_server!(rec_server)
    end

    test "timeout: :infinity waits across consumer pauses until :done for resolve_host and query_record" do
      ip1 = {192, 168, 14, 1}
      ip2 = {192, 168, 14, 2}

      host_server =
        start_server(
          watch_host_events: [
            {:address_added, ip1, 0},
            {:delay, 60, {:address_added, ip2, 0}},
            {:delay, 70, :done}
          ]
        )

      host_task =
        run_clean_enumerator(fn ->
          ZStream.resolve_host(host_server, "inf.local", timeout: :infinity)
          |> Enum.map(fn ip ->
            Process.sleep(40)
            ip
          end)
        end)

      assert [^ip1, ^ip2] = Task.await(host_task, 1_000)
      assert_receive {:mock_backend, {:backend_cancel, 1, 1}}, 500
      assert_clean_server!(host_server)

      rec1 = %Record{name: "inf.local", type: :txt, rdata: <<3, "a=1">>}
      rec2 = %Record{name: "inf.local", type: :txt, rdata: <<3, "b=2">>}

      rec_server =
        start_server(
          watch_record_events: [
            {:record_added, rec1},
            {:delay, 60, {:record_added, rec2}},
            {:delay, 70, :done}
          ]
        )

      rec_task =
        run_clean_enumerator(fn ->
          ZStream.query_record(rec_server, "inf.local", :txt, timeout: :infinity)
          |> Enum.map(fn rec ->
            Process.sleep(40)
            rec
          end)
        end)

      assert [^rec1, ^rec2] = Task.await(rec_task, 1_000)
      assert_receive {:mock_backend, {:backend_cancel, 1, 1}}, 500
      assert_clean_server!(rec_server)
    end

    test "Enum.take/2 cancels immediately and cleans mailbox for finite and :infinity timeouts" do
      ip1 = {192, 168, 15, 1}
      ip2 = {192, 168, 15, 2}
      ip3 = {192, 168, 15, 3}
      rec1 = %Record{name: "take.local", type: :txt, rdata: <<3, "a=1">>}
      rec2 = %Record{name: "take.local", type: :txt, rdata: <<3, "b=2">>}
      rec3 = %Record{name: "take.local", type: :txt, rdata: <<3, "c=3">>}

      for timeout <- [5_000, :infinity] do
        host_server =
          start_server(
            watch_host_events: [
              {:address_added, ip1, 0},
              {:address_added, ip2, 0},
              {:address_added, ip3, 0}
            ]
          )

        host_task =
          run_clean_enumerator(fn ->
            ZStream.resolve_host(host_server, "take.local", timeout: timeout)
            |> Enum.take(1)
          end)

        assert [^ip1] = Task.await(host_task, 1_000)
        assert_receive {:mock_backend, {:backend_cancel, 1, 1}}, 500
        assert_clean_server!(host_server)

        rec_server =
          start_server(
            watch_record_events: [
              {:record_added, rec1},
              {:record_added, rec2},
              {:record_added, rec3}
            ]
          )

        rec_task =
          run_clean_enumerator(fn ->
            ZStream.query_record(rec_server, "take.local", :txt, timeout: timeout)
            |> Enum.take(1)
          end)

        assert [^rec1] = Task.await(rec_task, 1_000)
        assert_receive {:mock_backend, {:backend_cancel, 1, 1}}, 500
        assert_clean_server!(rec_server)
      end
    end

    test "suspended enumeration releases the backend watch on deadline expiry before resuming or halting" do
      ip1 = {192, 168, 16, 1}
      ip2 = {192, 168, 16, 2}
      rec1 = %Record{name: "susp.local", type: :txt, rdata: <<3, "a=1">>}
      rec2 = %Record{name: "susp.local", type: :txt, rdata: <<3, "b=2">>}
      test_pid = self()

      # 1. resolve_host suspended then resumed after expiry
      host_server =
        start_server(
          watch_host_events: [
            {:address_added, ip1, 0},
            {:delay, 350, {:address_added, ip2, 0}}
          ]
        )

      host_task =
        run_clean_enumerator(fn ->
          {:suspended, [^ip1], cont} =
            Enumerable.reduce(
              ZStream.resolve_host(host_server, "susp.local", timeout: 100),
              {:cont, []},
              fn elem, acc -> {:suspend, [elem | acc]} end
            )

          send(test_pid, :host_suspended)
          assert_receive :resume_host, 1_000
          cont.({:cont, [ip1]})
        end)

      assert_receive :host_suspended, 500
      # Watch must cancel on deadline BEFORE the suspended enumerator resumes.
      assert_receive {:mock_backend, {:backend_cancel, 1, 1}}, 500
      assert_clean_server!(host_server)

      # Deliver a late event after expiry and sync server before resuming.
      send(host_server, {:mock_event, 1, {:address_added, ip2, 0}})
      assert_clean_server!(host_server)

      send(host_task.pid, :resume_host)
      assert {:halted, [^ip1]} = Task.await(host_task, 1_000)

      # 2. query_record suspended then halted after expiry
      rec_server =
        start_server(
          watch_record_events: [
            {:record_added, rec1},
            {:delay, 350, {:record_added, rec2}}
          ]
        )

      rec_task =
        run_clean_enumerator(fn ->
          {:suspended, [^rec1], cont} =
            Enumerable.reduce(
              ZStream.query_record(rec_server, "susp.local", :txt, timeout: 100),
              {:cont, []},
              fn elem, acc -> {:suspend, [elem | acc]} end
            )

          send(test_pid, :rec_suspended)
          assert_receive :halt_rec, 1_000
          cont.({:halt, [rec1]})
        end)

      assert_receive :rec_suspended, 500
      assert_receive {:mock_backend, {:backend_cancel, 1, 1}}, 500
      assert_clean_server!(rec_server)

      send(rec_server, {:mock_event, 1, {:record_added, rec2}})
      assert_clean_server!(rec_server)

      send(rec_task.pid, :halt_rec)
      assert {:halted, [^rec1]} = Task.await(rec_task, 1_000)
    end

    test "enumerator suspended inside receive discards event once resumed after deadline" do
      ip = {192, 168, 17, 1}
      rec = %Record{name: "in-receive.local", type: :txt, rdata: <<3, "r=1">>}

      # 1. resolve_host enumerator suspended while blocked inside receive
      host_server = start_server()

      host_task =
        run_clean_enumerator(fn ->
          ZStream.resolve_host(host_server, "in-receive.local", timeout: 100)
          |> Enum.to_list()
        end)

      assert_receive {:mock_backend, {:handle_allocated, :watch_host, host_id, _, _}}, 500

      wait_until(fn ->
        Process.info(host_task.pid, :status) == {:status, :waiting}
      end)

      true = :erlang.suspend_process(host_task.pid)

      try do
        send(host_server, {:mock_event, host_id, {:address_added, ip, 0}})

        wait_until(fn ->
          match?(
            {:message_queue_len, n} when n >= 2,
            Process.info(host_task.pid, :message_queue_len)
          )
        end)

        assert_receive {:mock_backend, {:backend_cancel, ^host_id, 1}}, 500
        Process.sleep(10)
      after
        :erlang.resume_process(host_task.pid)
      end

      assert [] == Task.await(host_task, 1_000)
      assert_clean_server!(host_server)

      # 2. query_record enumerator suspended while blocked inside receive
      rec_server = start_server()

      rec_task =
        run_clean_enumerator(fn ->
          ZStream.query_record(rec_server, "in-receive.local", :txt, timeout: 100)
          |> Enum.to_list()
        end)

      assert_receive {:mock_backend, {:handle_allocated, :watch_record, rec_id, _, _, _}}, 500

      wait_until(fn ->
        Process.info(rec_task.pid, :status) == {:status, :waiting}
      end)

      true = :erlang.suspend_process(rec_task.pid)

      try do
        send(rec_server, {:mock_event, rec_id, {:record_added, rec}})

        wait_until(fn ->
          match?(
            {:message_queue_len, n} when n >= 2,
            Process.info(rec_task.pid, :message_queue_len)
          )
        end)

        assert_receive {:mock_backend, {:backend_cancel, ^rec_id, 1}}, 500
        Process.sleep(10)
      after
        :erlang.resume_process(rec_task.pid)
      end

      assert [] == Task.await(rec_task, 1_000)
      assert_clean_server!(rec_server)

      # 3. relay suspended while blocked inside receive drops post-deadline event on resume
      relay_server = start_server()

      relay_task =
        run_clean_enumerator(fn ->
          ZStream.resolve_host(relay_server, "relay-receive.local", timeout: 100)
          |> Enum.to_list()
        end)

      assert_receive {:mock_backend, {:handle_allocated, :watch_host, relay_handle, _, _}}, 500

      [%{owner: relay_pid}] = :sys.get_state(relay_server).registry.refs |> Map.values()

      wait_until(fn ->
        Process.info(relay_task.pid, :status) == {:status, :waiting} and
          Process.info(relay_pid, :status) == {:status, :waiting}
      end)

      true = :erlang.suspend_process(relay_task.pid)
      true = :erlang.suspend_process(relay_pid)

      try do
        send(relay_server, {:mock_event, relay_handle, {:address_added, ip, 0}})

        wait_until(fn ->
          match?(
            {:message_queue_len, n} when n >= 1,
            Process.info(relay_pid, :message_queue_len)
          )
        end)

        Process.sleep(120)
        :erlang.resume_process(relay_pid)

        assert_receive {:mock_backend, {:backend_cancel, ^relay_handle, 1}}, 500
        {:messages, queued} = Process.info(relay_task.pid, :messages)

        refute Enum.any?(queued, fn
                 {_tag, _ref, {:address_added, ^ip, 0}} -> true
                 _other -> false
               end)
      after
        if Process.info(relay_pid, :status) == {:status, :suspended} do
          :erlang.resume_process(relay_pid)
        end

        if Process.info(relay_task.pid, :status) == {:status, :suspended} do
          :erlang.resume_process(relay_task.pid)
        end
      end

      assert [] == Task.await(relay_task, 1_000)
      assert_clean_server!(relay_server)
    end

    test "selective receives leave unrelated {other_ref, value} and subscription messages untouched" do
      ip = {192, 168, 20, 1}
      rec = %Record{name: "select.local", type: :txt, rdata: <<3, "s=1">>}
      inst = %Instance{name: "Keep", type: "_http._tcp", domain: "local", interface_index: 0}

      server =
        start_server(
          watch_host_events: [{:address_added, ip, 0}, :done],
          watch_record_events: [{:record_added, rec}, :done]
        )

      # 1. Enumerator mailbox retains Task replies and active subscription events across consumption & teardown.
      host_task =
        Task.async(fn ->
          {:ok, sub_ref} = Server.browse_services(server, "_http._tcp")
          task_ref = make_ref()
          send(self(), {task_ref, :task_result})
          send(self(), {sub_ref, {:service_added, inst}})

          ips = ZStream.resolve_host(server, "select.local", timeout: 500) |> Enum.to_list()

          recs =
            ZStream.query_record(server, "select.local", :txt, timeout: 500) |> Enum.to_list()

          assert_receive {^task_ref, :task_result}, 100
          assert_receive {^sub_ref, {:service_added, ^inst}}, 100
          assert :ok = Server.cancel(server, sub_ref)
          assert {:messages, []} = Process.info(self(), :messages)
          {ips, recs}
        end)

      assert {[^ip], [^rec]} = Task.await(host_task, 1_000)

      # 2. Relay process itself ignores unrelated {other_ref, value} messages while forwarding {^ref, event}.
      relay_server = start_server()
      other_ref = make_ref()
      test_pid = self()

      relay_task =
        Task.async(fn ->
          ZStream.resolve_host(relay_server, "relay-pin.local", timeout: 500)
          |> Stream.each(fn addr -> send(test_pid, {:enumerated, addr}) end)
          |> Enum.to_list()
        end)

      assert_receive {:mock_backend,
                      {:handle_allocated, :watch_host, relay_handle, "relay-pin.local", _}},
                     500

      [%{owner: relay_pid}] = :sys.get_state(relay_server).registry.refs |> Map.values()

      # Wait until relay is parked in receive, deliver an unrelated {other_ref, :ignore_me} first,
      # then send a real address event and verify the unrelated message remains untouched.
      wait_until(fn ->
        Process.info(relay_pid, :status) == {:status, :waiting}
      end)

      send(relay_pid, {other_ref, :ignore_me})

      wait_until(fn ->
        {:messages, msgs} = Process.info(relay_pid, :messages)
        {other_ref, :ignore_me} in msgs
      end)

      send(relay_server, {:mock_event, relay_handle, {:address_added, ip, 0}})
      assert_receive {:enumerated, ^ip}, 500

      assert {:messages, msgs} = Process.info(relay_pid, :messages)
      assert {other_ref, :ignore_me} in msgs

      send(relay_server, {:mock_event, relay_handle, :done})

      assert [^ip] = Task.await(relay_task, 1_000)
      assert_receive {:mock_backend, {:backend_cancel, ^relay_handle, 1}}, 500
      assert_clean_server!(relay_server)
    end
  end

  describe "strict option and portable range validation" do
    test "resolve_service returns {:error, %Error{reason: :invalid_option}} on unknown or duplicate keys" do
      server = start_server()
      inst = %Instance{name: "Web", type: "_http._tcp"}

      assert {:error, %Error{reason: :invalid_option, detail: {:unknown_option, :famly}}} =
               ZStream.resolve_service(server, inst, famly: :inet)

      assert {:error, %Error{reason: :invalid_option, detail: {:unknown_option, :deadline}}} =
               ZStream.resolve_service(server, inst, deadline: 100)

      assert {:error, %Error{reason: :invalid_option, detail: {:duplicate_option, :timeout}}} =
               ZStream.resolve_service(server, inst, timeout: 100, timeout: 200)

      assert {:error, %Error{reason: :invalid_option, detail: {:interface_index, 0x1_0000_0000}}} =
               ZStream.resolve_service(server, %{inst | interface_index: 0x1_0000_0000})

      refute_receive {:mock_backend, {:resolve_service_meta, _, _}}
    end

    test "resolve_host and query_record raise %Error{reason: :invalid_option} on unknown keys, duplicates, and out-of-range values" do
      server = start_server()

      err =
        assert_raise Error, fn ->
          ZStream.resolve_host(server, "host.local", interfce_index: 4)
        end

      assert err.reason == :invalid_option
      assert err.detail == {:unknown_option, :interfce_index}

      err =
        assert_raise Error, fn ->
          ZStream.resolve_host(server, "host.local", timeout: 100, timeout: 200)
        end

      assert err.reason == :invalid_option
      assert err.detail == {:duplicate_option, :timeout}

      err =
        assert_raise Error, fn ->
          ZStream.resolve_host(server, "host.local", interface_index: 0x1_0000_0000)
        end

      assert err.reason == :invalid_option
      assert err.detail == {:interface_index, 0x1_0000_0000}

      err =
        assert_raise Error, fn ->
          ZStream.query_record(server, "host.local", :txt, clas: :in)
        end

      assert err.reason == :invalid_option
      assert err.detail == {:unknown_option, :clas}

      err =
        assert_raise Error, fn ->
          ZStream.query_record(server, "host.local", :txt, deadline: 100)
        end

      assert err.reason == :invalid_option
      assert err.detail == {:unknown_option, :deadline}

      err =
        assert_raise Error, fn ->
          ZStream.query_record(server, "host.local", :txt, class: :in, class: :in)
        end

      assert err.reason == :invalid_option
      assert err.detail == {:duplicate_option, :class}

      err =
        assert_raise Error, fn ->
          ZStream.query_record(server, "host.local", 0)
        end

      assert err.reason == :invalid_option
      assert err.detail == {:type, 0}

      err =
        assert_raise Error, fn ->
          ZStream.query_record(server, "host.local", :txt, class: 0)
        end

      assert err.reason == :invalid_option
      assert err.detail == {:class, 0}

      err =
        assert_raise Error, fn ->
          ZStream.query_record(server, "host.local", :txt, interface_index: 0x1_0000_0000)
        end

      assert err.reason == :invalid_option
      assert err.detail == {:interface_index, 0x1_0000_0000}

      refute_receive {:mock_backend, {:watch_host, _, _}}
      refute_receive {:mock_backend, {:watch_record, _, _, _}}
    end
  end

  describe "continuous discovery streams" do
    test "all four discovery streams are lazy, support re-enumeration, yield additions/removals, and exclude :all_for_now and :done" do
      inst1 = %Instance{name: "Alpha", type: "_http._tcp", domain: "local", interface_index: 2}
      inst2 = %Instance{name: "Beta", type: "_http._tcp", domain: "local", interface_index: 2}
      rec1 = %Record{name: "host.local", type: :txt, rdata: <<3, "a=1">>, ttl: 120}
      rec2 = %Record{name: "host.local", type: :txt, rdata: <<3, "a=2">>, ttl: 120}

      service_events = [
        {:service_added, inst1},
        :all_for_now,
        :done,
        {:service_removed, inst1},
        :all_for_now,
        {:service_added, inst2}
      ]

      expected_service_events = [
        {:service_added, inst1},
        {:service_removed, inst1},
        {:service_added, inst2}
      ]

      type_events = [
        {:service_type_added, "_http._tcp", "local", 0},
        :all_for_now,
        :done,
        {:service_type_removed, "_http._tcp", "local", 0},
        {:service_type_added, "_ssh._tcp", "local", 0}
      ]

      expected_type_events = [
        {:service_type_added, "_http._tcp", "local", 0},
        {:service_type_removed, "_http._tcp", "local", 0},
        {:service_type_added, "_ssh._tcp", "local", 0}
      ]

      domain_events = [
        {:domain_added, "local", 0},
        :all_for_now,
        :done,
        {:domain_removed, "local", 0},
        {:domain_added, "corp.", 0}
      ]

      expected_domain_events = [
        {:domain_added, "local", 0},
        {:domain_removed, "local", 0},
        {:domain_added, "corp.", 0}
      ]

      record_events = [
        {:record_added, rec1},
        :all_for_now,
        :done,
        {:record_removed, rec1},
        {:record_added, rec2}
      ]

      expected_record_events = [
        {:record_added, rec1},
        {:record_removed, rec1},
        {:record_added, rec2}
      ]

      server =
        start_server(
          browse_services_events: service_events,
          browse_service_types_events: type_events,
          browse_domains_events: domain_events,
          watch_record_events: record_events
        )

      s_services =
        ZStream.browse_services(server, "_http._tcp", domain: "local", interface_index: 2)

      s_types = ZStream.browse_service_types(server, domain: "local")
      s_domains = ZStream.browse_domains(server, type: :register)
      s_records = ZStream.watch_record(server, "host.local", :txt, class: :in)

      # Lazy: zero backend calls before enumeration
      refute_receive {:mock_backend, {:browse_services, _, _}}
      refute_receive {:mock_backend, {:browse_service_types, _}}
      refute_receive {:mock_backend, {:browse_domains, _}}
      refute_receive {:mock_backend, {:watch_record, _, _, _}}

      # Each stream yields payloads (excluding :all_for_now and :done) and cancels on halt
      assert ^expected_service_events = Enum.take(s_services, 3)
      assert_receive {:mock_backend, {:handle_allocated, :browse_services, id1}}
      assert_receive {:mock_backend, {:backend_cancel, ^id1, 1}}

      # Re-enumerating opens a fresh independent subscription
      assert ^expected_service_events = Enum.take(s_services, 3)
      assert_receive {:mock_backend, {:handle_allocated, :browse_services, id2}}
      assert id2 != id1
      assert_receive {:mock_backend, {:backend_cancel, ^id2, 1}}

      assert ^expected_type_events = Enum.take(s_types, 3)
      assert_receive {:mock_backend, {:handle_allocated, :browse_service_types, tid1}}
      assert_receive {:mock_backend, {:backend_cancel, ^tid1, 1}}

      assert ^expected_type_events = Enum.take(s_types, 3)
      assert_receive {:mock_backend, {:handle_allocated, :browse_service_types, tid2}}
      assert tid2 != tid1
      assert_receive {:mock_backend, {:backend_cancel, ^tid2, 1}}

      assert ^expected_domain_events = Enum.take(s_domains, 3)
      assert_receive {:mock_backend, {:handle_allocated, :browse_domains, did1}}
      assert_receive {:mock_backend, {:backend_cancel, ^did1, 1}}

      assert ^expected_domain_events = Enum.take(s_domains, 3)
      assert_receive {:mock_backend, {:handle_allocated, :browse_domains, did2}}
      assert did2 != did1
      assert_receive {:mock_backend, {:backend_cancel, ^did2, 1}}

      assert ^expected_record_events = Enum.take(s_records, 3)
      assert_receive {:mock_backend, {:handle_allocated, :watch_record, rid1, _, _, _}}
      assert_receive {:mock_backend, {:backend_cancel, ^rid1, 1}}

      assert ^expected_record_events = Enum.take(s_records, 3)
      assert_receive {:mock_backend, {:handle_allocated, :watch_record, rid2, _, _, _}}
      assert rid2 != rid1
      assert_receive {:mock_backend, {:backend_cancel, ^rid2, 1}}

      assert_clean_server!(server)
      refute_event()
    end

    test "cancels cleanly on consumer exception and enumerator crash for continuous discovery streams" do
      inst1 = %Instance{name: "Boom", type: "_http._tcp", domain: "local", interface_index: 0}
      inst2 = %Instance{name: "After", type: "_http._tcp", domain: "local", interface_index: 0}

      server =
        start_server(browse_services_events: [{:service_added, inst1}, {:service_added, inst2}])

      # 1. Consumer exception triggers after_fun cleanup and leaves mailbox clean
      task =
        run_clean_enumerator(fn ->
          assert_raise RuntimeError, "consumer boom", fn ->
            ZStream.browse_services(server, "_http._tcp")
            |> Enum.each(fn {:service_added, ^inst1} ->
              raise "consumer boom"
            end)
          end

          :ok
        end)

      assert :ok == Task.await(task, 1_000)
      assert_receive {:mock_backend, {:handle_allocated, :browse_services, id1}}
      assert_receive {:mock_backend, {:backend_cancel, ^id1, 1}}
      assert_clean_server!(server)

      # 2. Hard enumerator exit releases backend handle via relay monitor
      silent_server = start_server()

      {enum_pid, enum_mon} =
        spawn_monitor(fn ->
          ZStream.browse_services(silent_server, "_http._tcp")
          |> Enum.to_list()
        end)

      assert_receive {:mock_backend, {:handle_allocated, :browse_services, id2}}, 500
      Process.exit(enum_pid, :kill)
      assert_receive {:DOWN, ^enum_mon, :process, ^enum_pid, :killed}, 500
      assert_receive {:mock_backend, {:backend_cancel, ^id2, 1}}, 500
      assert_clean_server!(silent_server)
    end

    test "continuous discovery streams isolate unrelated Task replies and active subscription messages" do
      inst1 = %Instance{name: "One", type: "_http._tcp", domain: "local", interface_index: 0}
      inst2 = %Instance{name: "Two", type: "_http._tcp", domain: "local", interface_index: 0}

      other_inst = %Instance{
        name: "Other",
        type: "_ssh._tcp",
        domain: "local",
        interface_index: 0
      }

      server =
        start_server(browse_services_events: [{:service_added, inst1}, {:service_added, inst2}])

      task =
        Task.async(fn ->
          {:ok, other_ref} = Server.browse_domains(server)
          task_ref = make_ref()
          send(self(), {task_ref, :task_reply})
          send(self(), {other_ref, {:service_added, other_inst}})

          got = ZStream.browse_services(server, "_http._tcp") |> Enum.take(1)

          assert_receive {^task_ref, :task_reply}, 100
          assert_receive {^other_ref, {:service_added, ^other_inst}}, 100
          assert :ok = Server.cancel(server, other_ref)
          assert {:messages, []} = Process.info(self(), :messages)
          got
        end)

      assert [{:service_added, ^inst1}] = Task.await(task, 1_000)
      assert_clean_server!(server)
    end

    test "raises %Zeroconf.Error{} on startup failure for all four continuous discovery streams" do
      err = Error.new(:daemon_error, :browse_failed)

      server =
        start_server(
          browse_services_error: err,
          browse_service_types_error: err,
          browse_domains_error: err,
          watch_record_error: err
        )

      streams = [
        ZStream.browse_services(server, "_http._tcp"),
        ZStream.browse_service_types(server),
        ZStream.browse_domains(server),
        ZStream.watch_record(server, "host.local", :txt)
      ]

      # Construction does not fail until enumeration begins
      refute_receive {:mock_backend, {:browse_services, _, _}}
      refute_receive {:mock_backend, {:browse_service_types, _}}
      refute_receive {:mock_backend, {:browse_domains, _}}
      refute_receive {:mock_backend, {:watch_record, _, _, _}}

      for stream <- streams do
        task =
          run_clean_enumerator(fn ->
            assert_raise Error, fn -> Enum.to_list(stream) end
          end)

        raised = Task.await(task, 1_000)
        assert raised == err
      end

      assert_clean_server!(server)

      # Unregistered server name raises %Error{reason: :disconnected, detail: :noproc}
      missing = :"zeroconf_discovery_missing_#{System.unique_integer([:positive])}"

      raised =
        assert_raise Error, fn ->
          ZStream.browse_services(missing, "_http._tcp") |> Enum.to_list()
        end

      assert raised.reason == :disconnected
      assert raised.detail == :noproc
    end

    test "raises %Zeroconf.Error{} on runtime operational error events and cleans up" do
      inst = %Instance{name: "BeforeErr", type: "_http._tcp", domain: "local", interface_index: 0}
      err = Error.new(:daemon_error, :dbus_dropped)

      # Non-terminal error event raises and cancels handle
      server1 =
        start_server(browse_services_events: [{:service_added, inst}, {:error, err}])

      seen = :ets.new(:seen_events, [:public, :bag])

      task1 =
        run_clean_enumerator(fn ->
          assert_raise Error, fn ->
            ZStream.browse_services(server1, "_http._tcp")
            |> Enum.each(fn event -> :ets.insert(seen, {event}) end)
          end
        end)

      assert Task.await(task1, 1_000) == err
      assert [{:service_added, ^inst}] = :ets.tab2list(seen) |> Enum.map(&elem(&1, 0))
      assert_receive {:mock_backend, {:backend_cancel, 1, 1}}, 500
      assert_clean_server!(server1)

      # Terminal error event raises without double-cancelling
      server2 =
        start_server(watch_record_events: [{:terminal, {:error, err}}])

      task2 =
        run_clean_enumerator(fn ->
          assert_raise Error, fn ->
            ZStream.watch_record(server2, "host.local", :txt) |> Enum.to_list()
          end
        end)

      assert Task.await(task2, 1_000) == err
      refute_receive {:mock_backend, {:backend_cancel, _, _}}, 50
      assert_clean_server!(server2)
    end

    @tag :capture_log
    test "raises %Zeroconf.Error{reason: :disconnected} on server exit after delivering pre-disconnect events" do
      Process.flag(:trap_exit, true)
      inst = %Instance{name: "LastOne", type: "_http._tcp", domain: "local", interface_index: 0}
      disconnect_err = Error.new(:disconnected, :eof)

      server = start_server()
      test_pid = self()

      task =
        run_clean_enumerator(fn ->
          assert_raise Error, fn ->
            ZStream.browse_services(server, "_http._tcp")
            |> Enum.each(fn event -> send(test_pid, {:yielded, event}) end)
          end
        end)

      assert_receive {:mock_backend, {:handle_allocated, :browse_services, id}}, 500

      send(
        server,
        {:mock_stop, {:shutdown, disconnect_err}, [{:event, id, {:service_added, inst}}]}
      )

      raised = Task.await(task, 1_000)
      assert raised.reason == :disconnected
      assert raised.detail == {:shutdown, disconnect_err}
      assert_receive {:yielded, {:service_added, ^inst}}, 500
      assert_receive {:EXIT, ^server, {:shutdown, ^disconnect_err}}
    end

    test "validates options eagerly on continuous discovery streams without calling backend" do
      server = start_server()

      assert_raise Error, ~r/invalid option/, fn ->
        ZStream.browse_services(server, "")
      end

      assert_raise Error, ~r/invalid option/, fn ->
        ZStream.browse_services(server, "_http._tcp", owner: self())
      end

      assert_raise Error, ~r/invalid option/, fn ->
        ZStream.browse_services(server, "_http._tcp", into: self())
      end

      assert_raise Error, ~r/invalid option/, fn ->
        ZStream.browse_service_types(server, domain: 123)
      end

      assert_raise Error, ~r/invalid option/, fn ->
        ZStream.browse_domains(server, type: :invalid)
      end

      assert_raise Error, ~r/invalid option/, fn ->
        ZStream.watch_record(server, "host.local", :bogus)
      end

      assert_raise Error, ~r/invalid option/, fn ->
        ZStream.browse_services(server, "_http._tcp", timeout: -1)
      end

      assert_raise Error, ~r/invalid option/, fn ->
        ZStream.browse_service_types(server, timeout: 0x1_0000_0000)
      end

      assert_raise Error, ~r/invalid option/, fn ->
        ZStream.browse_domains(server, timeout: "50")
      end

      assert_raise Error, ~r/invalid option/, fn ->
        ZStream.watch_record(server, "host.local", :txt, timeout: 10, timeout: 20)
      end

      refute_receive {:mock_backend, {:browse_services, _, _}}
      refute_receive {:mock_backend, {:browse_service_types, _}}
      refute_receive {:mock_backend, {:browse_domains, _}}
      refute_receive {:mock_backend, {:watch_record, _, _, _}}
    end

    test "supports timeout: 0, finite timeout, and timeout: :infinity across all four continuous discovery streams" do
      inst1 = %Instance{name: "Alpha", type: "_http._tcp", domain: "local", interface_index: 0}
      inst2 = %Instance{name: "Late", type: "_http._tcp", domain: "local", interface_index: 0}
      rec1 = %Record{name: "host.local", type: :txt, rdata: <<3, "a=1">>}
      rec2 = %Record{name: "host.local", type: :txt, rdata: <<3, "a=2">>}

      # 1. timeout: 0 halts immediately with [] without opening a backend watch
      zero_server =
        start_server(
          browse_services_events: [{:service_added, inst1}],
          browse_service_types_events: [{:service_type_added, "_http._tcp", "local", 0}],
          browse_domains_events: [{:domain_added, "local", 0}],
          watch_record_events: [{:record_added, rec1}]
        )

      assert [] ==
               ZStream.browse_services(zero_server, "_http._tcp", timeout: 0) |> Enum.to_list()

      assert [] == ZStream.browse_service_types(zero_server, timeout: 0) |> Enum.to_list()
      assert [] == ZStream.browse_domains(zero_server, timeout: 0) |> Enum.to_list()

      assert [] ==
               ZStream.watch_record(zero_server, "host.local", :txt, timeout: 0) |> Enum.to_list()

      refute_receive {:mock_backend, {:browse_services, _, _}}
      refute_receive {:mock_backend, {:browse_service_types, _}}
      refute_receive {:mock_backend, {:browse_domains, _}}
      refute_receive {:mock_backend, {:watch_record, _, _, _}}
      assert_clean_server!(zero_server)

      # 2. Silent watches with finite timeout expire normally with [] (never yielding :timeout)
      silent = start_server()

      for stream <- [
            ZStream.browse_services(silent, "_http._tcp", timeout: 25),
            ZStream.browse_service_types(silent, timeout: 25),
            ZStream.browse_domains(silent, timeout: 25),
            ZStream.watch_record(silent, "host.local", :txt, timeout: 25)
          ] do
        task = run_clean_enumerator(fn -> Enum.to_list(stream) end)
        assert [] == Task.await(task, 500)
      end

      assert_clean_server!(silent)

      # 3. Finite timeout yields in-window events across :all_for_now/:done and excludes post-deadline events
      finite_server =
        start_server(
          browse_services_events: [
            {:service_added, inst1},
            :all_for_now,
            :done,
            {:delay, 250, {:service_added, inst2}}
          ],
          browse_service_types_events: [
            {:service_type_added, "_http._tcp", "local", 0},
            :all_for_now,
            {:delay, 250, {:service_type_added, "_ssh._tcp", "local", 0}}
          ],
          browse_domains_events: [
            {:domain_added, "local", 0},
            :done,
            {:delay, 250, {:domain_added, "corp.", 0}}
          ],
          watch_record_events: [
            {:record_added, rec1},
            :all_for_now,
            :done,
            {:delay, 250, {:record_added, rec2}}
          ]
        )

      assert [{:service_added, ^inst1}] =
               ZStream.browse_services(finite_server, "_http._tcp", timeout: 80) |> Enum.to_list()

      assert [{:service_type_added, "_http._tcp", "local", 0}] =
               ZStream.browse_service_types(finite_server, timeout: 80) |> Enum.to_list()

      assert [{:domain_added, "local", 0}] =
               ZStream.browse_domains(finite_server, timeout: 80) |> Enum.to_list()

      assert [{:record_added, ^rec1}] =
               ZStream.watch_record(finite_server, "host.local", :txt, timeout: 80)
               |> Enum.to_list()

      assert_clean_server!(finite_server)

      # 4. Explicit timeout: :infinity stays open across pauses until consumer halts
      inf_server =
        start_server(
          browse_services_events: [
            {:service_added, inst1},
            {:delay, 40, {:service_added, inst2}}
          ]
        )

      assert [{:service_added, ^inst1}, {:service_added, ^inst2}] =
               ZStream.browse_services(inf_server, "_http._tcp", timeout: :infinity)
               |> Enum.take(2)

      assert_receive {:mock_backend, {:backend_cancel, 1, 1}}, 200
      assert_clean_server!(inf_server)
    end

    test "finite continuous discovery streams bound busy floods, paused consumers, and stalled setup" do
      inst1 = %Instance{name: "One", type: "_http._tcp", domain: "local", interface_index: 0}
      inst2 = %Instance{name: "Two", type: "_http._tcp", domain: "local", interface_index: 0}

      # 1. Busy flood cannot reset or extend the deadline
      flood_server = start_server()
      t0 = System.monotonic_time(:millisecond)

      flood_task =
        run_clean_enumerator(fn ->
          ZStream.browse_services(flood_server, "_http._tcp", timeout: 100) |> Enum.to_list()
        end)

      assert_receive {:mock_backend, {:handle_allocated, :browse_services, flood_id}}, 500

      feeder =
        start_continuous_feeder(flood_server, flood_id, fn n ->
          {:service_added, %Instance{name: "Svc-#{n}", type: "_http._tcp"}}
        end)

      flood_results = Task.await(flood_task, 1_000)
      elapsed = System.monotonic_time(:millisecond) - t0
      Process.unlink(feeder)
      Process.exit(feeder, :kill)

      assert elapsed < 450
      assert flood_results != []
      refute Enum.any?(flood_results, &(&1 in [:timeout, :all_for_now, :done]))
      assert_receive {:mock_backend, {:backend_cancel, ^flood_id, 1}}, 500
      assert_clean_server!(flood_server)

      # 2. Paused/slow consumer releases backend watch promptly at deadline and discards buffered late events
      slow_server =
        start_server(
          browse_services_events: [
            {:service_added, inst1},
            {:service_added, inst2}
          ]
        )

      t1 = System.monotonic_time(:millisecond)

      slow_task =
        run_clean_enumerator(fn ->
          ZStream.browse_services(slow_server, "_http._tcp", timeout: 70)
          |> Enum.map(fn event ->
            Process.sleep(200)
            event
          end)
        end)

      assert_receive {:mock_backend, {:backend_cancel, 1, 1}}, 220
      assert System.monotonic_time(:millisecond) - t1 < 220
      assert [{:service_added, ^inst1}] = Task.await(slow_task, 1_000)
      assert_clean_server!(slow_server)

      # 3. Stalled async setup exceeding finite timeout ends cleanly with [] without raising
      pending_server = start_server(pending_ops: [:browse_services])
      t2 = System.monotonic_time(:millisecond)

      assert [] ==
               ZStream.browse_services(pending_server, "_http._tcp", timeout: 40)
               |> Enum.to_list()

      assert System.monotonic_time(:millisecond) - t2 < 400
      assert_receive {:mock_backend, {:pending_started, :browse_services, tok, _}}, 200
      assert_receive {:mock_backend, {:backend_cancel_pending, ^tok, 1}}, 200
      assert_clean_server!(pending_server)

      # 4. Suspended server during finite setup returns [] promptly without leaking
      susp_server = start_server(browse_services_events: [{:service_added, inst1}])
      :sys.suspend(susp_server)
      t3 = System.monotonic_time(:millisecond)

      assert [] ==
               ZStream.browse_services(susp_server, "_suspended._tcp", timeout: 25)
               |> Enum.to_list()

      assert System.monotonic_time(:millisecond) - t3 < 200
      :sys.resume(susp_server)
      assert_clean_server!(susp_server)
      refute_receive {:mock_backend, {:browse_services, "_suspended._tcp", _}}, 30
    end

    defmodule SlowVia do
      def whereis_name({:latch, notify_pid}) do
        send(notify_pid, {:via_lookup_pid, self()})

        receive do
          :never_released -> :undefined
        end
      end

      def whereis_name({pid, delay_ms}) do
        Process.sleep(delay_ms)
        pid
      end
    end

    test "slow or indefinitely blocked :via server lookup exceeding stream timeout halts cleanly without opening a backend watch" do
      server = start_server()

      assert [] ==
               ZStream.browse_services({:via, SlowVia, {server, 80}}, "_via._tcp", timeout: 30)
               |> Enum.to_list()

      refute_receive {:mock_backend, {:browse_services, "_via._tcp", _}}, 30

      # Indefinitely blocked :via lookup (waiting on an unreleased latch) halts promptly at timeout
      t0 = System.monotonic_time(:millisecond)

      assert [] ==
               ZStream.browse_services({:via, SlowVia, {:latch, self()}}, "_latch._tcp",
                 timeout: 40
               )
               |> Enum.to_list()

      elapsed = System.monotonic_time(:millisecond) - t0
      assert elapsed < 200
      assert_receive {:via_lookup_pid, lookup_pid}, 100
      refute Process.alive?(lookup_pid)
      refute_receive {:mock_backend, {:browse_services, "_latch._tcp", _}}, 30
      assert_clean_server!(server)
    end

    test "killing enumerator during a blocked :via lookup terminates the lookup worker promptly" do
      test_pid = self()

      {enum_pid, enum_mon} =
        spawn_monitor(fn ->
          ZStream.browse_services({:via, SlowVia, {:latch, test_pid}}, "_kill-stream._tcp",
            timeout: 5_000
          )
          |> Enum.to_list()
        end)

      assert_receive {:via_lookup_pid, lookup_pid}, 500
      lookup_mon = Process.monitor(lookup_pid)

      Process.exit(enum_pid, :kill)
      assert_receive {:DOWN, ^enum_mon, :process, ^enum_pid, :killed}, 500
      assert_receive {:DOWN, ^lookup_mon, :process, ^lookup_pid, :killed}, 500
      refute Process.alive?(lookup_pid)
    end

    test "premature backend :timeout error before stream deadline raises %Zeroconf.Error{}" do
      premature_err = Error.new(:timeout, :daemon_busy)
      server = start_server(browse_services_error: premature_err)

      t0 = System.monotonic_time(:millisecond)

      raised =
        assert_raise Error, fn ->
          ZStream.browse_services(server, "_http._tcp", timeout: 3_000) |> Enum.to_list()
        end

      assert System.monotonic_time(:millisecond) - t0 < 500
      assert raised == premature_err
      assert_clean_server!(server)
    end
  end

  describe "scoped address resolution (scoped: true)" do
    test "default resolve_host/3 yields bare IPs deduplicated by IP even across interfaces" do
      ll6 = {0xFE80, 0, 0, 0, 0, 0, 0, 1}

      server =
        start_server(
          watch_host_events: [
            {:address_added, ll6, 2},
            {:address_added, ll6, 3},
            {:address_added, ll6, 2},
            :done
          ]
        )

      assert [^ll6] = ZStream.resolve_host(server, "multi.local", timeout: 500) |> Enum.to_list()
      assert_receive {:mock_backend, {:backend_cancel, 1, 1}}
    end

    test "resolve_host/3 with scoped: true yields {ip, interface_index}, deduplicates per scope, and respects family and timeouts" do
      ll6 = {0xFE80, 0, 0, 0, 0, 0, 0, 1}
      ip4 = {192, 168, 1, 50}

      server =
        start_server(
          watch_host_events: [
            {:address_added, ll6, 2},
            {:address_added, ll6, 2},
            {:address_added, ip4, 2},
            {:address_added, ll6, 3},
            {:address_added, ip4, 3},
            {:address_added, ll6, 3},
            :done
          ]
        )

      assert [{^ll6, 2}, {^ip4, 2}, {^ll6, 3}, {^ip4, 3}] =
               ZStream.resolve_host(server, "multi.local",
                 timeout: 500,
                 family: :any,
                 scoped: true
               )
               |> Enum.to_list()

      assert_receive {:mock_backend, {:backend_cancel, 1, 1}}

      assert [{^ll6, 2}, {^ll6, 3}] =
               ZStream.resolve_host(server, "multi.local",
                 timeout: 500,
                 family: :inet6,
                 scoped: true
               )
               |> Enum.to_list()

      assert_receive {:mock_backend, {:backend_cancel, 2, 1}}

      assert [{^ip4, 2}, {^ip4, 3}] =
               ZStream.resolve_host(server, "multi.local",
                 timeout: 500,
                 family: :inet,
                 scoped: true
               )
               |> Enum.to_list()

      assert_receive {:mock_backend, {:backend_cancel, 3, 1}}

      # :infinity stays open until consumer halts
      assert [{^ll6, 2}, {^ll6, 3}] =
               ZStream.resolve_host(server, "multi.local",
                 timeout: :infinity,
                 family: :inet6,
                 scoped: true
               )
               |> Enum.take(2)

      assert_receive {:mock_backend, {:backend_cancel, 4, 1}}

      # Drain watch_host notifications from the 4 prior enumerations
      for _ <- 1..4 do
        assert_receive {:mock_backend, {:watch_host, "multi.local", _}}
      end

      # timeout: 0 yields [] without starting a watch
      assert [] ==
               ZStream.resolve_host(server, "multi.local",
                 timeout: 0,
                 family: :inet6,
                 scoped: true
               )
               |> Enum.to_list()

      refute_receive {:mock_backend, {:watch_host, _, _}}
    end

    test "resolve_service/3 defaults to bare IPs and propagates scoped: true without leaking :scoped to backend" do
      ll6 = {0xFE80, 0, 0, 0, 0, 0, 0, 1}
      inst = %Instance{name: "Printer", type: "_ipp._tcp", domain: "local", interface_index: 0}

      server =
        start_server(
          resolve_service_result:
            {:ok,
             %Service{
               name: "Printer",
               type: "_ipp._tcp",
               domain: "local",
               host: "printer.local",
               port: 631,
               interface_index: 0
             }},
          watch_host_events: [
            {:address_added, ll6, 2},
            {:address_added, ll6, 3},
            {:address_added, ll6, 2},
            :done
          ]
        )

      assert {:ok, %Service{} = default_service} =
               ZStream.resolve_service(server, inst, timeout: 500, family: :inet6)

      assert [^ll6] = Enum.to_list(default_service.addresses)
      assert_receive {:mock_backend, {:resolve_service_meta, ^inst, rsm_default_opts}}
      refute Keyword.has_key?(rsm_default_opts, :scoped)
      assert_receive {:mock_backend, {:backend_cancel, 1, 1}}

      assert {:ok, %Service{} = scoped_service} =
               ZStream.resolve_service(server, inst, timeout: 500, family: :inet6, scoped: true)

      assert [{^ll6, 2}, {^ll6, 3}] = Enum.to_list(scoped_service.addresses)
      assert_receive {:mock_backend, {:resolve_service_meta, ^inst, rsm_scoped_opts}}
      refute Keyword.has_key?(rsm_scoped_opts, :scoped)
      assert_receive {:mock_backend, {:backend_cancel, 2, 1}}
    end

    test "rejects non-boolean :scoped on resolve_host/3 and resolve_service/3 without calling backend" do
      server = start_server()
      inst = %Instance{name: "Printer", type: "_ipp._tcp"}

      err =
        assert_raise Error, fn ->
          ZStream.resolve_host(server, "printer.local", scoped: :yes)
        end

      assert err.reason == :invalid_option
      assert err.detail == {:scoped, :yes}

      assert {:error, %Error{reason: :invalid_option, detail: {:scoped, :yes}}} =
               ZStream.resolve_service(server, inst, scoped: :yes)

      refute_receive {:mock_backend, {:watch_host, _, _}}
      refute_receive {:mock_backend, {:resolve_service_meta, _, _}}
    end
  end

  describe "browse_services :subtype filtering" do
    test "forwards :subtype alongside :domain, :interface_index, and :timeout, omits it when absent, and resolves base-type instances" do
      ip = {10, 0, 0, 55}
      inst = %Instance{name: "AdminUI", type: "_zctest._tcp", domain: "corp.", interface_index: 3}

      server =
        start_server(
          browse_services_events: [{:service_added, inst}],
          watch_host_events: [{:address_added, ip, 3}, :done]
        )

      stream =
        ZStream.browse_services(server, "_zctest._tcp",
          subtype: "_admin",
          domain: "corp.",
          interface_index: 3,
          timeout: 500
        )

      refute_receive {:mock_backend, {:browse_services, _, _}}

      assert [{:service_added, ^inst}] = Enum.take(stream, 1)
      assert_receive {:mock_backend, {:browse_services, "_zctest._tcp", sub_opts}}
      assert sub_opts[:subtype] == "_admin"
      assert sub_opts[:domain] == "corp."
      assert sub_opts[:interface_index] == 3
      assert is_integer(sub_opts[:deadline])
      assert_receive {:mock_backend, {:backend_cancel, 1, 1}}

      # Returned %Instance{type: base_type} resolves directly
      assert {:ok, %Service{name: "AdminUI", type: "_zctest._tcp"} = service} =
               ZStream.resolve_service(server, inst, timeout: 500)

      assert [^ip] = Enum.to_list(service.addresses)
      assert_receive {:mock_backend, {:backend_cancel, 2, 1}}

      # Omitting :subtype omits the key from backend opts
      assert [{:service_added, ^inst}] =
               ZStream.browse_services(server, "_zctest._tcp", timeout: 500) |> Enum.take(1)

      assert_receive {:mock_backend, {:browse_services, "_zctest._tcp", plain_opts}}
      refute Keyword.has_key?(plain_opts, :subtype)
      assert_receive {:mock_backend, {:backend_cancel, 3, 1}}
    end

    test "validates :subtype and embedded native subtype syntax in type eagerly without calling backend" do
      server = start_server()

      for bad_subtype <- [
            nil,
            "",
            123,
            "admin",
            "_",
            "_a",
            "_admin\\",
            <<"_a", 255>>,
            "_a\u00A0b",
            "_admin._sub._zctest._tcp",
            ",_admin",
            "_a._b"
          ] do
        err =
          assert_raise Error, fn ->
            ZStream.browse_services(server, "_zctest._tcp", subtype: bad_subtype)
          end

        assert err.reason == :invalid_option
        assert err.detail == {:subtype, bad_subtype}
      end

      dup_err =
        assert_raise Error, fn ->
          ZStream.browse_services(server, "_zctest._tcp",
            subtype: "_admin",
            subtype: "_printer"
          )
        end

      assert dup_err.reason == :invalid_option
      assert dup_err.detail == {:duplicate_option, :subtype}

      for bad_type <- [
            "_admin._http._tcp",
            "_sub._http._tcp",
            "_admin._http._tcp.",
            "_admin._http._udp",
            "_admin._sub._zctest._tcp",
            "_admin._SUB._http._tcp.",
            ~S(_admin.\095sub._http._tcp),
            "_zctest._tcp,_admin",
            <<"_http._tc", 255>>,
            "_http._tc\u00A0p"
          ] do
        err =
          assert_raise Error, fn ->
            ZStream.browse_services(server, bad_type)
          end

        assert err.reason == :invalid_option
        assert err.detail == {:type, bad_type}
      end

      for type <- ["_dns-sd._udp", "_DnS-Sd._UDP."],
          subtype <- ["_services", "_SeRvIcEs"] do
        err =
          assert_raise Error, fn ->
            ZStream.browse_services(server, type, subtype: subtype)
          end

        assert err.reason == :invalid_option
        assert err.detail == {:subtype, subtype}
      end

      refute_receive {:mock_backend, {:browse_services, _, _}}

      # Legitimate base service types whose first label is _sub and _services on ordinary types are accepted
      for {service_type, opts} <- [
            {"_sub._tcp", [timeout: 20]},
            {"_SuB._udp.", [timeout: 20]},
            {"_http._tcp", [subtype: "_services", timeout: 20]}
          ] do
        assert [] == ZStream.browse_services(server, service_type, opts) |> Enum.to_list()
        assert_receive {:mock_backend, {:browse_services, ^service_type, _}}
      end
    end
  end
end
