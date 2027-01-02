defmodule Zeroconf.StructsTest do
  use ExUnit.Case, async: true

  alias Zeroconf.{Error, Instance, Record, Service}

  describe "Zeroconf.Error" do
    test "constructs structured errors with optional detail" do
      assert %Error{reason: :collision, detail: nil} = Error.new(:collision)

      assert %Error{reason: :invalid_txt, detail: :truncated} =
               Error.new(:invalid_txt, :truncated)
    end

    test "formats messages lazily via Exception.message/1" do
      assert Exception.message(Error.new(:collision)) == "name or record collision"
      assert Exception.message(Error.new(:not_found)) == "resource not found"
      assert Exception.message(Error.new(:unsupported)) == "operation not supported by backend"
      assert Exception.message(Error.new(:timeout)) == "operation timed out"
      assert Exception.message(Error.new(:backend_not_loaded)) == "zeroconf backend is not loaded"
      assert Exception.message(Error.new(:invalid_txt)) == "invalid DNS-SD TXT record"
      assert Exception.message(Error.new(:invalid_dns_name)) == "invalid DNS name"
      assert Exception.message(Error.new(:invalid_rdata)) == "invalid DNS record rdata"
      assert Exception.message(Error.new(:invalid_option)) == "invalid option"

      assert Exception.message(Error.new(:invalid_state)) ==
               "operation not valid in current state"

      assert Exception.message(Error.new(:daemon_error)) == "mDNS daemon error"
      assert Exception.message(Error.new(:disconnected)) == "mDNS daemon disconnected"
      assert Exception.message(Error.new(:custom_reason)) == "custom_reason"

      assert Exception.message(Error.new(:daemon_error, "connection refused")) ==
               "mDNS daemon error: connection refused"

      assert Exception.message(Error.new(:invalid_txt, :entry_too_long)) ==
               "invalid DNS-SD TXT record: :entry_too_long"
    end

    test "can be raised and rescued as an exception" do
      assert_raise Error, "operation timed out", fn ->
        raise Error.new(:timeout)
      end
    end
  end

  describe "Zeroconf.Instance" do
    test "provides expected defaults and enforces required keys" do
      inst = %Instance{name: "My App", type: "_http._tcp"}
      assert inst.name == "My App"
      assert inst.type == "_http._tcp"
      assert inst.domain == "local"
      assert inst.interface_index == 0

      assert_raise ArgumentError, fn ->
        struct!(Instance, %{name: "Only Name"})
      end
    end
  end

  describe "Zeroconf.Service" do
    test "provides expected defaults and enforces required keys" do
      svc = %Service{name: "My App", type: "_http._tcp"}
      assert svc.name == "My App"
      assert svc.type == "_http._tcp"
      assert svc.domain == "local"
      assert svc.subtypes == []
      assert svc.host == nil
      assert svc.port == 0
      assert svc.txt == []
      assert svc.addresses == []
      assert svc.interface_index == 0

      assert_raise ArgumentError, fn ->
        struct!(Service, %{type: "_http._tcp"})
      end
    end
  end

  describe "Zeroconf.Record" do
    test "provides expected defaults and enforces required keys" do
      rec = %Record{name: "myalias.local", type: :a, rdata: <<192, 168, 1, 50>>}
      assert rec.name == "myalias.local"
      assert rec.type == :a
      assert rec.rdata == <<192, 168, 1, 50>>
      assert rec.class == :in
      assert rec.ttl == 120
      assert rec.interface_index == 0

      assert_raise ArgumentError, fn ->
        struct!(Record, %{name: "myalias.local", type: :a})
      end
    end

    test "supports nil TTL for unknown observed TTL and maps RR type/class codes" do
      observed = %Record{name: "myalias.local", type: :txt, rdata: <<0>>, ttl: nil}
      assert observed.ttl == nil

      for {atom, code} <- [a: 1, cname: 5, ptr: 12, txt: 16, aaaa: 28, srv: 33] do
        assert {:ok, ^code} = Record.rr_type_to_code(atom)
        assert {:ok, ^atom} = Record.code_to_rr_type(code)
      end

      assert {:ok, 65_535} = Record.rr_type_to_code(65_535)
      assert {:ok, 99} = Record.code_to_rr_type(99)
      assert :error = Record.rr_type_to_code(0)
      assert :error = Record.rr_type_to_code(65_536)
      assert :error = Record.rr_type_to_code(:bogus)
      assert :error = Record.code_to_rr_type(0)
      assert :error = Record.code_to_rr_type(65_536)

      assert {:ok, 1} = Record.rr_class_to_code(:in)
      assert {:ok, :in} = Record.code_to_rr_class(1)
      assert {:ok, 3} = Record.rr_class_to_code(3)
      assert {:ok, 3} = Record.code_to_rr_class(3)
      assert {:ok, 65_535} = Record.rr_class_to_code(65_535)
      assert :error = Record.rr_class_to_code(0)
      assert :error = Record.rr_class_to_code(65_536)
      assert :error = Record.rr_class_to_code(:ch)
      assert :error = Record.code_to_rr_class(0)
      assert :error = Record.code_to_rr_class(65_536)
    end
  end
end
