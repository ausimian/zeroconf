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

      # Browsing & watching
      assert {:ok, b1} = Zeroconf.browse_services(zc, "_http._tcp")
      assert {:ok, b2} = Zeroconf.browse_service_types(zc)
      assert {:ok, b3} = Zeroconf.browse_domains(zc)
      assert {:ok, w1} = Zeroconf.watch_record(zc, "myalias.local", :txt)
      for ref <- [b1, b2, b3, w1], do: assert(:ok = Zeroconf.cancel(zc, ref))

      # Resolution & streams
      inst = %Instance{name: "Demo", type: "_http._tcp", domain: "local", interface_index: 4}
      assert {:ok, %Service{} = service} = Zeroconf.resolve_service(zc, inst, timeout: 500)
      assert [^ip] = Enum.to_list(service.addresses)

      assert [^ip] = Zeroconf.resolve_host(zc, "myalias.local", timeout: 500) |> Enum.to_list()

      assert [^rec] =
               Zeroconf.query_record(zc, "myalias.local", :txt, timeout: 500) |> Enum.to_list()

      assert {:ok, "myalias.local"} = Zeroconf.resolve_address(zc, ip, timeout: 500)

      # Optional reconfirm_record
      assert :ok = Zeroconf.reconfirm_record(zc, rec)

      {:ok, minimal} = Zeroconf.start_link(backend: MinimalBackend)
      assert {:error, %Error{reason: :unsupported}} = Zeroconf.reconfirm_record(minimal, rec)
    end
  end
end
