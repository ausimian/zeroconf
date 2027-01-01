defmodule Zeroconf.Contract.Scenarios.Publishing do
  @moduledoc """
  Shared deterministic contract scenarios for publishing services, TXT updates,
  subtypes, host aliases, raw DNS records, and collision handling.

  Phase 2 extension points:
    * C13 — late post-establishment service rename notification.
    * C18 — aggregate TXT size validation before IPC.
    * A11 — alias sharing, TTL, updates, and collision parity.
    * B8  — back-to-back update delayed error delivery.
  """

  import ExUnit.Assertions

  alias Zeroconf.Contract.Helpers
  alias Zeroconf.{Record, Service}

  defmacro __using__(opts) do
    fixture = Keyword.fetch!(opts, :fixture)

    quote do
      describe "contract: publishing" do
        test "registers a service with TXT and subtypes, updates TXT, and cancels cleanly" do
          unquote(__MODULE__).run_service_lifecycle(unquote(fixture), &on_exit/1)
        end

        test "returns {:error, :collision} when auto_rename: false and renames when auto_rename: true" do
          unquote(__MODULE__).run_service_collision(unquote(fixture), &on_exit/1)
        end

        test "registers IPv4 and IPv6 host aliases, rejects collisions, and cancels cleanly" do
          unquote(__MODULE__).run_alias_lifecycle(unquote(fixture), &on_exit/1)
        end

        test "registers, updates, collides, and cancels raw DNS records" do
          unquote(__MODULE__).run_record_lifecycle(unquote(fixture), &on_exit/1)
        end
      end
    end
  end

  def run_service_lifecycle(fixture, on_exit_fun) do
    {:ok, ctx} = fixture.start_server([])
    on_exit_fun.(fn -> fixture.stop_server(ctx) end)

    initial_txt = [{"version", "1"}, "tls", {"order", "preserved"}]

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

  def run_alias_lifecycle(fixture, on_exit_fun) do
    {:ok, ctx} = fixture.start_server([])
    on_exit_fun.(fn -> fixture.stop_server(ctx) end)

    assert {:ok, v4_ref} =
             Zeroconf.register_alias(ctx.zc, "alias-v4.local", {192, 0, 2, 10},
               interface_index: 0,
               ttl: 120
             )

    assert {:ok, v6_ref} =
             Zeroconf.register_alias(
               ctx.zc,
               "alias-v6.local",
               {0xFE80, 0, 0, 0, 0, 0, 0, 0x10},
               interface_index: 0,
               ttl: 120
             )

    :ok = fixture.script_record_collision(ctx, "collide-alias.local")

    assert {:error, :collision} =
             Zeroconf.register_alias(ctx.zc, "collide-alias.local", {192, 0, 2, 11})

    assert :ok = Zeroconf.cancel(ctx.zc, v4_ref)
    assert :ok = Zeroconf.cancel(ctx.zc, v6_ref)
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
