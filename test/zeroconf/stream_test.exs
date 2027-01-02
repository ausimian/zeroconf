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
      refute_receive {:zeroconf, _, _}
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
      refute_receive {:zeroconf, _, _}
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
      refute_receive {:zeroconf, _, _}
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
        _ = ZStream.resolve_host(server, "race.local", timeout: 0) |> Enum.to_list()
        _ = ZStream.query_record(server, "race.local", :txt, timeout: 0) |> Enum.to_list()
      end

      state = :sys.get_state(server)
      assert state.registry.refs == %{}
      assert state.registry.monitors == %{}
      assert state.pending == %{}
      assert state.pending_monitors == %{}
      assert state.provisional_handoffs == %{}
      assert state.provisional_monitors == %{}
      assert MapSet.size(state.backend_state.active) == 0
      refute_receive {:zeroconf, _, _}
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
      refute_receive {:zeroconf, _, _}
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
end
