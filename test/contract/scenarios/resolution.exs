defmodule Zeroconf.Contract.Scenarios.Resolution do
  @moduledoc """
  Shared deterministic contract scenarios for `resolve_service/3`,
  `resolve_host/3`, `query_record/4`, and `resolve_address/3`.

  Phase 2 extension points:
    * C10 — stream expiry under slow consumers and busy traffic.
    * C14 — scoped address results for link-local IPv6 (`%Zeroconf.Address{}`).
    * C15 — unknown observed TTL representation (`nil` vs integer).
    * A9  — multi-address A/AAAA host resolution.
    * A10 — conflicting unicast vs multicast PTR reverse answers.
    * A12 — dual-stack coalescing and identity.
    * A13 — exact TXT entry ordering parity on Avahi.
  """

  import ExUnit.Assertions

  alias Zeroconf.Contract.Helpers
  alias Zeroconf.{Error, Instance, Record, Service}

  defmacro __using__(opts) do
    fixture = Keyword.fetch!(opts, :fixture)

    quote do
      describe "contract: resolution and querying" do
        test "resolve_service returns exact TXT order, keeps addresses lazy, and cleans up on Enum.take(1)" do
          unquote(__MODULE__).run_resolve_service(unquote(fixture), &on_exit/1)
        end

        test "resolve_host deduplicates addresses, filters by :family, and returns [] on timeout" do
          unquote(__MODULE__).run_resolve_host(unquote(fixture), &on_exit/1)
        end

        test "query_record streams deduplicated records and cleans up on halt and timeout" do
          unquote(__MODULE__).run_query_record(unquote(fixture), &on_exit/1)
        end

        test "resolve_address resolves IPv4 and IPv6 and times out cleanly when stalled" do
          unquote(__MODULE__).run_resolve_address(unquote(fixture), &on_exit/1)
        end
      end
    end
  end

  def run_resolve_service(fixture, on_exit_fun) do
    {:ok, ctx} = fixture.start_server([])
    on_exit_fun.(fn -> fixture.stop_server(ctx) end)

    inst = %Instance{
      name: "Web",
      type: "_http._tcp",
      domain: "local",
      interface_index: 2
    }

    expected_txt = [{"zeta", "1"}, "alpha", {"beta", "2"}]

    :ok =
      fixture.script_resolve_service(
        ctx,
        inst,
        {:ok, %{host: "web.local", port: 8080, txt: expected_txt, interface_index: 2}}
      )

    :ok =
      fixture.script_resolve_host(ctx, "web.local", [
        {:address_added, {192, 0, 2, 50}, 2},
        {:address_added, {0xFE80, 0, 0, 0, 0, 0, 0, 1}, 2}
      ])

    assert {:ok,
            %Service{
              name: "Web",
              type: "_http._tcp",
              domain: "local",
              host: "web.local",
              port: 8080,
              txt: ^expected_txt
            } = service} = Zeroconf.resolve_service(ctx.zc, inst, timeout: 1_000)

    # Stream must be lazy: no host watch started yet.
    Helpers.assert_clean_state(fixture, ctx)

    # Enum.take(1) fetches the first IP and immediately tears down the watch.
    assert [{192, 0, 2, 50}] = Enum.take(service.addresses, 1)
    Helpers.assert_clean_state(fixture, ctx)
  end

  def run_resolve_host(fixture, on_exit_fun) do
    {:ok, ctx} = fixture.start_server([])
    on_exit_fun.(fn -> fixture.stop_server(ctx) end)

    v4 = {192, 0, 2, 60}
    v6 = {0x2001, 0xDB8, 0, 0, 0, 0, 0, 60}

    :ok =
      fixture.script_resolve_host(ctx, "dual.local", [
        {:address_added, v4, 2},
        {:address_added, v4, 2},
        {:address_added, v6, 2}
      ])

    assert [^v4, ^v6] =
             ctx.zc
             |> Zeroconf.resolve_host("dual.local", timeout: 80, family: :any)
             |> Enum.to_list()

    Helpers.assert_clean_state(fixture, ctx)

    :ok =
      fixture.script_resolve_host(ctx, "v6only.local", [
        {:address_added, v4, 2},
        {:address_added, v6, 2}
      ])

    assert [^v6] =
             ctx.zc
             |> Zeroconf.resolve_host("v6only.local", timeout: 80, family: :inet6)
             |> Enum.take(1)

    Helpers.assert_clean_state(fixture, ctx)

    :ok = fixture.script_resolve_host(ctx, "missing.local", :stall)

    assert [] =
             ctx.zc
             |> Zeroconf.resolve_host("missing.local", timeout: 40)
             |> Enum.to_list()

    Helpers.assert_clean_state(fixture, ctx)
  end

  def run_query_record(fixture, on_exit_fun) do
    {:ok, ctx} = fixture.start_server([])
    on_exit_fun.(fn -> fixture.stop_server(ctx) end)

    rec1 = %Record{
      name: "box.local",
      type: :txt,
      class: :in,
      rdata: <<4, "k=v1">>,
      ttl: 120,
      interface_index: 2
    }

    rec2 = %Record{
      name: "box.local",
      type: :txt,
      class: :in,
      rdata: <<4, "k=v2">>,
      ttl: 120,
      interface_index: 2
    }

    :ok =
      fixture.script_query_record(ctx, "box.local", :txt, [
        {:record_added, rec1},
        {:record_added, rec1},
        {:record_added, rec2}
      ])

    records =
      ctx.zc
      |> Zeroconf.query_record("box.local", :txt, timeout: 80)
      |> Enum.to_list()

    assert Enum.map(records, & &1.rdata) == [<<4, "k=v1">>, <<4, "k=v2">>]
    Helpers.assert_clean_state(fixture, ctx)

    :ok = fixture.script_query_record(ctx, "missing.local", :txt, :stall)

    assert [] =
             ctx.zc
             |> Zeroconf.query_record("missing.local", :txt, timeout: 40)
             |> Enum.to_list()

    Helpers.assert_clean_state(fixture, ctx)
  end

  def run_resolve_address(fixture, on_exit_fun) do
    {:ok, ctx} = fixture.start_server([])
    on_exit_fun.(fn -> fixture.stop_server(ctx) end)

    v4 = {192, 0, 2, 70}
    v6 = {0x2001, 0xDB8, 0, 0, 0, 0, 0, 70}

    :ok = fixture.script_resolve_address(ctx, v4, {:ok, "v4host.local"})
    :ok = fixture.script_resolve_address(ctx, v6, {:ok, "v6host.local"})

    assert {:ok, "v4host.local"} = Zeroconf.resolve_address(ctx.zc, v4, timeout: 1_000)
    assert {:ok, "v6host.local"} = Zeroconf.resolve_address(ctx.zc, v6, timeout: 1_000)
    Helpers.assert_clean_state(fixture, ctx)

    if Map.get(fixture.capabilities(), :stall_resolve_address, true) do
      stalled_ip = {192, 0, 2, 71}
      :ok = fixture.script_resolve_address(ctx, stalled_ip, :stall)

      assert {:error, %Error{reason: :timeout}} =
               Zeroconf.resolve_address(ctx.zc, stalled_ip, timeout: 40)

      Helpers.assert_clean_state(fixture, ctx)
    end
  end
end
