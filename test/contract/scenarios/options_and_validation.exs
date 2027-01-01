defmodule Zeroconf.Contract.Scenarios.OptionsAndValidation do
  @moduledoc """
  Shared deterministic contract scenarios for option validation, error shapes,
  and optional backend capabilities (`reconfirm_record/2`).

  Phase 2 extension points:
    * C15 — unknown options rejection and unified TTL semantics.
    * C18 — aggregate TXT size validation before IPC.
  """

  import ExUnit.Assertions

  alias Zeroconf.Contract.Helpers
  alias Zeroconf.{Error, Record}

  defmacro __using__(opts) do
    fixture = Keyword.fetch!(opts, :fixture)

    quote do
      describe "contract: options, validation, and capabilities" do
        test "rejects invalid options cleanly without leaking handles" do
          unquote(__MODULE__).run_invalid_options(unquote(fixture), &on_exit/1)
        end

        test "reconfirm_record/2 honours documented backend capability" do
          unquote(__MODULE__).run_reconfirm_capability(unquote(fixture), &on_exit/1)
        end
      end
    end
  end

  def run_invalid_options(fixture, on_exit_fun) do
    {:ok, ctx} = fixture.start_server([])
    on_exit_fun.(fn -> fixture.stop_server(ctx) end)

    assert {:error, %Error{reason: :invalid_option}} =
             Zeroconf.register_service(ctx.zc, name: "", type: "_http._tcp", port: 80)

    assert {:error, %Error{reason: :invalid_option}} =
             Zeroconf.register_service(ctx.zc, name: "BadPort", type: "_http._tcp", port: -1)

    assert {:error, %Error{reason: :invalid_rdata}} =
             Zeroconf.register_alias(ctx.zc, "bad.local", :not_an_ip)

    assert {:error, %Error{reason: :invalid_option}} =
             Zeroconf.browse_domains(ctx.zc, type: :invalid)

    assert {:error, %Error{reason: :invalid_option}} =
             Zeroconf.watch_record(ctx.zc, "host.local", :invalid_rr)

    assert {:error, :not_found} = Zeroconf.update_service_txt(ctx.zc, make_ref(), [{"k", "v"}])
    assert {:error, :not_found} = Zeroconf.update_record(ctx.zc, make_ref(), <<3, "k=v">>)

    assert_raise Error, fn ->
      Zeroconf.resolve_host(ctx.zc, "host.local", timeout: -1)
    end

    assert_raise Error, fn ->
      Zeroconf.query_record(ctx.zc, "host.local", :txt, timeout: -1)
    end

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
