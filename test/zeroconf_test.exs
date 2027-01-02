defmodule ZeroconfTest do
  use ExUnit.Case, async: true

  alias Zeroconf.{Error, Instance, Record, Service}
  alias Zeroconf.Test.{LayerDependencies, MinimalBackend, MockBackend}

  @external_resource Boundary.Mix.manifest_path("boundary_references")
  @external_resource Boundary.Mix.manifest_path("boundary_modules")
  @external_resource Path.join(Mix.Project.manifest_path(), "compile.elixir")

  test "loads root module and satisfies layer boundaries" do
    assert Code.ensure_loaded?(Zeroconf)
    assert :ok == LayerDependencies.check_architecture()
  end

  describe "OS backend auto-detection and start_link/1" do
    test "detect_backend/1 maps Linux to Zeroconf.Avahi and macOS to Zeroconf.Bonjour" do
      assert {:error, %Error{reason: :backend_not_loaded, detail: :"Elixir.Zeroconf.Avahi"}} =
               Zeroconf.detect_backend({:unix, :linux})

      assert {:error, %Error{reason: :backend_not_loaded, detail: :"Elixir.Zeroconf.Bonjour"}} =
               Zeroconf.detect_backend({:unix, :darwin})

      assert {:error, %Error{reason: :unsupported, detail: {:os_type, {:win32, :nt}}}} =
               Zeroconf.detect_backend({:win32, :nt})
    end

    test "returns clear %Zeroconf.Error{} when backend is missing or invalid" do
      assert {:error, %Error{reason: :backend_not_loaded, detail: NonExistentBackend}} =
               Zeroconf.start_link(backend: NonExistentBackend)

      assert {:error, %Error{reason: :invalid_option, detail: {:backend, "bad"}}} =
               Zeroconf.start_link(backend: "bad")

      assert {:error, %Error{reason: :invalid_option, detail: {:opts, :bad}}} =
               Zeroconf.start_link(:bad)

      assert {:error, %Error{reason: :invalid_option, detail: {:opts, [:bad]}}} =
               Zeroconf.start_link([:bad])

      improper = [{:backend, MockBackend} | :bad]

      assert {:error, %Error{reason: :invalid_option, detail: {:opts, ^improper}}} =
               Zeroconf.start_link(improper)

      assert {:error, %Error{reason: :invalid_option, detail: {:unknown_option, :backnd}}} =
               Zeroconf.start_link(backnd: MockBackend)

      assert {:error, %Error{reason: :invalid_option, detail: {:duplicate_option, :backend}}} =
               Zeroconf.start_link(backend: MockBackend, backend: MinimalBackend)

      assert {:error, %Error{reason: :invalid_option, detail: {:name, 123}}} =
               Zeroconf.start_link(name: 123, backend: MockBackend)

      assert {:error, %Error{reason: :invalid_option, detail: {:backend_opts, :bad}}} =
               Zeroconf.start_link(backend: MockBackend, backend_opts: :bad)
    end

    test "can be supervised via child_spec/1 with a registered name" do
      name = :"zeroconf_sup_test_#{System.unique_integer([:positive])}"

      spec = Zeroconf.child_spec(name: name, backend: MockBackend, backend_opts: [notify: self()])
      assert spec.id == name

      assert spec.start ==
               {Zeroconf, :start_link,
                [[name: name, backend: MockBackend, backend_opts: [notify: self()]]]}

      {:ok, sup} = Supervisor.start_link([spec], strategy: :one_for_one)
      assert_receive {:mock_backend, {:backend_init, _}}
      assert is_pid(GenServer.whereis(name))

      assert :ok = Supervisor.stop(sup, :normal)
      assert_receive {:mock_backend, {:backend_terminate, :shutdown}}
    end
  end

  describe "public facade end-to-end" do
    test "delegates publishing, browsing, resolution, streaming, and reconfirm_record" do
      ip = {192, 168, 1, 50}
      rec = %Record{name: "myalias.local", type: :txt, rdata: <<3, "k=v">>}

      {:ok, zc} =
        Zeroconf.start_link(
          backend: MockBackend,
          backend_opts: [
            notify: self(),
            watch_host_events: [{:address_added, ip, 4}, :done],
            watch_record_events: [{:record_added, rec}, :done],
            resolve_address_result: {:ok, "myalias.local"}
          ]
        )

      assert_receive {:mock_backend, {:backend_init, _}}

      # Publishing
      assert {:ok, sref, %Service{name: "Demo"}} =
               Zeroconf.register_service(zc, name: "Demo", type: "_http._tcp", port: 4000)

      assert :ok = Zeroconf.update_service_txt(zc, sref, [{"v", "2"}])
      assert :ok = Zeroconf.cancel(zc, sref)
      assert {:error, :not_found} = Zeroconf.cancel(zc, sref)

      assert {:ok, aref} = Zeroconf.register_alias(zc, "myalias.local", ip, interface_index: 4)
      assert :ok = Zeroconf.cancel(zc, aref)

      assert {:ok, rref} = Zeroconf.register_record(zc, rec)
      assert :ok = Zeroconf.update_record(zc, rref, <<3, "k=2">>, ttl: 60)
      assert :ok = Zeroconf.cancel(zc, rref)

      # Browsing & watching (lazy stream default + into: pid message mode)
      assert {:ok, b1} = Zeroconf.browse_services(zc, "_http._tcp", into: self())
      assert {:ok, b2} = Zeroconf.browse_service_types(zc, into: self())
      assert {:ok, b3} = Zeroconf.browse_domains(zc, into: self())
      assert {:ok, w1} = Zeroconf.watch_record(zc, "myalias.local", :txt, into: self())
      for ref <- [b1, b2, b3, w1], do: assert(:ok = Zeroconf.cancel(zc, ref))

      assert [{:record_added, ^rec}] =
               Zeroconf.watch_record(zc, "myalias.local", :txt) |> Enum.take(1)

      # Resolution & streams
      inst = %Instance{name: "Demo", type: "_http._tcp", domain: "local", interface_index: 4}
      assert {:ok, %Service{} = service} = Zeroconf.resolve_service(zc, inst, timeout: 500)
      assert [^ip] = Enum.to_list(service.addresses)

      assert {:ok, %Service{} = scoped_service} =
               Zeroconf.resolve_service(zc, inst, timeout: 500, scoped: true)

      assert [{^ip, 4}] = Enum.to_list(scoped_service.addresses)

      assert [^ip] = Zeroconf.resolve_host(zc, "myalias.local", timeout: 500) |> Enum.to_list()

      assert [{^ip, 4}] =
               Zeroconf.resolve_host(zc, "myalias.local", timeout: 500, scoped: true)
               |> Enum.to_list()

      assert [^rec] =
               Zeroconf.query_record(zc, "myalias.local", :txt, timeout: 500) |> Enum.to_list()

      assert {:ok, "myalias.local"} = Zeroconf.resolve_address(zc, ip, timeout: 500)

      # Optional reconfirm_record
      assert :ok = Zeroconf.reconfirm_record(zc, rec)

      {:ok, minimal} = Zeroconf.start_link(backend: MinimalBackend)
      assert {:error, %Error{reason: :unsupported}} = Zeroconf.reconfirm_record(minimal, rec)
    end
  end

  describe "discovery lazy stream mode (default)" do
    test "all four discovery functions are lazy, exclude :all_for_now and :done, re-enumerate, and clean up on halt" do
      inst1 = %Instance{name: "Web", type: "_http._tcp", domain: "local", interface_index: 1}
      inst2 = %Instance{name: "API", type: "_http._tcp", domain: "local", interface_index: 1}
      rec1 = %Record{name: "app.local", type: :txt, rdata: <<3, "v=1">>}
      rec2 = %Record{name: "app.local", type: :txt, rdata: <<3, "v=2">>}

      {:ok, zc} =
        Zeroconf.start_link(
          backend: MockBackend,
          backend_opts: [
            notify: self(),
            browse_services_events: [
              {:service_added, inst1},
              :all_for_now,
              :done,
              {:service_removed, inst1},
              :all_for_now,
              {:service_added, inst2}
            ],
            browse_service_types_events: [
              {:service_type_added, "_http._tcp", "local", 0},
              :all_for_now,
              :done,
              {:service_type_removed, "_http._tcp", "local", 0}
            ],
            browse_domains_events: [
              {:domain_added, "local", 0},
              :all_for_now,
              :done,
              {:domain_removed, "local", 0}
            ],
            watch_record_events: [
              {:record_added, rec1},
              :all_for_now,
              :done,
              {:record_removed, rec1},
              {:record_added, rec2}
            ]
          ]
        )

      assert_receive {:mock_backend, {:backend_init, _}}

      s_services = Zeroconf.browse_services(zc, "_http._tcp")
      s_types = Zeroconf.browse_service_types(zc)
      s_domains = Zeroconf.browse_domains(zc)
      s_records = Zeroconf.watch_record(zc, "app.local", :txt)

      # Zero backend calls before enumeration
      refute_receive {:mock_backend, {:browse_services, _, _}}
      refute_receive {:mock_backend, {:browse_service_types, _}}
      refute_receive {:mock_backend, {:browse_domains, _}}
      refute_receive {:mock_backend, {:watch_record, _, _, _}}

      assert [
               {:service_added, ^inst1},
               {:service_removed, ^inst1},
               {:service_added, ^inst2}
             ] = Enum.take(s_services, 3)

      assert_receive {:mock_backend, {:handle_allocated, :browse_services, id1}}
      assert_receive {:mock_backend, {:backend_cancel, ^id1, 1}}

      # Re-enumeration opens a fresh subscription
      assert [{:service_added, ^inst1}] = Enum.take(s_services, 1)
      assert_receive {:mock_backend, {:handle_allocated, :browse_services, id2}}
      assert id2 != id1
      assert_receive {:mock_backend, {:backend_cancel, ^id2, 1}}

      assert [
               {:service_type_added, "_http._tcp", "local", 0},
               {:service_type_removed, "_http._tcp", "local", 0}
             ] = Enum.take(s_types, 2)

      assert_receive {:mock_backend, {:handle_allocated, :browse_service_types, tid}}
      assert_receive {:mock_backend, {:backend_cancel, ^tid, 1}}

      assert [
               {:domain_added, "local", 0},
               {:domain_removed, "local", 0}
             ] = Enum.take(s_domains, 2)

      assert_receive {:mock_backend, {:handle_allocated, :browse_domains, did}}
      assert_receive {:mock_backend, {:backend_cancel, ^did, 1}}

      assert [
               {:record_added, ^rec1},
               {:record_removed, ^rec1},
               {:record_added, ^rec2}
             ] = Enum.take(s_records, 3)

      assert_receive {:mock_backend, {:handle_allocated, :watch_record, rid, _, _, _}}
      assert_receive {:mock_backend, {:backend_cancel, ^rid, 1}}

      state = :sys.get_state(zc)
      assert state.registry.refs == %{}
      assert state.registry.monitors == %{}
      assert state.handle_meta == %{}
    end

    test "raises %Zeroconf.Error{} on startup failure, runtime error event, and server disconnect" do
      err = Error.new(:daemon_error, :browse_failed)

      {:ok, fail_zc} =
        Zeroconf.start_link(
          backend: MockBackend,
          backend_opts: [browse_services_error: err]
        )

      stream = Zeroconf.browse_services(fail_zc, "_http._tcp")
      assert assert_raise(Error, fn -> Enum.to_list(stream) end) == err

      {:ok, rt_zc} =
        Zeroconf.start_link(
          backend: MockBackend,
          backend_opts: [notify: self(), browse_domains_events: [{:error, err}]]
        )

      assert_receive {:mock_backend, {:backend_init, _}}

      assert assert_raise(Error, fn ->
               Zeroconf.browse_domains(rt_zc) |> Enum.to_list()
             end) == err

      assert_receive {:mock_backend, {:backend_cancel, 1, 1}}

      Process.flag(:trap_exit, true)

      {:ok, disc_zc} =
        Zeroconf.start_link(
          backend: MockBackend,
          backend_opts: [notify: self()]
        )

      assert_receive {:mock_backend, {:backend_init, _}}

      task =
        Task.async(fn ->
          assert_raise Error, fn ->
            Zeroconf.browse_service_types(disc_zc) |> Enum.to_list()
          end
        end)

      assert_receive {:mock_backend, {:handle_allocated, :browse_service_types, _id}}
      assert :ok = GenServer.stop(disc_zc, :normal)
      raised = Task.await(task, 1_000)
      assert raised.reason == :disconnected
      assert raised.detail == :normal
      assert_receive {:EXIT, ^disc_zc, :normal}
    end
  end

  describe "discovery immediate message mode (`into: pid`)" do
    defmodule TestDiscoveryReceiver do
      use GenServer

      def start_link(zc, notify) do
        GenServer.start_link(__MODULE__, {zc, notify})
      end

      @impl GenServer
      def init({zc, notify}) do
        {:ok, ref} = Zeroconf.browse_services(zc, "_http._tcp", into: self())
        send(notify, {:subscribed, ref})
        {:ok, %{zc: zc, ref: ref, notify: notify}}
      end

      @impl GenServer
      def handle_info({ref, event}, %{ref: ref, notify: notify} = state) do
        send(notify, {:received_event, ref, event})
        {:noreply, state}
      end
    end

    test "subscribes immediately, delivers {ref, event}, and cancels via cancel/2 for all four functions" do
      inst = %Instance{name: "Web", type: "_http._tcp", domain: "local", interface_index: 0}
      rec = %Record{name: "app.local", type: :txt, rdata: <<3, "k=v">>}

      {:ok, zc} =
        Zeroconf.start_link(
          backend: MockBackend,
          backend_opts: [
            notify: self(),
            browse_services_events: [{:service_added, inst}],
            browse_service_types_events: [{:service_type_added, "_http._tcp", "local", 0}],
            browse_domains_events: [{:domain_added, "local", 0}],
            watch_record_events: [{:record_added, rec}]
          ]
        )

      assert_receive {:mock_backend, {:backend_init, _}}

      assert {:ok, sref} = Zeroconf.browse_services(zc, "_http._tcp", into: self())
      assert_receive {:mock_backend, {:handle_allocated, :browse_services, sid}}
      assert_receive {^sref, {:service_added, ^inst}}
      assert :ok = Zeroconf.cancel(zc, sref)
      assert {:error, :not_found} = Zeroconf.cancel(zc, sref)
      assert_receive {:mock_backend, {:backend_cancel, ^sid, 1}}

      assert {:ok, tref} = Zeroconf.browse_service_types(zc, into: self())
      assert_receive {:mock_backend, {:handle_allocated, :browse_service_types, tid}}
      assert_receive {^tref, {:service_type_added, "_http._tcp", "local", 0}}
      assert :ok = Zeroconf.cancel(zc, tref)
      assert_receive {:mock_backend, {:backend_cancel, ^tid, 1}}

      assert {:ok, dref} = Zeroconf.browse_domains(zc, into: self())
      assert_receive {:mock_backend, {:handle_allocated, :browse_domains, did}}
      assert_receive {^dref, {:domain_added, "local", 0}}
      assert :ok = Zeroconf.cancel(zc, dref)
      assert_receive {:mock_backend, {:backend_cancel, ^did, 1}}

      assert {:ok, wref} = Zeroconf.watch_record(zc, "app.local", :txt, into: self())
      assert_receive {:mock_backend, {:handle_allocated, :watch_record, wid, _, _, _}}
      assert_receive {^wref, {:record_added, ^rec}}
      assert :ok = Zeroconf.cancel(zc, wref)
      assert_receive {:mock_backend, {:backend_cancel, ^wid, 1}}
    end

    test "recipient pid owns the subscription and cleans up when recipient exits even when caller != pid" do
      inst = %Instance{name: "Remote", type: "_http._tcp", domain: "local", interface_index: 0}

      {:ok, zc} =
        Zeroconf.start_link(
          backend: MockBackend,
          backend_opts: [notify: self()]
        )

      assert_receive {:mock_backend, {:backend_init, _}}

      test_pid = self()

      {recipient, mon} =
        spawn_monitor(fn ->
          receive do
            {ref, event} ->
              send(test_pid, {:recipient_got, ref, event})

              receive do
                :stop -> :ok
              end
          end
        end)

      # Initiating caller (test_pid) differs from recipient
      assert {:ok, ref} = Zeroconf.browse_services(zc, "_http._tcp", into: recipient)
      assert_receive {:mock_backend, {:handle_allocated, :browse_services, id}}

      send(zc, {:mock_event, id, {:service_added, inst}})
      assert_receive {:recipient_got, ^ref, {:service_added, ^inst}}

      # Recipient exits while initiating caller stays alive -> subscription cancels automatically
      send(recipient, :stop)
      assert_receive {:DOWN, ^mon, :process, ^recipient, :normal}
      assert_receive {:mock_backend, {:backend_cancel, ^id, 1}}

      state = :sys.get_state(zc)
      assert state.registry.refs == %{}
      assert state.registry.monitors == %{}
    end

    test "works cleanly from a GenServer handle_info/2 callback" do
      inst = %Instance{name: "GS", type: "_http._tcp", domain: "local", interface_index: 0}

      {:ok, zc} =
        Zeroconf.start_link(
          backend: MockBackend,
          backend_opts: [notify: self()]
        )

      assert_receive {:mock_backend, {:backend_init, _}}

      {:ok, gs} = TestDiscoveryReceiver.start_link(zc, self())
      assert_receive {:subscribed, ref}
      assert_receive {:mock_backend, {:handle_allocated, :browse_services, id}}

      send(zc, {:mock_event, id, {:service_added, inst}})
      assert_receive {:received_event, ^ref, {:service_added, ^inst}}

      assert :ok = GenServer.stop(gs, :normal)
      assert_receive {:mock_backend, {:backend_cancel, ^id, 1}}
    end

    test "returns {:error, %Zeroconf.Error{}} on invalid :into or other options in message mode" do
      {:ok, zc} = Zeroconf.start_link(backend: MockBackend, backend_opts: [notify: self()])
      assert_receive {:mock_backend, {:backend_init, _}}

      for bad_into <- [:not_a_pid, nil, "pid", 123] do
        assert {:error, %Error{reason: :invalid_option, detail: {:into, ^bad_into}}} =
                 Zeroconf.browse_services(zc, "_http._tcp", into: bad_into)

        assert {:error, %Error{reason: :invalid_option, detail: {:into, ^bad_into}}} =
                 Zeroconf.browse_service_types(zc, into: bad_into)

        assert {:error, %Error{reason: :invalid_option, detail: {:into, ^bad_into}}} =
                 Zeroconf.browse_domains(zc, into: bad_into)

        assert {:error, %Error{reason: :invalid_option, detail: {:into, ^bad_into}}} =
                 Zeroconf.watch_record(zc, "app.local", :txt, into: bad_into)
      end

      assert {:error, %Error{reason: :invalid_option, detail: {:type, ""}}} =
               Zeroconf.browse_services(zc, "", into: self())

      assert {:error, %Error{reason: :invalid_option, detail: {:type, :bogus}}} =
               Zeroconf.watch_record(zc, "app.local", :bogus, into: self())

      assert {:error, %Error{reason: :invalid_option, detail: {:type, :bad}}} =
               Zeroconf.browse_domains(zc, type: :bad, into: self())

      refute_receive {:mock_backend, {:browse_services, _, _}}
      refute_receive {:mock_backend, {:browse_service_types, _}}
      refute_receive {:mock_backend, {:browse_domains, _}}
      refute_receive {:mock_backend, {:watch_record, _, _, _}}
    end

    test "returns {:error, %Zeroconf.Error{reason: :disconnected}} without crashing when server is unregistered or stopped" do
      missing = :"zeroconf_missing_into_#{System.unique_integer([:positive])}"

      {:ok, stopped} = Zeroconf.start_link(backend: MockBackend)
      assert :ok = GenServer.stop(stopped, :normal)

      for target <- [missing, stopped] do
        assert {:error, %Error{reason: :disconnected}} =
                 Zeroconf.browse_services(target, "_http._tcp", into: self())

        assert {:error, %Error{reason: :disconnected}} =
                 Zeroconf.browse_service_types(target, into: self())

        assert {:error, %Error{reason: :disconnected}} =
                 Zeroconf.browse_domains(target, into: self())

        assert {:error, %Error{reason: :disconnected}} =
                 Zeroconf.watch_record(target, "app.local", :txt, into: self())
      end
    end

    test "normalizes unstructured pending backend errors into {:error, %Zeroconf.Error{}} in message mode" do
      {:ok, zc} =
        Zeroconf.start_link(
          backend: MockBackend,
          backend_opts: [
            notify: self(),
            pending_ops: [
              :browse_services,
              :browse_service_types,
              :browse_domains,
              :watch_record
            ]
          ]
        )

      assert_receive {:mock_backend, {:backend_init, _}}

      calls = [
        {:browse_services, fn -> Zeroconf.browse_services(zc, "_http._tcp", into: self()) end},
        {:browse_service_types, fn -> Zeroconf.browse_service_types(zc, into: self()) end},
        {:browse_domains, fn -> Zeroconf.browse_domains(zc, into: self()) end},
        {:watch_record, fn -> Zeroconf.watch_record(zc, "app.local", :txt, into: self()) end}
      ]

      for {op, call} <- calls do
        task = Task.async(call)
        assert_receive {:mock_backend, {:pending_started, ^op, token, _}}, 500
        send(zc, {:mock_pending_reply, token, {:error, :collision}})

        assert {:error, %Error{reason: :daemon_error, detail: :collision}} =
                 Task.await(task, 1_000)
      end
    end
  end

  describe "migration from :owner to :into" do
    test "rejects :owner alone and combined with :into on all four discovery functions while keeping :owner on publishing" do
      {:ok, zc} = Zeroconf.start_link(backend: MockBackend, backend_opts: [notify: self()])
      assert_receive {:mock_backend, {:backend_init, _}}

      # :owner alone on discovery raises %Error{reason: :invalid_option, detail: {:unknown_option, :owner}}
      for call <- [
            fn -> Zeroconf.browse_services(zc, "_http._tcp", owner: self()) end,
            fn -> Zeroconf.browse_service_types(zc, owner: self()) end,
            fn -> Zeroconf.browse_domains(zc, owner: self()) end,
            fn -> Zeroconf.watch_record(zc, "app.local", :txt, owner: self()) end
          ] do
        err = assert_raise Error, call
        assert err.reason == :invalid_option
        assert err.detail == {:unknown_option, :owner}
      end

      # :owner combined with :into returns {:error, %Error{reason: :invalid_option, detail: {:unknown_option, :owner}}}
      assert {:error, %Error{reason: :invalid_option, detail: {:unknown_option, :owner}}} =
               Zeroconf.browse_services(zc, "_http._tcp", into: self(), owner: self())

      assert {:error, %Error{reason: :invalid_option, detail: {:unknown_option, :owner}}} =
               Zeroconf.browse_service_types(zc, into: self(), owner: self())

      assert {:error, %Error{reason: :invalid_option, detail: {:unknown_option, :owner}}} =
               Zeroconf.browse_domains(zc, into: self(), owner: self())

      assert {:error, %Error{reason: :invalid_option, detail: {:unknown_option, :owner}}} =
               Zeroconf.watch_record(zc, "app.local", :txt, into: self(), owner: self())

      # :owner still works on publishing functions
      owner_pid = spawn(fn -> Process.sleep(:infinity) end)
      on_exit(fn -> Process.exit(owner_pid, :kill) end)

      rec = %Record{name: "app.local", type: :txt, rdata: <<3, "k=v">>}

      assert {:ok, sref, %Service{}} =
               Zeroconf.register_service(zc,
                 name: "Owned",
                 type: "_http._tcp",
                 port: 4000,
                 owner: owner_pid
               )

      assert {:ok, aref} =
               Zeroconf.register_alias(zc, "owned.local", {192, 168, 1, 10}, owner: owner_pid)

      assert {:ok, rref} = Zeroconf.register_record(zc, rec, owner: owner_pid)

      for ref <- [sref, aref, rref], do: assert(:ok = Zeroconf.cancel(zc, ref))
    end
  end

  describe "continuous discovery timeouts (stream and into: pid)" do
    test "supports timeout: 0, finite timeout, and timeout: :infinity across all four functions in stream mode" do
      inst1 = %Instance{name: "Web", type: "_http._tcp", domain: "local", interface_index: 0}
      inst2 = %Instance{name: "Late", type: "_http._tcp", domain: "local", interface_index: 0}
      rec1 = %Record{name: "app.local", type: :txt, rdata: <<3, "k=1">>}
      rec2 = %Record{name: "app.local", type: :txt, rdata: <<3, "k=2">>}

      {:ok, zc} =
        Zeroconf.start_link(
          backend: MockBackend,
          backend_opts: [
            notify: self(),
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
          ]
        )

      assert_receive {:mock_backend, {:backend_init, _}}

      # timeout: 0 yields [] immediately without backend calls
      assert [] == Zeroconf.browse_services(zc, "_http._tcp", timeout: 0) |> Enum.to_list()
      assert [] == Zeroconf.browse_service_types(zc, timeout: 0) |> Enum.to_list()
      assert [] == Zeroconf.browse_domains(zc, timeout: 0) |> Enum.to_list()
      assert [] == Zeroconf.watch_record(zc, "app.local", :txt, timeout: 0) |> Enum.to_list()

      refute_receive {:mock_backend, {:browse_services, _, _}}
      refute_receive {:mock_backend, {:browse_service_types, _}}
      refute_receive {:mock_backend, {:browse_domains, _}}
      refute_receive {:mock_backend, {:watch_record, _, _, _}}

      # finite timeout ends normally without yielding :timeout, :all_for_now, or :done
      assert [{:service_added, ^inst1}] =
               Zeroconf.browse_services(zc, "_http._tcp", timeout: 80) |> Enum.to_list()

      assert [{:service_type_added, "_http._tcp", "local", 0}] =
               Zeroconf.browse_service_types(zc, timeout: 80) |> Enum.to_list()

      assert [{:domain_added, "local", 0}] =
               Zeroconf.browse_domains(zc, timeout: 80) |> Enum.to_list()

      assert [{:record_added, ^rec1}] =
               Zeroconf.watch_record(zc, "app.local", :txt, timeout: 80) |> Enum.to_list()

      # :infinity stays open until consumer halts
      assert [{:service_added, ^inst1}, {:service_added, ^inst2}] =
               Zeroconf.browse_services(zc, "_http._tcp", timeout: :infinity) |> Enum.take(2)

      # Invalid timeout raises eagerly in stream mode
      for call <- [
            fn -> Zeroconf.browse_services(zc, "_http._tcp", timeout: -1) end,
            fn -> Zeroconf.browse_service_types(zc, timeout: 0x1_0000_0000) end,
            fn -> Zeroconf.browse_domains(zc, timeout: "100") end,
            fn -> Zeroconf.watch_record(zc, "app.local", :txt, timeout: 10, timeout: 20) end
          ] do
        err = assert_raise Error, call
        assert err.reason == :invalid_option
      end
    end

    test "supports timeout: 0, finite timeout, and timeout: :infinity across all four functions in into: pid mode" do
      inst1 = %Instance{name: "Web", type: "_http._tcp", domain: "local", interface_index: 0}
      rec1 = %Record{name: "app.local", type: :txt, rdata: <<3, "k=1">>}

      {:ok, zc} =
        Zeroconf.start_link(
          backend: MockBackend,
          backend_opts: [
            notify: self(),
            browse_services_events: [{:service_added, inst1}, :all_for_now, :done],
            browse_service_types_events: [
              {:service_type_added, "_http._tcp", "local", 0},
              :all_for_now,
              :done
            ],
            browse_domains_events: [{:domain_added, "local", 0}, :all_for_now, :done],
            watch_record_events: [{:record_added, rec1}, :all_for_now, :done]
          ]
        )

      assert_receive {:mock_backend, {:backend_init, _}}

      # timeout: 0 returns {:error, %Error{reason: :timeout}} without opening backend handles or sending {ref, :timeout}
      assert {:error, %Error{reason: :timeout, detail: :browse_services}} =
               Zeroconf.browse_services(zc, "_http._tcp", into: self(), timeout: 0)

      assert {:error, %Error{reason: :timeout, detail: :browse_service_types}} =
               Zeroconf.browse_service_types(zc, into: self(), timeout: 0)

      assert {:error, %Error{reason: :timeout, detail: :browse_domains}} =
               Zeroconf.browse_domains(zc, into: self(), timeout: 0)

      assert {:error, %Error{reason: :timeout, detail: :watch_record}} =
               Zeroconf.watch_record(zc, "app.local", :txt, into: self(), timeout: 0)

      refute_receive {:mock_backend, {:browse_services, _, _}}
      refute_receive {:mock_backend, {:browse_service_types, _}}
      refute_receive {:mock_backend, {:browse_domains, _}}
      refute_receive {:mock_backend, {:watch_record, _, _, _}}

      # Finite timeout delivers real events (excluding :all_for_now and :done) and then {ref, :timeout} once
      assert {:ok, sref} = Zeroconf.browse_services(zc, "_http._tcp", into: self(), timeout: 60)
      assert {:ok, tref} = Zeroconf.browse_service_types(zc, into: self(), timeout: 60)
      assert {:ok, dref} = Zeroconf.browse_domains(zc, into: self(), timeout: 60)
      assert {:ok, wref} = Zeroconf.watch_record(zc, "app.local", :txt, into: self(), timeout: 60)

      assert_receive {^sref, {:service_added, ^inst1}}, 200
      assert_receive {^tref, {:service_type_added, "_http._tcp", "local", 0}}, 200
      assert_receive {^dref, {:domain_added, "local", 0}}, 200
      assert_receive {^wref, {:record_added, ^rec1}}, 200

      assert_receive {^sref, :timeout}, 300
      assert_receive {^tref, :timeout}, 300
      assert_receive {^dref, :timeout}, 300
      assert_receive {^wref, :timeout}, 300

      for ref <- [sref, tref, dref, wref] do
        assert {:error, :not_found} = Zeroconf.cancel(zc, ref)
        refute_receive {^ref, :all_for_now}, 10
        refute_receive {^ref, :done}, 10
        refute_receive {^ref, :timeout}, 10
      end

      # Explicit timeout: :infinity stays active until cancelled
      assert {:ok, iref} =
               Zeroconf.browse_services(zc, "_http._tcp", into: self(), timeout: :infinity)

      assert_receive {^iref, {:service_added, ^inst1}}, 200
      refute_receive {^iref, :timeout}, 80
      assert :ok = Zeroconf.cancel(zc, iref)

      # Invalid timeout returns {:error, %Error{reason: :invalid_option}} in message mode
      assert {:error, %Error{reason: :invalid_option, detail: {:timeout, -1}}} =
               Zeroconf.browse_services(zc, "_http._tcp", into: self(), timeout: -1)

      assert {:error, %Error{reason: :invalid_option, detail: {:timeout, 0x1_0000_0000}}} =
               Zeroconf.browse_service_types(zc, into: self(), timeout: 0x1_0000_0000)

      assert {:error, %Error{reason: :invalid_option, detail: {:timeout, "bad"}}} =
               Zeroconf.browse_domains(zc, into: self(), timeout: "bad")

      assert {:error, %Error{reason: :invalid_option, detail: {:duplicate_option, :timeout}}} =
               Zeroconf.watch_record(zc, "app.local", :txt,
                 into: self(),
                 timeout: 10,
                 timeout: 20
               )

      state = :sys.get_state(zc)
      assert state.registry.refs == %{}
      assert state.registry.monitors == %{}
      assert state.handle_meta == %{}
    end

    test "message-mode timeout: 0 returns :disconnected when server is unavailable" do
      missing = :"zeroconf_missing_zero_#{System.unique_integer([:positive])}"

      assert {:error, %Error{reason: :disconnected}} =
               Zeroconf.browse_services(missing, "_http._tcp", into: self(), timeout: 0)
    end
  end

  describe "service conflict and late rename semantics" do
    test "initial collision fails with auto_rename: false and renames transparently with auto_rename: true" do
      {:ok, zc} =
        Zeroconf.start_link(
          backend: MockBackend,
          backend_opts: [notify: self(), collide_names: ["R"]]
        )

      assert_receive {:mock_backend, {:backend_init, _}}

      assert {:error, :collision} =
               Zeroconf.register_service(zc,
                 name: "R",
                 type: "_http._tcp",
                 port: 4000,
                 auto_rename: false
               )

      assert {:ok, ref, %Service{name: "R (2)", type: "_http._tcp", port: 4000}} =
               Zeroconf.register_service(zc,
                 name: "R",
                 type: "_http._tcp",
                 port: 4000,
                 auto_rename: true
               )

      assert :ok = Zeroconf.cancel(zc, ref)
    end

    test "post-establishment late rename notifies owner and keeps original ref usable" do
      {:ok, zc} =
        Zeroconf.start_link(
          backend: MockBackend,
          backend_opts: [notify: self()]
        )

      assert_receive {:mock_backend, {:backend_init, _}}

      assert {:ok, ref, %Service{name: "R", type: "_http._tcp", port: 4000}} =
               Zeroconf.register_service(zc,
                 name: "R",
                 type: "_http._tcp",
                 port: 4000,
                 txt: [{"v", "1"}],
                 auto_rename: true
               )

      renamed_2 = %Service{
        name: "R #2",
        type: "_http._tcp",
        domain: "local",
        port: 4000,
        txt: [{"v", "1"}]
      }

      send(zc, {:mock_event, 1, {:service_renamed, renamed_2}})
      assert_receive {^ref, {:service_renamed, ^renamed_2}}

      assert :ok = Zeroconf.update_service_txt(zc, ref, [{"v", "2"}])
      assert_receive {:mock_backend, {:update_service_txt, 1, [{"v", "2"}]}}

      renamed_3 = %{renamed_2 | name: "R #3", txt: [{"v", "2"}]}
      send(zc, {:mock_event, 1, {:service_renamed, renamed_3}})
      assert_receive {^ref, {:service_renamed, ^renamed_3}}

      assert :ok = Zeroconf.cancel(zc, ref)
      assert_receive {:mock_backend, {:backend_cancel, 1, 1}}
      assert {:error, :not_found} = Zeroconf.cancel(zc, ref)
    end

    test "post-establishment late rename delivers to explicit :owner including handoff replay" do
      {:ok, zc} =
        Zeroconf.start_link(
          backend: MockBackend,
          backend_opts: [notify: self(), pending_ops: [:register_service]]
        )

      assert_receive {:mock_backend, {:backend_init, _}}

      test_pid = self()

      {owner, owner_mon} =
        spawn_monitor(fn ->
          receive do
            {ref, {:service_renamed, service}} ->
              send(test_pid, {:owner_renamed, ref, service})

              receive do
                :stop -> :ok
              end
          end
        end)

      reg_task =
        Task.async(fn ->
          Zeroconf.register_service(zc,
            name: "R",
            type: "_http._tcp",
            port: 4000,
            auto_rename: true,
            owner: owner
          )
        end)

      assert_receive {:mock_backend, {:pending_started, :register_service, token, _}}

      initial = %Service{name: "R", type: "_http._tcp", domain: "local", port: 4000}
      renamed = %{initial | name: "R #2"}

      send(
        zc,
        {:mock_events,
         [
           {:pending_reply, token, {:service_registered, "/svc/owner-r", initial}},
           {:event, "/svc/owner-r", {:service_renamed, renamed}}
         ]}
      )

      assert {:ok, ref, ^initial} = Task.await(reg_task, 1_000)
      assert_receive {:owner_renamed, ^ref, ^renamed}, 300

      assert :ok = Zeroconf.cancel(zc, ref)
      assert_receive {:mock_backend, {:backend_cancel, "/svc/owner-r", 1}}

      send(owner, :stop)
      assert_receive {:DOWN, ^owner_mon, :process, ^owner, :normal}
    end

    test "post-establishment terminal collision with auto_rename: false delivers error and retires ref" do
      {:ok, zc} =
        Zeroconf.start_link(
          backend: MockBackend,
          backend_opts: [notify: self()]
        )

      assert_receive {:mock_backend, {:backend_init, _}}

      assert {:ok, ref, %Service{name: "Strict"}} =
               Zeroconf.register_service(zc,
                 name: "Strict",
                 type: "_http._tcp",
                 port: 4000,
                 auto_rename: false
               )

      collision_err = Error.new(:collision, :late_conflict)
      send(zc, {:mock_terminal_event, 1, {:error, collision_err}})
      assert_receive {^ref, {:error, ^collision_err}}

      assert {:error, :not_found} = Zeroconf.cancel(zc, ref)
      assert {:error, :not_found} = Zeroconf.update_service_txt(zc, ref, [{"v", "2"}])
      refute_receive {:mock_backend, {:backend_cancel, 1, _}}

      state = :sys.get_state(zc)
      assert state.registry.refs == %{}
      assert state.registry.monitors == %{}
    end
  end

  describe "portable subtype filtering in browse_services/3" do
    test "forwards :subtype in both stream and into: pid modes, resolves base-type instances, and cancels cleanly" do
      ip = {192, 168, 1, 77}

      inst = %Instance{
        name: "Admin Panel",
        type: "_zctest._tcp",
        domain: "corp.",
        interface_index: 4
      }

      {:ok, zc} =
        Zeroconf.start_link(
          backend: MockBackend,
          backend_opts: [
            notify: self(),
            browse_services_events: [{:service_added, inst}],
            watch_host_events: [{:address_added, ip, 4}, :done]
          ]
        )

      assert_receive {:mock_backend, {:backend_init, _}}

      # 1. Lazy stream mode with subtype:, domain:, interface_index:, and timeout:
      stream =
        Zeroconf.browse_services(zc, "_zctest._tcp",
          subtype: "_admin",
          domain: "corp.",
          interface_index: 4,
          timeout: 500
        )

      refute_receive {:mock_backend, {:browse_services, _, _}}

      assert [{:service_added, ^inst}] = Enum.take(stream, 1)
      assert_receive {:mock_backend, {:browse_services, "_zctest._tcp", stream_opts}}
      assert stream_opts[:subtype] == "_admin"
      assert stream_opts[:domain] == "corp."
      assert stream_opts[:interface_index] == 4
      assert is_integer(stream_opts[:deadline])
      assert_receive {:mock_backend, {:backend_cancel, 1, 1}}

      # Resolving the emitted base-type %Instance{} works directly
      assert {:ok, %Service{name: "Admin Panel", type: "_zctest._tcp"} = svc} =
               Zeroconf.resolve_service(zc, inst, timeout: 500)

      assert [^ip] = Enum.to_list(svc.addresses)
      assert_receive {:mock_backend, {:backend_cancel, 2, 1}}

      # 2. Message mode (`into: pid`) with subtype:, domain:, interface_index:, and timeout:
      assert {:ok, ref} =
               Zeroconf.browse_services(zc, "_zctest._tcp",
                 subtype: "_admin",
                 domain: "corp.",
                 interface_index: 4,
                 timeout: 500,
                 into: self()
               )

      assert_receive {:mock_backend, {:browse_services, "_zctest._tcp", into_opts}}
      assert into_opts[:subtype] == "_admin"
      assert into_opts[:domain] == "corp."
      assert into_opts[:interface_index] == 4
      assert is_integer(into_opts[:deadline])
      assert_receive {^ref, {:service_added, ^inst}}
      assert :ok = Zeroconf.cancel(zc, ref)
      assert {:error, :not_found} = Zeroconf.cancel(zc, ref)
      assert_receive {:mock_backend, {:backend_cancel, 3, 1}}

      # 3. Omitting :subtype does not include :subtype in backend opts
      assert {:ok, plain_ref} = Zeroconf.browse_services(zc, "_zctest._tcp", into: self())
      assert_receive {:mock_backend, {:browse_services, "_zctest._tcp", plain_opts}}
      refute Keyword.has_key?(plain_opts, :subtype)
      assert :ok = Zeroconf.cancel(zc, plain_ref)

      # 4. Legitimate _sub base types and _services on ordinary types work in both modes
      for {service_type, extra_opts} <- [
            {"_sub._tcp", []},
            {"_SuB._udp.", []},
            {"_http._tcp", [subtype: "_services"]}
          ] do
        assert [{:service_added, ^inst}] =
                 Zeroconf.browse_services(zc, service_type, [{:timeout, 500} | extra_opts])
                 |> Enum.take(1)

        assert_receive {:mock_backend, {:browse_services, ^service_type, _}}

        assert {:ok, sub_type_ref} =
                 Zeroconf.browse_services(zc, service_type, [{:into, self()} | extra_opts])

        assert_receive {:mock_backend, {:browse_services, ^service_type, _}}
        assert :ok = Zeroconf.cancel(zc, sub_type_ref)
      end
    end

    test "rejects invalid :subtype and embedded native subtype syntax before touching backend" do
      {:ok, zc} = Zeroconf.start_link(backend: MockBackend, backend_opts: [notify: self()])
      assert_receive {:mock_backend, {:backend_init, _}}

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
            Zeroconf.browse_services(zc, "_zctest._tcp", subtype: bad_subtype)
          end

        assert err.reason == :invalid_option
        assert err.detail == {:subtype, bad_subtype}

        assert {:error, %Error{reason: :invalid_option, detail: {:subtype, ^bad_subtype}}} =
                 Zeroconf.browse_services(zc, "_zctest._tcp", subtype: bad_subtype, into: self())
      end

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
            Zeroconf.browse_services(zc, bad_type)
          end

        assert err.reason == :invalid_option
        assert err.detail == {:type, bad_type}

        assert {:error, %Error{reason: :invalid_option, detail: {:type, ^bad_type}}} =
                 Zeroconf.browse_services(zc, bad_type, into: self())
      end

      for type <- ["_dns-sd._udp", "_DnS-Sd._UDP."],
          subtype <- ["_services", "_SeRvIcEs"] do
        err =
          assert_raise Error, fn ->
            Zeroconf.browse_services(zc, type, subtype: subtype)
          end

        assert err.reason == :invalid_option
        assert err.detail == {:subtype, subtype}

        assert {:error, %Error{reason: :invalid_option, detail: {:subtype, ^subtype}}} =
                 Zeroconf.browse_services(zc, type, subtype: subtype, into: self())
      end

      # :subtype remains rejected on other discovery functions
      for call <- [
            fn -> Zeroconf.browse_service_types(zc, subtype: "_admin") end,
            fn -> Zeroconf.browse_domains(zc, subtype: "_admin") end,
            fn -> Zeroconf.watch_record(zc, "app.local", :txt, subtype: "_admin") end
          ] do
        err = assert_raise Error, call
        assert err.reason == :invalid_option
        assert err.detail == {:unknown_option, :subtype}
      end

      refute_receive {:mock_backend, {:browse_services, _, _}}
      refute_receive {:mock_backend, {:browse_service_types, _}}
      refute_receive {:mock_backend, {:browse_domains, _}}
      refute_receive {:mock_backend, {:watch_record, _, _, _}}
    end
  end
end
