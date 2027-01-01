defmodule Zeroconf.Codec.Rdata do
  @moduledoc """
  Pure `A` (4-byte IPv4) and `AAAA` (16-byte IPv6) DNS RDATA codecs.

  Converts between Erlang `:inet.ip_address()` tuples and network-byte-order
  (big-endian) DNS wire RDATA binaries.
  """

  alias Zeroconf.Error

  defguardp is_u8(v) when is_integer(v) and v >= 0 and v <= 255
  defguardp is_u16(v) when is_integer(v) and v >= 0 and v <= 0xFFFF

  @doc """
  Encodes an `:inet.ip4_address()` tuple into a 4-byte `A` RDATA binary.
  """
  @spec encode_a(:inet.ip4_address()) :: {:ok, binary()} | {:error, Error.t()}
  def encode_a({a, b, c, d}) when is_u8(a) and is_u8(b) and is_u8(c) and is_u8(d) do
    {:ok, <<a::8, b::8, c::8, d::8>>}
  end

  def encode_a(_other) do
    {:error, Error.new(:invalid_rdata, :invalid_ipv4)}
  end

  @doc """
  Decodes a 4-byte `A` RDATA binary into an `:inet.ip4_address()` tuple.

  Total on all inputs; never raises.
  """
  @spec decode_a(binary()) :: {:ok, :inet.ip4_address()} | {:error, Error.t()}
  def decode_a(<<a::8, b::8, c::8, d::8>>) do
    {:ok, {a, b, c, d}}
  end

  def decode_a(_other) do
    {:error, Error.new(:invalid_rdata, :invalid_a_rdata)}
  end

  @doc """
  Encodes an `:inet.ip6_address()` tuple into a 16-byte `AAAA` RDATA binary.
  """
  @spec encode_aaaa(:inet.ip6_address()) :: {:ok, binary()} | {:error, Error.t()}
  def encode_aaaa({h1, h2, h3, h4, h5, h6, h7, h8})
      when is_u16(h1) and is_u16(h2) and is_u16(h3) and is_u16(h4) and
             is_u16(h5) and is_u16(h6) and is_u16(h7) and is_u16(h8) do
    {:ok,
     <<h1::unsigned-big-16, h2::unsigned-big-16, h3::unsigned-big-16, h4::unsigned-big-16,
       h5::unsigned-big-16, h6::unsigned-big-16, h7::unsigned-big-16, h8::unsigned-big-16>>}
  end

  def encode_aaaa(_other) do
    {:error, Error.new(:invalid_rdata, :invalid_ipv6)}
  end

  @doc """
  Decodes a 16-byte `AAAA` RDATA binary into an `:inet.ip6_address()` tuple.

  Total on all inputs; never raises.
  """
  @spec decode_aaaa(binary()) :: {:ok, :inet.ip6_address()} | {:error, Error.t()}
  def decode_aaaa(<<
        h1::unsigned-big-16,
        h2::unsigned-big-16,
        h3::unsigned-big-16,
        h4::unsigned-big-16,
        h5::unsigned-big-16,
        h6::unsigned-big-16,
        h7::unsigned-big-16,
        h8::unsigned-big-16
      >>) do
    {:ok, {h1, h2, h3, h4, h5, h6, h7, h8}}
  end

  def decode_aaaa(_other) do
    {:error, Error.new(:invalid_rdata, :invalid_aaaa_rdata)}
  end

  @doc """
  Encodes an `:inet.ip_address()` tuple, returning `{:ok, :a | :aaaa, rdata}`.
  """
  @spec encode_ip(:inet.ip_address()) :: {:ok, :a | :aaaa, binary()} | {:error, Error.t()}
  def encode_ip({_, _, _, _} = ip) do
    case encode_a(ip) do
      {:ok, rdata} -> {:ok, :a, rdata}
      {:error, _} = err -> err
    end
  end

  def encode_ip({_, _, _, _, _, _, _, _} = ip) do
    case encode_aaaa(ip) do
      {:ok, rdata} -> {:ok, :aaaa, rdata}
      {:error, _} = err -> err
    end
  end

  def encode_ip(_other) do
    {:error, Error.new(:invalid_rdata, :invalid_ip)}
  end

  @doc """
  Decodes either a 4-byte (`A`) or 16-byte (`AAAA`) RDATA binary into an
  `:inet.ip_address()` tuple.
  """
  @spec decode_ip(binary()) :: {:ok, :inet.ip_address()} | {:error, Error.t()}
  def decode_ip(<<a::8, b::8, c::8, d::8>>) do
    {:ok, {a, b, c, d}}
  end

  def decode_ip(<<
        h1::unsigned-big-16,
        h2::unsigned-big-16,
        h3::unsigned-big-16,
        h4::unsigned-big-16,
        h5::unsigned-big-16,
        h6::unsigned-big-16,
        h7::unsigned-big-16,
        h8::unsigned-big-16
      >>) do
    {:ok, {h1, h2, h3, h4, h5, h6, h7, h8}}
  end

  def decode_ip(_other) do
    {:error, Error.new(:invalid_rdata, :invalid_ip_rdata)}
  end
end
