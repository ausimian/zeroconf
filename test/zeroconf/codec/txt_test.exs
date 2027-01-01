defmodule Zeroconf.Codec.TxtTest do
  use ExUnit.Case, async: true

  alias Zeroconf.Codec.Txt
  alias Zeroconf.Error

  describe "encode/1 and decode/1" do
    test "encodes empty TXT record as canonical RFC 6763 single zero byte" do
      assert {:ok, <<0>>} = Txt.encode([])
      assert {:ok, []} = Txt.decode(<<0>>)
      assert {:ok, []} = Txt.decode(<<>>)
      assert {:ok, []} = Txt.decode(<<0, 0, 0>>)
    end

    test "preserves order, case, duplicates, flags, empty values, and binary values" do
      entries = [
        {"Version", "1"},
        "tls",
        {"empty", ""},
        {"expr", "a=b=c"},
        {"raw", <<0, 1, 255, ?=, 128>>},
        {"Version", "2"},
        "TLS"
      ]

      assert {:ok, wire} = Txt.encode(entries)
      assert {:ok, ^entries} = Txt.decode(wire)
    end

    test "distinguishes valueless flag from key with empty value" do
      assert {:ok, <<4, "flag", 5, "flag=">>} = Txt.encode(["flag", {"flag", ""}])
      assert {:ok, ["flag", {"flag", ""}]} = Txt.decode(<<4, "flag", 5, "flag=">>)
    end

    test "silently ignores zero-length segments, empty keys, and non-ASCII/control keys on decode" do
      wire =
        <<0, 4, "=bad", 1, 0xFF, 3, 0xFF, ?=, ?1, 3, 0x00, ?=, ?1, 4, "b\t=1", 4, "good", 1, "=",
          5, "k=val", 2, 0x7F, ?x, 5, "k=", 0x00, 0xFF, 0x7F, 0>>

      assert {:ok, ["good", {"k", "val"}, {"k", <<0x00, 0xFF, 0x7F>>}]} = Txt.decode(wire)
    end

    test "enforces 255-byte entry length boundary" do
      max_flag = String.duplicate("a", 255)
      assert {:ok, <<255, ^max_flag::binary>>} = Txt.encode([max_flag])
      assert {:ok, [^max_flag]} = Txt.decode(<<255, max_flag::binary>>)

      too_long_flag = String.duplicate("a", 256)

      assert {:error, %Error{reason: :invalid_txt, detail: :entry_too_long}} =
               Txt.encode([too_long_flag])

      max_value = :binary.copy(<<1>>, 253)
      assert {:ok, wire} = Txt.encode([{"k", max_value}])
      assert byte_size(wire) == 256
      assert {:ok, [{"k", ^max_value}]} = Txt.decode(wire)

      too_long_value = :binary.copy(<<1>>, 254)

      assert {:error, %Error{reason: :invalid_txt, detail: :entry_too_long}} =
               Txt.encode([{"k", too_long_value}])
    end

    test "enforces 65_535-byte aggregate wire length boundary" do
      max_entry = {"k", :binary.copy(<<?x>>, 253)}
      exact_limit = List.duplicate(max_entry, 255) ++ [{"k", :binary.copy(<<?x>>, 252)}]
      over_by_one = List.duplicate(max_entry, 256)

      assert Txt.wire_length([]) == 1
      assert Txt.wire_length(exact_limit) == 65_535
      assert Txt.wire_length(over_by_one) == 65_536

      assert {:ok, wire} = Txt.encode(exact_limit)
      assert byte_size(wire) == 65_535
      assert {:ok, ^exact_limit} = Txt.decode(wire)

      assert {:error, %Error{reason: :invalid_txt, detail: :txt_too_long}} =
               Txt.encode(over_by_one)

      assert {:ok, raws} = Txt.encode_entries(exact_limit)
      assert length(raws) == 256
      assert {:ok, ^exact_limit} = Txt.decode_entries(raws)

      assert {:error, %Error{reason: :invalid_txt, detail: :txt_too_long}} =
               Txt.encode_entries(over_by_one)

      # Many short entries hitting the exact 65_535-byte boundary
      short_exact = List.duplicate({"k", "v"}, 16_383) ++ ["ab"]
      short_over = List.duplicate({"k", "v"}, 16_384)

      assert Txt.wire_length(short_exact) == 65_535
      assert Txt.wire_length(short_over) == 65_536

      assert {:ok, short_wire} = Txt.encode(short_exact)
      assert byte_size(short_wire) == 65_535
      assert {:ok, ^short_exact} = Txt.decode(short_wire)

      assert {:error, %Error{reason: :invalid_txt, detail: :txt_too_long}} =
               Txt.encode(short_over)

      assert {:error, %Error{reason: :invalid_txt, detail: :txt_too_long}} =
               Txt.encode_entries(short_over)

      # Aggregate overflow fails before encountering a later invalid entry
      assert {:error, %Error{reason: :invalid_txt, detail: :txt_too_long}} =
               Txt.encode(over_by_one ++ [:invalid])

      assert {:error, %Error{reason: :invalid_txt, detail: :txt_too_long}} =
               Txt.encode_entries(over_by_one ++ [:invalid])
    end

    test "rejects empty keys, keys containing =, non-printable keys, and invalid inputs" do
      assert {:error, %Error{reason: :invalid_txt, detail: :empty_key}} = Txt.encode([""])
      assert {:error, %Error{reason: :invalid_txt, detail: :empty_key}} = Txt.encode([{"", "v"}])
      assert {:error, %Error{reason: :invalid_txt, detail: :invalid_key}} = Txt.encode(["a=b"])

      assert {:error, %Error{reason: :invalid_txt, detail: :invalid_key}} =
               Txt.encode([{"a=b", "c"}])

      assert {:error, %Error{reason: :invalid_txt, detail: :invalid_key}} =
               Txt.encode([{"bad\0key", "v"}])

      assert {:error, %Error{reason: :invalid_txt, detail: :invalid_key}} =
               Txt.encode([{"bad\x7Fkey", "v"}])

      assert {:error, %Error{reason: :invalid_txt, detail: :invalid_key}} =
               Txt.encode([{"café", "v"}])

      assert {:error, %Error{reason: :invalid_txt, detail: :invalid_entry}} =
               Txt.encode([123])

      assert {:error, %Error{reason: :invalid_txt, detail: :invalid_entry}} =
               Txt.encode([{:atom_key, "v"}])

      assert {:error, %Error{reason: :invalid_txt, detail: :invalid_input}} =
               Txt.encode(:not_a_list)

      assert {:error, %Error{reason: :invalid_txt, detail: :invalid_input}} =
               Txt.encode(["ok" | :improper])
    end

    test "decode is total on truncated and invalid inputs" do
      assert {:error, %Error{reason: :invalid_txt, detail: :truncated}} = Txt.decode(<<1>>)
      assert {:error, %Error{reason: :invalid_txt, detail: :truncated}} = Txt.decode(<<5, "abc">>)

      assert {:error, %Error{reason: :invalid_txt, detail: :truncated}} =
               Txt.decode(<<3, "ok!", 10, "short">>)

      assert {:error, %Error{reason: :invalid_txt, detail: :invalid_input}} = Txt.decode(:bad)
      assert {:error, %Error{reason: :invalid_txt, detail: :invalid_input}} = Txt.decode(<<1::1>>)
    end
  end

  describe "encode_entries/1 and decode_entries/1" do
    test "round-trips Avahi-style list of raw entry binaries" do
      assert {:ok, []} = Txt.encode_entries([])
      assert {:ok, []} = Txt.decode_entries([])

      entries = ["tls", {"path", "/a=b"}, {"empty", ""}, {"bin", <<0x00, 0xFF>>}]

      assert {:ok, ["tls", "path=/a=b", "empty=", <<"bin=", 0x00, 0xFF>>]} =
               Txt.encode_entries(entries)

      assert {:ok, ^entries} =
               Txt.decode_entries([
                 "",
                 "=ignored",
                 <<0xFF>>,
                 <<0x00, ?=, ?1>>,
                 <<0xFF, ?=, ?1>>,
                 "bad\tflag",
                 "tls",
                 "path=/a=b",
                 "empty=",
                 <<"bin=", 0x00, 0xFF>>
               ])
    end

    test "rejects invalid entries in encode_entries and decode_entries" do
      assert {:error, %Error{reason: :invalid_txt, detail: :invalid_input}} =
               Txt.encode_entries(:bad)

      assert {:error, %Error{reason: :invalid_txt, detail: :invalid_input}} =
               Txt.decode_entries(:bad)

      assert {:error, %Error{reason: :invalid_txt, detail: :invalid_input}} =
               Txt.decode_entries([123])

      assert {:error, %Error{reason: :invalid_txt, detail: :entry_too_long}} =
               Txt.decode_entries([String.duplicate("x", 256)])
    end
  end

  describe "valid_key?/1 and decode_entry/1" do
    test "validates printable ASCII keys excluding =" do
      assert Txt.valid_key?(" ")
      assert Txt.valid_key?("~")
      assert Txt.valid_key?("version-1.0_beta")
      refute Txt.valid_key?("")
      refute Txt.valid_key?("a=b")
      refute Txt.valid_key?("\t")
      refute Txt.valid_key?(<<0x7F>>)
      refute Txt.valid_key?(<<0x80>>)
      refute Txt.valid_key?(:atom)
    end

    test "decode_entry handles ignore, flags, pairs, and errors" do
      assert :ignore == Txt.decode_entry(<<>>)
      assert :ignore == Txt.decode_entry("=value")
      assert :ignore == Txt.decode_entry(<<0xFF>>)
      assert :ignore == Txt.decode_entry(<<0x00, ?=, ?1>>)
      assert :ignore == Txt.decode_entry(<<0xFF, ?=, ?1>>)
      assert :ignore == Txt.decode_entry("bad\x7Fkey=val")
      assert {:ok, "flag"} == Txt.decode_entry("flag")
      assert {:ok, {"k", ""}} == Txt.decode_entry("k=")
      assert {:ok, {"k", "a=b"}} == Txt.decode_entry("k=a=b")
      assert {:ok, {"k", <<0x00, 0xFF>>}} == Txt.decode_entry(<<"k=", 0x00, 0xFF>>)

      assert {:error, %Error{reason: :invalid_txt, detail: :entry_too_long}} =
               Txt.decode_entry(String.duplicate("a", 256))

      assert {:error, %Error{reason: :invalid_txt, detail: :invalid_input}} =
               Txt.decode_entry(123)
    end
  end
end
