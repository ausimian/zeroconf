defmodule Zeroconf.Contract.Scenarios.LiveIntegration do
  @moduledoc """
  Shared live-daemon integration contract scenarios executed against real
  `avahi-daemon` (Linux CI) and `mDNSResponder` (macOS CI).

  Intentional platform exceptions are declared explicitly by each backend's
  `Zeroconf.Contract.LiveFixture` implementation via `capabilities/0` and
  `platform_exceptions/0`.

  Phase 2 extension points:
    * Exact TXT order across both daemons (once A13 lands).
    * Dual-stack identity and coalescing (once A12 lands).
    * Link-local IPv6 address scope (once C14 lands).
    * Portable `subtype:` browsing (once C12 lands).
    * Alias sharing, TTL, update, and collision parity (once A11 lands).
    * Conflicting unicast vs multicast reverse answers (once A10 lands).
  """

  import ExUnit.Assertions

  alias Zeroconf.Codec.Txt
  alias Zeroconf.Contract.Helpers
  alias Zeroconf.{Error, Instance, Record, Service}

  defmacro __using__(opts) do
    fixture = Keyword.fetch!(opts, :fixture)

    quote do
      describe "live contract: platform integration" do
        test "OS auto-detection starts expected backend and registers/browses/resolves a service" do
          unquote(__MODULE__).run_auto_detect_and_service_flow(unquote(fixture), &on_exit/1)
        end

        test "updates service TXT in place and observes updated TXT via resolve_service and query_record" do
          unquote(__MODULE__).run_service_txt_update(unquote(fixture), &on_exit/1)
        end

        test "registers a .local host alias and resolves it via resolve_host" do
          unquote(__MODULE__).run_alias_publish_and_resolve(unquote(fixture), &on_exit/1)
        end

        test "handles service collisions: auto_rename: false collides and auto_rename: true renames" do
          unquote(__MODULE__).run_service_collision(unquote(fixture), &on_exit/1)
        end

        test "manages raw DNS record publish, watch, update, and query lifecycle" do
          unquote(__MODULE__).run_raw_record_lifecycle(unquote(fixture), &on_exit/1)
        end

        test "honours documented reconfirm_record capability and owner crash cleanup" do
          unquote(__MODULE__).run_reconfirm_and_owner_crash(unquote(fixture), &on_exit/1)
        end
      end
    end
  end

  def run_auto_detect_and_service_flow(fixture, on_exit_fun) do
    assert :os.type() == fixture.expected_os()

    {:ok, zc} = Zeroconf.start_link([])
    on_exit_fun.(fn -> fixture.stop_server(zc) end)

    token = Helpers.unique_token()
    svc_name = "zc-live-#{token}"
    svc_type = Helpers.unique_service_type(token)
    expected_txt = [{"version", "1"}, "tls"]

    assert {:ok, reg_ref,
            %Service{name: ^svc_name, type: ^svc_type, domain: "local", port: 42_100}} =
             Zeroconf.register_service(zc,
               name: svc_name,
               type: svc_type,
               port: 42_100,
               txt: expected_txt,
               subtypes: ["_admin"]
             )

    assert {:ok, browse_ref} = Zeroconf.browse_services(zc, svc_type, domain: "local")
    instance = await_service_added!(browse_ref, svc_name, svc_type)

    assert {:ok, %Service{name: ^svc_name, port: 42_100, host: host} = resolved} =
             Zeroconf.resolve_service(zc, instance, timeout: 5_000)

    assert is_binary(host) and String.ends_with?(host, ".local")
    assert_live_txt_equal(resolved.txt, expected_txt, fixture.capabilities())

    assert [ip] = Enum.take(resolved.addresses, 1)
    assert Helpers.valid_ip?(ip)

    assert :ok = Zeroconf.cancel(zc, browse_ref)
    assert :ok = Zeroconf.cancel(zc, reg_ref)
    assert {:error, :not_found} = Zeroconf.cancel(zc, reg_ref)
  end

  def run_service_txt_update(fixture, on_exit_fun) do
    {:ok, zc} = fixture.start_server([])
    on_exit_fun.(fn -> fixture.stop_server(zc) end)

    token = Helpers.unique_token()
    svc_name = "zc-txt-#{token}"
    svc_type = Helpers.unique_service_type(token)

    assert {:ok, reg_ref, %Service{}} =
             Zeroconf.register_service(zc,
               name: svc_name,
               type: svc_type,
               port: 42_101,
               txt: [{"ver", "1"}, "init"]
             )

    assert {:ok, browse_ref} = Zeroconf.browse_services(zc, svc_type, domain: "local")
    instance = await_service_added!(browse_ref, svc_name, svc_type)
    assert :ok = Zeroconf.cancel(zc, browse_ref)

    updated_txt = [{"ver", "2"}, "updated"]
    caps = fixture.capabilities()
    expected_cmp = expected_live_txt(updated_txt, caps)

    assert :ok = Zeroconf.update_service_txt(zc, reg_ref, updated_txt)

    Helpers.eventually_value(fn ->
      resolve_txt_matches(zc, instance, expected_cmp, caps)
    end)

    fqdn = "#{svc_name}.#{svc_type}.local"

    Helpers.eventually_value(fn ->
      query_txt_matches(zc, fqdn, expected_cmp, caps)
    end)

    assert :ok = Zeroconf.cancel(zc, reg_ref)
  end

  def run_alias_publish_and_resolve(fixture, on_exit_fun) do
    {:ok, zc} = fixture.start_server([])
    on_exit_fun.(fn -> fixture.stop_server(zc) end)

    token = Helpers.unique_token()
    alias_host = "zc-alias-#{token}.local"
    ip = {192, 0, 2, 42}

    assert {:ok, ref} = Zeroconf.register_alias(zc, alias_host, ip, ttl: 120)

    assert [^ip] =
             zc
             |> Zeroconf.resolve_host(alias_host, family: :inet, timeout: 5_000)
             |> Enum.take(1)

    assert :ok = Zeroconf.cancel(zc, ref)
  end

  def run_service_collision(fixture, on_exit_fun) do
    {:ok, zc1} = fixture.start_server([])
    {:ok, zc2} = fixture.start_server([])

    on_exit_fun.(fn ->
      fixture.stop_server(zc2)
      fixture.stop_server(zc1)
    end)

    token = Helpers.unique_token()
    svc_name = "zc-col-#{token}"
    svc_type = Helpers.unique_service_type(token)

    assert {:ok, ref1, %Service{name: ^svc_name}} =
             Zeroconf.register_service(zc1, name: svc_name, type: svc_type, port: 42_110)

    # Strictly lower port on zc2 ensures deterministic RFC 6762 §8.2 tiebreaking on both daemons.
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

  def run_raw_record_lifecycle(fixture, on_exit_fun) do
    {:ok, zc} = fixture.start_server([])
    on_exit_fun.(fn -> fixture.stop_server(zc) end)

    token = Helpers.unique_token()
    rec_name = "zc-rec-#{token}.local"
    rdata_v1 = <<4, "k=v1">>
    rdata_v2 = <<4, "k=v2">>

    assert {:ok, watch_ref} = Zeroconf.watch_record(zc, rec_name, :txt)

    rec = %Record{name: rec_name, type: :txt, class: :in, rdata: rdata_v1, ttl: 120}
    assert {:ok, rec_ref} = Zeroconf.register_record(zc, rec)
    await_record_rdata!(watch_ref, rec_name, rdata_v1)

    assert :ok = Zeroconf.update_record(zc, rec_ref, rdata_v2, ttl: 60)
    await_record_rdata!(watch_ref, rec_name, rdata_v2)

    assert [%Record{name: ^rec_name, type: :txt, rdata: ^rdata_v2}] =
             zc
             |> Zeroconf.query_record(rec_name, :txt, timeout: 5_000)
             |> Stream.filter(&(&1.rdata == rdata_v2))
             |> Enum.take(1)

    assert :ok = Zeroconf.cancel(zc, watch_ref)
    assert :ok = Zeroconf.cancel(zc, rec_ref)
  end

  def run_reconfirm_and_owner_crash(fixture, on_exit_fun) do
    {:ok, zc} = fixture.start_server([])
    on_exit_fun.(fn -> fixture.stop_server(zc) end)

    token = Helpers.unique_token()
    verify_live_reconfirm(fixture, zc, token)
    verify_live_owner_crash_cleanup(zc, token)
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

  defp await_record_rdata!(watch_ref, rec_name, expected_rdata) do
    Helpers.await_event!(watch_ref, fn
      {:record_added, %Record{name: ^rec_name, type: :txt, rdata: ^expected_rdata}} ->
        {:match, :ok}

      _other ->
        :continue
    end)
  end

  defp resolve_txt_matches(zc, instance, expected_cmp, caps) do
    case Zeroconf.resolve_service(zc, instance, timeout: 5_000) do
      {:ok, %Service{txt: txt}} ->
        if normalize_live_txt(txt, caps) == expected_cmp, do: {:ok, :matched}, else: :retry

      _other ->
        :retry
    end
  end

  defp query_txt_matches(zc, fqdn, expected_cmp, caps) do
    found? =
      zc
      |> Zeroconf.query_record(fqdn, :txt, timeout: 1_500)
      |> Enum.any?(&record_txt_matches?(&1, expected_cmp, caps))

    if found?, do: {:ok, :matched}, else: :retry
  end

  defp record_txt_matches?(%Record{rdata: rdata}, expected_cmp, caps) do
    case Txt.decode(rdata) do
      {:ok, entries} -> normalize_live_txt(entries, caps) == expected_cmp
      {:error, _} -> false
    end
  end

  defp assert_live_txt_equal(observed, expected, caps) do
    assert normalize_live_txt(observed, caps) == expected_live_txt(expected, caps)
  end

  defp normalize_live_txt(entries, caps) do
    entries =
      if Map.get(caps, :strip_avahi_cookie_txt, false) do
        Enum.reject(entries, &match?({"org.freedesktop.Avahi.cookie", _}, &1))
      else
        entries
      end

    if Map.get(caps, :exact_txt_order, true), do: entries, else: Enum.sort(entries)
  end

  defp expected_live_txt(entries, caps) do
    if Map.get(caps, :exact_txt_order, true), do: entries, else: Enum.sort(entries)
  end
end
