defmodule Zeroconf.Contract.Scenarios.Resolution do
  @moduledoc """
  Shared deterministic contract scenarios for `resolve_service/3`,
  `resolve_host/3`, `query_record/4`, and `resolve_address/3`, covering:

    * A13 — exact TXT entry ordering (flags, empty values, binary values).
    * A9 / C14 — multiple A/AAAA addresses, default bare IP dedup vs
      `scoped: true` `{ip, interface_index}` dedup for link-local IPv6.
    * C10 — monotonic stream deadline expiry under slow consumers and `timeout: 0`.
    * C15 — observed TTL (`non_neg_integer() | nil`).
    * A10 — reverse lookup (`resolve_address/3`) with conflicting unicast vs
      multicast PTR answers.
  """

  import ExUnit.Assertions

  alias Zeroconf.Contract.Helpers
  alias Zeroconf.{Error, Instance, Record, Service}

  defmacro __using__(opts) do
    fixture = Keyword.fetch!(opts, :fixture)

    quote do
      describe "contract: resolution and querying" do
        test "resolve_service returns exact TXT order, supports scoped: true, keeps addresses lazy, and cleans up on Enum.take(1)" do
          unquote(__MODULE__).run_resolve_service(unquote(fixture), &on_exit/1)
        end

        test "resolve_host returns multiple A/AAAA addresses, handles scoped: true link-local IPv6 dedup, filters by :family, and honours timeout: 0" do
          unquote(__MODULE__).run_resolve_host_scoped_and_multi(unquote(fixture), &on_exit/1)
        end

        test "resolve_host enforces monotonic deadline under slow consumer without resetting clock" do
          unquote(__MODULE__).run_slow_consumer_stream_deadline(unquote(fixture), &on_exit/1)
        end

        test "query_record streams deduplicated records with observed TTL and cleans up on halt, timeout, and timeout: 0" do
          unquote(__MODULE__).run_query_record(unquote(fixture), &on_exit/1)
        end

        test "resolve_address resolves IPv4/IPv6, prefers multicast over conflicting unicast PTR, and times out cleanly" do
          unquote(__MODULE__).run_resolve_address(unquote(fixture), &on_exit/1)
        end
      end
    end
  end

  def run_resolve_service(fixture, on_exit_fun) do
    {:ok, ctx} = fixture.start_server([])
    on_exit_fun.(fn -> fixture.stop_server(ctx) end)

    inst = %Instance{name: "Web", type: "_http._tcp", domain: "local", interface_index: 2}
    expected_txt = ["first", {"zeta", "1"}, {"empty", ""}, {"bin", <<0, 1, 255>>}, "alpha"]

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

    # Enum.take(1) fetches the first bare IP and immediately tears down the watch.
    assert [{192, 0, 2, 50}] = Enum.take(service.addresses, 1)
    Helpers.assert_clean_state(fixture, ctx)

    # scoped: true returns {ip, interface_index} tuples.
    :ok =
      fixture.script_resolve_service(
        ctx,
        inst,
        {:ok, %{host: "web.local", port: 8080, txt: expected_txt, interface_index: 2}}
      )

    :ok =
      fixture.script_resolve_host(ctx, "web.local", [
        {:address_added, {0xFE80, 0, 0, 0, 0, 0, 0, 1}, 2}
      ])

    assert {:ok, %Service{} = scoped_service} =
             Zeroconf.resolve_service(ctx.zc, inst,
               timeout: 1_000,
               family: :inet6,
               scoped: true
             )

    assert [{{0xFE80, 0, 0, 0, 0, 0, 0, 1}, 2}] = Enum.take(scoped_service.addresses, 1)
    Helpers.assert_clean_state(fixture, ctx)
  end

  def run_resolve_host_scoped_and_multi(fixture, on_exit_fun) do
    {:ok, ctx} = fixture.start_server([])
    on_exit_fun.(fn -> fixture.stop_server(ctx) end)

    # timeout: 0 halts immediately without opening any watch.
    assert [] = Zeroconf.resolve_host(ctx.zc, "zero.local", timeout: 0) |> Enum.to_list()
    Helpers.assert_clean_state(fixture, ctx)

    v4_1 = {192, 0, 2, 60}
    v4_2 = {192, 0, 2, 61}
    v6_1 = {0x2001, 0xDB8, 0, 0, 0, 0, 0, 60}
    v6_2 = {0x2001, 0xDB8, 0, 0, 0, 0, 0, 61}

    # Multiple A and AAAA records on one host (A9).
    :ok =
      fixture.script_resolve_host(ctx, "multi.local", [
        {:address_added, v4_1, 2},
        {:address_added, v4_1, 2},
        {:address_added, v4_2, 2},
        {:address_added, v6_1, 2},
        {:address_added, v6_2, 2}
      ])

    ips =
      ctx.zc
      |> Zeroconf.resolve_host("multi.local", timeout: 100, family: :any)
      |> Enum.to_list()

    assert MapSet.new(ips) == MapSet.new([v4_1, v4_2, v6_1, v6_2])
    assert length(ips) == 4
    Helpers.assert_clean_state(fixture, ctx)

    # Same link-local IPv6 on two interfaces:
    # - scoped: true preserves both {ip, 2} and {ip, 5} (C14)
    # - scoped: false deduplicates to a single bare ip
    ll = {0xFE80, 0, 0, 0, 0, 0, 0, 1}

    :ok =
      fixture.script_resolve_host(ctx, "ll-scoped.local", [
        {:address_added, ll, 2},
        {:address_added, ll, 2},
        {:address_added, ll, 5}
      ])

    assert [{^ll, 2}, {^ll, 5}] =
             ctx.zc
             |> Zeroconf.resolve_host("ll-scoped.local",
               timeout: 100,
               family: :inet6,
               scoped: true
             )
             |> Enum.to_list()

    Helpers.assert_clean_state(fixture, ctx)

    :ok =
      fixture.script_resolve_host(ctx, "ll-bare.local", [
        {:address_added, ll, 2},
        {:address_added, ll, 5}
      ])

    assert [^ll] =
             ctx.zc
             |> Zeroconf.resolve_host("ll-bare.local",
               timeout: 100,
               family: :inet6,
               scoped: false
             )
             |> Enum.to_list()

    Helpers.assert_clean_state(fixture, ctx)

    # Family filtering and timeout with no results.
    :ok =
      fixture.script_resolve_host(ctx, "v6only.local", [
        {:address_added, v4_1, 2},
        {:address_added, v6_1, 2}
      ])

    assert [^v6_1] =
             ctx.zc
             |> Zeroconf.resolve_host("v6only.local", timeout: 100, family: :inet6)
             |> Enum.take(1)

    Helpers.assert_clean_state(fixture, ctx)

    :ok = fixture.script_resolve_host(ctx, "missing.local", :stall)

    assert [] =
             ctx.zc
             |> Zeroconf.resolve_host("missing.local", timeout: 40)
             |> Enum.to_list()

    Helpers.assert_clean_state(fixture, ctx)
  end

  def run_slow_consumer_stream_deadline(fixture, on_exit_fun) do
    {:ok, ctx} = fixture.start_server([])
    on_exit_fun.(fn -> fixture.stop_server(ctx) end)

    addr1 = {192, 0, 2, 101}
    addr2 = {192, 0, 2, 102}
    addr3 = {192, 0, 2, 103}

    :ok =
      fixture.script_resolve_host(ctx, "slow.local", [
        {:address_added, addr1, 2},
        {:address_added, addr2, 2},
        {:address_added, addr3, 2}
      ])

    t0 = System.monotonic_time(:millisecond)

    collected =
      ctx.zc
      |> Zeroconf.resolve_host("slow.local", timeout: 80, family: :inet)
      |> Stream.each(fn _ip -> Process.sleep(110) end)
      |> Enum.to_list()

    elapsed = System.monotonic_time(:millisecond) - t0

    # addr1 arrives immediately before the 80ms deadline; after the 110ms consumer
    # pause past expiry, buffered addr2 and addr3 must be discarded.
    assert collected == [addr1]
    assert elapsed < 450
    Helpers.assert_clean_state(fixture, ctx)
  end

  def run_query_record(fixture, on_exit_fun) do
    {:ok, ctx} = fixture.start_server([])
    on_exit_fun.(fn -> fixture.stop_server(ctx) end)

    # timeout: 0 returns [] without opening any watch.
    assert [] = Zeroconf.query_record(ctx.zc, "zero.local", :txt, timeout: 0) |> Enum.to_list()
    Helpers.assert_clean_state(fixture, ctx)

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
      |> Zeroconf.query_record("box.local", :txt, timeout: 100)
      |> Enum.to_list()

    assert Enum.map(records, & &1.rdata) == [<<4, "k=v1">>, <<4, "k=v2">>]

    Enum.each(records, fn %Record{ttl: ttl} ->
      Helpers.assert_observed_ttl(ttl, fixture.capabilities())
    end)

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

    # A10: LAN/global IP forces multicast PTR and ignores conflicting unicast answer.
    if Map.get(fixture.capabilities(), :conflicting_reverse_ptr, false) do
      lan_ip = {192, 0, 2, 77}

      :ok =
        fixture.script_conflicting_reverse_address(
          ctx,
          lan_ip,
          "mdns-winner.local",
          "unicast-shadow.corp"
        )

      assert {:ok, "mdns-winner.local"} = Zeroconf.resolve_address(ctx.zc, lan_ip, timeout: 1_000)
      Helpers.assert_clean_state(fixture, ctx)
    end

    if Map.get(fixture.capabilities(), :stall_resolve_address, true) do
      stalled_ip = {192, 0, 2, 71}
      :ok = fixture.script_resolve_address(ctx, stalled_ip, :stall)

      assert {:error, %Error{reason: :timeout}} =
               Zeroconf.resolve_address(ctx.zc, stalled_ip, timeout: 40)

      Helpers.assert_clean_state(fixture, ctx)
    end
  end
end
