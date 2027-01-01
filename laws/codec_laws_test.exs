defmodule Zeroconf.CodecLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  alias Zeroconf.Codec.{DnsName, Rdata, Txt}
  alias Zeroconf.Error

  @doc false
  def valid_txt_entry?(flag) when is_binary(flag) do
    byte_size(flag) >= 1 and byte_size(flag) <= 255 and Txt.valid_key?(flag)
  end

  def valid_txt_entry?({key, value}) when is_binary(key) and is_binary(value) do
    Txt.valid_key?(key) and byte_size(key) + 1 + byte_size(value) <= 255
  end

  def valid_txt_entry?(_other), do: false

  @doc false
  def valid_txt_list?([]), do: true
  def valid_txt_list?([entry | rest]), do: valid_txt_entry?(entry) and valid_txt_list?(rest)
  def valid_txt_list?(_other), do: false

  @doc false
  def valid_label_list?([label]), do: DnsName.valid_label?(label)

  def valid_label_list?([label | rest]) do
    DnsName.valid_label?(label) and valid_label_list?(rest)
  end

  def valid_label_list?(_other), do: false

  laws "Codec.Rdata" do
    postlude "postlude/rdata"

    law a_roundtrip(a, b, c, d),
      requires:
        is_integer(a) and a >= 0 and a <= 255 and
          is_integer(b) and b >= 0 and b <= 255 and
          is_integer(c) and c >= 0 and c <= 255 and
          is_integer(d) and d >= 0 and d <= 255,
      ensures:
        (case Rdata.encode_a({a, b, c, d}) do
           {:ok, bin} -> byte_size(bin) === 4 and Rdata.decode_a(bin) === {:ok, {a, b, c, d}}
           _ -> false
         end),
      proof: ~LEAN"""
      exact RdataProofs.a_roundtrip a b c d requires
      """

    law a_binary_roundtrip(bin),
      requires: is_binary(bin) and byte_size(bin) === 4,
      ensures:
        (case Rdata.decode_a(bin) do
           {:ok, ip} -> Rdata.encode_a(ip) === {:ok, bin}
           _ -> false
         end),
      proof: ~LEAN"""
      exact RdataProofs.a_binary_roundtrip bin requires
      """

    law a_decode_total(bin),
      requires: is_binary(bin),
      ensures:
        (case Rdata.decode_a(bin) do
           {:ok, {a, b, c, d}} ->
             byte_size(bin) === 4 and
               is_integer(a) and a >= 0 and a <= 255 and
               is_integer(b) and b >= 0 and b <= 255 and
               is_integer(c) and c >= 0 and c <= 255 and
               is_integer(d) and d >= 0 and d <= 255

           {:error, %Error{reason: :invalid_rdata, detail: :invalid_a_rdata}} ->
             byte_size(bin) !== 4

           _ ->
             false
         end),
      proof: ~LEAN"""
      exact RdataProofs.a_decode_total bin requires
      """

    law aaaa_roundtrip(h1, h2, h3, h4, h5, h6, h7, h8),
      requires:
        is_integer(h1) and h1 >= 0 and h1 <= 0xFFFF and
          is_integer(h2) and h2 >= 0 and h2 <= 0xFFFF and
          is_integer(h3) and h3 >= 0 and h3 <= 0xFFFF and
          is_integer(h4) and h4 >= 0 and h4 <= 0xFFFF and
          is_integer(h5) and h5 >= 0 and h5 <= 0xFFFF and
          is_integer(h6) and h6 >= 0 and h6 <= 0xFFFF and
          is_integer(h7) and h7 >= 0 and h7 <= 0xFFFF and
          is_integer(h8) and h8 >= 0 and h8 <= 0xFFFF,
      ensures:
        (case Rdata.encode_aaaa({h1, h2, h3, h4, h5, h6, h7, h8}) do
           {:ok, bin} ->
             byte_size(bin) === 16 and
               Rdata.decode_aaaa(bin) === {:ok, {h1, h2, h3, h4, h5, h6, h7, h8}}

           _ ->
             false
         end),
      proof: ~LEAN"""
      exact RdataProofs.aaaa_roundtrip h1 h2 h3 h4 h5 h6 h7 h8 requires
      """

    law aaaa_binary_roundtrip(bin),
      requires: is_binary(bin) and byte_size(bin) === 16,
      ensures:
        (case Rdata.decode_aaaa(bin) do
           {:ok, ip} -> Rdata.encode_aaaa(ip) === {:ok, bin}
           _ -> false
         end),
      proof: ~LEAN"""
      exact RdataProofs.aaaa_binary_roundtrip bin requires
      """

    law aaaa_decode_total(bin),
      requires: is_binary(bin),
      ensures:
        (case Rdata.decode_aaaa(bin) do
           {:ok, {h1, h2, h3, h4, h5, h6, h7, h8}} ->
             byte_size(bin) === 16 and
               is_integer(h1) and h1 >= 0 and h1 <= 0xFFFF and
               is_integer(h2) and h2 >= 0 and h2 <= 0xFFFF and
               is_integer(h3) and h3 >= 0 and h3 <= 0xFFFF and
               is_integer(h4) and h4 >= 0 and h4 <= 0xFFFF and
               is_integer(h5) and h5 >= 0 and h5 <= 0xFFFF and
               is_integer(h6) and h6 >= 0 and h6 <= 0xFFFF and
               is_integer(h7) and h7 >= 0 and h7 <= 0xFFFF and
               is_integer(h8) and h8 >= 0 and h8 <= 0xFFFF

           {:error, %Error{reason: :invalid_rdata, detail: :invalid_aaaa_rdata}} ->
             byte_size(bin) !== 16

           _ ->
             false
         end),
      proof: ~LEAN"""
      exact RdataProofs.aaaa_decode_total bin requires
      """
  end

  laws "Codec.Txt" do
    postlude "postlude/txt"
    termination_suffix &Zeroconf.Codec.Txt.decode_wire/2, ~LEAN"partial_fixpoint"

    law txt_zero_segment_ignored(rest),
      requires: is_binary(rest),
      ensures: Txt.decode(<<0, rest::binary>>) === Txt.decode(rest),
      proof: ~LEAN"""
      exact TxtProofs.txt_zero_segment_ignored rest requires
      """

    law txt_encode_decode_roundtrip(entries),
      requires:
        Zeroconf.CodecLawsTest.valid_txt_list?(entries) and
          Txt.wire_length(entries) <= 65_535,
      ensures:
        (case Txt.encode(entries) do
           {:ok, bin} -> Txt.decode(bin) === {:ok, entries}
           _ -> false
         end),
      proof: ~LEAN"""
      exact TxtProofs.txt_encode_decode_roundtrip entries requires
      """

    law txt_encode_entries_decode_entries_roundtrip(entries),
      requires:
        Zeroconf.CodecLawsTest.valid_txt_list?(entries) and
          Txt.wire_length(entries) <= 65_535,
      ensures:
        (case Txt.encode_entries(entries) do
           {:ok, raws} -> Txt.decode_entries(raws) === {:ok, entries}
           _ -> false
         end),
      proof: ~LEAN"""
      exact TxtProofs.txt_encode_entries_decode_entries_roundtrip entries requires
      """

    law txt_rejects_oversized_record(entries),
      requires:
        Zeroconf.CodecLawsTest.valid_txt_list?(entries) and
          Txt.wire_length(entries) > 65_535,
      ensures:
        Txt.encode(entries) === {:error, Error.new(:invalid_txt, :txt_too_long)} and
          Txt.encode_entries(entries) === {:error, Error.new(:invalid_txt, :txt_too_long)},
      proof: ~LEAN"""
      exact TxtProofs.txt_rejects_oversized_record entries requires
      """

    law txt_decode_total(bin),
      requires: is_binary(bin),
      ensures:
        (case Txt.decode(bin) do
           {:ok, entries} -> Zeroconf.CodecLawsTest.valid_txt_list?(entries)
           {:error, %Error{reason: :invalid_txt, detail: :truncated}} -> true
           _ -> false
         end),
      proof: ~LEAN"""
      exact TxtProofs.txt_decode_total bin requires
      """

    law txt_rejects_oversized_entry(key, value),
      requires:
        Txt.valid_key?(key) and is_binary(value) and
          byte_size(key) + 1 + byte_size(value) > 255,
      ensures:
        Txt.encode_entry({key, value}) === {:error, Error.new(:invalid_txt, :entry_too_long)},
      proof: ~LEAN"""
      exact TxtProofs.txt_rejects_oversized_entry key value requires
      """

    law txt_rejects_key_with_equals(pre, suf, value),
      requires: is_binary(pre) and is_binary(suf) and is_binary(value),
      ensures:
        Txt.encode_entry({<<pre::binary, ?=, suf::binary>>, value}) ===
          {:error, Error.new(:invalid_txt, :invalid_key)},
      proof: ~LEAN"""
      exact TxtProofs.txt_rejects_key_with_equals pre suf value requires
      """
  end

  laws "Codec.DnsName" do
    postlude "postlude/dns_name"
    termination_suffix &Zeroconf.Codec.DnsName.unescape_bytes/2, ~LEAN"partial_fixpoint"
    termination_suffix &Zeroconf.Codec.DnsName.take_label/2, ~LEAN"partial_fixpoint"
    termination_suffix &Zeroconf.Codec.DnsName.split_labels/3, ~LEAN"partial_fixpoint"

    law dns_label_escape_unescape_roundtrip(label),
      requires: DnsName.valid_label?(label),
      ensures:
        (case DnsName.escape_label(label) do
           {:ok, escaped} -> DnsName.unescape_label(escaped) === {:ok, label}
           _ -> false
         end),
      proof: ~LEAN"""
      exact DnsNameProofs.dns_label_escape_unescape_roundtrip label requires
      """

    law dns_label_unescape_total(bin),
      requires: is_binary(bin),
      ensures:
        (case DnsName.unescape_label(bin) do
           {:ok, raw} -> DnsName.valid_label?(raw)
           {:error, %Error{reason: :invalid_dns_name}} -> true
           _ -> false
         end),
      proof: ~LEAN"""
      exact DnsNameProofs.dns_label_unescape_total bin requires
      """

    law dns_label_rejects_oversized(label),
      requires: is_binary(label) and byte_size(label) > 63,
      ensures:
        DnsName.escape_label(label) === {:error, Error.new(:invalid_dns_name, :label_too_long)},
      proof: ~LEAN"""
      exact DnsNameProofs.dns_label_rejects_oversized label requires
      """

    law dns_name_join_split_roundtrip(labels),
      requires:
        Zeroconf.CodecLawsTest.valid_label_list?(labels) and
          DnsName.wire_length(labels) <= 255,
      ensures:
        (case DnsName.join(labels) do
           {:ok, name} ->
             DnsName.split(name) === {:ok, labels} and
               DnsName.split(<<name::binary, ?.>>) === {:ok, labels}

           _ ->
             false
         end),
      proof: ~LEAN"""
      exact DnsNameProofs.dns_name_join_split_roundtrip labels requires
      """

    law dns_name_split_total(bin),
      requires: is_binary(bin),
      ensures:
        (case DnsName.split(bin) do
           {:ok, labels} ->
             Zeroconf.CodecLawsTest.valid_label_list?(labels) and
               DnsName.wire_length(labels) <= 255

           {:error, %Error{reason: :invalid_dns_name}} ->
             true

           _ ->
             false
         end),
      proof: ~LEAN"""
      exact DnsNameProofs.dns_name_split_total bin requires
      """
  end
end
