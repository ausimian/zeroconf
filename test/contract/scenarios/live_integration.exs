defmodule Zeroconf.Contract.Scenarios.LiveIntegration do
  @moduledoc """
  Shared live-daemon integration contract scenarios executed against real
  `avahi-daemon` (Linux CI / Docker) and `mDNSResponder` (macOS CI / native).

  Covers:
    * OS auto-detection and exact TXT order preservation (A13)
    * Service TXT in-place updates preserving exact order
    * Portable `subtype:` filtering with sibling exclusion (C12)
    * Dual-stack browse identity coalescing (A12)
    * Multiple A/AAAA addresses (A9) and `scoped: true` `{ip, interface_index}` (C14)
    * Host aliases with `shared: false | true`, `:ttl`, `update_record/4` (A11)
    * Raw DNS records with documented observed TTL parity (C15)
    * Continuous discovery lazy streams, `into: pid`, `{ref, :timeout}`, and
      batch-marker suppression (C19/C20/C21)
    * Reverse address lookup / multicast PTR (A10)
    * Service collisions, owner crash cleanup, and documented `reconfirm_record/2`
      platform exception.
  """

  import ExUnit.Assertions

  alias Zeroconf.Codec.{Rdata, Txt}
  alias Zeroconf.Contract.Helpers
  alias Zeroconf.{Error, Instance, Record, Service}

  defmacro __using__(opts) do
    fixture = Keyword.fetch!(opts, :fixture)

    quote do
      describe "live contract: platform integration" do
        test "OS auto-detection registers, browses, and resolves with exact TXT order and scoped addresses" do
          unquote(__MODULE__).run_auto_detect_and_exact_txt(unquote(fixture), &on_exit/1)
        end

        test "updates service TXT in place preserving exact order in resolve_service and query_record" do
          unquote(__MODULE__).run_service_txt_update(unquote(fixture), &on_exit/1)
        end

        test "portable subtype: filters matching services, excludes siblings, normalizes type, and rejects native syntax" do
          unquote(__MODULE__).run_portable_subtype_filtering(unquote(fixture), &on_exit/1)
        end

        test "dual-stack browse delivers one add and one remove per interface" do
          unquote(__MODULE__).run_dual_stack_browse_identity(unquote(fixture), &on_exit/1)
        end

        test "host aliases support unique collision, shared multi-address, TTL, update_record, and scoped resolve_host" do
          unquote(__MODULE__).run_aliases_and_multi_address_resolution(
            unquote(fixture),
            &on_exit/1
          )
        end

        test "manages raw DNS record publish, watch, update, and query with documented observed TTL" do
          unquote(__MODULE__).run_raw_record_lifecycle(unquote(fixture), &on_exit/1)
        end

        test "lazy discovery streams, into: pid, and finite timeouts omit batch markers and clean up live handles" do
          unquote(__MODULE__).run_discovery_modes_and_timeouts(unquote(fixture), &on_exit/1)
        end

        test "handles service collisions, reverse lookup, documented reconfirm_record exception, and owner crash cleanup" do
          unquote(__MODULE__).run_collision_reverse_reconfirm_and_crash(
            unquote(fixture),
            &on_exit/1
          )
        end
      end
    end
  end

  def run_auto_detect_and_exact_txt(fixture, on_exit_fun) do
    assert :os.type() == fixture.expected_os()

    {:ok, zc} = Zeroconf.start_link([])
    on_exit_fun.(fn -> fixture.stop_server(zc) end)

    token = Helpers.unique_token()
    svc_name = "zc-live-#{token}"
    svc_type = Helpers.unique_service_type(token)
    expected_txt = ["first", "flag", {"empty", ""}, {"bin", <<0, 1, 255>>}, {"version", "1"}]

    assert {:ok, reg_ref,
            %Service{name: ^svc_name, type: ^svc_type, domain: "local", port: 42_100}} =
             Zeroconf.register_service(zc,
               name: svc_name,
               type: svc_type,
               port: 42_100,
               txt: expected_txt,
               subtypes: ["_admin"]
             )

    assert {:ok, browse_ref} =
             Zeroconf.browse_services(zc, svc_type, domain: "local", into: self())

    instance = await_service_added!(browse_ref, svc_name, svc_type)
    refute_receive {^browse_ref, :all_for_now}, 50
    refute_receive {^browse_ref, :done}, 20

    assert {:ok, %Service{name: ^svc_name, port: 42_100, host: host} = resolved} =
             Zeroconf.resolve_service(zc, instance, timeout: 5_000, scoped: true)

    assert is_binary(host) and String.ends_with?(host, ".local")
    assert normalize_live_txt(resolved.txt, fixture.capabilities()) == expected_txt

    assert [{ip, if_idx}] = Enum.take(resolved.addresses, 1)
    assert Helpers.valid_ip?(ip)
    assert is_integer(if_idx) and if_idx >= 0

    assert :ok = Zeroconf.cancel(zc, browse_ref)
    assert :ok = Zeroconf.cancel(zc, reg_ref)
    assert {:error, :not_found} = Zeroconf.cancel(zc, reg_ref)
    Helpers.assert_live_handle_count(fixture, zc, 0)
  end

  def run_service_txt_update(fixture, on_exit_fun) do
    {:ok, zc} = fixture.start_server([])
    on_exit_fun.(fn -> fixture.stop_server(zc) end)

    token = Helpers.unique_token()
    svc_name = "zc-txt-#{token}"
    svc_type = Helpers.unique_service_type(token)
    initial_txt = ["first", "init", {"empty", ""}, {"ver", "1"}]

    assert {:ok, reg_ref, %Service{}} =
             Zeroconf.register_service(zc,
               name: svc_name,
               type: svc_type,
               port: 42_101,
               txt: initial_txt
             )

    assert {:ok, browse_ref} =
             Zeroconf.browse_services(zc, svc_type, domain: "local", into: self())

    instance = await_service_added!(browse_ref, svc_name, svc_type)
    assert :ok = Zeroconf.cancel(zc, browse_ref)

    updated_txt = [{"ver", "2"}, {"bin", <<255, 0, 42>>}, {"empty", ""}, "updated", "last"]
    caps = fixture.capabilities()

    assert :ok = Zeroconf.update_service_txt(zc, reg_ref, updated_txt)

    Helpers.eventually_value(fn ->
      resolve_txt_matches(zc, instance, updated_txt, caps)
    end)

    fqdn = "#{svc_name}.#{svc_type}.local"

    Helpers.eventually_value(fn ->
      query_txt_matches(zc, fqdn, updated_txt, caps)
    end)

    assert :ok = Zeroconf.cancel(zc, reg_ref)
    Helpers.assert_live_handle_count(fixture, zc, 0)
  end

  def run_portable_subtype_filtering(fixture, on_exit_fun) do
    {:ok, zc} = fixture.start_server([])
    on_exit_fun.(fn -> fixture.stop_server(zc) end)

    token = Helpers.unique_token()
    base_type = Helpers.unique_service_type(token)
    admin_name = "zc-adm-#{token}"
    plain_name = "zc-pln-#{token}"
    other_name = "zc-oth-#{token}"

    assert {:ok, admin_ref, %Service{}} =
             Zeroconf.register_service(zc,
               name: admin_name,
               type: base_type,
               port: 42_102,
               subtypes: ["_admin"]
             )

    assert {:ok, plain_ref, %Service{}} =
             Zeroconf.register_service(zc, name: plain_name, type: base_type, port: 42_103)

    assert {:ok, other_ref, %Service{}} =
             Zeroconf.register_service(zc,
               name: other_name,
               type: base_type,
               port: 42_104,
               subtypes: ["_other"]
             )

    # Confirm all 3 siblings are live on base_type.
    all_names =
      Zeroconf.browse_services(zc, base_type, domain: "local", timeout: 1_200)
      |> Enum.flat_map(fn
        {:service_added, %Instance{name: name, type: ^base_type}} -> [name]
        _other -> []
      end)
      |> MapSet.new()

    assert MapSet.subset?(MapSet.new([admin_name, plain_name, other_name]), all_names)

    # Portable subtype: "_admin" returns ONLY admin_name with normalized base_type.
    sub_events =
      Zeroconf.browse_services(zc, base_type, domain: "local", subtype: "_admin", timeout: 1_200)
      |> Enum.to_list()

    sub_added =
      for {:service_added, %Instance{} = inst} <- sub_events do
        assert inst.type == base_type
        inst
      end

    assert sub_added != []
    assert Enum.all?(sub_added, &(&1.name == admin_name))
    refute Enum.any?(sub_added, &(&1.name in [plain_name, other_name]))

    [admin_inst | _] = sub_added

    assert {:ok, %Service{name: ^admin_name, type: ^base_type, port: 42_102}} =
             Zeroconf.resolve_service(zc, admin_inst, timeout: 5_000)

    # Native syntax rejected before IPC.
    assert {:error, %Error{reason: :invalid_option}} =
             Zeroconf.browse_services(zc, "_admin._sub.#{base_type}", into: self())

    assert {:error, %Error{reason: :invalid_option}} =
             Zeroconf.browse_services(zc, "#{base_type},_admin", into: self())

    assert :ok = Zeroconf.cancel(zc, other_ref)
    assert :ok = Zeroconf.cancel(zc, plain_ref)
    assert :ok = Zeroconf.cancel(zc, admin_ref)
    Helpers.assert_live_handle_count(fixture, zc, 0)
  end

  def run_dual_stack_browse_identity(fixture, on_exit_fun) do
    {:ok, zc} = fixture.start_server([])
    on_exit_fun.(fn -> fixture.stop_server(zc) end)

    token = Helpers.unique_token()
    svc_name = "zc-dual-#{token}"
    svc_type = Helpers.unique_service_type(token)
    caps = fixture.capabilities()

    assert {:ok, reg_ref, %Service{}} =
             Zeroconf.register_service(zc, name: svc_name, type: svc_type, port: 42_105)

    assert {:ok, browse_ref} =
             Zeroconf.browse_services(zc, svc_type, domain: "local", into: self())

    first = await_dual_stack_first_add!(browse_ref, svc_name, svc_type)

    # Establish active interfaces and verify dual-stack precondition when requested.
    assert {:ok, %Service{host: host}} = Zeroconf.resolve_service(zc, first, timeout: 5_000)

    scoped_addrs =
      zc
      |> Zeroconf.resolve_host(host, family: :any, scoped: true, timeout: 1_500)
      |> Enum.to_list()

    dual_stack_ifs =
      if Map.get(caps, :check_avahi_dual_stack_env, false) and
           System.get_env("ZEROCONF_AVAHI_EXPECT_DUAL_STACK") in ["1", "true", "yes"] do
        has_v4? = Enum.any?(scoped_addrs, fn {ip, _ifi} -> tuple_size(ip) == 4 end)
        has_v6? = Enum.any?(scoped_addrs, fn {ip, _ifi} -> tuple_size(ip) == 8 end)

        assert has_v4? and has_v6?,
               "expected dual-stack host #{host} to resolve both IPv4 and IPv6 addresses, " <>
                 "got #{inspect(scoped_addrs)}"

        wait_for_dual_stack_tracked_interfaces(fixture, zc, svc_name, svc_type)
      else
        MapSet.new()
      end

    # Drain any additional events queued during the addition phase (before cancel).
    {extra_adds, early_removes} = collect_service_events(browse_ref, svc_name, svc_type, 100)

    assert early_removes == [],
           "expected no :service_removed during addition phase before cancel, got #{inspect(early_removes)}"

    added = [first | extra_adds]

    added_by_if = Enum.frequencies_by(added, & &1.interface_index)

    assert Enum.all?(added_by_if, fn {_if_idx, count} -> count == 1 end),
           "expected one :service_added per interface_index, got #{inspect(added)}"

    assert_dual_stack_interfaces_present(dual_stack_ifs, added_by_if, :service_added)

    expected_ifs = MapSet.new(added, & &1.interface_index)

    assert :ok = Zeroconf.cancel(zc, reg_ref)

    {removed, late_adds} =
      collect_removals_for_interfaces(browse_ref, svc_name, svc_type, expected_ifs)

    assert late_adds == [],
           "expected no :service_added during removal phase after cancel, got #{inspect(late_adds)}"

    removed_by_if = Enum.frequencies_by(removed, & &1.interface_index)

    assert Enum.all?(removed_by_if, fn {_if_idx, count} -> count == 1 end),
           "expected one :service_removed per interface_index, got #{inspect(removed)}"

    assert MapSet.new(removed, & &1.interface_index) == expected_ifs
    assert_dual_stack_interfaces_present(dual_stack_ifs, removed_by_if, :service_removed)

    assert :ok = Zeroconf.cancel(zc, browse_ref)
    Helpers.assert_live_handle_count(fixture, zc, 0)
  end

  def run_aliases_and_multi_address_resolution(fixture, on_exit_fun) do
    {:ok, zc} = fixture.start_server([])
    on_exit_fun.(fn -> fixture.stop_server(zc) end)

    token = Helpers.unique_token()

    # 1. Unique alias collision + live update_record + withdrawal.
    u_alias = "zc-ualias-#{token}.local"
    ip1 = {192, 0, 2, 141}
    ip2 = {192, 0, 2, 142}
    {:ok, rdata2} = Rdata.encode_a(ip2)

    assert {:ok, u_ref} = Zeroconf.register_alias(zc, u_alias, ip1, ttl: 180)
    assert {:error, :collision} = Zeroconf.register_alias(zc, u_alias, ip2, ttl: 180)

    assert [{^ip1, if_idx}] =
             zc
             |> Zeroconf.resolve_host(u_alias, family: :inet, scoped: true, timeout: 5_000)
             |> Enum.take(1)

    assert is_integer(if_idx) and if_idx >= 0

    assert :ok = Zeroconf.update_record(zc, u_ref, rdata2, ttl: 60)

    Helpers.eventually_value(
      fn ->
        ips = MapSet.new(Zeroconf.resolve_host(zc, u_alias, family: :inet, timeout: 500))
        if ips == MapSet.new([ip2]), do: {:ok, ips}, else: :retry
      end,
      5_000
    )

    assert :ok = Zeroconf.cancel(zc, u_ref)

    # 2. Shared multi-address alias (A + A + AAAA) resolved via resolve_host/3 (A9 + A11).
    s_alias = "zc-salias-#{token}.local"
    s_ip4_a = {192, 0, 2, 151}
    s_ip4_b = {192, 0, 2, 152}
    s_ip6 = {0x2001, 0xDB8, 0, 0, 0, 0, 0, 0x151}

    assert {:ok, r1} = Zeroconf.register_alias(zc, s_alias, s_ip4_a, shared: true, ttl: 120)
    assert {:ok, r2} = Zeroconf.register_alias(zc, s_alias, s_ip4_b, shared: true, ttl: 120)
    assert {:ok, r3} = Zeroconf.register_alias(zc, s_alias, s_ip6, shared: true, ttl: 120)

    Helpers.eventually_value(
      fn ->
        got = MapSet.new(Zeroconf.resolve_host(zc, s_alias, family: :any, timeout: 1_000))
        expected = MapSet.new([s_ip4_a, s_ip4_b, s_ip6])
        if MapSet.subset?(expected, got), do: {:ok, got}, else: :retry
      end,
      5_000
    )

    for ref <- [r3, r2, r1], do: assert(:ok = Zeroconf.cancel(zc, ref))
    Helpers.assert_live_handle_count(fixture, zc, 0)
  end

  def run_raw_record_lifecycle(fixture, on_exit_fun) do
    {:ok, zc} = fixture.start_server([])
    on_exit_fun.(fn -> fixture.stop_server(zc) end)

    token = Helpers.unique_token()
    rec_name = "zc-rec-#{token}.local"
    rdata_v1 = <<4, "k=v1">>
    rdata_v2 = <<4, "k=v2">>
    caps = fixture.capabilities()

    assert {:ok, watch_ref} = Zeroconf.watch_record(zc, rec_name, :txt, into: self())

    rec = %Record{name: rec_name, type: :txt, class: :in, rdata: rdata_v1, ttl: 120}
    assert {:ok, rec_ref} = Zeroconf.register_record(zc, rec)
    seen1 = await_record_rdata!(watch_ref, rec_name, rdata_v1)
    Helpers.assert_observed_ttl(seen1.ttl, caps)

    assert :ok = Zeroconf.update_record(zc, rec_ref, rdata_v2, ttl: 60)
    seen2 = await_record_rdata!(watch_ref, rec_name, rdata_v2)
    Helpers.assert_observed_ttl(seen2.ttl, caps)

    assert [%Record{name: ^rec_name, type: :txt, rdata: ^rdata_v2, ttl: q_ttl}] =
             zc
             |> Zeroconf.query_record(rec_name, :txt, timeout: 5_000)
             |> Stream.filter(&(&1.rdata == rdata_v2))
             |> Enum.take(1)

    Helpers.assert_observed_ttl(q_ttl, caps)

    assert :ok = Zeroconf.cancel(zc, watch_ref)
    assert :ok = Zeroconf.cancel(zc, rec_ref)
    Helpers.assert_live_handle_count(fixture, zc, 0)
  end

  def run_discovery_modes_and_timeouts(fixture, on_exit_fun) do
    {:ok, zc} = fixture.start_server([])
    on_exit_fun.(fn -> fixture.stop_server(zc) end)

    token = Helpers.unique_token()
    svc_name = "zc-mode-#{token}"
    svc_type = Helpers.unique_service_type(token)

    # Lazy creation and timeout: 0 open zero live handles.
    stream = Zeroconf.browse_services(zc, svc_type, domain: "local")

    assert [] =
             Zeroconf.browse_services(zc, svc_type, domain: "local", timeout: 0) |> Enum.to_list()

    Helpers.assert_live_handle_count(fixture, zc, 0)

    assert {:ok, reg_ref, %Service{}} =
             Zeroconf.register_service(zc, name: svc_name, type: svc_type, port: 42_106)

    # Re-enumerate stream twice with Enum.take(1) and verify handle cleanup each time.
    for _ <- 1..2 do
      assert [{:service_added, %Instance{name: ^svc_name, type: ^svc_type}}] =
               stream
               |> Stream.filter(&match?({:service_added, %Instance{name: ^svc_name}}, &1))
               |> Enum.take(1)

      Helpers.assert_live_handle_count(fixture, zc, 1)
    end

    # Bounded stream omits batch markers and :timeout sentinel.
    stream_events =
      Zeroconf.browse_services(zc, svc_type, domain: "local", timeout: 800)
      |> Enum.to_list()

    assert Enum.any?(stream_events, &match?({:service_added, %Instance{name: ^svc_name}}, &1))
    refute :all_for_now in stream_events
    refute :done in stream_events
    refute :timeout in stream_events
    Helpers.assert_live_handle_count(fixture, zc, 1)

    # Bounded into: self() delivers {ref, :timeout} and retires ref.
    assert {:ok, b_ref} =
             Zeroconf.browse_services(zc, svc_type, domain: "local", into: self(), timeout: 800)

    into_events = Helpers.collect_until_timeout!(b_ref, 3_000)
    assert Enum.any?(into_events, &match?({:service_added, %Instance{name: ^svc_name}}, &1))
    refute :all_for_now in into_events
    refute :done in into_events
    assert {:error, :not_found} = Zeroconf.cancel(zc, b_ref)
    Helpers.assert_live_handle_count(fixture, zc, 1)

    assert :ok = Zeroconf.cancel(zc, reg_ref)
    Helpers.assert_live_handle_count(fixture, zc, 0)
  end

  def run_collision_reverse_reconfirm_and_crash(fixture, on_exit_fun) do
    {:ok, zc1} = fixture.start_server([])
    {:ok, zc2} = fixture.start_server([])

    on_exit_fun.(fn ->
      fixture.stop_server(zc2)
      fixture.stop_server(zc1)
    end)

    token = Helpers.unique_token()
    verify_live_service_collision(zc1, zc2, token)
    verify_live_reverse_lookup(fixture, zc1, token)
    verify_live_reconfirm(fixture, zc1, token)
    verify_live_owner_crash_cleanup(zc1, token)
    Helpers.assert_live_handle_count(fixture, zc1, 0)
    Helpers.assert_live_handle_count(fixture, zc2, 0)
  end

  defp verify_live_service_collision(zc1, zc2, token) do
    svc_name = "zc-col-#{token}"
    svc_type = Helpers.unique_service_type(token)

    assert {:ok, ref1, %Service{name: ^svc_name}} =
             Zeroconf.register_service(zc1, name: svc_name, type: svc_type, port: 42_110)

    assert {:error, :collision} =
             Zeroconf.register_service(zc2,
               name: svc_name,
               type: svc_type,
               port: 42_109,
               auto_rename: false
             )

    assert {:ok, ref2, %Service{name: renamed}} =
             Zeroconf.register_service(zc2,
               name: svc_name,
               type: svc_type,
               port: 42_109,
               auto_rename: true
             )

    assert renamed != svc_name
    assert String.starts_with?(renamed, svc_name)

    assert :ok = Zeroconf.cancel(zc2, ref2)
    assert :ok = Zeroconf.cancel(zc1, ref1)
  end

  defp verify_live_reverse_lookup(fixture, zc, token) do
    caps = fixture.capabilities()

    # 1. Local host reverse lookup: when strict_local_host_reverse_match is true (Avahi),
    #    require a non-empty IPv4 resolution and unconditionally assert the resolved
    #    hostname matches host_name (catching any conflicting unicast PTR shadow).
    if Map.get(caps, :strict_local_host_reverse_match, false) do
      {host_name, host_ip} = discover_local_host_ip(zc, token)
      assert Helpers.valid_ip?(host_ip), "expected live IPv4 address for #{host_name}"
      assert {:ok, reversed} = Zeroconf.resolve_address(zc, host_ip, timeout: 5_000)

      assert Helpers.matches_host?(reversed, host_name),
             "expected reverse lookup of #{inspect(host_ip)} to match #{host_name}, got #{inspect(reversed)}"
    else
      assert Map.has_key?(fixture.platform_exceptions(), :local_host_reverse_match)
      assert {:ok, loopback} = Zeroconf.resolve_address(zc, {127, 0, 0, 1}, timeout: 5_000)
      assert is_binary(loopback) and byte_size(loopback) > 0
    end

    # 2. When supported by the daemon (Bonjour), also verify synthetic RFC 5737
    #    ForceMulticast PTR registration & unconditional reverse hostname match.
    if Map.get(caps, :supports_multicast_ptr_registration, false) do
      octet = :rand.uniform(240) + 10
      test_ip = {192, 0, 2, octet}
      arpa_name = "#{octet}.2.0.192.in-addr.arpa"
      label = "zc-ptr-#{token}"
      target = "#{label}.local"
      rdata = <<byte_size(label), label::binary, 5, "local", 0>>

      rec = %Record{name: arpa_name, type: :ptr, class: :in, rdata: rdata, ttl: 120}
      assert {:ok, ptr_ref} = Zeroconf.register_record(zc, rec, shared: true)

      assert {:ok, reversed} = Zeroconf.resolve_address(zc, test_ip, timeout: 5_000)

      assert Helpers.matches_host?(reversed, target),
             "expected reverse lookup of #{inspect(test_ip)} to match #{target}, got #{inspect(reversed)}"

      assert :ok = Zeroconf.cancel(zc, ptr_ref)
    else
      assert Map.has_key?(fixture.platform_exceptions(), :multicast_ptr_registration)
    end
  end

  defp wait_for_dual_stack_tracked_interfaces(fixture, zc, svc_name, svc_type) do
    assert function_exported?(fixture, :dual_stack_tracked_interfaces, 3),
           "expected #{inspect(fixture)} to implement dual_stack_tracked_interfaces/3"

    Helpers.wait_until(
      fn -> MapSet.size(fixture.dual_stack_tracked_interfaces(zc, svc_name, svc_type)) > 0 end,
      3_000,
      fn ->
        "expected #{inspect(fixture)} to report both IPv4 and IPv6 protocols for #{svc_name} (#{svc_type})"
      end
    )

    dual_stack_ifs = fixture.dual_stack_tracked_interfaces(zc, svc_name, svc_type)
    assert MapSet.size(dual_stack_ifs) > 0
    dual_stack_ifs
  end

  defp assert_dual_stack_interfaces_present(dual_stack_ifs, counts_by_if, event_kind) do
    for if_idx <- dual_stack_ifs do
      assert Map.get(counts_by_if, if_idx) == 1,
             "expected dual-stack interface #{if_idx} to appear exactly once in #{inspect(event_kind)}, " <>
               "got #{inspect(counts_by_if)}"
    end
  end

  defp discover_local_host_ip(zc, token) do
    svc_name = "zc-rev-#{token}"
    svc_type = Helpers.unique_service_type(token)

    assert {:ok, reg_ref, %Service{}} =
             Zeroconf.register_service(zc, name: svc_name, type: svc_type, port: 42_115)

    assert {:ok, browse_ref} =
             Zeroconf.browse_services(zc, svc_type, domain: "local", into: self())

    instance = await_service_added!(browse_ref, svc_name, svc_type)
    assert :ok = Zeroconf.cancel(zc, browse_ref)

    assert {:ok, %Service{host: host} = resolved} =
             Zeroconf.resolve_service(zc, instance, timeout: 5_000, family: :inet)

    ip = resolved.addresses |> Enum.take(1) |> List.first()
    assert :ok = Zeroconf.cancel(zc, reg_ref)
    {host, ip}
  end

  defp verify_live_reconfirm(fixture, zc, token) do
    rec_name = "zc-reconf-#{token}.local"
    rec = %Record{name: rec_name, type: :txt, class: :in, rdata: <<3, "k=v">>, ttl: 120}

    if Map.get(fixture.capabilities(), :reconfirm_record, false) do
      assert {:ok, r_ref} = Zeroconf.register_record(zc, rec)

      assert [queried] =
               zc
               |> Zeroconf.query_record(rec_name, :txt, timeout: 5_000)
               |> Enum.take(1)

      assert :ok = Zeroconf.reconfirm_record(zc, queried)
      assert :ok = Zeroconf.cancel(zc, r_ref)
    else
      assert Map.has_key?(fixture.platform_exceptions(), :reconfirm_record)
      assert {:error, %Error{reason: :unsupported}} = Zeroconf.reconfirm_record(zc, rec)
    end
  end

  defp verify_live_owner_crash_cleanup(zc, token) do
    svc_name = "zc-crash-#{token}"
    svc_type = Helpers.unique_service_type(token)
    parent = self()

    owner =
      spawn(fn ->
        {:ok, _ref, %Service{}} =
          Zeroconf.register_service(zc, name: svc_name, type: svc_type, port: 42_120)

        send(parent, :registered)
        receive do: (:hold -> :ok)
      end)

    mon = Process.monitor(owner)
    assert_receive :registered, 5_000

    Process.exit(owner, :kill)
    assert_receive {:DOWN, ^mon, :process, ^owner, :killed}, 2_000

    ref2 =
      Helpers.eventually_value(
        fn -> try_reregister_after_crash(zc, svc_name, svc_type) end,
        5_000
      )

    assert :ok = Zeroconf.cancel(zc, ref2)
  end

  defp try_reregister_after_crash(zc, svc_name, svc_type) do
    case Zeroconf.register_service(zc,
           name: svc_name,
           type: svc_type,
           port: 42_119,
           auto_rename: false
         ) do
      {:ok, ref, %Service{name: ^svc_name}} -> {:ok, ref}
      {:error, :collision} -> :retry
    end
  end

  defp await_service_added!(browse_ref, svc_name, svc_type) do
    Helpers.await_event!(browse_ref, fn
      {:service_added, %Instance{name: ^svc_name, type: ^svc_type} = inst} -> {:match, inst}
      _other -> :continue
    end)
  end

  defp await_dual_stack_first_add!(browse_ref, svc_name, svc_type) do
    Helpers.await_event!(browse_ref, fn
      {:service_added, %Instance{name: ^svc_name, type: ^svc_type} = inst} ->
        {:match, inst}

      {:service_removed, %Instance{name: ^svc_name, type: ^svc_type} = inst} ->
        flunk(
          "expected no :service_removed during addition phase before cancel, got #{inspect(inst)}"
        )

      _other ->
        :continue
    end)
  end

  defp await_record_rdata!(watch_ref, rec_name, expected_rdata) do
    Helpers.await_event!(watch_ref, fn
      {:record_added, %Record{name: ^rec_name, type: :txt, rdata: ^expected_rdata} = rec} ->
        {:match, rec}

      _other ->
        :continue
    end)
  end

  defp collect_service_events(ref, name, type, window_ms) do
    deadline = System.monotonic_time(:millisecond) + window_ms
    do_collect_service_events(ref, name, type, deadline, [], [])
  end

  defp do_collect_service_events(ref, name, type, deadline, adds, removes) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {^ref, {:service_added, %Instance{name: ^name, type: ^type} = inst}} ->
        do_collect_service_events(ref, name, type, deadline, [inst | adds], removes)

      {^ref, {:service_removed, %Instance{name: ^name, type: ^type} = inst}} ->
        do_collect_service_events(ref, name, type, deadline, adds, [inst | removes])

      {^ref, _other} ->
        do_collect_service_events(ref, name, type, deadline, adds, removes)
    after
      remaining -> {Enum.reverse(adds), Enum.reverse(removes)}
    end
  end

  defp collect_removals_for_interfaces(ref, name, type, expected_ifs) do
    state = %{
      ref: ref,
      name: name,
      type: type,
      expected_ifs: expected_ifs,
      seen_ifs: MapSet.new(),
      deadline: System.monotonic_time(:millisecond) + 5_000,
      removes: [],
      adds: []
    }

    do_collect_removals(state)
  end

  defp do_collect_removals(%{expected_ifs: expected_ifs, seen_ifs: seen_ifs} = state) do
    if MapSet.subset?(expected_ifs, seen_ifs) do
      {extra_adds, extra_removes} =
        collect_service_events(state.ref, state.name, state.type, 250)

      {Enum.reverse(state.removes) ++ extra_removes, Enum.reverse(state.adds) ++ extra_adds}
    else
      receive_removal_event(state)
    end
  end

  defp receive_removal_event(%{ref: ref, name: name, type: type, deadline: deadline} = state) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {^ref, {:service_removed, %Instance{name: ^name, type: ^type} = inst}} ->
        do_collect_removals(%{
          state
          | seen_ifs: MapSet.put(state.seen_ifs, inst.interface_index),
            removes: [inst | state.removes]
        })

      {^ref, {:service_added, %Instance{name: ^name, type: ^type} = inst}} ->
        do_collect_removals(%{state | adds: [inst | state.adds]})

      {^ref, _other} ->
        do_collect_removals(state)
    after
      remaining ->
        flunk(
          "timed out waiting for :service_removed on interfaces #{inspect(state.expected_ifs)}, " <>
            "got #{inspect(state.seen_ifs)}"
        )
    end
  end

  defp resolve_txt_matches(zc, instance, expected_txt, caps) do
    case Zeroconf.resolve_service(zc, instance, timeout: 5_000) do
      {:ok, %Service{txt: txt}} ->
        if normalize_live_txt(txt, caps) == expected_txt, do: {:ok, :matched}, else: :retry

      _other ->
        :retry
    end
  end

  defp query_txt_matches(zc, fqdn, expected_txt, caps) do
    found? =
      zc
      |> Zeroconf.query_record(fqdn, :txt, timeout: 1_500)
      |> Enum.any?(&record_txt_matches?(&1, expected_txt, caps))

    if found?, do: {:ok, :matched}, else: :retry
  end

  defp record_txt_matches?(%Record{rdata: rdata}, expected_txt, caps) do
    case Txt.decode(rdata) do
      {:ok, entries} -> normalize_live_txt(entries, caps) == expected_txt
      {:error, _} -> false
    end
  end

  defp normalize_live_txt(entries, caps) do
    if Map.get(caps, :strip_avahi_cookie_txt, false) do
      Enum.reject(entries, &match?({"org.freedesktop.Avahi.cookie", _}, &1))
    else
      entries
    end
  end
end
