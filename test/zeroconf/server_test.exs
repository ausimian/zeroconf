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

      assert_receive {:zeroconf, ^ref, {:error, ^disconnect_err}}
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

      refute_receive {:mock_backend, {:resolve_service_meta, _, _}}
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
                      {:register_alias, "myalias.local", {192, 168, 1, 50},
                       [interface_index: 4, ttl: 60, shared: true]}}

      rec = %Record{name: "myalias.local", type: :txt, rdata: <<3, "a=1">>, ttl: 120}
      assert {:ok, rec_ref} = Server.register_record(server, rec, shared: false)
      assert_receive {:mock_backend, {:register_record, ^rec, [shared: false]}}

      assert :ok = Server.update_record(server, rec_ref, <<3, "a=2">>, ttl: 300)
      assert_receive {:mock_backend, {:update_record, 2, <<3, "a=2">>, [ttl: 300]}}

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
      assert_receive {:zeroconf, ^ref, {:service_added, ^inst}}

      send(server, {:mock_events, [{:event, b_id, :all_for_now}]})
      assert_receive {:zeroconf, ^ref, :all_for_now}

      assert :ok = Server.cancel(server, ref)
      assert_receive {:mock_backend, {:backend_cancel, ^b_id, 1}}

      # Late backend event for cancelled handle is silently dropped
      send(server, {:mock_event, b_id, {:service_removed, inst}})
      _ = :sys.get_state(server)
      refute_receive {:zeroconf, ^ref, _}
    end

    test "supports browse_service_types, browse_domains, watch_record, and watch_host" do
      server = start_server()

      assert {:ok, r1} = Server.browse_service_types(server)
      assert_receive {:mock_backend, {:handle_allocated, :browse_service_types, id1}}
      send(server, {:mock_event, id1, {:service_type_added, "_http._tcp", "local", 0}})
      assert_receive {:zeroconf, ^r1, {:service_type_added, "_http._tcp", "local", 0}}

      assert {:ok, r2} = Server.browse_domains(server, type: :register)
      assert_receive {:mock_backend, {:handle_allocated, :browse_domains, id2}}
      send(server, {:mock_event, id2, {:domain_added, "local", 0}})
      assert_receive {:zeroconf, ^r2, {:domain_added, "local", 0}}

      assert {:ok, r3} = Server.watch_record(server, "myalias.local", :txt)
      assert_receive {:mock_backend, {:handle_allocated, :watch_record, id3, _, _, _}}
      rec = %Record{name: "myalias.local", type: :txt, rdata: <<3, "k=v">>}
      send(server, {:mock_event, id3, {:record_added, rec}})
      assert_receive {:zeroconf, ^r3, {:record_added, ^rec}}

      assert {:ok, r4} = Server.watch_host(server, "myalias.local", family: :inet)
      assert_receive {:mock_backend, {:handle_allocated, :watch_host, id4, _, _}}
      send(server, {:mock_event, id4, {:address_added, {192, 168, 1, 50}, 4}})
      assert_receive {:zeroconf, ^r4, {:address_added, {192, 168, 1, 50}, 4}}

      for ref <- [r1, r2, r3, r4], do: assert(:ok = Server.cancel(server, ref))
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
      dead_owner = spawn(fn -> :ok end)
      ref = Process.monitor(dead_owner)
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
end
