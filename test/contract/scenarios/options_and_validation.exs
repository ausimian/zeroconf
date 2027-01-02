defmodule Zeroconf.Contract.Scenarios.OptionsAndValidation do
  @moduledoc """
  Shared deterministic contract scenarios for strict option validation (C15),
  aggregate TXT / RDATA limits (C18), `:owner` vs `:into` rules (C19),
  `:backend_opts` validation, and optional `reconfirm_record/2` capabilities.
  """

  import ExUnit.Assertions

  alias Zeroconf.Contract.Helpers
  alias Zeroconf.{Error, Instance, Record}

  defmacro __using__(opts) do
    fixture = Keyword.fetch!(opts, :fixture)

    quote do
      describe "contract: options, validation, and capabilities" do
        test "rejects unknown, duplicate, internal (:deadline), and :owner discovery options without leaking handles" do
          unquote(__MODULE__).run_strict_option_validation(unquote(fixture), &on_exit/1)
        end

        test "enforces portable publish TTL (1..0xFFFF_FFFF), aggregate TXT size, and RDATA limits before IPC" do
          unquote(__MODULE__).run_ttl_txt_and_rdata_limits(unquote(fixture), &on_exit/1)
        end

        test "reconfirm_record/2 honours documented backend capability" do
          unquote(__MODULE__).run_reconfirm_capability(unquote(fixture), &on_exit/1)
        end
      end
    end
  end

  def run_strict_option_validation(fixture, on_exit_fun) do
    {:ok, ctx} = fixture.start_server([])
    on_exit_fun.(fn -> fixture.stop_server(ctx) end)

    # Unknown option, duplicate option, and internal :deadline key rejected on public APIs (C15).
    assert {:error, %Error{reason: :invalid_option, detail: {:unknown_option, :bogus}}} =
             Zeroconf.register_service(ctx.zc,
               name: "App",
               type: "_http._tcp",
               port: 80,
               bogus: true
             )

    assert {:error, %Error{reason: :invalid_option, detail: {:duplicate_option, :port}}} =
             Zeroconf.register_service(ctx.zc,
               name: "App",
               type: "_http._tcp",
               port: 80,
               port: 81
             )

    assert {:error, %Error{reason: :invalid_option, detail: {:unknown_option, :deadline}}} =
             Zeroconf.browse_services(ctx.zc, "_http._tcp", into: self(), deadline: 123)

    # :owner is rejected on all 4 continuous discovery functions (C19).
    assert_raise Error, fn ->
      Zeroconf.browse_services(ctx.zc, "_http._tcp", owner: self())
    end

    assert_raise Error, fn ->
      Zeroconf.browse_service_types(ctx.zc, owner: self())
    end

    assert_raise Error, fn ->
      Zeroconf.browse_domains(ctx.zc, owner: self())
    end

    assert_raise Error, fn ->
      Zeroconf.watch_record(ctx.zc, "host.local", :txt, owner: self())
    end

    assert {:error, %Error{reason: :invalid_option}} =
             Zeroconf.browse_services(ctx.zc, "_http._tcp", into: self(), owner: self())

    assert {:error, %Error{reason: :invalid_option}} =
             Zeroconf.browse_services(ctx.zc, "_http._tcp", into: :not_a_pid)

    # Invalid argument values across publishing, browsing, resolution, and streams.
    assert {:error, %Error{reason: :invalid_option}} =
             Zeroconf.register_service(ctx.zc, name: "", type: "_http._tcp", port: 80)

    assert {:error, %Error{reason: :invalid_option}} =
             Zeroconf.register_service(ctx.zc, name: "BadPort", type: "_http._tcp", port: -1)

    assert {:error, %Error{reason: :invalid_rdata}} =
             Zeroconf.register_alias(ctx.zc, "bad.local", :not_an_ip)

    assert {:error, %Error{reason: :invalid_option}} =
             Zeroconf.browse_domains(ctx.zc, type: :invalid, into: self())

    assert {:error, %Error{reason: :invalid_option}} =
             Zeroconf.watch_record(ctx.zc, "host.local", :invalid_rr, into: self())

    inst = %Instance{name: "App", type: "_http._tcp", domain: "local", interface_index: 0}

    assert {:error, %Error{reason: :invalid_option, detail: {:unknown_option, :extra}}} =
             Zeroconf.resolve_service(ctx.zc, inst, extra: 1)

    assert {:error, %Error{reason: :invalid_option, detail: {:unknown_option, :extra}}} =
             Zeroconf.resolve_address(ctx.zc, {192, 0, 2, 1}, extra: 1)

    assert {:error, :not_found} = Zeroconf.update_service_txt(ctx.zc, make_ref(), [{"k", "v"}])
    assert {:error, :not_found} = Zeroconf.update_record(ctx.zc, make_ref(), <<3, "k=v">>)

    assert_raise Error, fn -> Zeroconf.resolve_host(ctx.zc, "host.local", timeout: -1) end
    assert_raise Error, fn -> Zeroconf.resolve_host(ctx.zc, "host.local", bogus: true) end
    assert_raise Error, fn -> Zeroconf.query_record(ctx.zc, "host.local", :txt, timeout: -1) end
    assert_raise Error, fn -> Zeroconf.query_record(ctx.zc, "host.local", :txt, bogus: true) end

    if Map.get(fixture.capabilities(), :validate_backend_opts, false) do
      Process.flag(:trap_exit, true)

      assert {:error, %Error{reason: :invalid_option, detail: {:unknown_option, :unknown_opt}}} =
               fixture.start_server(extra_backend_opts: [unknown_opt: true])
    end

    Helpers.assert_clean_state(fixture, ctx)
  end

  def run_ttl_txt_and_rdata_limits(fixture, on_exit_fun) do
    {:ok, ctx} = fixture.start_server([])
    on_exit_fun.(fn -> fixture.stop_server(ctx) end)

    # Portable publish TTL: 1..0xFFFF_FFFF (reject 0 and > 0xFFFF_FFFF).
    assert {:error, %Error{reason: :invalid_option}} =
             Zeroconf.register_alias(ctx.zc, "ttl0.local", {192, 0, 2, 1}, ttl: 0)

    assert {:error, %Error{reason: :invalid_option}} =
             Zeroconf.register_alias(ctx.zc, "ttlbig.local", {192, 0, 2, 1}, ttl: 0x1_0000_0000)

    assert {:error, %Error{reason: :invalid_option}} =
             Zeroconf.register_record(ctx.zc, %Record{
               name: "ttl0.local",
               type: :txt,
               rdata: <<3, "k=v">>,
               ttl: 0
             })

    # Oversized RDATA (> 65_535 bytes) rejected before IPC.
    oversized_rdata = :binary.copy(<<0>>, 65_536)

    assert {:error, %Error{reason: :invalid_option, detail: {:rdata, :too_long}}} =
             Zeroconf.register_record(ctx.zc, %Record{
               name: "bigrdata.local",
               type: :txt,
               rdata: oversized_rdata,
               ttl: 120
             })

    # C18: Aggregate TXT wire size (> 65_535 bytes) rejected before IPC.
    big_entry = String.duplicate("a", 250)
    oversized_txt = List.duplicate(big_entry, 265)

    assert {:error, %Error{reason: :invalid_txt}} =
             Zeroconf.register_service(ctx.zc,
               name: "BigTxt",
               type: "_http._tcp",
               port: 4000,
               txt: oversized_txt
             )

    # Also rejected on update_service_txt/3 and update_record/4 without disturbing active handles.
    assert {:ok, s_ref, _svc} =
             Zeroconf.register_service(ctx.zc, name: "OkTxt", type: "_http._tcp", port: 4000)

    assert {:error, %Error{reason: :invalid_txt}} =
             Zeroconf.update_service_txt(ctx.zc, s_ref, oversized_txt)

    assert {:ok, r_ref} =
             Zeroconf.register_record(ctx.zc, %Record{
               name: "okrec.local",
               type: :txt,
               rdata: <<3, "k=1">>,
               ttl: 120
             })

    assert {:error, %Error{reason: :invalid_option}} =
             Zeroconf.update_record(ctx.zc, r_ref, <<3, "k=2">>, ttl: 0)

    assert {:error, %Error{reason: :invalid_option, detail: {:rdata, :too_long}}} =
             Zeroconf.update_record(ctx.zc, r_ref, oversized_rdata, ttl: 60)

    assert :ok = Zeroconf.cancel(ctx.zc, s_ref)
    assert :ok = Zeroconf.cancel(ctx.zc, r_ref)
    Helpers.assert_clean_state(fixture, ctx)
  end

  def run_reconfirm_capability(fixture, on_exit_fun) do
    {:ok, ctx} = fixture.start_server([])
    on_exit_fun.(fn -> fixture.stop_server(ctx) end)

    rec = %Record{
      name: "reconfirm.local",
      type: :a,
      class: :in,
      rdata: <<192, 0, 2, 42>>,
      ttl: 120,
      interface_index: 0
    }

    if Map.get(fixture.capabilities(), :reconfirm_record, false) do
      assert :ok = Zeroconf.reconfirm_record(ctx.zc, rec)
    else
      assert {:error, %Error{reason: :unsupported}} = Zeroconf.reconfirm_record(ctx.zc, rec)
    end

    Helpers.assert_clean_state(fixture, ctx)
  end
end
