defmodule Zeroconf.ServerTest do
  use ExUnit.Case, async: true

  alias Zeroconf.{Error, Instance, Record, Server, Service}
  alias Zeroconf.Test.{MinimalBackend, MockBackend}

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

  describe "lifecycle" do
    test "validates backend and backend_opts on init" do
      Process.flag(:trap_exit, true)

      assert {:error, %Error{reason: :invalid_option, detail: {:backend, nil}}} =
               Server.start_link([])

      assert {:error, %Error{reason: :invalid_option, detail: {:backend_opts, :bad}}} =
               Server.start_link(backend: MockBackend, backend_opts: :bad)

      assert {:error, %Error{reason: :invalid_option, detail: {:opts, _}}} =
               Server.start_link([{:backend, MockBackend} | :improper])

      assert {:error, %Error{reason: :invalid_option, detail: {:opts, [:bad]}}} =
               Server.start_link([:bad])

      assert {:error, %Error{reason: :invalid_option, detail: {:backend_opts, _}}} =
               Server.start_link(backend: MockBackend, backend_opts: [{:notify, self()} | :bad])
    end

    test "propagates backend init errors" do
      Process.flag(:trap_exit, true)
      err = Error.new(:disconnected, :no_daemon)

      assert {:error, ^err} =
               Server.start_link(backend: MockBackend, backend_opts: [init_error: err])
    end

    test "invokes backend.terminate/2 on GenServer.stop/1" do
      server = start_server()
      assert :ok = GenServer.stop(server, :normal)
      assert_receive {:mock_backend, {:backend_terminate, :normal}}
    end

    test "flushes final events and stops server when backend.handle_info/2 returns {:stop, ...}" do
      Process.flag(:trap_exit, true)
      server = start_server()
      mon = Process.monitor(server)

      assert {:ok, ref} = Server.browse_services(server, "_http._tcp")
      assert_receive {:mock_backend, {:handle_allocated, :browse_services, b_id}}

      disconnect_err = Error.new(:disconnected, :eof)

      send(
        server,
        {:mock_stop, {:shutdown, disconnect_err}, [{:event, b_id, {:error, disconnect_err}}]}
      )

      assert_receive {^ref, {:error, ^disconnect_err}}
      assert_receive {:mock_backend, {:backend_terminate, {:shutdown, ^disconnect_err}}}
      assert_receive {:DOWN, ^mon, :process, ^server, {:shutdown, ^disconnect_err}}
    end
  end

  describe "publishing operations" do
    test "registers service with defaults, updates TXT, and cancels idempotently" do
      server = start_server()

      assert {:ok, ref, %Service{name: "My App", type: "_http._tcp", port: 4000, domain: "local"}} =
               Server.register_service(server,
                 name: "My App",
                 type: "_http._tcp",
                 port: 4000,
                 txt: [{"version", "1"}, "tls"]
               )

      assert is_reference(ref)
      assert_receive {:mock_backend, {:register_service, backend_opts}}
      assert backend_opts[:subtypes] == []
      assert backend_opts[:auto_rename] == false
      assert backend_opts[:interface_index] == 0
      refute Keyword.has_key?(backend_opts, :owner)

      assert :ok = Server.update_service_txt(server, ref, [{"version", "2"}, "tls"])
      assert_receive {:mock_backend, {:update_service_txt, 1, [{"version", "2"}, "tls"]}}

      assert :ok = Server.cancel(server, ref)
      assert_receive {:mock_backend, {:backend_cancel, 1, 1}}

      # Second cancel is idempotent and does not invoke backend.cancel/2 again
      assert {:error, :not_found} = Server.cancel(server, ref)
      refute_receive {:mock_backend, {:backend_cancel, 1, _}}

      # Updating a cancelled service returns :not_found
      assert {:error, :not_found} = Server.update_service_txt(server, ref, ["v3"])
    end

    test "enforces collision by default and supports auto_rename: true" do
      server = start_server(collide_names: ["Taken"])

      assert {:error, :collision} =
               Server.register_service(server, name: "Taken", type: "_http._tcp", port: 80)

      state = :sys.get_state(server)
      assert map_size(state.registry.refs) == 0
      assert map_size(state.registry.monitors) == 0

      assert {:ok, ref, %Service{name: "Taken (2)"}} =
               Server.register_service(server,
                 name: "Taken",
                 type: "_http._tcp",
                 port: 80,
                 auto_rename: true
               )

      assert :ok = Server.cancel(server, ref)
    end

    test "routes post-establishment {:service_renamed, %Service{}} events while keeping original ref active" do
      server = start_server()

      assert {:ok, ref, %Service{name: "R", type: "_http._tcp", port: 4000}} =
               Server.register_service(server,
                 name: "R",
                 type: "_http._tcp",
                 port: 4000,
                 txt: [{"v", "1"}],
                 auto_rename: true
               )

      assert_receive {:mock_backend, {:register_service, backend_opts}}
      assert backend_opts[:auto_rename] == true

      renamed_2 = %Service{
        name: "R #2",
        type: "_http._tcp",
        domain: "local",
        port: 4000,
        txt: [{"v", "1"}]
      }

      send(server, {:mock_event, 1, {:service_renamed, renamed_2}})
      assert_receive {^ref, {:service_renamed, ^renamed_2}}

      # Original ref stays registered and monitored; TXT updates and further renames still work
      state_after_first = :sys.get_state(server)
      assert Map.has_key?(state_after_first.registry.refs, ref)
      assert map_size(state_after_first.registry.monitors) == 1

      assert :ok = Server.update_service_txt(server, ref, [{"v", "2"}])
      assert_receive {:mock_backend, {:update_service_txt, 1, [{"v", "2"}]}}

      renamed_3 = %{renamed_2 | name: "R #3", txt: [{"v", "2"}]}
      send(server, {:mock_event, 1, {:service_renamed, renamed_3}})
      assert_receive {^ref, {:service_renamed, ^renamed_3}}

      # Cancel on original ref succeeds once and drops any late renames afterwards
      assert :ok = Server.cancel(server, ref)
      assert_receive {:mock_backend, {:backend_cancel, 1, 1}}
      assert {:error, :not_found} = Server.cancel(server, ref)
      assert {:error, :not_found} = Server.update_service_txt(server, ref, [{"v", "3"}])

      send(server, {:mock_event, 1, {:service_renamed, %{renamed_3 | name: "R #4"}}})
      _ = :sys.get_state(server)
      refute_receive {^ref, _}

      final_state = :sys.get_state(server)
      assert final_state.registry.refs == %{}
      assert final_state.registry.monitors == %{}
    end

    test "allows a later terminal error after a late {:service_renamed, %Service{}} event" do
      server = start_server()

      assert {:ok, ref, %Service{name: "R"}} =
               Server.register_service(server,
                 name: "R",
                 type: "_http._tcp",
                 port: 4000,
                 auto_rename: true
               )

      assert_receive {:mock_backend, {:register_service, _}}

      renamed = %Service{name: "R #2", type: "_http._tcp", domain: "local", port: 4000}
      fatal_err = Error.new(:daemon_error, :group_failed)

      send(server, {:mock_event, 1, {:service_renamed, renamed}})
      assert_receive {^ref, {:service_renamed, ^renamed}}

      send(server, {:mock_terminal_event, 1, {:error, fatal_err}})
      assert_receive {^ref, {:error, ^fatal_err}}

      assert {:error, :not_found} = Server.update_service_txt(server, ref, [{"v", "2"}])
      assert {:error, :not_found} = Server.cancel(server, ref)
      refute_receive {:mock_backend, {:backend_cancel, 1, _}}

      state = :sys.get_state(server)
      assert state.registry.refs == %{}
      assert state.registry.monitors == %{}
    end

    test "routes post-establishment {:service_renamed, %Service{}} to distinct owner including provisional handoff replay" do
      test_pid = self()

      # 1. Sync registration with provisional handoff: rename arrives before :ack_handoff and replays on ack
      renamed_sync = %Service{name: "R #2", type: "_http._tcp", domain: "local", port: 4000}
      sync_server = start_server(register_service_events: [{:service_renamed, renamed_sync}])

      {owner1, owner1_mon} =
        spawn_monitor(fn ->
          loop = fn loop ->
            receive do
              {ref, event} when is_reference(ref) ->
                send(test_pid, {:owner1_event, ref, event})
                loop.(loop)

              :stop ->
                :ok
            end
          end

          loop.(loop)
        end)

      token1 = make_ref()
      deadline1 = {:monotonic, System.monotonic_time(:millisecond) + 5_000, false}

      assert {:zeroconf_handoff, ^token1, {:ok, ref1, %Service{name: "R"}}} =
               GenServer.call(
                 sync_server,
                 {:with_deadline_token, deadline1, token1,
                  {:register_service,
                   [
                     name: "R",
                     type: "_http._tcp",
                     port: 4000,
                     auto_rename: true,
                     owner: owner1
                   ]}},
                 :infinity
               )

      assert_receive {:mock_backend, {:register_service, _}}

      # Rename was processed while provisional -> buffered, not delivered before ack
      pre_ack = :sys.get_state(sync_server)
      assert map_size(pre_ack.provisional_handoffs) == 1
      refute_receive {:owner1_event, _, _}, 30

      # Acking handoff replays the buffered rename to owner1 and keeps ref1 active
      GenServer.cast(sync_server, {:ack_handoff, token1})
      assert_receive {:owner1_event, ^ref1, {:service_renamed, ^renamed_sync}}, 300

      assert :ok = Server.update_service_txt(sync_server, ref1, [{"v", "2"}])
      assert_receive {:mock_backend, {:update_service_txt, 1, [{"v", "2"}]}}

      renamed_sync_3 = %{renamed_sync | name: "R #3"}
      send(sync_server, {:mock_event, 1, {:service_renamed, renamed_sync_3}})
      assert_receive {:owner1_event, ^ref1, {:service_renamed, ^renamed_sync_3}}, 300

      # Exiting owner1 cancels the still-active handle automatically
      send(owner1, :stop)
      assert_receive {:DOWN, ^owner1_mon, :process, ^owner1, :normal}
      assert_receive {:mock_backend, {:backend_cancel, 1, 1}}

      sync_end = :sys.get_state(sync_server)
      assert sync_end.registry.refs == %{}
      assert sync_end.registry.monitors == %{}
      assert sync_end.provisional_handoffs == %{}

      # 2. Async pending registration with caller != owner: rename right after
      # registration in the same batch replays cleanly on handoff ack.
      async_server = start_server(pending_ops: [:register_service])
      svc_initial = %Service{name: "R", type: "_http._tcp", domain: "local", port: 4000}
      svc_renamed = %{svc_initial | name: "R #2"}

      {owner2, owner2_mon} =
        spawn_monitor(fn ->
          loop = fn loop ->
            receive do
              {ref, event} when is_reference(ref) ->
                send(test_pid, {:owner2_event, ref, event})
                loop.(loop)

              :stop ->
                :ok
            end
          end

          loop.(loop)
        end)

      reg_task =
        Task.async(fn ->
          Server.register_service(async_server,
            name: "R",
            type: "_http._tcp",
            port: 4000,
            auto_rename: true,
            owner: owner2
          )
        end)

      assert_receive {:mock_backend, {:pending_started, :register_service, tok, _}}

      send(
        async_server,
        {:mock_events,
         [
           {:pending_reply, tok, {:service_registered, "/svc/r", svc_initial}},
           {:event, "/svc/r", {:service_renamed, svc_renamed}}
         ]}
      )

      assert {:ok, ref2, ^svc_initial} = Task.await(reg_task, 1_000)
      assert_receive {:owner2_event, ^ref2, {:service_renamed, ^svc_renamed}}, 300

      assert :ok = Server.cancel(async_server, ref2)
      assert_receive {:mock_backend, {:backend_cancel, "/svc/r", 1}}

      send(owner2, :stop)
      assert_receive {:DOWN, ^owner2_mon, :process, ^owner2, :normal}

      async_end = :sys.get_state(async_server)
      assert async_end.registry.refs == %{}
      assert async_end.registry.monitors == %{}
      assert async_end.provisional_handoffs == %{}
    end

    test "retires handle and releases monitor on post-establishment terminal collision with auto_rename: false" do
      server = start_server()

      assert {:ok, ref, %Service{name: "Strict"}} =
               Server.register_service(server,
                 name: "Strict",
                 type: "_http._tcp",
                 port: 4000,
                 auto_rename: false
               )

      assert_receive {:mock_backend, {:register_service, backend_opts}}
      assert backend_opts[:auto_rename] == false

      collision_err = Error.new(:collision, :late_conflict)
      send(server, {:mock_terminal_event, 1, {:error, collision_err}})
      assert_receive {^ref, {:error, ^collision_err}}

      state = :sys.get_state(server)
      assert state.registry.refs == %{}
      assert state.registry.backend_refs == %{}
      assert state.registry.owners == %{}
      assert state.registry.monitors == %{}
      assert state.backend_state.cancelled == []

      # Subsequent operations see :not_found and backend.cancel/2 is never called
      assert {:error, :not_found} = Server.cancel(server, ref)
      assert {:error, :not_found} = Server.update_service_txt(server, ref, [{"v", "2"}])
      refute_receive {:mock_backend, {:backend_cancel, 1, _}}

      # Duplicate/subsequent events for the retired handle are dropped
      send(server, {:mock_terminal_event, 1, {:error, collision_err}})
      send(server, {:mock_event, 1, {:service_renamed, %Service{name: "X", type: "_http._tcp"}}})
      _ = :sys.get_state(server)
      refute_receive {^ref, _}
    end

    test "validates service options and TXT records before calling backend" do
      server = start_server()

      assert {:error, %Error{reason: :invalid_option, detail: {:name, ""}}} =
               Server.register_service(server, name: "", type: "_http._tcp", port: 80)

      assert {:error, %Error{reason: :invalid_option, detail: {:port, 70_000}}} =
               Server.register_service(server, name: "App", type: "_http._tcp", port: 70_000)

      assert {:error, %Error{reason: :invalid_txt}} =
               Server.register_service(server,
                 name: "App",
                 type: "_http._tcp",
                 port: 80,
                 txt: [{"bad=key", "v"}]
               )

      assert {:error, %Error{reason: :invalid_option, detail: {:owner, :not_a_pid}}} =
               Server.register_service(server,
                 name: "App",
                 type: "_http._tcp",
                 port: 80,
                 owner: :not_a_pid
               )

      refute_receive {:mock_backend, {:register_service, _}}
    end

    test "rejects aggregate oversized TXT records before hitting backend" do
      server = start_server()
      max_entry = {"k", :binary.copy(<<?x>>, 253)}
      exact_limit = List.duplicate(max_entry, 255) ++ [{"k", :binary.copy(<<?x>>, 252)}]
      over_by_one = List.duplicate(max_entry, 256)

      assert {:error, %Error{reason: :invalid_txt, detail: :txt_too_long}} =
               Server.register_service(server,
                 name: "App",
                 type: "_http._tcp",
                 port: 80,
                 txt: over_by_one
               )

      refute_receive {:mock_backend, {:register_service, _}}

      assert {:ok, ref, _service} =
               Server.register_service(server,
                 name: "App",
                 type: "_http._tcp",
                 port: 80,
                 txt: exact_limit
               )

      assert_receive {:mock_backend, {:register_service, _}}

      assert {:error, %Error{reason: :invalid_txt, detail: :txt_too_long}} =
               Server.update_service_txt(server, ref, over_by_one)

      refute_receive {:mock_backend, {:update_service_txt, _, _}}

      assert :ok = Server.update_service_txt(server, ref, exact_limit)
      assert_receive {:mock_backend, {:update_service_txt, _, ^exact_limit}}

      assert :ok = Server.cancel(server, ref)
    end

    test "rejects improper and non-keyword opts without crashing the server" do
      server = start_server()

      assert {:ok, active_ref} = Server.browse_services(server, "_http._tcp")

      improper = [{:name, "App"}, {:type, "_http._tcp"}, {:port, 80} | :tail]

      assert {:error, %Error{reason: :invalid_option, detail: {:opts, ^improper}}} =
               Server.register_service(server, improper)

      assert {:error, %Error{reason: :invalid_option, detail: {:opts, _}}} =
               Server.register_service(server, [
                 :auto_rename,
                 name: "App",
                 type: "_http._tcp",
                 port: 80
               ])

      assert {:error, %Error{reason: :invalid_option, detail: {:opts, _}}} =
               Server.browse_services(server, "_http._tcp", [{:domain, "local"} | :tail])

      assert {:error, %Error{reason: :invalid_option, detail: {:opts, _}}} =
               Server.resolve_address(server, {192, 168, 1, 1}, [{:timeout, 100} | :tail])

      # Server remains alive and existing handles are unaffected
      assert Process.alive?(server)
      assert :ok = Server.cancel(server, active_ref)
    end

    test "validates %Zeroconf.Instance{} fields before calling backend.resolve_service_meta/3" do
      server = start_server()

      assert {:error, %Error{reason: :invalid_option, detail: {:name, ""}}} =
               Server.resolve_service_meta(server, %Instance{name: "", type: "_http._tcp"})

      assert {:error, %Error{reason: :invalid_option, detail: {:type, ""}}} =
               Server.resolve_service_meta(server, %Instance{name: "Web", type: ""})

      assert {:error, %Error{reason: :invalid_option, detail: {:domain, :bad}}} =
               Server.resolve_service_meta(server, %Instance{
                 name: "Web",
                 type: "_http._tcp",
                 domain: :bad
               })

      assert {:error, %Error{reason: :invalid_option, detail: {:interface_index, -1}}} =
               Server.resolve_service_meta(server, %Instance{
                 name: "Web",
                 type: "_http._tcp",
                 interface_index: -1
               })

      assert {:error, %Error{reason: :invalid_option, detail: {:timeout, 5_000_000_000}}} =
               Server.resolve_service_meta(
                 server,
                 %Instance{name: "Web", type: "_http._tcp"},
                 timeout: 5_000_000_000
               )

      assert {:error, %Error{reason: :invalid_option, detail: {:timeout, 5_000_000_000}}} =
               Server.resolve_address(server, {192, 168, 1, 1}, timeout: 5_000_000_000)

      assert {:error, %Error{reason: :invalid_option, detail: {:timeout, 5_000_000_000}}} =
               Server.register_service(
                 server,
                 [name: "Web", type: "_http._tcp", port: 80],
                 5_000_000_000
               )

      refute_receive {:mock_backend, {:resolve_service_meta, _, _}}
      refute_receive {:mock_backend, {:resolve_address, _, _}}
      refute_receive {:mock_backend, {:register_service, _}}
    end

    test "rejects oversized timeout and invalid opts immediately even while server is suspended" do
      server = start_server()
      inst = %Instance{name: "Web", type: "_http._tcp"}
      :sys.suspend(server)

      t0 = System.monotonic_time(:millisecond)

      assert {:error, %Error{reason: :invalid_option, detail: {:timeout, 5_000_000_000}}} =
               Server.resolve_service_meta(server, inst, timeout: 5_000_000_000)

      assert {:error, %Error{reason: :invalid_option, detail: {:timeout, 5_000_000_000}}} =
               Server.resolve_address(server, {192, 168, 1, 1}, timeout: 5_000_000_000)

      assert {:error, %Error{reason: :invalid_option, detail: {:opts, _}}} =
               Server.resolve_service_meta(server, inst, [{:timeout, 100} | :tail])

      assert {:error, %Error{reason: :invalid_option, detail: {:opts, _}}} =
               Server.resolve_address(server, {192, 168, 1, 1}, [{:timeout, 100} | :tail])

      assert System.monotonic_time(:millisecond) - t0 < 200

      :sys.resume(server)
      _ = :sys.get_state(server)
      refute_receive {:mock_backend, {:resolve_service_meta, _, _}}
      refute_receive {:mock_backend, {:resolve_address, _, _}}
    end

    test "registers and validates aliases and raw records" do
      server = start_server(collide_hosts: ["taken.local"], collide_records: ["taken.local"])

      assert {:error, %Error{reason: :invalid_rdata}} =
               Server.register_alias(server, "bad.local", {999, 0, 0, 1})

      assert {:error, :collision} =
               Server.register_alias(server, "taken.local", {192, 168, 1, 50})

      assert {:ok, alias_ref} =
               Server.register_alias(server, "myalias.local", {192, 168, 1, 50},
                 interface_index: 4,
                 ttl: 60,
                 shared: true
               )

      assert_receive {:mock_backend,
                      {:register_alias, "myalias.local", {192, 168, 1, 50}, alias_opts}}

      assert alias_opts[:interface_index] == 4
      assert alias_opts[:ttl] == 60
      assert alias_opts[:shared] == true
      assert is_integer(alias_opts[:deadline])

      rec = %Record{name: "myalias.local", type: :txt, rdata: <<3, "a=1">>, ttl: 120}
      assert {:ok, rec_ref} = Server.register_record(server, rec, shared: false)
      assert_receive {:mock_backend, {:register_record, ^rec, record_opts}}
      assert record_opts[:shared] == false
      assert is_integer(record_opts[:deadline])

      assert :ok = Server.update_record(server, rec_ref, <<3, "a=2">>, ttl: 300)
      assert_receive {:mock_backend, {:update_record, 2, <<3, "a=2">>, update_opts}}
      assert update_opts[:ttl] == 300
      assert is_integer(update_opts[:deadline])

      assert :ok = Server.cancel(server, alias_ref)
      assert :ok = Server.cancel(server, rec_ref)
      assert {:error, :not_found} = Server.update_record(server, rec_ref, <<0>>)
    end
  end

  describe "browsing, watching, and message routing" do
    test "routes backend events to the handle owner and drops events after cancel" do
      server = start_server()

      assert {:ok, ref} = Server.browse_services(server, "_http._tcp", domain: "local")
      assert_receive {:mock_backend, {:handle_allocated, :browse_services, b_id}}

      inst = %Instance{name: "Web", type: "_http._tcp", domain: "local", interface_index: 2}
      send(server, {:mock_event, b_id, {:service_added, inst}})
      assert_receive {^ref, {:service_added, ^inst}}

      send(server, {:mock_events, [{:event, b_id, :all_for_now}, {:event, b_id, :done}]})
      send(server, {:mock_event, b_id, {:service_removed, inst}})
      assert_receive {^ref, {:service_removed, ^inst}}
      refute_receive {^ref, :all_for_now}, 20
      refute_receive {^ref, :done}, 20

      assert :ok = Server.cancel(server, ref)
      assert_receive {:mock_backend, {:backend_cancel, ^b_id, 1}}

      # Late backend event for cancelled handle is silently dropped
      send(server, {:mock_event, b_id, {:service_removed, inst}})
      _ = :sys.get_state(server)
      refute_receive {^ref, _}
    end

    test "supports browse_service_types, browse_domains, watch_record, and watch_host" do
      server = start_server()

      assert {:ok, r1} = Server.browse_service_types(server)
      assert_receive {:mock_backend, {:handle_allocated, :browse_service_types, id1}}
      send(server, {:mock_event, id1, {:service_type_added, "_http._tcp", "local", 0}})
      assert_receive {^r1, {:service_type_added, "_http._tcp", "local", 0}}

      assert {:ok, r2} = Server.browse_domains(server, type: :register)
      assert_receive {:mock_backend, {:handle_allocated, :browse_domains, id2}}
      send(server, {:mock_event, id2, {:domain_added, "local", 0}})
      assert_receive {^r2, {:domain_added, "local", 0}}

      assert {:ok, r3} = Server.watch_record(server, "myalias.local", :txt)
      assert_receive {:mock_backend, {:handle_allocated, :watch_record, id3, _, _, _}}
      rec = %Record{name: "myalias.local", type: :txt, rdata: <<3, "k=v">>}
      send(server, {:mock_event, id3, {:record_added, rec}})
      assert_receive {^r3, {:record_added, ^rec}}

      assert {:ok, r4} = Server.watch_host(server, "myalias.local", family: :inet)
      assert_receive {:mock_backend, {:handle_allocated, :watch_host, id4, _, _}}
      send(server, {:mock_event, id4, {:address_added, {192, 168, 1, 50}, 4}})
      assert_receive {^r4, {:address_added, {192, 168, 1, 50}, 4}}

      for ref <- [r1, r2, r3, r4], do: assert(:ok = Server.cancel(server, ref))
    end

    test "interleaves two concurrent subscriptions in one process and cancels independently" do
      server = start_server()

      assert {:ok, ref1} = Server.browse_services(server, "_http._tcp")
      assert_receive {:mock_backend, {:handle_allocated, :browse_services, id1}}

      assert {:ok, ref2} = Server.browse_services(server, "_ssh._tcp")
      assert_receive {:mock_backend, {:handle_allocated, :browse_services, id2}}

      refute ref1 == ref2

      inst1_a = %Instance{name: "Web A", type: "_http._tcp", domain: "local", interface_index: 1}
      inst2_a = %Instance{name: "SSH A", type: "_ssh._tcp", domain: "local", interface_index: 1}
      inst1_b = %Instance{name: "Web B", type: "_http._tcp", domain: "local", interface_index: 1}
      inst2_b = %Instance{name: "SSH B", type: "_ssh._tcp", domain: "local", interface_index: 1}

      send(
        server,
        {:mock_events,
         [
           {:event, id1, {:service_added, inst1_a}},
           {:event, id2, {:service_added, inst2_a}},
           {:event, id1, {:service_added, inst1_b}}
         ]}
      )

      assert_receive {^ref1, {:service_added, ^inst1_a}}
      assert_receive {^ref2, {:service_added, ^inst2_a}}
      assert_receive {^ref1, {:service_added, ^inst1_b}}
      assert_no_event_messages_in_mailbox()

      # Cancelling ref1 drops future events for id1 while ref2 stays active.
      assert :ok = Server.cancel(server, ref1)
      assert_receive {:mock_backend, {:backend_cancel, ^id1, 1}}

      send(
        server,
        {:mock_events,
         [
           {:event, id1, {:service_removed, inst1_a}},
           {:event, id2, {:service_added, inst2_b}}
         ]}
      )

      assert_receive {^ref2, {:service_added, ^inst2_b}}
      _ = :sys.get_state(server)
      refute_receive {^ref1, _}
      assert_no_event_messages_in_mailbox()

      assert :ok = Server.cancel(server, ref2)
      assert_receive {:mock_backend, {:backend_cancel, ^id2, 1}}
      assert_no_event_messages_in_mailbox()
    end

    defp assert_no_event_messages_in_mailbox do
      {:messages, msgs} = Process.info(self(), :messages)
      legacy_tag = :zeroconf

      refute Enum.any?(msgs, fn
               {r, _} when is_reference(r) -> true
               {^legacy_tag, _, _} -> true
               _ -> false
             end)
    end
  end

  describe "ownership monitors and teardown" do
    test "shares one monitor per owner and tears down all handles on owner crash" do
      server = start_server()

      owner1 = spawn(fn -> Process.sleep(:infinity) end)
      owner2 = spawn(fn -> Process.sleep(:infinity) end)

      assert {:ok, r1, _} =
               Server.register_service(server,
                 name: "Svc1",
                 type: "_http._tcp",
                 port: 4001,
                 owner: owner1
               )

      assert {:ok, r2} = Server.browse_services(server, "_http._tcp", owner: owner1)
      assert {:ok, r3} = Server.browse_services(server, "_ssh._tcp", owner: owner2)

      state = :sys.get_state(server)
      assert map_size(state.registry.refs) == 3
      assert map_size(state.registry.monitors) == 2

      # Kill owner1: both r1 and r2 are cancelled once; r3 survives
      Process.exit(owner1, :kill)
      assert_receive {:mock_backend, {:backend_cancel, 1, 1}}
      assert_receive {:mock_backend, {:backend_cancel, 2, 1}}
      refute_receive {:mock_backend, {:backend_cancel, 3, _}}

      # Cancelling already-torn-down refs returns :not_found without double-cancelling
      assert {:error, :not_found} = Server.cancel(server, r1)
      assert {:error, :not_found} = Server.cancel(server, r2)
      refute_receive {:mock_backend, {:backend_cancel, 1, _}}
      refute_receive {:mock_backend, {:backend_cancel, 2, _}}

      state_after = :sys.get_state(server)
      assert map_size(state_after.registry.refs) == 1
      assert map_size(state_after.registry.monitors) == 1

      # Cleanup owner2
      assert :ok = Server.cancel(server, r3)
      assert_receive {:mock_backend, {:backend_cancel, 3, 1}}
      Process.exit(owner2, :kill)

      final_state = :sys.get_state(server)
      assert map_size(final_state.registry.refs) == 0
      assert map_size(final_state.registry.monitors) == 0
    end

    test "cancelling an already-dead owner's handle cleans up without double-cancel" do
      server = start_server()
      {dead_owner, ref} = spawn_monitor(fn -> :ok end)
      assert_receive {:DOWN, ^ref, :process, ^dead_owner, :normal}

      assert {:ok, handle_ref} = Server.browse_services(server, "_http._tcp", owner: dead_owner)
      assert_receive {:mock_backend, {:backend_cancel, 1, 1}}
      assert {:error, :not_found} = Server.cancel(server, handle_ref)
      refute_receive {:mock_backend, {:backend_cancel, 1, 2}}
    end

    test "demonitors freshly created monitor if backend returns duplicate handle" do
      server = start_server(duplicate_handle: true)

      owner1 = spawn(fn -> Process.sleep(:infinity) end)
      owner2 = spawn(fn -> Process.sleep(:infinity) end)

      assert {:ok, r1, _} =
               Server.register_service(server,
                 name: "First",
                 type: "_http._tcp",
                 port: 4001,
                 owner: owner1
               )

      assert {:error, %Error{reason: :invalid_state, detail: :duplicate_backend_ref}} =
               Server.register_service(server,
                 name: "Second",
                 type: "_http._tcp",
                 port: 4002,
                 owner: owner2
               )

      state = :sys.get_state(server)
      assert map_size(state.registry.refs) == 1
      assert map_size(state.registry.monitors) == 1

      assert :ok = Server.cancel(server, r1)
      Process.exit(owner1, :kill)
      Process.exit(owner2, :kill)
    end

    test "forwards non-owner :DOWN messages to backend.handle_info/2" do
      server = start_server()
      down = {:DOWN, make_ref(), :process, self(), :normal}
      send(server, down)
      assert_receive {:mock_backend, {:backend_down_forwarded, ^down}}
    end
  end

  describe "optional reconfirm_record/2" do
    test "dispatches reconfirm_record/2 when implemented by backend" do
      server = start_server()
      rec = %Record{name: "host.local", type: :a, rdata: <<192, 168, 1, 1>>}
      assert :ok = Server.reconfirm_record(server, rec)
      assert_receive {:mock_backend, {:reconfirm_record, ^rec}}
    end

    test "returns {:error, %Error{reason: :unsupported}} when backend omits reconfirm_record/2" do
      {:ok, server} = Server.start_link(backend: MinimalBackend)
      rec = %Record{name: "host.local", type: :a, rdata: <<192, 168, 1, 1>>}

      state_before = :sys.get_state(server)
      assert {:error, %Error{reason: :unsupported}} = Server.reconfirm_record(server, rec)
      assert :sys.get_state(server) == state_before
    end
  end

  describe "asynchronous pending backend calls" do
    test "keeps browse, event routing, and cancel responsive during a stalled infinite lookup" do
      server = start_server(pending_ops: [:resolve_address])

      lookup_task =
        Task.async(fn ->
          Server.resolve_address(server, {192, 168, 1, 50}, timeout: :infinity)
        end)

      assert_receive {:mock_backend, {:pending_started, :resolve_address, token, _}}

      # Another owner can browse, receive events, and cancel while lookup is stalled.
      assert {:ok, browse_ref} = Server.browse_services(server, "_http._tcp")
      assert_receive {:mock_backend, {:handle_allocated, :browse_services, browse_id}}

      inst = %Instance{name: "Web", type: "_http._tcp", domain: "local", interface_index: 1}
      send(server, {:mock_event, browse_id, {:service_added, inst}})
      assert_receive {^browse_ref, {:service_added, ^inst}}

      assert :ok = Server.cancel(server, browse_ref)
      assert_receive {:mock_backend, {:backend_cancel, ^browse_id, 1}}

      # Complete the pending lookup asynchronously.
      send(server, {:mock_pending_reply, token, {:value, "printer.local"}})
      assert {:ok, "printer.local"} = Task.await(lookup_task, 1_000)

      # Late duplicate reply is harmless.
      send(server, {:mock_pending_reply, token, {:value, "late.local"}})
      state = :sys.get_state(server)
      assert state.pending == %{}
      assert state.pending_monitors == %{}
      assert state.pending_order == []
      refute_receive {:mock_backend, {:backend_cancel, "late.local", _}}
    end

    test "multiple concurrent pending lookups complete out of order independently" do
      server = start_server(pending_ops: [:resolve_address, :resolve_service_meta])

      t1 = Task.async(fn -> Server.resolve_address(server, {10, 0, 0, 1}, timeout: 2_000) end)
      assert_receive {:mock_backend, {:pending_started, :resolve_address, tok1, _}}

      inst = %Instance{name: "App", type: "_http._tcp", domain: "local", interface_index: 0}
      t2 = Task.async(fn -> Server.resolve_service_meta(server, inst, timeout: 2_000) end)
      assert_receive {:mock_backend, {:pending_started, :resolve_service_meta, tok2, _}}

      svc = %Service{name: "App", type: "_http._tcp", host: "app.local", port: 8080}

      # Complete second request before first.
      send(server, {:mock_pending_reply, tok2, {:value, svc}})
      assert {:ok, ^svc} = Task.await(t2, 1_000)

      send(server, {:mock_pending_reply, tok1, {:value, "one.local"}})
      assert {:ok, "one.local"} = Task.await(t1, 1_000)

      state = :sys.get_state(server)
      assert state.pending == %{}
      assert state.pending_monitors == %{}
      assert state.pending_order == []
    end

    test "caller death during infinite lookup retires pending request once and keeps server responsive" do
      server = start_server(pending_ops: [:resolve_address])
      parent = self()

      # Caller holds both a live browse handle AND a stalled infinite lookup.
      caller =
        spawn(fn ->
          {:ok, browse_ref} = Server.browse_services(server, "_http._tcp")
          send(parent, {:browse_started, browse_ref})
          Server.resolve_address(server, {192, 168, 1, 50}, timeout: :infinity)
        end)

      assert_receive {:browse_started, _browse_ref}
      assert_receive {:mock_backend, {:handle_allocated, :browse_services, browse_id}}
      assert_receive {:mock_backend, {:pending_started, :resolve_address, token, _}}

      Process.exit(caller, :kill)

      assert_receive {:mock_backend, {:backend_cancel, ^browse_id, 1}}
      assert_receive {:mock_backend, {:backend_cancel_pending, ^token, 1}}
      refute_receive {:mock_backend, {:backend_cancel_pending, ^token, 2}}, 50

      # Late reply after caller death is ignored harmlessly.
      send(server, {:mock_pending_reply, token, {:value, "too-late.local"}})
      refute_receive {:mock_backend, {:backend_cancel, "too-late.local", _}}, 50

      # Server remains completely healthy and responsive.
      assert {:ok, ref} = Server.browse_services(server, "_ssh._tcp")
      assert :ok = Server.cancel(server, ref)

      state = :sys.get_state(server)
      assert state.pending == %{}
      assert state.pending_monitors == %{}
      assert state.pending_order == []
      assert map_size(state.registry.refs) == 0
      assert map_size(state.registry.monitors) == 0
    end

    test "finite pending timeout retires request once, cancels backend token, and ignores late reply" do
      server = start_server(pending_ops: [:resolve_address, :resolve_service_meta])

      assert {:error, %Error{reason: :timeout, detail: :resolve_address}} =
               Server.resolve_address(server, {192, 168, 1, 99}, timeout: 30)

      assert_receive {:mock_backend, {:pending_started, :resolve_address, tok1, _}}
      assert_receive {:mock_backend, {:backend_cancel_pending, ^tok1, 1}}

      inst = %Instance{name: "Slow", type: "_http._tcp", domain: "local"}

      assert {:error, %Error{reason: :timeout, detail: :resolve_service}} =
               Server.resolve_service_meta(server, inst, timeout: 30)

      assert_receive {:mock_backend, {:pending_started, :resolve_service_meta, tok2, _}}
      assert_receive {:mock_backend, {:backend_cancel_pending, ^tok2, 1}}

      # Late replies after timeout are harmless and do not trigger cancel/2 on non-handles.
      send(server, {:mock_pending_reply, tok1, {:value, "late.local"}})

      send(
        server,
        {:mock_pending_reply, tok2, {:value, %Service{name: "Slow", type: "_http._tcp"}}}
      )

      _ = :sys.get_state(server)
      refute_receive {:mock_backend, {:backend_cancel, _, _}}

      state = :sys.get_state(server)
      assert state.pending == %{}
      assert state.pending_monitors == %{}
      assert state.pending_order == []
    end

    @tag :capture_log
    test "daemon disconnect replies :disconnected to all pending callers and flushes handle events" do
      Process.flag(:trap_exit, true)
      server = start_server(pending_ops: [:resolve_address, :register_service])
      mon = Process.monitor(server)

      assert {:ok, browse_ref} = Server.browse_services(server, "_http._tcp")
      assert_receive {:mock_backend, {:handle_allocated, :browse_services, browse_id}}

      t_addr =
        Task.async(fn ->
          Server.resolve_address(server, {192, 168, 1, 50}, timeout: :infinity)
        end)

      assert_receive {:mock_backend, {:pending_started, :resolve_address, _tok1, _}}

      t_reg =
        Task.async(fn ->
          Server.register_service(server, name: "Web", type: "_http._tcp", port: 4000)
        end)

      assert_receive {:mock_backend, {:pending_started, :register_service, _tok2, _}}

      disconnect_err = Error.new(:disconnected, :eof)

      send(
        server,
        {:mock_stop, {:disconnected, :eof}, [{:event, browse_id, {:error, disconnect_err}}]}
      )

      assert_receive {^browse_ref, {:error, ^disconnect_err}}
      assert {:error, %Error{reason: :disconnected, detail: :eof}} = Task.await(t_addr, 1_000)
      assert {:error, %Error{reason: :disconnected, detail: :eof}} = Task.await(t_reg, 1_000)
      assert_receive {:DOWN, ^mon, :process, ^server, {:disconnected, :eof}}
    end

    test "pending handle-creating ops track handles, cancel late handles, and handle dead owners" do
      server =
        start_server(
          pending_ops: [
            :register_service,
            :register_alias,
            :register_record,
            :update_service_txt,
            :update_record,
            :reconfirm_record
          ]
        )

      # 1. Pending register_service completes and tracks handle in Registry.
      owner = self()

      reg_task =
        Task.async(fn ->
          Server.register_service(server,
            name: "Web",
            type: "_http._tcp",
            port: 4000,
            owner: owner
          )
        end)

      assert_receive {:mock_backend, {:pending_started, :register_service, reg_tok, _}}
      svc = %Service{name: "Web", type: "_http._tcp", domain: "local", port: 4000}
      send(server, {:mock_pending_reply, reg_tok, {:service_registered, 101, svc}})
      assert {:ok, svc_ref, ^svc} = Task.await(reg_task, 1_000)

      # Duplicate completion for an already-live registered handle MUST NOT cancel it.
      send(server, {:mock_pending_reply, reg_tok, {:service_registered, 101, svc}})
      _ = :sys.get_state(server)
      refute_receive {:mock_backend, {:backend_cancel, 101, _}}

      # 2. Pending update_service_txt completes with :ok.
      upd_task = Task.async(fn -> Server.update_service_txt(server, svc_ref, [{"v", "2"}]) end)
      assert_receive {:mock_backend, {:pending_started, :update_service_txt, upd_tok, _}}
      send(server, {:mock_pending_reply, upd_tok, :ok})
      assert :ok = Task.await(upd_task, 1_000)

      # 3. Pending register_alias completes and tracks handle.
      alias_task =
        Task.async(fn ->
          Server.register_alias(server, "a.local", {192, 168, 1, 2}, owner: owner)
        end)

      assert_receive {:mock_backend, {:pending_started, :register_alias, alias_tok, _}}
      send(server, {:mock_pending_reply, alias_tok, {:handle, 102}})
      assert {:ok, alias_ref} = Task.await(alias_task, 1_000)

      # Duplicate completion for an already-live alias handle MUST NOT cancel it.
      send(server, {:mock_pending_reply, alias_tok, {:handle, 102}})
      _ = :sys.get_state(server)
      refute_receive {:mock_backend, {:backend_cancel, 102, _}}

      # 4. Pending reconfirm_record completes with :ok.
      rec = %Record{name: "a.local", type: :a, rdata: <<192, 168, 1, 2>>}
      reconf_task = Task.async(fn -> Server.reconfirm_record(server, rec) end)
      assert_receive {:mock_backend, {:pending_started, :reconfirm_record, reconf_tok, _}}
      send(server, {:mock_pending_reply, reconf_tok, :ok})
      assert :ok = Task.await(reconf_task, 1_000)

      # 5. Late handle-carrying pending_reply for genuinely abandoned tokens cancels
      # each handle once, including arbitrary binary handles.
      assert {:error, %Error{reason: :timeout, detail: :register_service}} =
               Server.register_service(
                 server,
                 [name: "LateSvc", type: "_http._tcp", port: 4002],
                 20
               )

      assert_receive {:mock_backend, {:pending_started, :register_service, abandoned_svc_tok, _}}
      assert_receive {:mock_backend, {:backend_cancel_pending, ^abandoned_svc_tok, 1}}

      send(server, {:mock_pending_reply, abandoned_svc_tok, {:service_registered, 201, svc}})
      assert_receive {:mock_backend, {:backend_cancel, 201, 1}}

      assert {:error, %Error{reason: :timeout, detail: :register_alias}} =
               Server.register_alias(server, "late.local", {192, 168, 1, 3}, [], 20)

      assert_receive {:mock_backend, {:pending_started, :register_alias, abandoned_alias_tok, _}}
      assert_receive {:mock_backend, {:backend_cancel_pending, ^abandoned_alias_tok, 1}}

      send(server, {:mock_pending_reply, abandoned_alias_tok, {:handle, "/alias/123"}})
      assert_receive {:mock_backend, {:backend_cancel, "/alias/123", 1}}

      # 6. Pending register_service whose explicit owner died before reply cancels handle immediately.
      {dead_owner, dead_mon} = spawn_monitor(fn -> :ok end)
      assert_receive {:DOWN, ^dead_mon, :process, ^dead_owner, :normal}

      dead_task =
        Task.async(fn ->
          Server.register_service(server,
            name: "Dead",
            type: "_http._tcp",
            port: 4001,
            owner: dead_owner
          )
        end)

      assert_receive {:mock_backend, {:pending_started, :register_service, dead_tok, _}}
      send(server, {:mock_pending_reply, dead_tok, {:service_registered, 301, svc}})
      assert_receive {:mock_backend, {:backend_cancel, 301, 1}}

      assert {:error, %Error{reason: :invalid_state, detail: :owner_down}} =
               Task.await(dead_task, 1_000)

      # Cancelling live handles cancels each backend handle exactly once.
      assert :ok = Server.cancel(server, svc_ref)
      assert_receive {:mock_backend, {:backend_cancel, 101, 1}}
      assert :ok = Server.cancel(server, alias_ref)
      assert_receive {:mock_backend, {:backend_cancel, 102, 1}}
    end

    test "caller death before completion with a distinct live owner cancels handle and keeps registry empty" do
      server = start_server(pending_ops: [:browse_services])
      live_owner = spawn(fn -> Process.sleep(:infinity) end)

      caller =
        spawn(fn ->
          Server.browse_services(server, "_http._tcp", [owner: live_owner], :infinity)
        end)

      assert_receive {:mock_backend, {:pending_started, :browse_services, tok, _}}

      # Suspend server briefly so caller :DOWN and pending_reply queue together,
      # with pending_reply arriving first in the mailbox (worst-case race).
      :sys.suspend(server)
      send(server, {:mock_pending_reply, tok, {:handle, "/browse/123"}})
      Process.exit(caller, :kill)
      wait_until(fn -> not Process.alive?(caller) end)
      :sys.resume(server)

      assert_receive {:mock_backend, {:backend_cancel, "/browse/123", 1}}

      state = :sys.get_state(server)
      assert state.pending == %{}
      assert state.pending_monitors == %{}
      assert state.pending_order == []
      assert map_size(state.registry.refs) == 0
      assert map_size(state.registry.monitors) == 0

      Process.exit(live_owner, :kill)
    end

    test "stale timeout message cannot expire a newer request reusing a token, and duplicate active tokens are rejected" do
      server = start_server(pending_ops: [:resolve_address], fixed_token: :reused_tok)

      # Request 1 completes quickly, then request 2 reuses :reused_tok with :infinity.
      t1 = Task.async(fn -> Server.resolve_address(server, {10, 0, 0, 1}, timeout: 20) end)
      assert_receive {:mock_backend, {:pending_started, :resolve_address, :reused_tok, _}}
      send(server, {:mock_pending_reply, :reused_tok, {:value, "first.local"}})
      assert {:ok, "first.local"} = Task.await(t1, 1_000)

      t2 = Task.async(fn -> Server.resolve_address(server, {10, 0, 0, 2}, timeout: :infinity) end)
      assert_receive {:mock_backend, {:pending_started, :resolve_address, :reused_tok, _}}

      # Inject a stale timeout with a mismatched pending_id and wait past t1's 20ms window.
      send(server, {:zeroconf_pending_timeout, make_ref(), :reused_tok})
      Process.sleep(40)

      # Simultaneous duplicate active token is rejected without disturbing t2.
      assert {:error,
              %Error{reason: :invalid_state, detail: {:duplicate_pending_token, :reused_tok}}} =
               Server.resolve_address(server, {10, 0, 0, 3}, timeout: 1_000)

      # t2 is still active and completes cleanly.
      send(server, {:mock_pending_reply, :reused_tok, {:value, "second.local"}})
      assert {:ok, "second.local"} = Task.await(t2, 1_000)
    end

    test "client call_timeout constrains pending handle creation and cancels backend token promptly" do
      server = start_server(pending_ops: [:browse_services])
      started_ms = System.monotonic_time(:millisecond)

      assert {:error, %Error{reason: :timeout, detail: :browse_services}} =
               Server.browse_services(server, "_http._tcp", [], 20)

      elapsed_ms = System.monotonic_time(:millisecond) - started_ms
      assert elapsed_ms < 500

      assert_receive {:mock_backend, {:pending_started, :browse_services, tok, _}}
      assert_receive {:mock_backend, {:backend_cancel_pending, ^tok, 1}}

      # Late binary handle reply after short timeout is cancelled immediately.
      send(server, {:mock_pending_reply, tok, {:handle, "/browse/late"}})
      assert_receive {:mock_backend, {:backend_cancel, "/browse/late", 1}}
    end

    test "duplicate pending completions never double-cancel handles (active, after explicit cancel, or after timeout/caller death)" do
      server = start_server(pending_ops: [:browse_services])

      # 1. Duplicate completion while active (0 extra cancels) and after explicit cancel (total == 1).
      owner = self()

      t_live =
        Task.async(fn ->
          Server.browse_services(server, "_http._tcp", [owner: owner], :infinity)
        end)

      assert_receive {:mock_backend, {:pending_started, :browse_services, tok_live, _}}
      send(server, {:mock_pending_reply, tok_live, {:handle, "/browse/live"}})
      assert {:ok, ref} = Task.await(t_live, 1_000)

      send(server, {:mock_pending_reply, tok_live, {:handle, "/browse/live"}})
      _ = :sys.get_state(server)
      refute_receive {:mock_backend, {:backend_cancel, "/browse/live", _}}

      assert :ok = Server.cancel(server, ref)
      assert_receive {:mock_backend, {:backend_cancel, "/browse/live", 1}}

      # Duplicate completion AFTER explicit cancel MUST NOT cancel again.
      send(server, {:mock_pending_reply, tok_live, {:handle, "/browse/live"}})
      _ = :sys.get_state(server)
      refute_receive {:mock_backend, {:backend_cancel, "/browse/live", _}}

      # 2. Two identical late completions after timeout -> total cancels == 1.
      assert {:error, %Error{reason: :timeout, detail: :browse_services}} =
               Server.browse_services(server, "_http._tcp", [], 20)

      assert_receive {:mock_backend, {:pending_started, :browse_services, tok_timeout, _}}
      assert_receive {:mock_backend, {:backend_cancel_pending, ^tok_timeout, 1}}

      send(server, {:mock_pending_reply, tok_timeout, {:handle, "/browse/dup-timeout"}})
      send(server, {:mock_pending_reply, tok_timeout, {:handle, "/browse/dup-timeout"}})
      assert_receive {:mock_backend, {:backend_cancel, "/browse/dup-timeout", 1}}
      _ = :sys.get_state(server)
      refute_receive {:mock_backend, {:backend_cancel, "/browse/dup-timeout", _}}

      # 3. Two identical late completions after caller death -> total cancels == 1.
      caller =
        spawn(fn -> Server.browse_services(server, "_http._tcp", [], :infinity) end)

      assert_receive {:mock_backend, {:pending_started, :browse_services, tok_dead, _}}
      Process.exit(caller, :kill)
      assert_receive {:mock_backend, {:backend_cancel_pending, ^tok_dead, 1}}

      send(server, {:mock_pending_reply, tok_dead, {:handle, "/browse/dup-dead"}})
      send(server, {:mock_pending_reply, tok_dead, {:handle, "/browse/dup-dead"}})
      assert_receive {:mock_backend, {:backend_cancel, "/browse/dup-dead", 1}}
      _ = :sys.get_state(server)
      refute_receive {:mock_backend, {:backend_cancel, "/browse/dup-dead", _}}

      # 4. Unsolicited reply for a never-abandoned unknown token does not cancel.
      send(server, {:mock_pending_reply, :never_seen_tok, {:handle, "/browse/unknown"}})
      _ = :sys.get_state(server)
      refute_receive {:mock_backend, {:backend_cancel, "/browse/unknown", _}}
    end

    test "pending reply arriving after monotonic deadline expiry cancels handle once and returns :timeout" do
      server = start_server(pending_ops: [:browse_services])

      t = Task.async(fn -> Server.browse_services(server, "_http._tcp", [], 30) end)
      assert_receive {:mock_backend, {:pending_started, :browse_services, tok, _}}

      # Suspend the server before the 30ms deadline so the completion message is queued
      # ahead of the timer expiration, then let the deadline pass before resuming.
      :sys.suspend(server)
      send(server, {:mock_pending_reply, tok, {:handle, "/browse/expired-reply"}})
      Process.sleep(50)
      :sys.resume(server)

      assert {:error, %Error{reason: :timeout, detail: :browse_services}} = Task.await(t, 1_000)
      assert_receive {:mock_backend, {:backend_cancel, "/browse/expired-reply", 1}}
      refute_receive {:mock_backend, {:backend_cancel_pending, ^tok, _}}

      state = :sys.get_state(server)
      assert state.registry.refs == %{}
      assert state.pending == %{}
    end

    test "rejected :ok pending reply on expired deadline calls cancel_pending/2 once and returns :timeout" do
      server = start_server(pending_ops: [:update_record])
      rec = %Record{name: "host.local", type: :txt, rdata: <<3, "a=1">>, ttl: 120}
      assert {:ok, rec_ref} = Server.register_record(server, rec)

      t = Task.async(fn -> Server.update_record(server, rec_ref, <<3, "a=2">>, [], 30) end)
      assert_receive {:mock_backend, {:pending_started, :update_record, tok, _}}

      :sys.suspend(server)
      send(server, {:mock_pending_reply, tok, :ok})
      Process.sleep(50)
      :sys.resume(server)

      assert {:error, %Error{reason: :timeout, detail: :update_record}} = Task.await(t, 1_000)
      assert_receive {:mock_backend, {:backend_cancel_pending, ^tok, 1}}

      state = :sys.get_state(server)
      refute_receive {:mock_backend, {:backend_cancel_pending, ^tok, 2}}
      assert state.pending == %{}
      assert state.pending_monitors == %{}
      assert state.pending_order == []
      assert Map.has_key?(state.registry.refs, rec_ref)
    end

    test "rejected :ok pending reply for dead caller calls cancel_pending/2 once" do
      server = start_server(pending_ops: [:update_record])
      rec = %Record{name: "host.local", type: :txt, rdata: <<3, "a=1">>, ttl: 120}
      assert {:ok, rec_ref} = Server.register_record(server, rec)

      caller =
        spawn(fn ->
          Server.update_record(server, rec_ref, <<3, "a=2">>, [], :infinity)
        end)

      assert_receive {:mock_backend, {:pending_started, :update_record, tok, _}}

      :sys.suspend(server)
      send(server, {:mock_pending_reply, tok, :ok})
      Process.exit(caller, :kill)
      wait_until(fn -> not Process.alive?(caller) end)
      :sys.resume(server)

      assert_receive {:mock_backend, {:backend_cancel_pending, ^tok, 1}}

      state = :sys.get_state(server)
      refute_receive {:mock_backend, {:backend_cancel_pending, ^tok, 2}}
      assert state.pending == %{}
      assert state.pending_monitors == %{}
      assert state.pending_order == []
      assert Map.has_key?(state.registry.refs, rec_ref)
    end

    test "rejected :ok pending reply works cleanly when backend omits optional cancel_pending/2" do
      defmodule RejectedOkWithoutCancelBackend do
        @behaviour Zeroconf.Backend

        @impl true
        def init(opts), do: {:ok, %{notify: Keyword.fetch!(opts, :notify), next: 1}}
        @impl true
        def register_service(_opts, st), do: {:error, :collision, st}
        @impl true
        def update_service_txt(_h, _txt, st), do: {:ok, st}
        @impl true
        def register_alias(_h, _ip, _opts, st), do: {:error, :collision, st}
        @impl true
        def register_record(_r, _opts, st), do: {:ok, st.next, %{st | next: st.next + 1}}

        @impl true
        def update_record(_h, _rd, _opts, st) do
          tok = {:tok, st.next}
          send(st.notify, {:update_started, tok})
          {:pending, tok, %{st | next: st.next + 1}}
        end

        @impl true
        def browse_services(_t, _opts, st), do: {:ok, st.next, %{st | next: st.next + 1}}
        @impl true
        def browse_service_types(_opts, st), do: {:ok, st.next, %{st | next: st.next + 1}}
        @impl true
        def browse_domains(_opts, st), do: {:ok, st.next, %{st | next: st.next + 1}}
        @impl true
        def watch_record(_n, _t, _opts, st), do: {:ok, st.next, %{st | next: st.next + 1}}

        @impl true
        def resolve_service_meta(_i, _opts, st),
          do: {:error, Error.new(:unsupported, :resolve), st}

        @impl true
        def watch_host(_h, _opts, st), do: {:ok, st.next, %{st | next: st.next + 1}}
        @impl true
        def resolve_address(_ip, _opts, st), do: {:error, Error.new(:unsupported, :resolve), st}
        @impl true
        def cancel(_h, st), do: {:ok, st}

        @impl true
        def handle_info({:reply_ok, tok}, st), do: {:ok, [{:pending_reply, tok, :ok}], st}
        def handle_info(_msg, st), do: {:ok, [], st}

        @impl true
        def terminate(_reason, _st), do: :ok
      end

      {:ok, server} =
        Server.start_link(
          backend: RejectedOkWithoutCancelBackend,
          backend_opts: [notify: self()]
        )

      rec = %Record{name: "host.local", type: :txt, rdata: <<3, "a=1">>, ttl: 120}
      assert {:ok, rec_ref} = Server.register_record(server, rec)

      # 1. Expired deadline with late :ok reply.
      t = Task.async(fn -> Server.update_record(server, rec_ref, <<3, "a=2">>, [], 30) end)
      assert_receive {:update_started, tok1}

      :sys.suspend(server)
      send(server, {:reply_ok, tok1})
      Process.sleep(50)
      :sys.resume(server)

      assert {:error, %Error{reason: :timeout, detail: :update_record}} = Task.await(t, 1_000)

      # 2. Dead caller with late :ok reply.
      caller =
        spawn(fn ->
          Server.update_record(server, rec_ref, <<3, "a=3">>, [], :infinity)
        end)

      assert_receive {:update_started, tok2}

      :sys.suspend(server)
      send(server, {:reply_ok, tok2})
      Process.exit(caller, :kill)
      wait_until(fn -> not Process.alive?(caller) end)
      :sys.resume(server)

      state = :sys.get_state(server)
      assert state.pending == %{}
      assert state.pending_monitors == %{}
      assert state.pending_order == []
      assert Map.has_key?(state.registry.refs, rec_ref)
    end

    test "rejected non-:ok pending replies do not spuriously call cancel_pending/2" do
      server = start_server(pending_ops: [:update_record, :resolve_address])
      rec = %Record{name: "host.local", type: :txt, rdata: <<3, "a=1">>, ttl: 120}
      assert {:ok, rec_ref} = Server.register_record(server, rec)

      # 1. Expired deadline with {:error, _} reply.
      t_err = Task.async(fn -> Server.update_record(server, rec_ref, <<3, "a=2">>, [], 30) end)
      assert_receive {:mock_backend, {:pending_started, :update_record, tok_err, _}}

      :sys.suspend(server)
      send(server, {:mock_pending_reply, tok_err, {:error, Error.new(:daemon_error, :boom)}})
      Process.sleep(50)
      :sys.resume(server)

      assert {:error, %Error{reason: :timeout, detail: :update_record}} = Task.await(t_err, 1_000)
      _ = :sys.get_state(server)
      refute_receive {:mock_backend, {:backend_cancel_pending, ^tok_err, _}}

      # 2. Dead caller with {:error, _} reply.
      caller =
        spawn(fn ->
          Server.update_record(server, rec_ref, <<3, "a=3">>, [], :infinity)
        end)

      assert_receive {:mock_backend, {:pending_started, :update_record, tok_dead_err, _}}

      :sys.suspend(server)
      send(server, {:mock_pending_reply, tok_dead_err, {:error, Error.new(:daemon_error, :boom)}})
      Process.exit(caller, :kill)
      wait_until(fn -> not Process.alive?(caller) end)
      :sys.resume(server)

      _ = :sys.get_state(server)
      refute_receive {:mock_backend, {:backend_cancel_pending, ^tok_dead_err, _}}

      # 3. Expired deadline with {:value, _} reply.
      t_val = Task.async(fn -> Server.resolve_address(server, {10, 0, 0, 1}, timeout: 30) end)
      assert_receive {:mock_backend, {:pending_started, :resolve_address, tok_val, _}}

      :sys.suspend(server)
      send(server, {:mock_pending_reply, tok_val, {:value, "late.local"}})
      Process.sleep(50)
      :sys.resume(server)

      assert {:error, %Error{reason: :timeout, detail: :resolve_address}} =
               Task.await(t_val, 1_000)

      _ = :sys.get_state(server)
      refute_receive {:mock_backend, {:backend_cancel_pending, ^tok_val, _}}
    end

    test "provisional handoff rolls back handle when distinct caller dies before ack and commits when caller acks then exits" do
      live_owner = spawn(fn -> Process.sleep(:infinity) end)

      # 1. Async caller != owner dies after receiving provisional handoff WITHOUT acking -> rollback.
      async_server = start_server(pending_ops: [:browse_services])

      {unacked_async_caller, async_mon} =
        spawn_monitor(fn ->
          {:zeroconf_handoff, _handoff_token, {:ok, _ref}} =
            GenServer.call(
              async_server,
              {:with_deadline, :infinity, {:browse_services, "_http._tcp", [owner: live_owner]}},
              :infinity
            )

          # Exit immediately without sending {:ack_handoff, handoff_token}.
          :ok
        end)

      assert_receive {:mock_backend, {:pending_started, :browse_services, tok1, _}}
      send(async_server, {:mock_pending_reply, tok1, {:handle, "/browse/unacked-async"}})
      assert_receive {:DOWN, ^async_mon, :process, ^unacked_async_caller, :normal}
      assert_receive {:mock_backend, {:backend_cancel, "/browse/unacked-async", 1}}

      async_state = :sys.get_state(async_server)
      assert async_state.registry.refs == %{}
      assert async_state.registry.monitors == %{}
      assert async_state.provisional_handoffs == %{}
      assert async_state.provisional_monitors == %{}

      # 2. Sync caller != owner dies without acking -> rollback.
      sync_server = start_server()

      {unacked_sync_caller, sync_mon} =
        spawn_monitor(fn ->
          {:zeroconf_handoff, _handoff_token, {:ok, _ref}} =
            GenServer.call(
              sync_server,
              {:with_deadline, :infinity, {:browse_services, "_http._tcp", [owner: live_owner]}},
              :infinity
            )

          :ok
        end)

      assert_receive {:mock_backend, {:handle_allocated, :browse_services, sync_id}}
      assert_receive {:DOWN, ^sync_mon, :process, ^unacked_sync_caller, :normal}
      assert_receive {:mock_backend, {:backend_cancel, ^sync_id, 1}}

      sync_state = :sys.get_state(sync_server)
      assert sync_state.registry.refs == %{}
      assert sync_state.registry.monitors == %{}
      assert sync_state.provisional_handoffs == %{}
      assert sync_state.provisional_monitors == %{}

      # 3. Normal Server.browse_services/4 acks handoff before returning, so immediate caller exit
      # keeps the handle alive under live_owner (both async and sync).
      test_pid = self()

      {acked_async_caller, acked_async_mon} =
        spawn_monitor(fn ->
          {:ok, ref} =
            Server.browse_services(async_server, "_http._tcp", [owner: live_owner], :infinity)

          send(test_pid, {:acked_async_ref, ref})
        end)

      assert_receive {:mock_backend, {:pending_started, :browse_services, tok2, _}}
      send(async_server, {:mock_pending_reply, tok2, {:handle, "/browse/acked-async"}})
      assert_receive {:acked_async_ref, async_ref}
      assert_receive {:DOWN, ^acked_async_mon, :process, ^acked_async_caller, :normal}

      _ = :sys.get_state(async_server)
      refute_receive {:mock_backend, {:backend_cancel, "/browse/acked-async", _}}

      committed_async = :sys.get_state(async_server)
      assert committed_async.provisional_handoffs == %{}
      assert committed_async.provisional_monitors == %{}
      assert Map.has_key?(committed_async.registry.refs, async_ref)
      assert :ok = Server.cancel(async_server, async_ref)
      assert_receive {:mock_backend, {:backend_cancel, "/browse/acked-async", 1}}

      {acked_sync_caller, acked_sync_mon} =
        spawn_monitor(fn ->
          {:ok, ref} =
            Server.browse_services(sync_server, "_http._tcp", [owner: live_owner], :infinity)

          send(test_pid, {:acked_sync_ref, ref})
        end)

      assert_receive {:mock_backend, {:handle_allocated, :browse_services, sync_id2}}
      assert_receive {:acked_sync_ref, sync_ref}
      assert_receive {:DOWN, ^acked_sync_mon, :process, ^acked_sync_caller, :normal}

      _ = :sys.get_state(sync_server)
      refute_receive {:mock_backend, {:backend_cancel, ^sync_id2, _}}

      committed_sync = :sys.get_state(sync_server)
      assert committed_sync.provisional_handoffs == %{}
      assert committed_sync.provisional_monitors == %{}
      assert Map.has_key?(committed_sync.registry.refs, sync_ref)
      assert :ok = Server.cancel(sync_server, sync_ref)
      assert_receive {:mock_backend, {:backend_cancel, ^sync_id2, 1}}

      Process.exit(live_owner, :kill)
    end

    test "alternating caller death and late completion retains zero abandoned state across 5,000 iterations" do
      server = start_server(pending_ops: [:browse_services])
      iterations = 5_000

      for i <- 1..iterations do
        caller =
          spawn(fn ->
            Server.browse_services(server, "_http._tcp", [], :infinity)
          end)

        assert_receive {:mock_backend, {:pending_started, :browse_services, tok, _}}
        Process.exit(caller, :kill)
        assert_receive {:mock_backend, {:backend_cancel_pending, ^tok, 1}}

        send(server, {:mock_pending_reply, tok, {:handle, {:late, i}}})
        assert_receive {:mock_backend, {:backend_cancel, {:late, ^i}, 1}}
      end

      state = :sys.get_state(server)
      assert state.pending == %{}
      assert state.abandoned_pending == %{}
      assert state.registry.refs == %{}
      assert length(state.backend_state.cancelled) == iterations
    end

    test "abandoned_pending enforces admission limit without losing any late handle cancellation" do
      {:ok, server} =
        Server.start_link(
          backend: MockBackend,
          backend_opts: [pending_ops: [:browse_services]]
        )

      limit = 4_096

      # Abandon exactly `limit` pending browse requests via caller death (without late replies).
      callers =
        for _ <- 1..limit do
          spawn(fn -> Server.browse_services(server, "_http._tcp", [], :infinity) end)
        end

      wait_until(fn -> map_size(:sys.get_state(server).pending) == limit end, 400)
      Enum.each(callers, &Process.exit(&1, :kill))
      wait_until(fn -> map_size(:sys.get_state(server).abandoned_pending) == limit end, 400)

      # Admission control rejects further handle-creating calls without invoking backend.
      before_next_token = :sys.get_state(server).backend_state.next_token

      assert {:error, %Error{reason: :invalid_state, detail: :abandoned_pending_limit}} =
               Server.browse_services(server, "_http._tcp", [], 500)

      assert {:error, %Error{reason: :invalid_state, detail: :abandoned_pending_limit}} =
               Server.register_service(
                 server,
                 [name: "Blocked", type: "_http._tcp", port: 4000],
                 500
               )

      assert :sys.get_state(server).backend_state.next_token == before_next_token

      # Retire one token asynchronously via {:pending_retired, token} and cancel the rest via late replies.
      [retired_tok | late_tokens] = Map.keys(:sys.get_state(server).abandoned_pending)
      send(server, {:mock_pending_retired, retired_tok})

      # Once below the limit, a new handle-creating request is admitted immediately.
      owner = self()

      admitted =
        Task.async(fn ->
          Server.browse_services(server, "_http._tcp", [owner: owner], :infinity)
        end)

      wait_until(fn -> map_size(:sys.get_state(server).pending) == 1 end, 200)
      [admitted_tok] = Map.keys(:sys.get_state(server).pending)
      send(server, {:mock_pending_reply, admitted_tok, {:handle, :admitted_handle}})
      assert {:ok, admitted_ref} = Task.await(admitted, 1_000)

      # Every single remaining abandoned token still cancels its late handle (0 lost cancels!).
      for {tok, idx} <- Enum.with_index(late_tokens, 1) do
        send(server, {:mock_pending_reply, tok, {:handle, {:late_handle, idx}}})
      end

      assert :ok = Server.cancel(server, admitted_ref)

      final_state = :sys.get_state(server)
      assert final_state.abandoned_pending == %{}
      assert final_state.registry.refs == %{}
      assert length(final_state.backend_state.cancelled) == limit
    end

    test "backend returning {:retired, state} from cancel_pending/2 does not accumulate abandoned_pending across 5,000 abandonments" do
      server = start_server(pending_ops: [:browse_services], cancel_pending_status: :retired)
      iterations = 5_000

      for _ <- 1..iterations do
        caller = spawn(fn -> Server.browse_services(server, "_http._tcp", [], :infinity) end)
        assert_receive {:mock_backend, {:pending_started, :browse_services, tok, _}}
        Process.exit(caller, :kill)
        assert_receive {:mock_backend, {:backend_cancel_pending, ^tok, 1}}
      end

      state = :sys.get_state(server)
      assert state.pending == %{}
      assert state.abandoned_pending == %{}
      assert length(state.backend_state.pending_cancelled) == iterations

      # New handle-creating calls continue to be admitted normally.
      owner = self()

      t =
        Task.async(fn ->
          Server.browse_services(server, "_http._tcp", [owner: owner], :infinity)
        end)

      assert_receive {:mock_backend, {:pending_started, :browse_services, tok, _}}
      send(server, {:mock_pending_reply, tok, {:handle, :after_retired}})
      assert {:ok, ref} = Task.await(t, 1_000)
      assert :ok = Server.cancel(server, ref)
    end

    test "slow synchronous register_service exceeding deadline cancels handle once and returns :timeout" do
      server = start_server(sync_delay_ms: [register_service: 80])

      assert {:error, %Error{reason: :timeout, detail: :register_service}} =
               Server.register_service(
                 server,
                 [name: "SlowSvc", type: "_http._tcp", port: 4000],
                 25
               )

      assert_receive {:mock_backend, {:backend_cancel, 1, 1}}
      state = :sys.get_state(server)
      assert state.registry.refs == %{}
      assert state.registry.monitors == %{}
    end

    test "propagates monotonic :deadline (or :infinity) in backend opts across all option-taking callbacks" do
      server = start_server()
      rec = %Record{name: "myalias.local", type: :txt, rdata: <<3, "a=1">>, ttl: 120}
      inst = %Instance{name: "Web", type: "_http._tcp", domain: "local", interface_index: 0}

      # Finite deadline propagation
      t0 = System.monotonic_time(:millisecond)

      assert {:ok, sref, _svc} =
               Server.register_service(
                 server,
                 [name: "Svc", type: "_http._tcp", port: 4000],
                 1_200
               )

      t1 = System.monotonic_time(:millisecond)
      assert_receive {:mock_backend, {:register_service, svc_opts}}
      assert svc_opts[:deadline] in (t0 + 1_200)..(t1 + 1_200)

      assert {:ok, aref} =
               Server.register_alias(server, "a.local", {192, 168, 1, 10}, [], 1_200)

      assert_receive {:mock_backend, {:register_alias, "a.local", {192, 168, 1, 10}, alias_opts}}
      assert is_integer(alias_opts[:deadline])

      assert {:ok, rref} = Server.register_record(server, rec, [], 1_200)
      assert_receive {:mock_backend, {:register_record, ^rec, rec_opts}}
      assert is_integer(rec_opts[:deadline])

      assert :ok = Server.update_record(server, rref, <<3, "a=2">>, [ttl: 60], 1_200)
      assert_receive {:mock_backend, {:update_record, _, <<3, "a=2">>, upd_opts}}
      assert is_integer(upd_opts[:deadline])

      assert {:ok, b1} = Server.browse_services(server, "_http._tcp", [], 1_200)
      assert_receive {:mock_backend, {:browse_services, "_http._tcp", bs_opts}}
      assert is_integer(bs_opts[:deadline])

      assert {:ok, b2} = Server.browse_service_types(server, [], 1_200)
      assert_receive {:mock_backend, {:browse_service_types, bst_opts}}
      assert is_integer(bst_opts[:deadline])

      assert {:ok, b3} = Server.browse_domains(server, [], 1_200)
      assert_receive {:mock_backend, {:browse_domains, bd_opts}}
      assert is_integer(bd_opts[:deadline])

      assert {:ok, w1} = Server.watch_record(server, "a.local", :txt, [], 1_200)
      assert_receive {:mock_backend, {:watch_record, "a.local", :txt, wr_opts}}
      assert is_integer(wr_opts[:deadline])

      assert {:ok, w2} = Server.watch_host(server, "a.local", [], 1_200)
      assert_receive {:mock_backend, {:watch_host, "a.local", wh_opts}}
      assert is_integer(wh_opts[:deadline])

      assert {:ok, _service} = Server.resolve_service_meta(server, inst, timeout: 1_200)
      assert_receive {:mock_backend, {:resolve_service_meta, ^inst, rsm_opts}}
      assert is_integer(rsm_opts[:deadline])

      assert {:ok, _host} = Server.resolve_address(server, {192, 168, 1, 10}, timeout: 1_200)
      assert_receive {:mock_backend, {:resolve_address, {192, 168, 1, 10}, ra_opts}}
      assert is_integer(ra_opts[:deadline])

      # Infinite deadline propagation
      assert {:ok, b_inf} = Server.browse_services(server, "_http._tcp", [], :infinity)
      assert_receive {:mock_backend, {:browse_services, "_http._tcp", bs_inf_opts}}
      assert bs_inf_opts[:deadline] == :infinity

      assert {:ok, _host} = Server.resolve_address(server, {192, 168, 1, 10}, timeout: :infinity)
      assert_receive {:mock_backend, {:resolve_address, {192, 168, 1, 10}, ra_inf_opts}}
      assert ra_inf_opts[:deadline] == :infinity

      for ref <- [sref, aref, rref, b1, b2, b3, w1, w2, b_inf] do
        assert :ok = Server.cancel(server, ref)
      end
    end

    test "stalled default register_service/2, register_alias/3, and register_record/2 return structured :timeout instead of exiting" do
      server = start_server(pending_ops: [:register_service, :register_alias, :register_record])
      rec = %Record{name: "stalled.local", type: :txt, rdata: <<3, "k=v">>}

      t_svc =
        Task.async(fn ->
          Zeroconf.register_service(server, name: "Stalled", type: "_http._tcp", port: 4000)
        end)

      t_alias =
        Task.async(fn ->
          Zeroconf.register_alias(server, "stalled.local", {192, 168, 1, 50})
        end)

      t_rec =
        Task.async(fn ->
          Zeroconf.register_record(server, rec)
        end)

      assert_receive {:mock_backend, {:pending_started, :register_service, svc_tok, svc_opts}}
      assert is_integer(svc_opts[:deadline])

      assert_receive {:mock_backend,
                      {:pending_started, :register_alias, alias_tok, {_, _, alias_opts}}}

      assert is_integer(alias_opts[:deadline])

      assert_receive {:mock_backend, {:pending_started, :register_record, rec_tok, {_, rec_opts}}}

      assert is_integer(rec_opts[:deadline])

      assert {:error, %Error{reason: :timeout, detail: :register_service}} =
               Task.await(t_svc, 7_000)

      assert {:error, %Error{reason: :timeout, detail: :register_alias}} =
               Task.await(t_alias, 7_000)

      assert {:error, %Error{reason: :timeout, detail: :register_record}} =
               Task.await(t_rec, 7_000)

      assert_receive {:mock_backend, {:backend_cancel_pending, ^svc_tok, 1}}
      assert_receive {:mock_backend, {:backend_cancel_pending, ^alias_tok, 1}}
      assert_receive {:mock_backend, {:backend_cancel_pending, ^rec_tok, 1}}

      state = :sys.get_state(server)
      assert state.registry.refs == %{}
      assert state.registry.monitors == %{}
      assert state.pending == %{}
      assert state.pending_monitors == %{}
    end

    test "stalled synchronous default register_service/2 exceeding outer call grace returns structured :timeout and cancels late handle" do
      server = start_server(sync_delay_ms: [register_service: 6_300])

      assert {:error, %Error{reason: :timeout, detail: :register_service}} =
               Zeroconf.register_service(server,
                 name: "SlowSync",
                 type: "_http._tcp",
                 port: 4000
               )

      assert_receive {:mock_backend, {:backend_cancel, 1, 1}}, 2_000

      state = :sys.get_state(server)
      assert state.registry.refs == %{}
      assert state.registry.monitors == %{}
      assert state.provisional_handoffs == %{}
      assert state.provisional_monitors == %{}
      assert MapSet.size(state.backend_state.active) == 0
    end

    @tag :capture_log
    test "daemon disconnect flushes buffered and final events to live owner for provisional handles" do
      Process.flag(:trap_exit, true)
      server = start_server(pending_ops: [:browse_services])
      mon = Process.monitor(server)
      live_owner = self()

      browse_task =
        Task.async(fn ->
          Server.browse_services(server, "_http._tcp", [owner: live_owner], :infinity)
        end)

      assert_receive {:mock_backend, {:pending_started, :browse_services, tok, _}}

      inst = %Instance{name: "Web", type: "_http._tcp", domain: "local", interface_index: 1}
      disconnect_err = Error.new(:disconnected, :eof)

      # Queue completion, an event, and daemon disconnect together so the server
      # processes all three while the handle is still provisional (before :ack_handoff).
      :sys.suspend(server)
      send(server, {:mock_pending_reply, tok, {:handle, "/browse/prov-disc"}})
      send(server, {:mock_event, "/browse/prov-disc", {:service_added, inst}})

      send(
        server,
        {:mock_stop, {:disconnected, :eof},
         [{:event, "/browse/prov-disc", {:error, disconnect_err}}]}
      )

      :sys.resume(server)

      assert {:ok, ref} = Task.await(browse_task, 1_000)
      assert_receive {^ref, {:service_added, ^inst}}
      assert_receive {^ref, {:error, ^disconnect_err}}
      assert_receive {:DOWN, ^mon, :process, ^server, {:disconnected, :eof}}
      legacy_tag = :zeroconf
      refute_receive {^legacy_tag, ^ref, _}
    end

    test "abandon_call cancels sync and async watch handles and suppresses buffered events" do
      ip = {192, 168, 1, 55}

      # 1. Sync watch completes just before deadline, emits event before ack, then caller abandons.
      sync_server = start_server(watch_host_events: [{:address_added, ip, 0}])
      sync_token = make_ref()
      deadline = {:monotonic, System.monotonic_time(:millisecond) + 5_000, false}

      assert {:zeroconf_handoff, ^sync_token, {:ok, _ref}} =
               GenServer.call(
                 sync_server,
                 {:with_deadline_token, deadline, sync_token,
                  {:watch_host, "race-sync.local", [owner: self()]}},
                 :infinity
               )

      assert_receive {:mock_backend, {:handle_allocated, :watch_host, sync_id, _, _}}

      # Sync with server so MockBackend's scheduled {:address_added, ...} is processed while provisional.
      _ = :sys.get_state(sync_server)
      refute_event()

      # Caller timed out before acking -> abandon_call cancels handle and discards buffered events.
      assert :ok = Server.abandon_call(sync_server, sync_token)
      assert_receive {:mock_backend, {:backend_cancel, ^sync_id, 1}}

      # Even a subsequent backend event for sync_id is dropped.
      send(sync_server, {:mock_event, sync_id, {:address_added, {192, 168, 1, 56}, 0}})
      sync_state = :sys.get_state(sync_server)
      assert sync_state.registry.refs == %{}
      assert sync_state.registry.monitors == %{}
      assert sync_state.provisional_handoffs == %{}
      assert sync_state.provisional_monitors == %{}
      assert MapSet.size(sync_state.backend_state.active) == 0
      refute_event()

      # 2. Async pending watch: abandon_call arrives BEFORE pending_reply -> cancel_pending + cancel late handle.
      async_server = start_server(pending_ops: [:watch_host])
      tok_before = make_ref()
      tag1 = make_ref()

      send(
        async_server,
        {:"$gen_call", {self(), tag1},
         {:with_deadline_token, deadline, tok_before,
          {:watch_host, "race-async-1.local", [owner: self()]}}}
      )

      assert_receive {:mock_backend, {:pending_started, :watch_host, backend_tok1, _}}
      assert :ok = Server.abandon_call(async_server, tok_before)
      assert_receive {:mock_backend, {:backend_cancel_pending, ^backend_tok1, 1}}

      send(async_server, {:mock_pending_reply, backend_tok1, {:handle, "/watch/late-1"}})
      assert_receive {:mock_backend, {:backend_cancel, "/watch/late-1", 1}}

      # 3. Async pending watch: pending_reply + event arrive BEFORE abandon_call ->
      # provisional cancel + zero stray events.
      tok_after = make_ref()
      tag2 = make_ref()

      send(
        async_server,
        {:"$gen_call", {self(), tag2},
         {:with_deadline_token, deadline, tok_after,
          {:watch_host, "race-async-2.local", [owner: self()]}}}
      )

      assert_receive {:mock_backend, {:pending_started, :watch_host, backend_tok2, _}}
      send(async_server, {:mock_pending_reply, backend_tok2, {:handle, "/watch/late-2"}})
      send(async_server, {:mock_event, "/watch/late-2", {:address_added, ip, 0}})
      assert_receive {^tag2, {:zeroconf_handoff, ^tok_after, {:ok, _ref}}}

      _ = :sys.get_state(async_server)
      refute_event()

      assert :ok = Server.abandon_call(async_server, tok_after)
      assert_receive {:mock_backend, {:backend_cancel, "/watch/late-2", 1}}

      async_state = :sys.get_state(async_server)
      assert async_state.registry.refs == %{}
      assert async_state.registry.monitors == %{}
      assert async_state.pending == %{}
      assert async_state.pending_monitors == %{}
      assert async_state.abandoned_pending == %{}
      assert async_state.provisional_handoffs == %{}
      assert async_state.provisional_monitors == %{}
      refute_event()
    end

    test "handles timeout and caller death cleanly when backend omits optional cancel_pending/2" do
      defmodule PendingWithoutCancelBackend do
        @behaviour Zeroconf.Backend

        @impl true
        def init(_opts), do: {:ok, %{next: 1}}
        @impl true
        def register_service(_opts, st), do: {:error, :collision, st}
        @impl true
        def update_service_txt(_h, _txt, st), do: {:ok, st}
        @impl true
        def register_alias(_h, _ip, _opts, st), do: {:error, :collision, st}
        @impl true
        def register_record(_r, _opts, st), do: {:error, :collision, st}
        @impl true
        def update_record(_h, _rd, _opts, st), do: {:ok, st}
        @impl true
        def browse_services(_t, _opts, st), do: {:ok, st.next, %{st | next: st.next + 1}}
        @impl true
        def browse_service_types(_opts, st), do: {:ok, st.next, %{st | next: st.next + 1}}
        @impl true
        def browse_domains(_opts, st), do: {:ok, st.next, %{st | next: st.next + 1}}
        @impl true
        def watch_record(_n, _t, _opts, st), do: {:ok, st.next, %{st | next: st.next + 1}}
        @impl true
        def resolve_service_meta(_i, _opts, st),
          do: {:pending, {:tok, st.next}, %{st | next: st.next + 1}}

        @impl true
        def watch_host(_h, _opts, st), do: {:ok, st.next, %{st | next: st.next + 1}}
        @impl true
        def resolve_address(_ip, _opts, st),
          do: {:pending, {:tok, st.next}, %{st | next: st.next + 1}}

        @impl true
        def cancel(_h, st), do: {:ok, st}
        @impl true
        def handle_info(_msg, st), do: {:ok, [], st}
        @impl true
        def terminate(_reason, _st), do: :ok
      end

      {:ok, server} = Server.start_link(backend: PendingWithoutCancelBackend)

      assert {:error, %Error{reason: :timeout, detail: :resolve_address}} =
               Server.resolve_address(server, {10, 0, 0, 1}, timeout: 20)

      caller =
        spawn(fn ->
          Server.resolve_address(server, {10, 0, 0, 2}, timeout: :infinity)
        end)

      wait_until(fn -> map_size(:sys.get_state(server).pending) == 1 end)
      Process.exit(caller, :kill)
      wait_until(fn -> map_size(:sys.get_state(server).pending) == 0 end)
    end
  end

  describe "terminal backend events" do
    test "repeated terminal failures under one long-lived owner retire refs, release the owner monitor, and skip backend.cancel/2" do
      server = start_server()
      err = Error.new(:collision, :late_collision)

      # 1. Six consecutive terminal failures with no other handles held:
      # each failure delivers once, empties registry + monitors, and never invokes cancel/2.
      retired_refs =
        for i <- 1..6 do
          {ref, id} =
            case rem(i, 3) do
              0 ->
                assert {:ok, ref, _svc} =
                         Server.register_service(server,
                           name: "Svc-#{i}",
                           type: "_http._tcp",
                           port: 4000 + i
                         )

                assert_receive {:mock_backend, {:register_service, _}}
                {ref, i}

              1 ->
                assert {:ok, ref} = Server.browse_services(server, "_http._tcp")
                assert_receive {:mock_backend, {:handle_allocated, :browse_services, id}}
                {ref, id}

              2 ->
                assert {:ok, ref} = Server.watch_host(server, "host-#{i}.local")
                assert_receive {:mock_backend, {:handle_allocated, :watch_host, id, _, _}}
                {ref, id}
            end

          send(server, {:mock_terminal_event, id, {:error, err}})
          assert_receive {^ref, {:error, ^err}}

          state = :sys.get_state(server)
          assert state.registry.refs == %{}
          assert state.registry.backend_refs == %{}
          assert state.registry.owners == %{}
          assert state.registry.monitors == %{}
          assert state.provisional_handoffs == %{}
          assert state.provisional_monitors == %{}
          assert state.backend_state.cancelled == []
          assert state.backend_state.cancel_counts == %{}

          ref
        end

      # Explicit cancel after terminal retirement returns :not_found without calling backend.cancel/2.
      for ref <- retired_refs do
        assert {:error, :not_found} = Zeroconf.cancel(server, ref)
      end

      refute_receive {:mock_backend, {:backend_cancel, _, _}}
      assert :sys.get_state(server).backend_state.cancelled == []

      # 2. Repeated terminal failures while the same owner holds 1 live handle:
      # only the live handle and its single owner monitor remain.
      assert {:ok, live_ref} = Server.browse_services(server, "_live._tcp")
      assert_receive {:mock_backend, {:handle_allocated, :browse_services, live_id}}

      for _ <- 1..5 do
        assert {:ok, failing_ref} = Server.browse_services(server, "_fail._tcp")
        assert_receive {:mock_backend, {:handle_allocated, :browse_services, failing_id}}
        send(server, {:mock_terminal_event, failing_id, {:error, err}})
        assert_receive {^failing_ref, {:error, ^err}}
      end

      state = :sys.get_state(server)
      assert map_size(state.registry.refs) == 1
      assert Map.has_key?(state.registry.refs, live_ref)
      assert map_size(state.registry.owners) == 1
      assert map_size(state.registry.monitors) == 1
      assert state.backend_state.cancelled == []

      inst = %Instance{name: "Alive", type: "_live._tcp", domain: "local", interface_index: 0}
      send(server, {:mock_event, live_id, {:service_added, inst}})
      assert_receive {^live_ref, {:service_added, ^inst}}

      assert :ok = Zeroconf.cancel(server, live_ref)
      assert_receive {:mock_backend, {:backend_cancel, ^live_id, 1}}
      assert :sys.get_state(server).registry.refs == %{}
      assert :sys.get_state(server).registry.monitors == %{}
    end

    test "retiring one of two handles keeps the shared owner monitor active for the live handle" do
      server = start_server()
      test_pid = self()

      owner =
        spawn(fn ->
          loop = fn loop ->
            receive do
              {r, _} = msg when is_reference(r) ->
                send(test_pid, {:owner_received, msg})
                loop.(loop)
            end
          end

          loop.(loop)
        end)

      assert {:ok, ref1} = Server.browse_services(server, "_http._tcp", owner: owner)
      assert_receive {:mock_backend, {:handle_allocated, :browse_services, id1}}

      assert {:ok, ref2} = Server.browse_services(server, "_ssh._tcp", owner: owner)
      assert_receive {:mock_backend, {:handle_allocated, :browse_services, id2}}

      err = Error.new(:daemon_error, :bad_subtype)
      send(server, {:mock_terminal_event, id1, {:error, err}})
      assert_receive {:owner_received, {^ref1, {:error, ^err}}}

      state = :sys.get_state(server)
      refute Map.has_key?(state.registry.refs, ref1)
      assert Map.has_key?(state.registry.refs, ref2)
      assert map_size(state.registry.owners) == 1
      assert map_size(state.registry.monitors) == 1
      refute_receive {:mock_backend, {:backend_cancel, ^id1, _}}

      # Explicit cancel of already-retired ref1 returns :not_found without calling backend.cancel/2.
      assert {:error, :not_found} = Zeroconf.cancel(server, ref1)
      refute_receive {:mock_backend, {:backend_cancel, ^id1, _}}

      # Handle 2 still receives events normally.
      inst = %Instance{name: "SSH", type: "_ssh._tcp", domain: "local", interface_index: 1}
      send(server, {:mock_event, id2, {:service_added, inst}})
      assert_receive {:owner_received, {^ref2, {:service_added, ^inst}}}

      # When owner exits, only handle 2 is cancelled via backend.cancel/2.
      Process.exit(owner, :kill)
      assert_receive {:mock_backend, {:backend_cancel, ^id2, 1}}
      _ = :sys.get_state(server)
      refute_receive {:mock_backend, {:backend_cancel, ^id1, _}}

      final_state = :sys.get_state(server)
      assert final_state.registry.refs == %{}
      assert final_state.registry.backend_refs == %{}
      assert final_state.registry.owners == %{}
      assert final_state.registry.monitors == %{}
    end

    test "delivers terminal notification exactly once and drops duplicate or late events" do
      server = start_server()

      assert {:ok, ref} = Server.browse_services(server, "_http._tcp")
      assert_receive {:mock_backend, {:handle_allocated, :browse_services, id}}

      inst = %Instance{name: "Web", type: "_http._tcp", domain: "local", interface_index: 0}
      err = Error.new(:daemon_error, :browse_failed)

      # Single batch containing a live event, terminal error, duplicate terminal error, and late event.
      send(
        server,
        {:mock_events,
         [
           {:event, id, {:service_added, inst}},
           {:terminal_event, id, {:error, err}},
           {:terminal_event, id, {:error, err}},
           {:event, id, {:service_removed, inst}}
         ]}
      )

      # Additional separate late messages after retirement.
      send(server, {:mock_terminal_event, id, {:error, err}})
      send(server, {:mock_event, id, :all_for_now})

      assert_receive {^ref, {:service_added, ^inst}}
      assert_receive {^ref, {:error, ^err}}

      _ = :sys.get_state(server)
      refute_receive {^ref, _}
      refute_receive {:mock_backend, {:backend_cancel, ^id, _}}

      assert {:error, :not_found} = Zeroconf.cancel(server, ref)
      refute_receive {:mock_backend, {:backend_cancel, ^id, _}}
    end

    test "recoverable {:event, handle, {:error, err}} delivers error while leaving handle active, usable, and cancellable" do
      server = start_server()

      assert {:ok, svc_ref, _svc} =
               Server.register_service(server, name: "Web", type: "_http._tcp", port: 4000)

      assert_receive {:mock_backend, {:register_service, _}}

      rec = %Record{name: "myalias.local", type: :txt, rdata: <<3, "a=1">>, ttl: 120}
      assert {:ok, rec_ref} = Server.register_record(server, rec)
      assert_receive {:mock_backend, {:register_record, ^rec, _}}

      recoverable_err = Error.new(:daemon_error, :update_rejected)
      send(server, {:mock_event, 1, {:error, recoverable_err}})
      send(server, {:mock_event, 2, {:error, recoverable_err}})

      assert_receive {^svc_ref, {:error, ^recoverable_err}}
      assert_receive {^rec_ref, {:error, ^recoverable_err}}

      # Handles remain tracked and usable for updates and subsequent events.
      state = :sys.get_state(server)
      assert Map.has_key?(state.registry.refs, svc_ref)
      assert Map.has_key?(state.registry.refs, rec_ref)
      assert map_size(state.registry.monitors) == 1

      assert :ok = Server.update_service_txt(server, svc_ref, [{"v", "2"}])
      assert_receive {:mock_backend, {:update_service_txt, 1, [{"v", "2"}]}}

      assert :ok = Server.update_record(server, rec_ref, <<3, "a=2">>, ttl: 300)
      assert_receive {:mock_backend, {:update_record, 2, <<3, "a=2">>, _}}

      # Handles remain explicitly cancellable.
      assert :ok = Zeroconf.cancel(server, svc_ref)
      assert_receive {:mock_backend, {:backend_cancel, 1, 1}}

      assert :ok = Zeroconf.cancel(server, rec_ref)
      assert_receive {:mock_backend, {:backend_cancel, 2, 1}}

      final_state = :sys.get_state(server)
      assert final_state.registry.refs == %{}
      assert final_state.registry.monitors == %{}
    end

    test "terminal event arriving while handle is provisional delivers on ack and drops late events" do
      server = start_server(pending_ops: [:browse_services])
      live_owner = self()

      browse_task =
        Task.async(fn ->
          Server.browse_services(server, "_http._tcp", [owner: live_owner], :infinity)
        end)

      assert_receive {:mock_backend, {:pending_started, :browse_services, tok, _}}

      inst = %Instance{name: "PreFail", type: "_http._tcp", domain: "local", interface_index: 0}
      err = Error.new(:daemon_error, :bad_subtype)

      # Queue completion, a live event, a terminal error, and a late event together so all
      # are processed before the caller's :ack_handoff cast arrives.
      :sys.suspend(server)
      send(server, {:mock_pending_reply, tok, {:handle, "/browse/prov-term"}})
      send(server, {:mock_event, "/browse/prov-term", {:service_added, inst}})
      send(server, {:mock_terminal_event, "/browse/prov-term", {:error, err}})
      send(server, {:mock_event, "/browse/prov-term", {:service_removed, inst}})
      send(server, {:mock_terminal_event, "/browse/prov-term", {:error, err}})
      :sys.resume(server)

      assert {:ok, ref} = Task.await(browse_task, 1_000)

      assert_receive {^ref, {:service_added, ^inst}}
      assert_receive {^ref, {:error, ^err}}

      state = :sys.get_state(server)
      assert state.registry.refs == %{}
      assert state.registry.backend_refs == %{}
      assert state.registry.owners == %{}
      assert state.registry.monitors == %{}
      assert state.provisional_handoffs == %{}
      assert state.provisional_monitors == %{}
      refute_receive {^ref, _}
      legacy_tag = :zeroconf
      refute_receive {^legacy_tag, ^ref, _}
      refute_receive {:mock_backend, {:backend_cancel, "/browse/prov-term", _}}

      assert {:error, :not_found} = Zeroconf.cancel(server, ref)
      refute_receive {:mock_backend, {:backend_cancel, "/browse/prov-term", _}}
    end

    test "terminal event arriving for an abandoned or unacked provisional handle delivers zero events and skips backend.cancel/2" do
      err = Error.new(:daemon_error, :immediate_failure)

      # 1. Caller abandons via abandon_call/2 after terminal event already retired the handle.
      sync_server = start_server(watch_host_events: [{:terminal, {:error, err}}])
      call_token = make_ref()
      deadline = {:monotonic, System.monotonic_time(:millisecond) + 5_000, false}

      assert {:zeroconf_handoff, ^call_token, {:ok, ref}} =
               GenServer.call(
                 sync_server,
                 {:with_deadline_token, deadline, call_token,
                  {:watch_host, "prov-abandon.local", [owner: self()]}},
                 :infinity
               )

      assert_receive {:mock_backend, {:handle_allocated, :watch_host, sync_id, _, _}}

      # Wait until MockBackend's scheduled terminal event has been processed while provisional.
      pre_abandon = :sys.get_state(sync_server)
      assert pre_abandon.registry.refs == %{}
      assert pre_abandon.registry.monitors == %{}
      assert map_size(pre_abandon.provisional_handoffs) == 1
      refute_receive {^ref, _}

      # Caller abandons -> provisional entry cleared, zero messages delivered, no backend.cancel/2.
      assert :ok = Server.abandon_call(sync_server, call_token)

      post_abandon = :sys.get_state(sync_server)
      assert post_abandon.registry.refs == %{}
      assert post_abandon.registry.monitors == %{}
      assert post_abandon.provisional_handoffs == %{}
      assert post_abandon.provisional_monitors == %{}
      refute_receive {^ref, _}
      refute_receive {:mock_backend, {:backend_cancel, ^sync_id, _}}

      # 2. Distinct caller crashes without acking after terminal event already retired the handle.
      live_owner = self()
      crash_server = start_server(watch_host_events: [{:terminal, {:error, err}}])

      {unacked_caller, caller_mon} =
        spawn_monitor(fn ->
          {:zeroconf_handoff, _tok, {:ok, _ref}} =
            GenServer.call(
              crash_server,
              {:with_deadline, :infinity, {:watch_host, "prov-crash.local", [owner: live_owner]}},
              :infinity
            )

          # Let the server process the terminal event before exiting unacked.
          _ = :sys.get_state(crash_server)
          :ok
        end)

      assert_receive {:mock_backend, {:handle_allocated, :watch_host, crash_id, _, _}}
      assert_receive {:DOWN, ^caller_mon, :process, ^unacked_caller, :normal}

      wait_until(fn ->
        state = :sys.get_state(crash_server)
        state.provisional_handoffs == %{} and state.provisional_monitors == %{}
      end)

      post_crash = :sys.get_state(crash_server)
      assert post_crash.registry.refs == %{}
      assert post_crash.registry.monitors == %{}
      assert post_crash.provisional_handoffs == %{}
      assert post_crash.provisional_monitors == %{}
      refute_event()
      refute_receive {:mock_backend, {:backend_cancel, ^crash_id, _}}
    end

    @tag :capture_log
    test "daemon disconnect {:stop, ...} with {:terminal_event, ...} flushes to both active and provisional handles" do
      Process.flag(:trap_exit, true)
      server = start_server(pending_ops: [:browse_services])
      mon = Process.monitor(server)
      live_owner = self()

      # Create one committed active handle via register_service (sync) and one provisional browse handle (async).
      assert {:ok, active_ref, _svc} =
               Server.register_service(server, name: "Active", type: "_http._tcp", port: 4000)

      assert_receive {:mock_backend, {:register_service, _}}

      browse_task =
        Task.async(fn ->
          Server.browse_services(server, "_http._tcp", [owner: live_owner], :infinity)
        end)

      assert_receive {:mock_backend, {:pending_started, :browse_services, tok, _}}
      disconnect_err = Error.new(:disconnected, :eof)

      :sys.suspend(server)
      send(server, {:mock_pending_reply, tok, {:handle, "/browse/stop-term"}})

      send(
        server,
        {:mock_stop, {:disconnected, :eof},
         [
           {:terminal_event, 1, {:error, disconnect_err}},
           {:terminal_event, "/browse/stop-term", {:error, disconnect_err}}
         ]}
      )

      :sys.resume(server)

      assert {:ok, prov_ref} = Task.await(browse_task, 1_000)
      assert_receive {^active_ref, {:error, ^disconnect_err}}
      assert_receive {^prov_ref, {:error, ^disconnect_err}}
      assert_receive {:DOWN, ^mon, :process, ^server, {:disconnected, :eof}}
      legacy_tag = :zeroconf
      refute_receive {^legacy_tag, _, _}
    end

    test "batched pending completion + terminal failure skips backend.cancel/2 for timed-out caller, dead caller, and dead explicit owner" do
      server = start_server(pending_ops: [:browse_services, :register_service])
      err = Error.new(:daemon_error, :retired_in_batch)
      svc = %Service{name: "BatchSvc", type: "_http._tcp", domain: "local", port: 4000}

      # 1. Timed-out callers (abandoned pending) with {:handle, _} and {:service_registered, _, _}.
      assert {:error, %Error{reason: :timeout, detail: :browse_services}} =
               Server.browse_services(server, "_http._tcp", [], 20)

      assert_receive {:mock_backend, {:pending_started, :browse_services, tok_timeout_h, _}}
      assert_receive {:mock_backend, {:backend_cancel_pending, ^tok_timeout_h, 1}}

      assert {:error, %Error{reason: :timeout, detail: :register_service}} =
               Server.register_service(
                 server,
                 [name: "BatchSvc", type: "_http._tcp", port: 4000],
                 20
               )

      assert_receive {:mock_backend, {:pending_started, :register_service, tok_timeout_s, _}}
      assert_receive {:mock_backend, {:backend_cancel_pending, ^tok_timeout_s, 1}}

      # Also include a third timed-out pending whose handle is NOT terminally retired in the batch
      # to confirm live orphaned handles are still cancelled.
      assert {:error, %Error{reason: :timeout, detail: :browse_services}} =
               Server.browse_services(server, "_live-orphan._tcp", [], 20)

      assert_receive {:mock_backend, {:pending_started, :browse_services, tok_timeout_live, _}}
      assert_receive {:mock_backend, {:backend_cancel_pending, ^tok_timeout_live, 1}}

      send(
        server,
        {:mock_events,
         [
           {:pending_reply, tok_timeout_h, {:handle, "/batch/timeout-h"}},
           {:terminal_event, "/batch/timeout-h", {:error, err}},
           {:pending_reply, tok_timeout_s, {:service_registered, "/batch/timeout-s", svc}},
           {:terminal_event, "/batch/timeout-s", {:error, err}},
           {:pending_reply, tok_timeout_live, {:handle, "/batch/timeout-live"}}
         ]}
      )

      assert_receive {:mock_backend, {:backend_cancel, "/batch/timeout-live", 1}}
      _ = :sys.get_state(server)
      refute_receive {:mock_backend, {:backend_cancel, "/batch/timeout-h", _}}
      refute_receive {:mock_backend, {:backend_cancel, "/batch/timeout-s", _}}

      # 2. In-flight expired monotonic deadline (before timer fires) for {:handle, _} and {:service_registered, _, _}.
      t_exp_h = Task.async(fn -> Server.browse_services(server, "_http._tcp", [], 25) end)
      assert_receive {:mock_backend, {:pending_started, :browse_services, tok_exp_h, _}}

      t_exp_s =
        Task.async(fn ->
          Server.register_service(server, [name: "BatchSvc", type: "_http._tcp", port: 4000], 25)
        end)

      assert_receive {:mock_backend, {:pending_started, :register_service, tok_exp_s, _}}

      :sys.suspend(server)

      send(
        server,
        {:mock_events,
         [
           {:pending_reply, tok_exp_h, {:handle, "/batch/exp-h"}},
           {:terminal_event, "/batch/exp-h", {:error, err}},
           {:pending_reply, tok_exp_s, {:service_registered, "/batch/exp-s", svc}},
           {:terminal_event, "/batch/exp-s", {:error, err}}
         ]}
      )

      Process.sleep(45)
      :sys.resume(server)

      assert {:error, %Error{reason: :timeout, detail: :browse_services}} =
               Task.await(t_exp_h, 1_000)

      assert {:error, %Error{reason: :timeout, detail: :register_service}} =
               Task.await(t_exp_s, 1_000)

      _ = :sys.get_state(server)
      refute_receive {:mock_backend, {:backend_cancel, "/batch/exp-h", _}}
      refute_receive {:mock_backend, {:backend_cancel, "/batch/exp-s", _}}

      # 3. Dead callers (both abandoned after :DOWN and suspended race before :DOWN)
      # for {:handle, _} and {:service_registered, _, _}.
      dead_caller_h = spawn(fn -> Server.browse_services(server, "_http._tcp", [], :infinity) end)
      assert_receive {:mock_backend, {:pending_started, :browse_services, tok_dead_h, _}}
      Process.exit(dead_caller_h, :kill)
      assert_receive {:mock_backend, {:backend_cancel_pending, ^tok_dead_h, 1}}

      dead_caller_s =
        spawn(fn ->
          Server.register_service(
            server,
            [name: "BatchSvc", type: "_http._tcp", port: 4000],
            :infinity
          )
        end)

      assert_receive {:mock_backend, {:pending_started, :register_service, tok_dead_s, _}}
      Process.exit(dead_caller_s, :kill)
      assert_receive {:mock_backend, {:backend_cancel_pending, ^tok_dead_s, 1}}

      send(
        server,
        {:mock_events,
         [
           {:pending_reply, tok_dead_h, {:handle, "/batch/dead-h"}},
           {:terminal_event, "/batch/dead-h", {:error, err}},
           {:pending_reply, tok_dead_s, {:service_registered, "/batch/dead-s", svc}},
           {:terminal_event, "/batch/dead-s", {:error, err}}
         ]}
      )

      race_caller_h = spawn(fn -> Server.browse_services(server, "_http._tcp", [], :infinity) end)
      assert_receive {:mock_backend, {:pending_started, :browse_services, tok_race_h, _}}

      race_caller_s =
        spawn(fn ->
          Server.register_service(
            server,
            [name: "BatchSvc", type: "_http._tcp", port: 4000],
            :infinity
          )
        end)

      assert_receive {:mock_backend, {:pending_started, :register_service, tok_race_s, _}}

      :sys.suspend(server)

      send(
        server,
        {:mock_events,
         [
           {:pending_reply, tok_race_h, {:handle, "/batch/race-h"}},
           {:terminal_event, "/batch/race-h", {:error, err}},
           {:pending_reply, tok_race_s, {:service_registered, "/batch/race-s", svc}},
           {:terminal_event, "/batch/race-s", {:error, err}}
         ]}
      )

      Process.exit(race_caller_h, :kill)
      Process.exit(race_caller_s, :kill)

      wait_until(fn ->
        not Process.alive?(race_caller_h) and not Process.alive?(race_caller_s)
      end)

      :sys.resume(server)

      _ = :sys.get_state(server)
      refute_receive {:mock_backend, {:backend_cancel, "/batch/dead-h", _}}
      refute_receive {:mock_backend, {:backend_cancel, "/batch/dead-s", _}}
      refute_receive {:mock_backend, {:backend_cancel, "/batch/race-h", _}}
      refute_receive {:mock_backend, {:backend_cancel, "/batch/race-s", _}}

      # 4. Dead explicit owner for {:handle, _} and {:service_registered, _, _}.
      dead_owner = spawn(fn -> Process.sleep(:infinity) end)

      t_owner_h =
        Task.async(fn ->
          Server.browse_services(server, "_http._tcp", [owner: dead_owner], :infinity)
        end)

      assert_receive {:mock_backend, {:pending_started, :browse_services, tok_owner_h, _}}

      t_owner_s =
        Task.async(fn ->
          Server.register_service(
            server,
            [name: "BatchSvc", type: "_http._tcp", port: 4000, owner: dead_owner],
            :infinity
          )
        end)

      assert_receive {:mock_backend, {:pending_started, :register_service, tok_owner_s, _}}

      Process.exit(dead_owner, :kill)
      wait_until(fn -> not Process.alive?(dead_owner) end)

      send(
        server,
        {:mock_events,
         [
           {:pending_reply, tok_owner_h, {:handle, "/batch/owner-h"}},
           {:terminal_event, "/batch/owner-h", {:error, err}},
           {:pending_reply, tok_owner_s, {:service_registered, "/batch/owner-s", svc}},
           {:terminal_event, "/batch/owner-s", {:error, err}}
         ]}
      )

      assert {:error, %Error{reason: :invalid_state, detail: :owner_down}} =
               Task.await(t_owner_h, 1_000)

      assert {:error, %Error{reason: :invalid_state, detail: :owner_down}} =
               Task.await(t_owner_s, 1_000)

      final_state = :sys.get_state(server)
      assert final_state.registry.refs == %{}
      assert final_state.registry.monitors == %{}
      assert final_state.pending == %{}
      assert final_state.abandoned_pending == %{}
      assert final_state.provisional_handoffs == %{}
      assert final_state.provisional_monitors == %{}
      assert final_state.backend_state.cancelled == ["/batch/timeout-live"]
      refute_receive {:mock_backend, {:backend_cancel, _, _}}
    end

    test "reversed batch [{:terminal_event, ...}, {:pending_reply, ...}] retires handle once and releases monitors for live caller" do
      server = start_server(pending_ops: [:browse_services, :register_service])
      err1 = Error.new(:daemon_error, :first_terminal)
      err2 = Error.new(:daemon_error, :second_terminal)
      svc = %Service{name: "RevSvc", type: "_http._tcp", domain: "local", port: 4000}
      live_owner = self()

      # 1. Provisional handoff path (caller != owner): both {:handle, _} and {:service_registered, _, _}.
      t_handle =
        Task.async(fn ->
          Server.browse_services(server, "_http._tcp", [owner: live_owner], :infinity)
        end)

      assert_receive {:mock_backend, {:pending_started, :browse_services, tok_h, _}}

      t_svc =
        Task.async(fn ->
          Server.register_service(
            server,
            [name: "RevSvc", type: "_http._tcp", port: 4000, owner: live_owner],
            :infinity
          )
        end)

      assert_receive {:mock_backend, {:pending_started, :register_service, tok_s, _}}

      # Emit duplicate terminal events BEFORE pending_reply (and a trailing one after) to prove
      # only the first terminal event is delivered once per handle.
      send(
        server,
        {:mock_events,
         [
           {:terminal_event, "/rev/handle", {:error, err1}},
           {:terminal_event, "/rev/handle", {:error, err2}},
           {:pending_reply, tok_h, {:handle, "/rev/handle"}},
           {:terminal_event, "/rev/handle", {:error, err2}},
           {:terminal_event, "/rev/svc", {:error, err1}},
           {:pending_reply, tok_s, {:service_registered, "/rev/svc", svc}}
         ]}
      )

      assert {:ok, ref_h} = Task.await(t_handle, 1_000)
      assert {:ok, ref_s, ^svc} = Task.await(t_svc, 1_000)

      assert_receive {^ref_h, {:error, ^err1}}
      assert_receive {^ref_s, {:error, ^err1}}

      # Wait for :ack_handoff casts to complete and verify zero refs, zero monitors, zero cancels.
      wait_until(fn ->
        state = :sys.get_state(server)
        state.provisional_handoffs == %{} and state.provisional_monitors == %{}
      end)

      state = :sys.get_state(server)
      assert state.registry.refs == %{}
      assert state.registry.backend_refs == %{}
      assert state.registry.owners == %{}
      assert state.registry.monitors == %{}
      assert {:monitors, []} = Process.info(server, :monitors)
      assert state.backend_state.cancelled == []

      refute_receive {^ref_h, _}
      refute_receive {^ref_s, _}
      assert {:error, :not_found} = Zeroconf.cancel(server, ref_h)
      assert {:error, :not_found} = Zeroconf.cancel(server, ref_s)
      refute_receive {:mock_backend, {:backend_cancel, _, _}}

      # 2. Direct non-provisional path (caller === owner, :infinity): {:handle, _} and {:service_registered, _, _}.
      test_pid = self()

      direct_owner =
        spawn(fn ->
          {:ok, d_ref_h} = Server.browse_services(server, "_http._tcp", [], :infinity)
          send(test_pid, {:direct_handle_ref, d_ref_h})

          {:ok, d_ref_s, _} =
            Server.register_service(
              server,
              [name: "RevSvc", type: "_http._tcp", port: 4000],
              :infinity
            )

          send(test_pid, {:direct_svc_ref, d_ref_s})

          receive do
            {^d_ref_h, {:error, ^err1}} -> send(test_pid, :got_direct_h_err)
          end

          receive do
            {^d_ref_s, {:error, ^err1}} -> send(test_pid, :got_direct_s_err)
          end

          receive do
            {r, _} = extra when is_reference(r) -> send(test_pid, {:unexpected_extra, extra})
          after
            50 -> send(test_pid, :direct_done)
          end
        end)

      assert_receive {:mock_backend, {:pending_started, :browse_services, d_tok_h, _}}

      send(
        server,
        {:mock_events,
         [
           {:terminal_event, "/rev/direct-h", {:error, err1}},
           {:pending_reply, d_tok_h, {:handle, "/rev/direct-h"}}
         ]}
      )

      assert_receive {:direct_handle_ref, d_ref_h}
      assert_receive {:mock_backend, {:pending_started, :register_service, d_tok_s, _}}

      send(
        server,
        {:mock_events,
         [
           {:terminal_event, "/rev/direct-s", {:error, err1}},
           {:pending_reply, d_tok_s, {:service_registered, "/rev/direct-s", svc}}
         ]}
      )

      assert_receive {:direct_svc_ref, d_ref_s}, 1_000
      assert_receive :got_direct_h_err, 1_000
      assert_receive :got_direct_s_err, 1_000
      assert_receive :direct_done, 1_000
      refute_receive {:unexpected_extra, _}

      final_state = :sys.get_state(server)
      assert final_state.registry.refs == %{}
      assert final_state.registry.owners == %{}
      assert final_state.registry.monitors == %{}
      assert {:monitors, []} = Process.info(server, :monitors)
      assert final_state.backend_state.cancelled == []
      assert {:error, :not_found} = Zeroconf.cancel(server, d_ref_h)
      assert {:error, :not_found} = Zeroconf.cancel(server, d_ref_s)
      refute_receive {:mock_backend, {:backend_cancel, _, _}}

      wait_until(fn -> not Process.alive?(direct_owner) end)
    end
  end

  describe "strict option and portable range validation" do
    test "rejects unknown and duplicate top-level options on start_link while preserving backend_opts" do
      Process.flag(:trap_exit, true)

      assert {:error, %Error{reason: :invalid_option, detail: {:unknown_option, :notify}}} =
               Server.start_link(backend: MockBackend, notify: self())

      assert {:error, %Error{reason: :invalid_option, detail: {:duplicate_option, :backend}}} =
               Server.start_link(backend: MockBackend, backend: MinimalBackend)

      assert {:error, %Error{reason: :invalid_option, detail: {:name, "not_an_atom"}}} =
               Server.start_link(backend: MockBackend, name: "not_an_atom")

      refute_receive {:mock_backend, {:backend_init, _}}

      # Arbitrary backend-specific keys inside :backend_opts are preserved verbatim
      server = start_server(custom_backend_flag: :enabled)
      assert Process.alive?(server)
      assert :ok = GenServer.stop(server, :normal)
    end

    test "rejects unknown keys, duplicate keys, and external :deadline across all operations before calling backend" do
      server = start_server()
      ip = {192, 168, 1, 50}
      inst = %Instance{name: "Web", type: "_http._tcp"}
      rec = %Record{name: "host.local", type: :txt, rdata: <<3, "k=v">>}

      assert {:ok, rec_ref} = Server.register_record(server, rec)
      assert_receive {:mock_backend, {:register_record, ^rec, _}}

      assert {:error, %Error{reason: :invalid_option, detail: {:unknown_option, :interfce_index}}} =
               Server.register_service(server,
                 name: "App",
                 type: "_http._tcp",
                 port: 4000,
                 interfce_index: 4
               )

      assert {:error, %Error{reason: :invalid_option, detail: {:unknown_option, :deadline}}} =
               Server.register_service(server,
                 name: "App",
                 type: "_http._tcp",
                 port: 4000,
                 deadline: 1_000
               )

      assert {:error, %Error{reason: :invalid_option, detail: {:unknown_option, :interfce_index}}} =
               Server.register_alias(server, "a.local", ip, interfce_index: 4)

      assert {:error, %Error{reason: :invalid_option, detail: {:unknown_option, :ownr}}} =
               Server.register_record(server, rec, ownr: self())

      assert {:error, %Error{reason: :invalid_option, detail: {:unknown_option, :tll}}} =
               Server.update_record(server, rec_ref, <<3, "k=2">>, tll: 60)

      assert {:error, %Error{reason: :invalid_option, detail: {:unknown_option, :subtypes}}} =
               Server.browse_services(server, "_http._tcp", subtypes: ["_admin"])

      assert {:error, %Error{reason: :invalid_option, detail: {:unknown_option, :subtype}}} =
               Server.browse_service_types(server, subtype: "_admin")

      assert {:error, %Error{reason: :invalid_option, detail: {:unknown_option, :subtype}}} =
               Server.browse_domains(server, subtype: "_admin")

      assert {:error, %Error{reason: :invalid_option, detail: {:unknown_option, :subtype}}} =
               Server.watch_record(server, "host.local", :txt, subtype: "_admin")

      assert {:error, %Error{reason: :invalid_option, detail: {:unknown_option, :subtype}}} =
               Server.register_service(server,
                 name: "App",
                 type: "_http._tcp",
                 port: 4000,
                 subtype: "_admin"
               )

      assert {:error, %Error{reason: :invalid_option, detail: {:unknown_option, :family}}} =
               Server.browse_service_types(server, family: :inet)

      assert {:error, %Error{reason: :invalid_option, detail: {:unknown_option, :domain}}} =
               Server.browse_domains(server, domain: "local")

      assert {:error, %Error{reason: :invalid_option, detail: {:unknown_option, :clas}}} =
               Server.watch_record(server, "host.local", :txt, clas: :in)

      assert {:error, %Error{reason: :invalid_option, detail: {:unknown_option, :famly}}} =
               Server.watch_host(server, "host.local", famly: :inet)

      assert {:error,
              %Error{reason: :invalid_option, detail: {:unknown_option, :interface_index}}} =
               Server.resolve_service_meta(server, inst, interface_index: 2)

      assert {:error, %Error{reason: :invalid_option, detail: {:unknown_option, :family}}} =
               Server.resolve_address(server, ip, family: :inet)

      assert {:error, %Error{reason: :invalid_option, detail: {:duplicate_option, :ttl}}} =
               Server.register_alias(server, "a.local", ip, ttl: 60, ttl: 120)

      assert {:error, %Error{reason: :invalid_option, detail: {:duplicate_option, :timeout}}} =
               Server.resolve_service_meta(server, inst, timeout: 100, timeout: 200)

      assert {:error, %Error{reason: :invalid_option, detail: {:opts, :bad}}} =
               Server.register_service(server, :bad)

      assert {:error, %Error{reason: :invalid_option, detail: {:opts, :bad}}} =
               Server.browse_services(server, "_http._tcp", :bad)

      refute_receive {:mock_backend, {:register_service, _}}
      refute_receive {:mock_backend, {:register_alias, _, _, _}}
      refute_receive {:mock_backend, {:register_record, _, _}}
      refute_receive {:mock_backend, {:update_record, _, _, _}}
      refute_receive {:mock_backend, {:browse_services, _, _}}
      refute_receive {:mock_backend, {:browse_service_types, _}}
      refute_receive {:mock_backend, {:browse_domains, _}}
      refute_receive {:mock_backend, {:watch_record, _, _, _}}
      refute_receive {:mock_backend, {:watch_host, _, _}}
      refute_receive {:mock_backend, {:resolve_service_meta, _, _}}
      refute_receive {:mock_backend, {:resolve_address, _, _}}

      assert :ok = Server.cancel(server, rec_ref)
    end

    test "enforces portable TTL, RDATA size, RR type/class, and uint32 interface_index ranges" do
      server = start_server()
      ip = {192, 168, 1, 50}
      rec = %Record{name: "host.local", type: :txt, rdata: <<3, "k=v">>, ttl: 120}

      assert {:ok, rec_ref} = Server.register_record(server, rec)
      assert_receive {:mock_backend, {:register_record, ^rec, _}}

      # Publication TTL must be 1..0xFFFF_FFFF
      assert {:error, %Error{reason: :invalid_option, detail: {:ttl, 0}}} =
               Server.register_alias(server, "a.local", ip, ttl: 0)

      assert {:error, %Error{reason: :invalid_option, detail: {:ttl, 0x1_0000_0000}}} =
               Server.register_alias(server, "a.local", ip, ttl: 0x1_0000_0000)

      assert {:error, %Error{reason: :invalid_option, detail: {:ttl, 0}}} =
               Server.register_record(server, %{rec | ttl: 0})

      assert {:error, %Error{reason: :invalid_option, detail: {:ttl, nil}}} =
               Server.register_record(server, %{rec | ttl: nil})

      assert {:error, %Error{reason: :invalid_option, detail: {:ttl, 0}}} =
               Server.update_record(server, rec_ref, <<3, "k=2">>, ttl: 0)

      # Reconfirm accepts nil and 0 observed TTLs, rejects negative and > uint32
      nil_ttl_rec = %{rec | ttl: nil}
      zero_ttl_rec = %{rec | ttl: 0}
      assert :ok = Server.reconfirm_record(server, nil_ttl_rec)
      assert_receive {:mock_backend, {:reconfirm_record, ^nil_ttl_rec}}
      assert :ok = Server.reconfirm_record(server, zero_ttl_rec)
      assert_receive {:mock_backend, {:reconfirm_record, ^zero_ttl_rec}}

      assert {:error, %Error{reason: :invalid_option, detail: {:ttl, -1}}} =
               Server.reconfirm_record(server, %{rec | ttl: -1})

      assert {:error, %Error{reason: :invalid_option, detail: {:ttl, 0x1_0000_0000}}} =
               Server.reconfirm_record(server, %{rec | ttl: 0x1_0000_0000})

      # RDATA > 65_535 bytes rejected
      oversized = :binary.copy(<<0>>, 65_536)

      assert {:error, %Error{reason: :invalid_option, detail: {:rdata, :too_long}}} =
               Server.register_record(server, %{rec | rdata: oversized})

      assert {:error, %Error{reason: :invalid_option, detail: {:rdata, :too_long}}} =
               Server.update_record(server, rec_ref, oversized)

      assert {:error, %Error{reason: :invalid_option, detail: {:rdata, :too_long}}} =
               Server.reconfirm_record(server, %{rec | rdata: oversized})

      # RR type 0 and class 0 rejected; interface_index > uint32 rejected
      assert {:error, %Error{reason: :invalid_option, detail: {:type, 0}}} =
               Server.watch_record(server, "host.local", 0)

      assert {:error, %Error{reason: :invalid_option, detail: {:class, 0}}} =
               Server.watch_record(server, "host.local", :txt, class: 0)

      assert {:error, %Error{reason: :invalid_option, detail: {:interface_index, 0x1_0000_0000}}} =
               Server.browse_services(server, "_http._tcp", interface_index: 0x1_0000_0000)

      refute_receive {:mock_backend, {:register_alias, _, _, _}}
      refute_receive {:mock_backend, {:register_record, _, _}}
      refute_receive {:mock_backend, {:update_record, _, _, _}}
      refute_receive {:mock_backend, {:watch_record, _, _, _}}
      refute_receive {:mock_backend, {:browse_services, _, _}}

      assert :ok = Server.cancel(server, rec_ref)
    end
  end

  describe "continuous discovery deadlines and batch marker suppression" do
    test "suppresses :all_for_now and :done on all four discovery ops while preserving them for watch_host and watch_record_until" do
      server = start_server()
      inst1 = %Instance{name: "First", type: "_http._tcp", domain: "local", interface_index: 0}
      inst2 = %Instance{name: "Second", type: "_http._tcp", domain: "local", interface_index: 0}
      rec1 = %Record{name: "app.local", type: :txt, rdata: <<3, "a=1">>}
      rec2 = %Record{name: "app.local", type: :txt, rdata: <<3, "a=2">>}

      assert {:ok, s_ref} = Server.browse_services(server, "_http._tcp")
      assert_receive {:mock_backend, {:handle_allocated, :browse_services, s_id}}

      assert {:ok, t_ref} = Server.browse_service_types(server)
      assert_receive {:mock_backend, {:handle_allocated, :browse_service_types, t_id}}

      assert {:ok, d_ref} = Server.browse_domains(server)
      assert_receive {:mock_backend, {:handle_allocated, :browse_domains, d_id}}

      assert {:ok, w_ref} = Server.watch_record(server, "app.local", :txt)
      assert_receive {:mock_backend, {:handle_allocated, :watch_record, w_id, _, _, _}}

      # Multiple :all_for_now and :done markers are never delivered and never end the watch
      send(
        server,
        {:mock_events,
         [
           {:event, s_id, {:service_added, inst1}},
           {:event, s_id, :all_for_now},
           {:event, s_id, :done},
           {:event, s_id, :all_for_now},
           {:event, s_id, {:service_added, inst2}},
           {:event, t_id, :all_for_now},
           {:event, t_id, :done},
           {:event, t_id, {:service_type_added, "_http._tcp", "local", 0}},
           {:event, d_id, :all_for_now},
           {:event, d_id, :done},
           {:event, d_id, {:domain_added, "local", 0}},
           {:event, w_id, {:record_added, rec1}},
           {:event, w_id, :all_for_now},
           {:event, w_id, :done},
           {:event, w_id, {:record_added, rec2}}
         ]}
      )

      assert_receive {^s_ref, {:service_added, ^inst1}}
      assert_receive {^s_ref, {:service_added, ^inst2}}
      assert_receive {^t_ref, {:service_type_added, "_http._tcp", "local", 0}}
      assert_receive {^d_ref, {:domain_added, "local", 0}}
      assert_receive {^w_ref, {:record_added, ^rec1}}
      assert_receive {^w_ref, {:record_added, ^rec2}}

      # Internal watch_host and watch_record_until still preserve :all_for_now and :done
      assert {:ok, h_ref} = Server.watch_host(server, "app.local")
      assert_receive {:mock_backend, {:handle_allocated, :watch_host, h_id, _, _}}

      assert {:ok, q_ref} =
               Server.watch_record_until(server, "app.local", :txt, [], :infinity)

      assert_receive {:mock_backend, {:handle_allocated, :watch_record, q_id, _, _, _}}

      send(
        server,
        {:mock_events,
         [
           {:event, h_id, :all_for_now},
           {:event, h_id, :done},
           {:event, q_id, :all_for_now},
           {:event, q_id, :done}
         ]}
      )

      assert_receive {^h_ref, :all_for_now}
      assert_receive {^h_ref, :done}
      assert_receive {^q_ref, :all_for_now}
      assert_receive {^q_ref, :done}

      for ref <- [s_ref, t_ref, d_ref, w_ref, h_ref, q_ref] do
        assert :ok = Server.cancel(server, ref)
      end

      refute_event(30)
      state = :sys.get_state(server)
      assert state.registry.refs == %{}
      assert state.handle_meta == %{}
    end

    test "timeout: 0 deterministically fails setup with :timeout without opening backend handles or sending {ref, :timeout}" do
      for pending_ops <- [
            [],
            [:browse_services, :browse_service_types, :browse_domains, :watch_record]
          ] do
        server = start_server(pending_ops: pending_ops)

        assert {:error, %Error{reason: :timeout, detail: :browse_services}} =
                 Server.browse_services(server, "_http._tcp", timeout: 0)

        assert {:error, %Error{reason: :timeout, detail: :browse_service_types}} =
                 Server.browse_service_types(server, timeout: 0)

        assert {:error, %Error{reason: :timeout, detail: :browse_domains}} =
                 Server.browse_domains(server, timeout: 0)

        assert {:error, %Error{reason: :timeout, detail: :watch_record}} =
                 Server.watch_record(server, "app.local", :txt, timeout: 0)

        refute_receive {:mock_backend, {:browse_services, _, _}}, 20
        refute_receive {:mock_backend, {:browse_service_types, _}}, 20
        refute_receive {:mock_backend, {:browse_domains, _}}, 20
        refute_receive {:mock_backend, {:watch_record, _, _, _}}, 20
        refute_event(30)

        state = :sys.get_state(server)
        assert state.registry.refs == %{}
        assert state.handle_meta == %{}
      end
    end

    test "one monotonic deadline covers async setup plus active lifetime and never resets on events" do
      server = start_server(pending_ops: [:browse_services])
      inst = %Instance{name: "Busy", type: "_http._tcp", domain: "local", interface_index: 0}

      test_pid = self()
      t0 = System.monotonic_time(:millisecond)

      task =
        Task.async(fn ->
          Server.browse_services(server, "_http._tcp", owner: test_pid, timeout: 140)
        end)

      assert_receive {:mock_backend, {:pending_started, :browse_services, token, opts}}, 500
      # :timeout is not leaked into backend opts; :deadline is propagated
      refute Keyword.has_key?(opts |> elem(1), :timeout)
      assert is_integer(opts |> elem(1) |> Keyword.fetch!(:deadline))

      # Consume 60ms during setup before completing handle
      Process.sleep(60)
      send(server, {:mock_pending_reply, token, {:handle, :async_browse_1}})
      assert {:ok, ref} = Task.await(task, 500)

      # Flood events during remaining ~80ms; deadline must not reset
      feeder =
        spawn_link(fn ->
          Stream.iterate(1, &(&1 + 1))
          |> Enum.each(fn _ ->
            send(server, {:mock_event, :async_browse_1, {:service_added, inst}})
            Process.sleep(5)
          end)
        end)

      assert_receive {^ref, :timeout}, 400
      elapsed = System.monotonic_time(:millisecond) - t0
      Process.unlink(feeder)
      Process.exit(feeder, :kill)

      assert elapsed >= 120
      assert elapsed < 350

      assert_receive {:mock_backend, {:backend_cancel, :async_browse_1, 1}}, 200
      assert {:error, :not_found} = Server.cancel(server, ref)

      # Drain any pre-timeout service_added events and ensure no second :timeout arrives
      drain_service_added = fn loop ->
        receive do
          {^ref, {:service_added, ^inst}} -> loop.(loop)
          {^ref, :timeout} -> flunk("duplicate :timeout received")
        after
          50 -> :ok
        end
      end

      drain_service_added.(drain_service_added)

      state = :sys.get_state(server)
      assert state.registry.refs == %{}
      assert state.registry.monitors == %{}
      assert state.handle_meta == %{}
    end

    test "setup timeout returns {:error, %Error{reason: :timeout}} without sending {ref, :timeout}" do
      server = start_server(pending_ops: [:browse_services])

      assert {:error, %Error{reason: :timeout, detail: :browse_services}} =
               Server.browse_services(server, "_http._tcp", timeout: 40)

      assert_receive {:mock_backend, {:pending_started, :browse_services, token, _}}, 200
      assert_receive {:mock_backend, {:backend_cancel_pending, ^token, 1}}, 200
      refute_event(80)

      state = :sys.get_state(server)
      assert state.registry.refs == %{}
      assert state.handle_meta == %{}
    end

    test "guards against post-expiry event delivery when event arrives before handle timeout message" do
      server = start_server()
      inst = %Instance{name: "LateEvent", type: "_http._tcp", domain: "local", interface_index: 0}

      assert {:ok, ref} = Server.browse_services(server, "_http._tcp", timeout: 40)
      assert_receive {:mock_backend, {:handle_allocated, :browse_services, id}}

      # Suspend server, queue a backend event FIRST, wait past the 40ms deadline, then resume.
      # The queued backend event is processed ahead of {:zeroconf_handle_timeout, ref} and must
      # trigger expiry with {ref, :timeout} instead of delivering the post-deadline event.
      :sys.suspend(server)
      send(server, {:mock_event, id, {:service_added, inst}})
      Process.sleep(80)
      :sys.resume(server)

      assert_receive {^ref, :timeout}, 500
      assert_receive {:mock_backend, {:backend_cancel, ^id, 1}}, 500
      refute_receive {^ref, {:service_added, ^inst}}, 50
      refute_receive {^ref, :timeout}, 50

      state = :sys.get_state(server)
      assert state.registry.refs == %{}
      assert state.registry.monitors == %{}
      assert state.handle_meta == %{}
    end

    test "explicit cancel, owner death, and terminal backend error prevent later {ref, :timeout}" do
      server = start_server()
      err = Error.new(:daemon_error, :fatal)

      # 1. Explicit cancel
      assert {:ok, r_cancel} = Server.browse_services(server, "_http._tcp", timeout: 60)
      assert_receive {:mock_backend, {:handle_allocated, :browse_services, id_cancel}}
      assert :ok = Server.cancel(server, r_cancel)
      assert_receive {:mock_backend, {:backend_cancel, ^id_cancel, 1}}

      # 2. Owner death
      owner = spawn(fn -> Process.sleep(:infinity) end)

      assert {:ok, _r_down} =
               Server.browse_domains(server, owner: owner, timeout: 60)

      assert_receive {:mock_backend, {:handle_allocated, :browse_domains, id_down}}
      Process.exit(owner, :kill)
      assert_receive {:mock_backend, {:backend_cancel, ^id_down, 1}}, 200

      # 3. Terminal backend error
      assert {:ok, r_err} = Server.watch_record(server, "app.local", :txt, timeout: 60)
      assert_receive {:mock_backend, {:handle_allocated, :watch_record, id_err, _, _, _}}
      send(server, {:mock_terminal_event, id_err, {:error, err}})
      assert_receive {^r_err, {:error, ^err}}, 200

      # Wait past all 60ms deadlines: no :timeout messages and no extra cancels
      refute_receive {_, :timeout}, 120
      refute_receive {:mock_backend, {:backend_cancel, ^id_err, _}}, 20

      state = :sys.get_state(server)
      assert state.registry.refs == %{}
      assert state.registry.monitors == %{}
      assert state.handle_meta == %{}
    end

    test "provisional handoff expiry buffers {ref, :timeout} for acking caller and discards on abandoned call" do
      # 1. Caller acks handoff after expiry -> owner receives {ref, :timeout} once
      server1 = start_server()
      test_pid = self()

      {owner1, _mon1} =
        spawn_monitor(fn ->
          receive do
            {ref, :timeout} -> send(test_pid, {:owner1_timeout, ref})
          end
        end)

      # Use raw :with_deadline_token so we control when :ack_handoff is sent
      deadline1 = {:monotonic, System.monotonic_time(:millisecond) + 30, false}
      token1 = make_ref()

      assert {:zeroconf_handoff, ^token1, {:ok, ref1}} =
               GenServer.call(
                 server1,
                 {:with_deadline_token, deadline1, token1,
                  {:browse_services, "_http._tcp", [owner: owner1, timeout: 30]}}
               )

      assert_receive {:mock_backend, {:handle_allocated, :browse_services, id1}}
      # Wait for handle expiry BEFORE sending :ack_handoff
      assert_receive {:mock_backend, {:backend_cancel, ^id1, 1}}, 300
      refute_receive {:owner1_timeout, _}, 30

      GenServer.cast(server1, {:ack_handoff, token1})
      assert_receive {:owner1_timeout, ^ref1}, 300

      state1 = :sys.get_state(server1)
      assert state1.registry.refs == %{}
      assert state1.handle_meta == %{}
      assert state1.provisional_handoffs == %{}
      assert state1.provisional_monitors == %{}

      # 2. Caller abandons handoff after expiry -> owner receives nothing, backend cancelled once
      server2 = start_server()

      {owner2, _mon2} =
        spawn_monitor(fn ->
          receive do
            msg -> send(test_pid, {:owner2_unexpected, msg})
          end
        end)

      deadline2 = {:monotonic, System.monotonic_time(:millisecond) + 30, false}
      token2 = make_ref()

      assert {:zeroconf_handoff, ^token2, {:ok, _ref2}} =
               GenServer.call(
                 server2,
                 {:with_deadline_token, deadline2, token2,
                  {:browse_services, "_http._tcp", [owner: owner2, timeout: 30]}}
               )

      assert_receive {:mock_backend, {:handle_allocated, :browse_services, id2}}
      assert_receive {:mock_backend, {:backend_cancel, ^id2, 1}}, 300

      GenServer.cast(server2, {:abandon_call, token2})
      _ = :sys.get_state(server2)
      refute_receive {:owner2_unexpected, _}, 50
      refute_receive {:mock_backend, {:backend_cancel, ^id2, 2}}, 50

      Process.exit(owner2, :kill)
      state2 = :sys.get_state(server2)
      assert state2.registry.refs == %{}
      assert state2.handle_meta == %{}
      assert state2.provisional_handoffs == %{}
      assert state2.provisional_monitors == %{}
    end

    test "independent refs in the same owner have independent deadlines and shared monitor cleanup" do
      server = start_server()
      inst = %Instance{name: "StillAlive", type: "_ssh._tcp", domain: "local", interface_index: 0}

      assert {:ok, ref1} = Server.browse_services(server, "_http._tcp", timeout: 50)
      assert_receive {:mock_backend, {:handle_allocated, :browse_services, id1}}

      assert {:ok, ref2} = Server.browse_services(server, "_ssh._tcp", timeout: 180)
      assert_receive {:mock_backend, {:handle_allocated, :browse_services, id2}}

      # ref1 expires first; ref2 keeps working and owner monitor stays active
      assert_receive {^ref1, :timeout}, 300
      assert_receive {:mock_backend, {:backend_cancel, ^id1, 1}}, 200
      refute_receive {^ref2, :timeout}, 20

      state_mid = :sys.get_state(server)
      assert map_size(state_mid.registry.refs) == 1
      assert map_size(state_mid.registry.monitors) == 1
      assert map_size(state_mid.handle_meta) == 1

      send(server, {:mock_event, id2, {:service_added, inst}})
      assert_receive {^ref2, {:service_added, ^inst}}, 100

      # ref2 expires later and releases the last owner monitor
      assert_receive {^ref2, :timeout}, 400
      assert_receive {:mock_backend, {:backend_cancel, ^id2, 1}}, 200

      state_end = :sys.get_state(server)
      assert state_end.registry.refs == %{}
      assert state_end.registry.monitors == %{}
      assert state_end.handle_meta == %{}
    end

    test "skips backend.cancel/2 when post-expiry event shares a batch with {:terminal_event, handle, _}" do
      server = start_server()
      err = Error.new(:daemon_error, :retired_in_batch)

      assert {:ok, ref} = Server.browse_services(server, "_http._tcp", timeout: 40)
      assert_receive {:mock_backend, {:handle_allocated, :browse_services, id}}

      :sys.suspend(server)

      send(
        server,
        {:mock_events, [{:event, id, :all_for_now}, {:terminal_event, id, {:error, err}}]}
      )

      Process.sleep(80)
      :sys.resume(server)

      assert_receive {^ref, :timeout}, 500
      refute_receive {:mock_backend, {:backend_cancel, ^id, _}}, 50
      refute_receive {^ref, {:error, _}}, 50
      refute_receive {^ref, :timeout}, 50

      state = :sys.get_state(server)
      assert state.registry.refs == %{}
      assert state.registry.monitors == %{}
      assert state.handle_meta == %{}
      assert state.backend_state.cancel_counts == %{}
    end

    test "suspended server bounds finite and zero-timeout message-mode discovery setup without grace delay or handle leaks" do
      server = start_server()
      :sys.suspend(server)

      t0 = System.monotonic_time(:millisecond)

      assert {:error, %Error{reason: :timeout, detail: :browse_services}} =
               Zeroconf.browse_services(server, "_http._tcp", into: self(), timeout: 40)

      elapsed_finite = System.monotonic_time(:millisecond) - t0
      assert elapsed_finite < 500

      t1 = System.monotonic_time(:millisecond)

      assert {:error, %Error{reason: :timeout, detail: :browse_services}} =
               Zeroconf.browse_services(server, "_http._tcp", into: self(), timeout: 0)

      elapsed_zero = System.monotonic_time(:millisecond) - t1
      assert elapsed_zero < 200

      :sys.resume(server)

      state = :sys.get_state(server)
      assert state.registry.refs == %{}
      assert state.registry.monitors == %{}
      assert state.handle_meta == %{}
      assert state.pending == %{}
      assert state.pending_monitors == %{}
      assert state.provisional_handoffs == %{}
      assert state.provisional_monitors == %{}
      assert MapSet.size(state.backend_state.active) == 0

      refute_receive {:mock_backend, {:browse_services, _, _}}, 30
      refute_event(30)
    end

    defmodule SlowViaRegistry do
      def whereis_name({:delay, pid, delay_ms}) do
        Process.sleep(delay_ms)
        pid
      end

      def whereis_name({:latch, notify_pid}) do
        send(notify_pid, {:via_lookup_pid, self()})

        receive do
          :never_released -> :undefined
        end
      end

      def whereis_name({:agent, agent}) do
        Agent.get(agent, & &1)
      end
    end

    test "killing caller during a blocked :via lookup in message mode terminates the lookup worker promptly" do
      test_pid = self()

      {caller, caller_mon} =
        spawn_monitor(fn ->
          Zeroconf.browse_services(
            {:via, SlowViaRegistry, {:latch, test_pid}},
            "_kill-via._tcp",
            into: test_pid,
            timeout: 5_000
          )
        end)

      assert_receive {:via_lookup_pid, lookup_pid}, 500
      lookup_mon = Process.monitor(lookup_pid)

      Process.exit(caller, :kill)
      assert_receive {:DOWN, ^caller_mon, :process, ^caller, :killed}, 500
      assert_receive {:DOWN, ^lookup_mon, :process, ^lookup_pid, :killed}, 500
      refute Process.alive?(lookup_pid)
    end

    test "message-mode finite discovery bounds slow :via lookups and pins PID across registry reassignment" do
      # 1. 120ms :via lookup on 40ms timeout returns :timeout promptly without opening a watch
      server = start_server()
      t0 = System.monotonic_time(:millisecond)

      assert {:error, %Error{reason: :timeout, detail: :browse_services}} =
               Zeroconf.browse_services(
                 {:via, SlowViaRegistry, {:delay, server, 120}},
                 "_slow-via._tcp",
                 into: self(),
                 timeout: 40
               )

      assert System.monotonic_time(:millisecond) - t0 < 200
      refute_receive {:mock_backend, {:browse_services, "_slow-via._tcp", _}}, 30

      # 2. Slow :via lookup + suspended server shares one remaining budget
      :sys.suspend(server)
      t1 = System.monotonic_time(:millisecond)

      assert {:error, %Error{reason: :timeout, detail: :browse_services}} =
               Zeroconf.browse_services(
                 {:via, SlowViaRegistry, {:delay, server, 20}},
                 "_susp-via._tcp",
                 into: self(),
                 timeout: 60
               )

      assert System.monotonic_time(:millisecond) - t1 < 250
      :sys.resume(server)
      _ = :sys.get_state(server)
      refute_receive {:mock_backend, {:browse_services, "_susp-via._tcp", _}}, 30

      # 3. Registry reassignment during async setup still acks handoff on the original pinned PID
      server1 = start_server(pending_ops: [:browse_services])
      server2 = start_server()
      {:ok, agent} = Agent.start_link(fn -> server1 end)
      on_exit(fn -> if Process.alive?(agent), do: Agent.stop(agent) end)

      test_pid = self()
      inst = %Instance{name: "Pinned", type: "_pin._tcp", domain: "local", interface_index: 0}

      task =
        Task.async(fn ->
          Zeroconf.browse_services(
            {:via, SlowViaRegistry, {:agent, agent}},
            "_pin._tcp",
            into: test_pid,
            timeout: 500
          )
        end)

      assert_receive {:mock_backend, {:pending_started, :browse_services, token, _}}, 500

      # Reassign :via name to server2 BEFORE server1 replies with provisional handoff
      :ok = Agent.update(agent, fn _ -> server2 end)

      send(server1, {:mock_pending_reply, token, {:handle, :pinned_handle}})
      assert {:ok, ref} = Task.await(task, 500)

      # Provisional handoff must be acked on server1 (not sent to server2)
      wait_until(fn ->
        s1 = :sys.get_state(server1)
        s1.provisional_handoffs == %{} and s1.provisional_monitors == %{}
      end)

      send(server1, {:mock_event, :pinned_handle, {:service_added, inst}})
      assert_receive {^ref, {:service_added, ^inst}}, 200
      assert :ok = Server.cancel(server1, ref)

      s1_end = :sys.get_state(server1)
      assert s1_end.registry.refs == %{}
      assert s1_end.handle_meta == %{}

      s2_end = :sys.get_state(server2)
      assert s2_end.registry.refs == %{}
      assert s2_end.backend_state.next_id == 1
    end
  end

  describe "browse_services :subtype option" do
    test "forwards validated :subtype to backend when present and omits it when absent" do
      server = start_server()

      assert {:ok, ref_base} =
               Server.browse_services(server, "_zctest._tcp",
                 domain: "corp.",
                 interface_index: 2,
                 timeout: 500
               )

      assert_receive {:mock_backend, {:browse_services, "_zctest._tcp", base_opts}}
      assert base_opts[:domain] == "corp."
      assert base_opts[:interface_index] == 2
      assert is_integer(base_opts[:deadline])
      refute Keyword.has_key?(base_opts, :subtype)
      refute Keyword.has_key?(base_opts, :timeout)
      refute Keyword.has_key?(base_opts, :owner)

      assert {:ok, ref_sub} =
               Server.browse_services(server, "_zctest._tcp",
                 subtype: "_admin",
                 domain: "corp.",
                 interface_index: 2,
                 timeout: 500
               )

      assert_receive {:mock_backend, {:browse_services, "_zctest._tcp", sub_opts}}
      assert sub_opts[:subtype] == "_admin"
      assert sub_opts[:domain] == "corp."
      assert sub_opts[:interface_index] == 2
      assert is_integer(sub_opts[:deadline])
      assert_receive {:mock_backend, {:handle_allocated, :browse_services, id_base}}
      assert_receive {:mock_backend, {:handle_allocated, :browse_services, id_sub}}

      inst = %Instance{name: "Panel", type: "_zctest._tcp", domain: "corp.", interface_index: 2}
      send(server, {:mock_event, id_sub, {:service_added, inst}})
      assert_receive {^ref_sub, {:service_added, ^inst}}

      assert {:ok, %Service{name: "Panel", type: "_zctest._tcp"}} =
               Server.resolve_service_meta(server, inst)

      assert :ok = Server.cancel(server, ref_sub)
      assert_receive {:mock_backend, {:backend_cancel, ^id_sub, 1}}
      assert :ok = Server.cancel(server, ref_base)
      assert_receive {:mock_backend, {:backend_cancel, ^id_base, 1}}
    end

    test "rejects invalid :subtype and embedded native subtype syntax in type before touching backend" do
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
        assert {:error, %Error{reason: :invalid_option, detail: {:subtype, ^bad_subtype}}} =
                 Server.browse_services(server, "_zctest._tcp", subtype: bad_subtype)
      end

      assert {:error, %Error{reason: :invalid_option, detail: {:duplicate_option, :subtype}}} =
               Server.browse_services(server, "_zctest._tcp",
                 subtype: "_admin",
                 subtype: "_printer"
               )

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
        assert {:error, %Error{reason: :invalid_option, detail: {:type, ^bad_type}}} =
                 Server.browse_services(server, bad_type)
      end

      for type <- ["_dns-sd._udp", "_DnS-Sd._UDP."],
          subtype <- ["_services", "_SeRvIcEs"] do
        assert {:error, %Error{reason: :invalid_option, detail: {:subtype, ^subtype}}} =
                 Server.browse_services(server, type, subtype: subtype)
      end

      refute_receive {:mock_backend, {:browse_services, _, _}}

      # Legitimate base service types whose first label is _sub and _services on ordinary types are accepted
      for {service_type, opts} <- [
            {"_sub._tcp", []},
            {"_SuB._udp.", []},
            {"_http._tcp", [subtype: "_services"]}
          ] do
        assert {:ok, ref} = Server.browse_services(server, service_type, opts)
        assert_receive {:mock_backend, {:browse_services, ^service_type, _}}
        assert :ok = Server.cancel(server, ref)
      end
    end
  end

  defp wait_until(pred, attempts \\ 50)
  defp wait_until(_pred, 0), do: flunk("condition not met in time")

  defp wait_until(pred, attempts) do
    if pred.() do
      :ok
    else
      Process.sleep(5)
      wait_until(pred, attempts - 1)
    end
  end
end
