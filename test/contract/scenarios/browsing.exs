defmodule Zeroconf.Contract.Scenarios.Browsing do
  @moduledoc """
  Shared deterministic contract scenarios for continuous browsing and record
  watching (`browse_services/3`, `browse_service_types/2`, `browse_domains/2`,
  `watch_record/4`).

  Phase 2 extension points:
    * C12 — portable `subtype:` option on `browse_services/3`.
    * C19/C20/C21 — lazy streams by default, `into: pid`, `{ref, event}`
      message shape, absolute `timeout:`, and removal of `:all_for_now`/`:done`
      from public continuous discovery.
  """

  import ExUnit.Assertions

  alias Zeroconf.Contract.Helpers
  alias Zeroconf.{Instance, Record}

  defmacro __using__(opts) do
    fixture = Keyword.fetch!(opts, :fixture)

    quote do
      describe "contract: browsing and watching" do
        test "browse_services delivers added and removed instance events" do
          unquote(__MODULE__).run_browse_services(unquote(fixture), &on_exit/1)
        end

        test "browse_service_types and browse_domains deliver typed discovery events" do
          unquote(__MODULE__).run_browse_types_and_domains(unquote(fixture), &on_exit/1)
        end

        test "watch_record delivers standard and numeric RR types and routes to explicit :owner" do
          unquote(__MODULE__).run_watch_record_explicit_owner(unquote(fixture), &on_exit/1)
        end
      end
    end
  end

  def run_browse_services(fixture, on_exit_fun) do
    {:ok, ctx} = fixture.start_server([])
    on_exit_fun.(fn -> fixture.stop_server(ctx) end)

    assert {:ok, ref} = Zeroconf.browse_services(ctx.zc, "_http._tcp", domain: "local")

    inst = %Instance{
      name: "Printer",
      type: "_http._tcp",
      domain: "local",
      interface_index: 2
    }

    :ok = fixture.emit_event(ctx, ref, {:service_added, inst})
    :ok = fixture.emit_event(ctx, ref, {:service_removed, inst})

    assert_receive {:zeroconf, ^ref, {:service_added, ^inst}}, 1_000
    assert_receive {:zeroconf, ^ref, {:service_removed, ^inst}}, 1_000

    assert :ok = Zeroconf.cancel(ctx.zc, ref)
    Helpers.assert_clean_state(fixture, ctx)
  end

  def run_browse_types_and_domains(fixture, on_exit_fun) do
    {:ok, ctx} = fixture.start_server([])
    on_exit_fun.(fn -> fixture.stop_server(ctx) end)

    assert {:ok, t_ref} = Zeroconf.browse_service_types(ctx.zc, domain: "local")
    assert {:ok, d_ref} = Zeroconf.browse_domains(ctx.zc, type: :browse)

    :ok = fixture.emit_event(ctx, t_ref, {:service_type_added, "_ssh._tcp", "local", 2})
    :ok = fixture.emit_event(ctx, t_ref, {:service_type_removed, "_ssh._tcp", "local", 2})
    :ok = fixture.emit_event(ctx, d_ref, {:domain_added, "local", 3})
    :ok = fixture.emit_event(ctx, d_ref, {:domain_removed, "local", 3})

    assert_receive {:zeroconf, ^t_ref, {:service_type_added, "_ssh._tcp", "local", 2}}, 1_000
    assert_receive {:zeroconf, ^t_ref, {:service_type_removed, "_ssh._tcp", "local", 2}}, 1_000
    assert_receive {:zeroconf, ^d_ref, {:domain_added, "local", 3}}, 1_000
    assert_receive {:zeroconf, ^d_ref, {:domain_removed, "local", 3}}, 1_000

    assert :ok = Zeroconf.cancel(ctx.zc, t_ref)
    assert :ok = Zeroconf.cancel(ctx.zc, d_ref)
    Helpers.assert_clean_state(fixture, ctx)
  end

  def run_watch_record_explicit_owner(fixture, on_exit_fun) do
    {:ok, ctx} = fixture.start_server([])
    on_exit_fun.(fn -> fixture.stop_server(ctx) end)

    parent = self()
    owner = spawn_link(fn -> owner_watch_loop(parent) end)

    assert {:ok, ref} = Zeroconf.watch_record(ctx.zc, "host.local", 13, owner: owner)
    send(owner, {:watch_ref, ref})

    rec = %Record{
      name: "host.local",
      type: 13,
      class: :in,
      rdata: <<3, "CPU", 2, "OS">>,
      ttl: 0,
      interface_index: 2
    }

    :ok = fixture.emit_event(ctx, ref, {:record_added, rec})

    assert_receive {:owner_received,
                    %Record{
                      name: "host.local",
                      type: 13,
                      class: :in,
                      rdata: <<3, "CPU", 2, "OS">>,
                      interface_index: 2
                    }},
                   1_000

    refute_receive {:zeroconf, ^ref, _}, 50

    assert :ok = Zeroconf.cancel(ctx.zc, ref)
    send(owner, :stop)
    Helpers.assert_clean_state(fixture, ctx)
  end

  defp owner_watch_loop(parent) do
    receive do
      {:watch_ref, ref} ->
        await_owner_record(parent, ref)
        receive do: (:stop -> :ok)
    end
  end

  defp await_owner_record(parent, ref) do
    receive do
      {:zeroconf, ^ref, {:record_added, rec}} ->
        send(parent, {:owner_received, rec})
    after
      2_000 ->
        send(parent, :owner_timeout)
    end
  end
end
