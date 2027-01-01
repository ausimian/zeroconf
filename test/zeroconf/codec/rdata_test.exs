defmodule Zeroconf.Codec.RdataTest do
  use ExUnit.Case, async: true

  alias Zeroconf.Codec.Rdata
  alias Zeroconf.Error

  describe "A record (IPv4) codec" do
    test "round-trips valid IPv4 addresses in network byte order" do
      for {ip, expected} <- [
            {{0, 0, 0, 0}, <<0, 0, 0, 0>>},
            {{127, 0, 0, 1}, <<127, 0, 0, 1>>},
            {{192, 168, 1, 50}, <<192, 168, 1, 50>>},
            {{255, 255, 255, 255}, <<255, 255, 255, 255>>}
          ] do
        assert {:ok, ^expected} = Rdata.encode_a(ip)
        assert {:ok, ^ip} = Rdata.decode_a(expected)
        assert {:ok, :a, ^expected} = Rdata.encode_ip(ip)
        assert {:ok, ^ip} = Rdata.decode_ip(expected)
      end
    end

    test "rejects invalid IPv4 tuples and malformed A binaries" do
      for bad <- [
            {-1, 0, 0, 0},
            {256, 0, 0, 0},
            {0, 0, 0, 256},
            {1, 2, 3},
            {1, 2, 3, 4, 5},
            {"1", 2, 3, 4},
            "127.0.0.1"
          ] do
        assert {:error, %Error{reason: :invalid_rdata, detail: :invalid_ipv4}} =
                 Rdata.encode_a(bad)
      end

      for bad_bin <- [<<>>, <<1, 2, 3>>, <<1, 2, 3, 4, 5>>, <<1::1>>, :not_binary] do
        assert {:error, %Error{reason: :invalid_rdata, detail: :invalid_a_rdata}} =
                 Rdata.decode_a(bad_bin)
      end
    end
  end

  describe "AAAA record (IPv6) codec" do
    test "round-trips valid IPv6 addresses in big-endian network byte order" do
      for {ip, expected} <- [
            {{0, 0, 0, 0, 0, 0, 0, 0}, <<0::128>>},
            {{0, 0, 0, 0, 0, 0, 0, 1}, <<0::112, 1::16-big>>},
            {{0xFE80, 0, 0, 0, 0x0211, 0x22FF, 0xFE33, 0x4455},
             <<0xFE, 0x80, 0, 0, 0, 0, 0, 0, 0x02, 0x11, 0x22, 0xFF, 0xFE, 0x33, 0x44, 0x55>>},
            {{0xFFFF, 0xFFFF, 0xFFFF, 0xFFFF, 0xFFFF, 0xFFFF, 0xFFFF, 0xFFFF},
             :binary.copy(<<0xFF>>, 16)}
          ] do
        assert {:ok, ^expected} = Rdata.encode_aaaa(ip)
        assert {:ok, ^ip} = Rdata.decode_aaaa(expected)
        assert {:ok, :aaaa, ^expected} = Rdata.encode_ip(ip)
        assert {:ok, ^ip} = Rdata.decode_ip(expected)
      end
    end

    test "rejects invalid IPv6 tuples and malformed AAAA binaries" do
      for bad <- [
            {-1, 0, 0, 0, 0, 0, 0, 0},
            {0x10000, 0, 0, 0, 0, 0, 0, 0},
            {0, 0, 0, 0, 0, 0, 0, 0x10000},
            {0, 0, 0, 0},
            "::1"
          ] do
        assert {:error, %Error{reason: :invalid_rdata, detail: :invalid_ipv6}} =
                 Rdata.encode_aaaa(bad)
      end

      for bad_bin <- [
            <<>>,
            <<1, 2, 3, 4>>,
            :binary.copy(<<0>>, 15),
            :binary.copy(<<0>>, 17),
            :bad
          ] do
        assert {:error, %Error{reason: :invalid_rdata, detail: :invalid_aaaa_rdata}} =
                 Rdata.decode_aaaa(bad_bin)
      end
    end
  end

  describe "encode_ip/1 and decode_ip/1" do
    test "rejects unsupported IP shapes and binary sizes" do
      assert {:error, %Error{reason: :invalid_rdata, detail: :invalid_ip}} =
               Rdata.encode_ip(:not_an_ip)

      assert {:error, %Error{reason: :invalid_rdata, detail: :invalid_ipv4}} =
               Rdata.encode_ip({256, 0, 0, 1})

      assert {:error, %Error{reason: :invalid_rdata, detail: :invalid_ipv6}} =
               Rdata.encode_ip({0x10000, 0, 0, 0, 0, 0, 0, 1})

      assert {:error, %Error{reason: :invalid_rdata, detail: :invalid_ip_rdata}} =
               Rdata.decode_ip(<<1, 2, 3>>)

      assert {:error, %Error{reason: :invalid_rdata, detail: :invalid_ip_rdata}} =
               Rdata.decode_ip(:bad)
    end
  end
end
