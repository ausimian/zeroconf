defmodule Zeroconf.OptionsTest do
  use ExUnit.Case, async: true

  alias Zeroconf.{Error, Instance, Options, Record}

  @max_u16 65_535
  @max_u32 0xFFFF_FFFF

  describe "parse_start_link_opts/2" do
    test "validates top-level keys and preserves arbitrary backend_opts" do
      assert {:ok, %{name: nil, backend: nil, backend_opts: []}} =
               Options.parse_start_link_opts([], false)

      assert {:ok,
              %{
                name: :my_zc,
                backend: FakeBackend,
                backend_opts: [socket_path: "/tmp/mdns", custom_flag: true]
              }} =
               Options.parse_start_link_opts(
                 [
                   name: :my_zc,
                   backend: FakeBackend,
                   backend_opts: [socket_path: "/tmp/mdns", custom_flag: true]
                 ],
                 true
               )

      assert {:ok, %{name: {:global, :zc}}} =
               Options.parse_start_link_opts([name: {:global, :zc}], false)

      assert {:ok, %{name: {:via, Registry, {MyReg, :zc}}}} =
               Options.parse_start_link_opts([name: {:via, Registry, {MyReg, :zc}}], false)
    end

    test "rejects unknown, duplicate, malformed, and invalid start_link options" do
      assert {:error, %Error{reason: :invalid_option, detail: {:unknown_option, :socket_path}}} =
               Options.parse_start_link_opts([socket_path: "/tmp/mdns"], false)

      assert {:error, %Error{reason: :invalid_option, detail: {:unknown_option, :deadline}}} =
               Options.parse_start_link_opts([deadline: 100], false)

      assert {:error, %Error{reason: :invalid_option, detail: {:duplicate_option, :name}}} =
               Options.parse_start_link_opts([name: :a, name: :b], false)

      assert {:error, %Error{reason: :invalid_option, detail: {:backend, nil}}} =
               Options.parse_start_link_opts([], true)

      assert {:error, %Error{reason: :invalid_option, detail: {:backend, true}}} =
               Options.parse_start_link_opts([backend: true], false)

      assert {:error, %Error{reason: :invalid_option, detail: {:name, true}}} =
               Options.parse_start_link_opts([name: true], false)

      assert {:error, %Error{reason: :invalid_option, detail: {:name, {:via, nil, :k}}}} =
               Options.parse_start_link_opts([name: {:via, nil, :k}], false)

      assert {:error, %Error{reason: :invalid_option, detail: {:backend_opts, [:not_kw]}}} =
               Options.parse_start_link_opts([backend_opts: [:not_kw]], false)

      assert {:error, %Error{reason: :invalid_option, detail: {:opts, :bad}}} =
               Options.parse_start_link_opts(:bad, false)
    end
  end

  describe "unknown and duplicate option rejection" do
    test "rejects unknown keys including misspelled options and :deadline on every operation" do
      caller = self()

      assert {:error, %Error{reason: :invalid_option, detail: {:unknown_option, :interfce_index}}} =
               Options.parse_register_service_opts(
                 [name: "App", type: "_http._tcp", port: 80, interfce_index: 4],
                 caller
               )

      assert {:error, %Error{reason: :invalid_option, detail: {:unknown_option, :deadline}}} =
               Options.parse_register_service_opts(
                 [name: "App", type: "_http._tcp", port: 80, deadline: 123],
                 caller
               )

      assert {:error, %Error{reason: :invalid_option, detail: {:unknown_option, :ownr}}} =
               Options.parse_register_alias_opts([ownr: caller], caller)

      assert {:error, %Error{reason: :invalid_option, detail: {:unknown_option, :ttl}}} =
               Options.parse_register_record_opts([ttl: 60], caller)

      assert {:error, %Error{reason: :invalid_option, detail: {:unknown_option, :shared}}} =
               Options.parse_update_record_opts(shared: true)

      assert {:error, %Error{reason: :invalid_option, detail: {:unknown_option, :subtype}}} =
               Options.parse_browse_services_opts([subtype: "_admin"], caller)

      assert {:error, %Error{reason: :invalid_option, detail: {:unknown_option, :timeout}}} =
               Options.parse_browse_service_types_opts([timeout: 100], caller)

      assert {:error, %Error{reason: :invalid_option, detail: {:unknown_option, :domain}}} =
               Options.parse_browse_domains_opts([domain: "local"], caller)

      assert {:error, %Error{reason: :invalid_option, detail: {:unknown_option, :clas}}} =
               Options.parse_watch_record_opts([clas: :in], caller)

      assert {:error, %Error{reason: :invalid_option, detail: {:unknown_option, :timeout}}} =
               Options.parse_watch_host_opts([timeout: 100], caller)

      assert {:error,
              %Error{reason: :invalid_option, detail: {:unknown_option, :interface_index}}} =
               Options.parse_resolve_service_opts(interface_index: 2)

      assert {:error, %Error{reason: :invalid_option, detail: {:unknown_option, :owner}}} =
               Options.parse_resolve_host_opts(owner: caller)

      assert {:error, %Error{reason: :invalid_option, detail: {:unknown_option, :ttl}}} =
               Options.parse_query_record_opts(ttl: 60)

      assert {:error, %Error{reason: :invalid_option, detail: {:unknown_option, :family}}} =
               Options.parse_resolve_address_opts(family: :inet)
    end

    test "rejects duplicate keys deterministically" do
      caller = self()

      assert {:error, %Error{reason: :invalid_option, detail: {:duplicate_option, :ttl}}} =
               Options.parse_register_alias_opts([ttl: 60, ttl: 120], caller)

      assert {:error, %Error{reason: :invalid_option, detail: {:duplicate_option, :timeout}}} =
               Options.parse_resolve_host_opts(timeout: 100, timeout: 200)

      assert {:error, %Error{reason: :invalid_option, detail: {:duplicate_option, :owner}}} =
               Options.parse_browse_services_opts([owner: caller, owner: caller], caller)

      # Unknown key checked before duplicate key when the same unknown key repeats
      assert {:error, %Error{reason: :invalid_option, detail: {:unknown_option, :bogus}}} =
               Options.parse_update_record_opts(bogus: 1, bogus: 2)
    end
  end

  describe "portable numeric, TTL, and record ranges" do
    test "enforces positive uint32 publication TTL (1..0xFFFF_FFFF) and allows nil/0 for observed TTL" do
      assert :ok == Options.validate_publish_ttl(1)
      assert :ok == Options.validate_publish_ttl(@max_u32)

      for bad <- [0, -1, nil, @max_u32 + 1, "120", :infinity] do
        assert {:error, %Error{reason: :invalid_option, detail: {:ttl, ^bad}}} =
                 Options.validate_publish_ttl(bad)
      end

      assert :ok == Options.validate_observed_ttl(nil)
      assert :ok == Options.validate_observed_ttl(0)
      assert :ok == Options.validate_observed_ttl(1)
      assert :ok == Options.validate_observed_ttl(@max_u32)

      for bad <- [-1, @max_u32 + 1, "120", :infinity] do
        assert {:error, %Error{reason: :invalid_option, detail: {:ttl, ^bad}}} =
                 Options.validate_observed_ttl(bad)
      end
    end

    test "enforces uint32 interface_index, uint16 port, RDATA size <= 65_535, and 1..65_535 RR type/class" do
      assert :ok == Options.validate_interface_index(0)
      assert :ok == Options.validate_interface_index(@max_u32)

      assert {:error, %Error{reason: :invalid_option, detail: {:interface_index, -1}}} =
               Options.validate_interface_index(-1)

      assert {:error, %Error{reason: :invalid_option, detail: {:interface_index, 4_294_967_296}}} =
               Options.validate_interface_index(@max_u32 + 1)

      assert :ok == Options.validate_port(0)
      assert :ok == Options.validate_port(@max_u16)

      assert {:error, %Error{reason: :invalid_option, detail: {:port, -1}}} =
               Options.validate_port(-1)

      assert {:error, %Error{reason: :invalid_option, detail: {:port, 65_536}}} =
               Options.validate_port(@max_u16 + 1)

      assert :ok == Options.validate_rdata(<<>>)
      assert :ok == Options.validate_rdata(:binary.copy(<<0>>, @max_u16))

      assert {:error, %Error{reason: :invalid_option, detail: {:rdata, :too_long}}} =
               Options.validate_rdata(:binary.copy(<<0>>, @max_u16 + 1))

      assert {:error, %Error{reason: :invalid_option, detail: {:rdata, :not_binary}}} =
               Options.validate_rdata(:not_binary)

      for valid_type <- [:a, :aaaa, :txt, :ptr, :srv, :cname, 1, 16, @max_u16] do
        assert :ok == Options.validate_rr_type(valid_type)
      end

      for bad_type <- [0, -1, @max_u16 + 1, :unknown, "A"] do
        assert {:error, %Error{reason: :invalid_option, detail: {:type, ^bad_type}}} =
                 Options.validate_rr_type(bad_type)
      end

      for valid_class <- [:in, 1, 3, @max_u16] do
        assert :ok == Options.validate_rr_class(valid_class)
      end

      for bad_class <- [0, -1, @max_u16 + 1, :ch, "IN"] do
        assert {:error, %Error{reason: :invalid_option, detail: {:class, ^bad_class}}} =
                 Options.validate_rr_class(bad_class)
      end
    end

    test "distinguishes publish record validation from reconfirm record validation on TTL" do
      base = %Record{name: "host.local", type: :a, rdata: <<192, 168, 1, 1>>, ttl: 120}
      assert :ok == Options.validate_publish_record(base)
      assert :ok == Options.validate_reconfirm_record(base)

      nil_ttl = %{base | ttl: nil}
      zero_ttl = %{base | ttl: 0}

      assert {:error, %Error{reason: :invalid_option, detail: {:ttl, nil}}} =
               Options.validate_publish_record(nil_ttl)

      assert {:error, %Error{reason: :invalid_option, detail: {:ttl, 0}}} =
               Options.validate_publish_record(zero_ttl)

      assert :ok == Options.validate_reconfirm_record(nil_ttl)
      assert :ok == Options.validate_reconfirm_record(zero_ttl)

      oversized = %{base | rdata: :binary.copy(<<1>>, @max_u16 + 1)}

      assert {:error, %Error{reason: :invalid_option, detail: {:rdata, :too_long}}} =
               Options.validate_publish_record(oversized)

      assert {:error, %Error{reason: :invalid_option, detail: {:rdata, :too_long}}} =
               Options.validate_reconfirm_record(oversized)
    end

    test "validates %Zeroconf.Instance{} upper bound on interface_index" do
      valid = %Instance{name: "Web", type: "_http._tcp", interface_index: @max_u32}
      assert :ok == Options.validate_instance(valid)

      too_big = %{valid | interface_index: @max_u32 + 1}

      assert {:error, %Error{reason: :invalid_option, detail: {:interface_index, 4_294_967_296}}} =
               Options.validate_instance(too_big)
    end
  end
end
