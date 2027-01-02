defmodule Zeroconf.Contract.Scenarios.Publishing do
  @moduledoc """
  Shared deterministic contract scenarios for publishing services, TXT order &
  updates, subtypes, late service renames (C13), host aliases (A11), raw DNS
  records, collision handling, and recoverable record update errors (C11/A11/B8).
  """

  import ExUnit.Assertions

  alias Zeroconf.Codec.Rdata
  alias Zeroconf.Contract.Helpers
  alias Zeroconf.{Error, Record, Service}

  defmacro __using__(opts) do
    fixture = Keyword.fetch!(opts, :fixture)

    quote do
      describe "contract: publishing" do
        test "registers a service with exact TXT order and subtypes, updates TXT, and cancels cleanly" do
          unquote(__MODULE__).run_service_lifecycle(unquote(fixture), &on_exit/1)
        end

        test "handles initial service collisions with auto_rename: false and auto_rename: true" do
          unquote(__MODULE__).run_service_collision(unquote(fixture), &on_exit/1)
        end

        test "handles late post-establishment collision: auto_rename: true renames non-terminally and auto_rename: false retires handle" do
          unquote(__MODULE__).run_late_service_collision(unquote(fixture), &on_exit/1)
        end

        test "registers IPv4 and IPv6 host aliases with unique/shared semantics, TTL, and update_record" do
          unquote(__MODULE__).run_alias_lifecycle(unquote(fixture), &on_exit/1)
        end

        test "registers, updates, handles recoverable update error without retiring handle, collides, and cancels raw records" do
          unquote(__MODULE__).run_record_lifecycle(unquote(fixture), &on_exit/1)
        end
      end
    end
  end

  def run_service_lifecycle(fixture, on_exit_fun) do
    {:ok, ctx} = fixture.start_server([])
    on_exit_fun.(fn -> fixture.stop_server(ctx) end)

    initial_txt = ["first", "flag", {"empty", ""}, {"bin", <<0, 1, 255>>}, {"version", "1"}]

    assert {:ok, ref,
            %Service{
              name: "Contract Web",
              type: "_http._tcp",
              domain: "local",
              port: 4000,
              txt: ^initial_txt,
              subtypes: ["_admin", "_v2"]
            }} =
             Zeroconf.register_service(ctx.zc,
               name: "Contract Web",
               type: "_http._tcp",
               port: 4000,
               txt: initial_txt,
               subtypes: ["_admin", "_v2"]
             )

    assert :ok = Zeroconf.update_service_txt(ctx.zc, ref, [{"version", "2"}, "h2"])
    assert :ok = Zeroconf.cancel(ctx.zc, ref)
    assert {:error, :not_found} = Zeroconf.cancel(ctx.zc, ref)
    Helpers.assert_clean_state(fixture, ctx)
  end

  def run_service_collision(fixture, on_exit_fun) do
    {:ok, ctx} = fixture.start_server([])
    on_exit_fun.(fn -> fixture.stop_server(ctx) end)

    :ok = fixture.script_service_collision(ctx, "Dup")

    assert {:error, :collision} =
             Zeroconf.register_service(ctx.zc,
               name: "Dup",
               type: "_http._tcp",
               port: 4001,
               auto_rename: false
             )

    Helpers.assert_clean_state(fixture, ctx)

    :ok = fixture.script_service_collision(ctx, "Dup")

    assert {:ok, ref, %Service{name: renamed, type: "_http._tcp", port: 4001}} =
             Zeroconf.register_service(ctx.zc,
               name: "Dup",
               type: "_http._tcp",
               port: 4001,
               auto_rename: true
             )

    assert renamed != "Dup"
    assert String.starts_with?(renamed, "Dup")

    assert :ok = Zeroconf.cancel(ctx.zc, ref)
    Helpers.assert_clean_state(fixture, ctx)
  end

  def run_late_service_collision(fixture, on_exit_fun) do
    {:ok, ctx} = fixture.start_server([])
    on_exit_fun.(fn -> fixture.stop_server(ctx) end)

    # 1. auto_rename: true -> non-terminal {:service_renamed, %Service{}} keeping ref active.
    assert {:ok, ref_auto, %Service{name: "LateAuto", txt: [{"v", "1"}]}} =
             Zeroconf.register_service(ctx.zc,
               name: "LateAuto",
               type: "_http._tcp",
               port: 4010,
               txt: [{"v", "1"}],
               auto_rename: true
             )

    :ok = fixture.inject_service_late_collision(ctx, ref_auto, true)

    assert_receive {^ref_auto,
                    {:service_renamed,
                     %Service{name: renamed1, type: "_http._tcp", port: 4010, txt: [{"v", "1"}]}}},
                   1_000

    assert renamed1 != "LateAuto"
    assert String.starts_with?(renamed1, "LateAuto")

    # Original ref remains active for update_service_txt/3, further renames, and cancel/2.
    assert :ok = Zeroconf.update_service_txt(ctx.zc, ref_auto, [{"v", "2"}])

    :ok = fixture.inject_service_late_collision(ctx, ref_auto, true)

    assert_receive {^ref_auto,
                    {:service_renamed,
                     %Service{name: renamed2, type: "_http._tcp", port: 4010, txt: [{"v", "2"}]}}},
                   1_000

    assert renamed2 != renamed1
    assert :ok = Zeroconf.cancel(ctx.zc, ref_auto)
    assert {:error, :not_found} = Zeroconf.cancel(ctx.zc, ref_auto)
    Helpers.assert_clean_state(fixture, ctx)

    # 2. auto_rename: false -> terminal {:error, %Error{reason: :collision}} retiring ref.
    assert {:ok, ref_fixed, %Service{name: "LateFixed"}} =
             Zeroconf.register_service(ctx.zc,
               name: "LateFixed",
               type: "_http._tcp",
               port: 4011,
               auto_rename: false
             )

    :ok = fixture.inject_service_late_collision(ctx, ref_fixed, false)

    assert_receive {^ref_fixed, {:error, %Error{reason: :collision}}}, 1_000
    assert {:error, :not_found} = Zeroconf.update_service_txt(ctx.zc, ref_fixed, [{"v", "2"}])
    assert {:error, :not_found} = Zeroconf.cancel(ctx.zc, ref_fixed)
    Helpers.assert_clean_state(fixture, ctx)
  end

  def run_alias_lifecycle(fixture, on_exit_fun) do
    {:ok, ctx} = fixture.start_server([])
    on_exit_fun.(fn -> fixture.stop_server(ctx) end)

    assert {:ok, v4_ref} =
             Zeroconf.register_alias(ctx.zc, "alias-v4.local", {192, 0, 2, 10},
               interface_index: 0,
               ttl: 180,
               shared: false
             )

    assert {:ok, v6_ref} =
             Zeroconf.register_alias(
               ctx.zc,
               "alias-v6.local",
               {0x2001, 0xDB8, 0, 0, 0, 0, 0, 0x10},
               interface_index: 0,
               ttl: 180,
               shared: false
             )

    # Updating an alias handle in place via update_record/4 succeeds.
    {:ok, updated_v4} = Rdata.encode_a({192, 0, 2, 12})
    assert :ok = Zeroconf.update_record(ctx.zc, v4_ref, updated_v4, ttl: 60)

    # Shared aliases allow multiple records under the same hostname.
    assert {:ok, shared_ref1} =
             Zeroconf.register_alias(ctx.zc, "shared-alias.local", {192, 0, 2, 20},
               ttl: 90,
               shared: true
             )

    assert {:ok, shared_ref2} =
             Zeroconf.register_alias(ctx.zc, "shared-alias.local", {192, 0, 2, 21},
               ttl: 90,
               shared: true
             )

    # Unique collision returns {:error, :collision} without leaking handles.
    :ok = fixture.script_record_collision(ctx, "collide-alias.local")

    assert {:error, :collision} =
             Zeroconf.register_alias(ctx.zc, "collide-alias.local", {192, 0, 2, 11})

    for ref <- [shared_ref2, shared_ref1, v6_ref, v4_ref] do
      assert :ok = Zeroconf.cancel(ctx.zc, ref)
    end

    Helpers.assert_clean_state(fixture, ctx)
  end

  def run_record_lifecycle(fixture, on_exit_fun) do
    {:ok, ctx} = fixture.start_server([])
    on_exit_fun.(fn -> fixture.stop_server(ctx) end)

    rec = %Record{
      name: "raw-contract.local",
      type: :txt,
      class: :in,
      rdata: <<4, "k=v1">>,
      ttl: 120
    }

    assert {:ok, ref} = Zeroconf.register_record(ctx.zc, rec, shared: true)
    assert :ok = Zeroconf.update_record(ctx.zc, ref, <<4, "k=v2">>, ttl: 60)

    # Recoverable update error leaves the registration handle active and usable.
    :ok = fixture.script_update_record_error(ctx, ref, :daemon_error)

    if Map.get(fixture.capabilities(), :async_update_record_errors, false) do
      assert :ok = Zeroconf.update_record(ctx.zc, ref, <<4, "k=v3">>, ttl: 60)
      assert_receive {^ref, {:error, %Error{}}}, 1_000
    else
      assert {:error, %Error{}} = Zeroconf.update_record(ctx.zc, ref, <<4, "k=v3">>, ttl: 60)
    end

    # Subsequent valid update and explicit cancel prove handle stayed alive.
    assert :ok = Zeroconf.update_record(ctx.zc, ref, <<4, "k=v4">>, ttl: 90)

    :ok = fixture.script_record_collision(ctx, "raw-collide.local")

    collide_rec = %Record{
      name: "raw-collide.local",
      type: :txt,
      class: :in,
      rdata: <<4, "k=v1">>,
      ttl: 120
    }

    assert {:error, :collision} = Zeroconf.register_record(ctx.zc, collide_rec)

    assert :ok = Zeroconf.cancel(ctx.zc, ref)
    Helpers.assert_clean_state(fixture, ctx)
  end
end
