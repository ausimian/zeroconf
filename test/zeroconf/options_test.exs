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

      assert {:error, %Error{reason: :invalid_option, detail: {:unknown_option, :subtypes}}} =
               Options.parse_browse_services_opts([subtypes: ["_admin"]], caller)

      assert {:error, %Error{reason: :invalid_option, detail: {:unknown_option, :subtype}}} =
               Options.parse_register_service_opts(
                 [name: "App", type: "_http._tcp", port: 80, subtype: "_admin"],
                 caller
               )

      assert {:error, %Error{reason: :invalid_option, detail: {:unknown_option, :subtype}}} =
               Options.parse_browse_service_types_opts([subtype: "_admin"], caller)

      assert {:error, %Error{reason: :invalid_option, detail: {:unknown_option, :subtype}}} =
               Options.parse_browse_domains_opts([subtype: "_admin"], caller)

      assert {:error, %Error{reason: :invalid_option, detail: {:unknown_option, :subtype}}} =
               Options.parse_watch_record_opts([subtype: "_admin"], caller)

      assert {:error, %Error{reason: :invalid_option, detail: {:unknown_option, :subtype}}} =
               Options.parse_watch_host_opts([subtype: "_admin"], caller)

      assert {:error, %Error{reason: :invalid_option, detail: {:unknown_option, :family}}} =
               Options.parse_browse_service_types_opts([family: :inet], caller)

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

  describe "stream and public discovery option parsers" do
    test "stream discovery parsers normalize valid options and reject :owner and :into" do
      pid = self()

      assert {:ok, [domain: "local", interface_index: 0, timeout: :infinity]} ==
               Options.parse_browse_services_stream_opts([])

      assert {:ok, [domain: "corp.", interface_index: 2, timeout: 1_500]} ==
               Options.parse_browse_services_stream_opts(
                 domain: "corp.",
                 interface_index: 2,
                 timeout: 1_500
               )

      assert {:ok, [domain: "local", interface_index: 0, timeout: :infinity]} ==
               Options.parse_browse_service_types_stream_opts([])

      assert {:ok, [domain: "local", interface_index: 0, timeout: 0]} ==
               Options.parse_browse_service_types_stream_opts(timeout: 0)

      assert {:ok, [type: :browse, interface_index: 0, timeout: :infinity]} ==
               Options.parse_browse_domains_stream_opts([])

      assert {:ok, [type: :register, interface_index: 3, timeout: @max_u32]} ==
               Options.parse_browse_domains_stream_opts(
                 type: :register,
                 interface_index: 3,
                 timeout: @max_u32
               )

      assert {:ok, [class: :in, interface_index: 0, timeout: :infinity]} ==
               Options.parse_watch_record_stream_opts([])

      assert {:ok, [class: 3, interface_index: 4, timeout: 250]} ==
               Options.parse_watch_record_stream_opts(class: 3, interface_index: 4, timeout: 250)

      for parser <- [
            &Options.parse_browse_services_stream_opts/1,
            &Options.parse_browse_service_types_stream_opts/1,
            &Options.parse_browse_domains_stream_opts/1,
            &Options.parse_watch_record_stream_opts/1
          ] do
        assert {:error, %Error{reason: :invalid_option, detail: {:unknown_option, :owner}}} =
                 parser.(owner: pid)

        assert {:error, %Error{reason: :invalid_option, detail: {:unknown_option, :into}}} =
                 parser.(into: pid)

        assert {:error, %Error{reason: :invalid_option, detail: {:timeout, -1}}} =
                 parser.(timeout: -1)

        assert {:error, %Error{reason: :invalid_option, detail: {:timeout, 4_294_967_296}}} =
                 parser.(timeout: @max_u32 + 1)

        assert {:error, %Error{reason: :invalid_option, detail: {:duplicate_option, :timeout}}} =
                 parser.(timeout: 100, timeout: 200)

        assert {:error, %Error{reason: :invalid_option, detail: {:opts, :bad}}} = parser.(:bad)
      end
    end

    test "public discovery parsers dispatch :stream vs :into and validate :into, :timeout, and :owner" do
      pid = self()

      assert {:stream, {:ok, [domain: "local", interface_index: 0, timeout: :infinity]}} ==
               Options.parse_public_browse_services_opts([])

      assert {:into, {:ok, pid, [domain: "corp.", interface_index: 2, timeout: 500]}} ==
               Options.parse_public_browse_services_opts(
                 domain: "corp.",
                 interface_index: 2,
                 timeout: 500,
                 into: pid
               )

      assert {:stream, {:ok, [domain: "local", interface_index: 0, timeout: :infinity]}} ==
               Options.parse_public_browse_service_types_opts([])

      assert {:into, {:ok, pid, [domain: "local", interface_index: 1, timeout: 0]}} ==
               Options.parse_public_browse_service_types_opts(
                 interface_index: 1,
                 timeout: 0,
                 into: pid
               )

      assert {:stream, {:ok, [type: :browse, interface_index: 0, timeout: :infinity]}} ==
               Options.parse_public_browse_domains_opts([])

      assert {:into, {:ok, pid, [type: :register, interface_index: 0, timeout: :infinity]}} ==
               Options.parse_public_browse_domains_opts(type: :register, into: pid)

      assert {:stream, {:ok, [class: :in, interface_index: 0, timeout: :infinity]}} ==
               Options.parse_public_watch_record_opts([])

      assert {:into, {:ok, pid, [class: :in, interface_index: 4, timeout: 1_000]}} ==
               Options.parse_public_watch_record_opts(
                 interface_index: 4,
                 timeout: 1_000,
                 into: pid
               )

      for parser <- [
            &Options.parse_public_browse_services_opts/1,
            &Options.parse_public_browse_service_types_opts/1,
            &Options.parse_public_browse_domains_opts/1,
            &Options.parse_public_watch_record_opts/1
          ] do
        assert {:stream,
                {:error, %Error{reason: :invalid_option, detail: {:unknown_option, :owner}}}} =
                 parser.(owner: pid)

        assert {:into,
                {:error, %Error{reason: :invalid_option, detail: {:unknown_option, :owner}}}} =
                 parser.(into: pid, owner: pid)

        assert {:into,
                {:error, %Error{reason: :invalid_option, detail: {:unknown_option, :owner}}}} =
                 parser.(owner: pid, into: pid)

        assert {:into, {:error, %Error{reason: :invalid_option, detail: {:into, :not_a_pid}}}} =
                 parser.(into: :not_a_pid)

        assert {:into, {:error, %Error{reason: :invalid_option, detail: {:into, nil}}}} =
                 parser.(into: nil)

        assert {:into,
                {:error, %Error{reason: :invalid_option, detail: {:duplicate_option, :into}}}} =
                 parser.(into: pid, into: pid)

        assert {:stream, {:error, %Error{reason: :invalid_option, detail: {:timeout, -1}}}} =
                 parser.(timeout: -1)

        assert {:into, {:error, %Error{reason: :invalid_option, detail: {:timeout, -1}}}} =
                 parser.(into: pid, timeout: -1)

        assert {:stream, {:error, %Error{reason: :invalid_option, detail: {:opts, :bad}}}} =
                 parser.(:bad)

        improper_into = [{:into, pid} | :bad]

        assert {:into, {:error, %Error{reason: :invalid_option, detail: {:opts, ^improper_into}}}} =
                 parser.(improper_into)
      end
    end

    test "parses and validates :scoped for resolve_service and resolve_host" do
      assert {:ok, [timeout: 5_000, family: :any, scoped: false]} ==
               Options.parse_resolve_service_opts([])

      assert {:ok, [timeout: 1_000, family: :inet6, scoped: true]} ==
               Options.parse_resolve_service_opts(timeout: 1_000, family: :inet6, scoped: true)

      assert {:ok, [timeout: 5_000, family: :any, interface_index: 0, scoped: false]} ==
               Options.parse_resolve_host_opts([])

      assert {:ok, [timeout: 2_000, family: :inet6, interface_index: 3, scoped: true]} ==
               Options.parse_resolve_host_opts(
                 timeout: 2_000,
                 family: :inet6,
                 interface_index: 3,
                 scoped: true
               )

      for bad_scoped <- [:yes, 1, "true", nil] do
        assert {:error, %Error{reason: :invalid_option, detail: {:scoped, ^bad_scoped}}} =
                 Options.parse_resolve_service_opts(scoped: bad_scoped)

        assert {:error, %Error{reason: :invalid_option, detail: {:scoped, ^bad_scoped}}} =
                 Options.parse_resolve_host_opts(scoped: bad_scoped)
      end

      assert {:error, %Error{reason: :invalid_option, detail: {:duplicate_option, :scoped}}} =
               Options.parse_resolve_service_opts(scoped: true, scoped: false)

      assert {:error, %Error{reason: :invalid_option, detail: {:duplicate_option, :scoped}}} =
               Options.parse_resolve_host_opts(scoped: true, scoped: false)
    end
  end

  describe "browse_services :subtype and base type validation" do
    test "accepts valid single-label :subtype and omits :subtype when not provided" do
      caller = self()
      max_label = "_" <> String.duplicate("a", 62)

      assert {:ok, ^caller, [domain: "local", interface_index: 0, timeout: :infinity]} =
               Options.parse_browse_services_opts([], caller)

      assert {:ok, [domain: "local", interface_index: 0, timeout: :infinity]} ==
               Options.parse_browse_services_stream_opts([])

      assert {:stream, {:ok, [domain: "local", interface_index: 0, timeout: :infinity]}} ==
               Options.parse_public_browse_services_opts([])

      for label <- ["_ab", "_admin", "_printer", "_café", max_label] do
        assert :ok == Options.validate_subtype(label)

        assert {:ok, ^caller,
                [domain: "corp.", interface_index: 2, timeout: 500, subtype: ^label]} =
                 Options.parse_browse_services_opts(
                   [domain: "corp.", interface_index: 2, timeout: 500, subtype: label],
                   caller
                 )

        assert {:ok, [domain: "local", interface_index: 0, timeout: 250, subtype: ^label]} =
                 Options.parse_browse_services_stream_opts(subtype: label, timeout: 250)

        assert {:stream,
                {:ok, [domain: "local", interface_index: 0, timeout: :infinity, subtype: ^label]}} =
                 Options.parse_public_browse_services_opts(subtype: label)

        assert {:into,
                {:ok, ^caller,
                 [domain: "local", interface_index: 1, timeout: 300, subtype: ^label]}} =
                 Options.parse_public_browse_services_opts(
                   subtype: label,
                   interface_index: 1,
                   timeout: 300,
                   into: caller
                 )
      end
    end

    test "rejects invalid and duplicate :subtype values and enforces identical rules on register_service :subtypes" do
      caller = self()
      too_long = "_" <> String.duplicate("a", 63)

      invalid_labels = [
        nil,
        "",
        123,
        :_admin,
        "admin",
        "_",
        "_a",
        "_admin\\",
        ~S(_admin\095sub),
        "_admin._sub._zctest._tcp",
        ",_admin",
        "_a._b",
        "_a,_b",
        " _admin",
        "_admin ",
        "_admin\t",
        "_admin\n",
        "_admin\r",
        <<0, "_admin">>,
        <<"_admin", 0x7F>>,
        <<"_a", 255>>,
        <<"_a", 0xED, 0xA0, 0x80>>,
        "_a\u00A0b",
        "_a\u2003b",
        "_a\u3000b",
        too_long
      ]

      for bad <- invalid_labels do
        assert {:error, %Error{reason: :invalid_option, detail: {:subtype, ^bad}}} =
                 Options.validate_subtype(bad)

        assert {:error, %Error{reason: :invalid_option, detail: {:subtype, ^bad}}} =
                 Options.parse_browse_services_opts([subtype: bad], caller)

        assert {:error, %Error{reason: :invalid_option, detail: {:subtype, ^bad}}} =
                 Options.parse_browse_services_stream_opts(subtype: bad)

        assert {:stream, {:error, %Error{reason: :invalid_option, detail: {:subtype, ^bad}}}} =
                 Options.parse_public_browse_services_opts(subtype: bad)

        assert {:into, {:error, %Error{reason: :invalid_option, detail: {:subtype, ^bad}}}} =
                 Options.parse_public_browse_services_opts(subtype: bad, into: caller)

        assert {:error, %Error{reason: :invalid_option, detail: {:subtypes, [^bad]}}} =
                 Options.parse_register_service_opts(
                   [name: "App", type: "_http._tcp", port: 80, subtypes: [bad]],
                   caller
                 )
      end

      assert {:ok, ^caller, reg_opts} =
               Options.parse_register_service_opts(
                 [name: "App", type: "_http._tcp", port: 80, subtypes: ["_admin", "_printer"]],
                 caller
               )

      assert reg_opts[:subtypes] == ["_admin", "_printer"]

      assert {:error, %Error{reason: :invalid_option, detail: {:duplicate_option, :subtype}}} =
               Options.parse_browse_services_opts(
                 [subtype: "_admin", subtype: "_printer"],
                 caller
               )

      assert {:error, %Error{reason: :invalid_option, detail: {:duplicate_option, :subtype}}} =
               Options.parse_browse_services_stream_opts(subtype: "_admin", subtype: "_printer")

      assert {:stream,
              {:error, %Error{reason: :invalid_option, detail: {:duplicate_option, :subtype}}}} =
               Options.parse_public_browse_services_opts(subtype: "_admin", subtype: "_printer")

      assert {:into,
              {:error, %Error{reason: :invalid_option, detail: {:duplicate_option, :subtype}}}} =
               Options.parse_public_browse_services_opts(
                 subtype: "_admin",
                 subtype: "_printer",
                 into: caller
               )
    end

    test "rejects :subtype as unknown on non-browse_services stream and public discovery parsers" do
      pid = self()

      for stream_parser <- [
            &Options.parse_browse_service_types_stream_opts/1,
            &Options.parse_browse_domains_stream_opts/1,
            &Options.parse_watch_record_stream_opts/1
          ] do
        assert {:error, %Error{reason: :invalid_option, detail: {:unknown_option, :subtype}}} =
                 stream_parser.(subtype: "_admin")
      end

      for public_parser <- [
            &Options.parse_public_browse_service_types_opts/1,
            &Options.parse_public_browse_domains_opts/1,
            &Options.parse_public_watch_record_opts/1
          ] do
        assert {:stream,
                {:error, %Error{reason: :invalid_option, detail: {:unknown_option, :subtype}}}} =
                 public_parser.(subtype: "_admin")

        assert {:into,
                {:error, %Error{reason: :invalid_option, detail: {:unknown_option, :subtype}}}} =
                 public_parser.(subtype: "_admin", into: pid)
      end

      assert {:error, %Error{reason: :invalid_option, detail: {:unknown_option, :subtype}}} =
               Options.parse_resolve_service_opts(subtype: "_admin")

      assert {:error, %Error{reason: :invalid_option, detail: {:unknown_option, :subtype}}} =
               Options.parse_resolve_host_opts(subtype: "_admin")

      assert {:error, %Error{reason: :invalid_option, detail: {:unknown_option, :subtype}}} =
               Options.parse_query_record_opts(subtype: "_admin")

      assert {:error, %Error{reason: :invalid_option, detail: {:unknown_option, :subtype}}} =
               Options.parse_resolve_address_opts(subtype: "_admin")
    end

    test "validate_browse_service_type/1 accepts base service types and rejects embedded native subtype syntax" do
      for valid <- [
            "_http._tcp",
            "_zctest._tcp",
            "_http._udp",
            "_http._tcp.",
            "_foo_sub._tcp",
            "_café._tcp",
            "_sub._tcp",
            "_SuB._udp."
          ] do
        assert :ok == Options.validate_browse_service_type(valid)
      end

      for bad <- [
            "",
            nil,
            123,
            :_http,
            "_http",
            "_http.",
            "._tcp",
            "_http.._tcp",
            "_http._tcp..",
            "_admin._http._tcp",
            "_sub._http._tcp",
            "_admin._http._tcp.",
            "_admin._http._udp",
            "_admin._sub._http._tcp",
            "_admin._sub._zctest._tcp",
            "_admin._SUB._http._tcp.",
            "_admin._SUB._zctest._tcp",
            "_admin._sub",
            ~S(_admin.\095sub._http._tcp),
            "_http._tcp,_admin",
            "_zctest._tcp,_admin",
            "_http._tcp ",
            "_http._tcp\n",
            "_http._tc\u00A0p",
            <<"_http._tc", 255>>
          ] do
        assert {:error, %Error{reason: :invalid_option, detail: {:type, ^bad}}} =
                 Options.validate_browse_service_type(bad)
      end
    end

    test "validate_browse_service_subtype_pair/2 rejects reserved _dns-sd._udp + _services combination" do
      for type <- ["_dns-sd._udp", "_dns-sd._udp.", "_DnS-Sd._UDP", "_DnS-Sd._UDP."],
          subtype <- ["_services", "_SeRvIcEs", "_SERVICES"] do
        assert {:error, %Error{reason: :invalid_option, detail: {:subtype, ^subtype}}} =
                 Options.validate_browse_service_subtype_pair(type, subtype: subtype)
      end

      assert :ok == Options.validate_browse_service_subtype_pair("_dns-sd._udp", [])

      assert :ok ==
               Options.validate_browse_service_subtype_pair("_dns-sd._udp", subtype: "_admin")

      assert :ok ==
               Options.validate_browse_service_subtype_pair("_http._tcp", subtype: "_services")

      assert :ok ==
               Options.validate_browse_service_subtype_pair("_http._tcp", subtype: "_SeRvIcEs")
    end
  end
end
