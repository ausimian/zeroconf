defmodule Zeroconf.Codec.DnsNameTest do
  use ExUnit.Case, async: true

  alias Zeroconf.Codec.DnsName
  alias Zeroconf.Error

  describe "escape_label/1 and unescape_label/1" do
    test "round-trips labels with dots, backslashes, spaces, UTF-8, and control bytes" do
      labels = [
        "My App",
        "My.App",
        "back\\slash",
        "both\\.here",
        "Café ☃ 日本語",
        <<0, 1, 9, 10, 31, 32, 46, 92, 126, 127, 128, 255>>
      ]

      for label <- labels do
        assert {:ok, escaped} = DnsName.escape_label(label)
        assert {:ok, ^label} = DnsName.unescape_label(escaped)
      end

      assert {:ok, "My\\.App"} = DnsName.escape_label("My.App")
      assert {:ok, "a\\\\b"} = DnsName.escape_label("a\\b")
      assert {:ok, "\\000\\031\\127"} = DnsName.escape_label(<<0, 31, 127>>)
      assert {:ok, "Café"} = DnsName.escape_label("Café")
    end

    test "unescapes RFC 1035 decimal and non-digit escapes" do
      assert {:ok, <<0, 32, 46, 92, 255>>} =
               DnsName.unescape_label("\\000\\032\\046\\092\\255")

      assert {:ok, "a.b\\c d"} = DnsName.unescape_label("a\\.b\\\\c\\ d")
    end

    test "enforces 1..63 byte label length limits" do
      label63 = String.duplicate("a", 63)
      assert DnsName.valid_label?(label63)
      assert {:ok, ^label63} = DnsName.escape_label(label63)
      assert {:ok, ^label63} = DnsName.unescape_label(label63)

      # 63 escaped dots still represent 63 raw bytes
      dots63 = String.duplicate(".", 63)
      assert {:ok, escaped_dots} = DnsName.escape_label(dots63)
      assert byte_size(escaped_dots) == 126
      assert {:ok, ^dots63} = DnsName.unescape_label(escaped_dots)

      label64 = String.duplicate("a", 64)
      refute DnsName.valid_label?(label64)
      refute DnsName.valid_label?("")
      refute DnsName.valid_label?(:atom)

      assert {:error, %Error{reason: :invalid_dns_name, detail: :empty_label}} =
               DnsName.escape_label("")

      assert {:error, %Error{reason: :invalid_dns_name, detail: :label_too_long}} =
               DnsName.escape_label(label64)

      assert {:error, %Error{reason: :invalid_dns_name, detail: :label_too_long}} =
               DnsName.unescape_label(label64)

      assert {:error, %Error{reason: :invalid_dns_name, detail: :label_too_long}} =
               DnsName.unescape_label(String.duplicate("\\.", 64))
    end

    test "rejects malformed escapes, unescaped dots, and invalid inputs" do
      assert {:error, %Error{reason: :invalid_dns_name, detail: :empty_label}} =
               DnsName.unescape_label("")

      assert {:error, %Error{reason: :invalid_dns_name, detail: :unescaped_dot}} =
               DnsName.unescape_label("a.b")

      assert {:error, %Error{reason: :invalid_dns_name, detail: :dangling_escape}} =
               DnsName.unescape_label("abc\\")

      assert {:error, %Error{reason: :invalid_dns_name, detail: :invalid_decimal_escape}} =
               DnsName.unescape_label("\\256")

      assert {:error, %Error{reason: :invalid_dns_name, detail: :invalid_decimal_escape}} =
               DnsName.unescape_label("\\999")

      assert {:error, %Error{reason: :invalid_dns_name, detail: :invalid_decimal_escape}} =
               DnsName.unescape_label("\\1")

      assert {:error, %Error{reason: :invalid_dns_name, detail: :invalid_decimal_escape}} =
               DnsName.unescape_label("\\12")

      assert {:error, %Error{reason: :invalid_dns_name, detail: :invalid_decimal_escape}} =
               DnsName.unescape_label("\\12a")

      assert {:error, %Error{reason: :invalid_dns_name, detail: :invalid_input}} =
               DnsName.escape_label(123)

      assert {:error, %Error{reason: :invalid_dns_name, detail: :invalid_input}} =
               DnsName.unescape_label(123)
    end
  end

  describe "join/1, split/1, validate/1, and wire_length/1" do
    test "round-trips DNS-SD service names with escaped instance labels" do
      labels = ["My.Printer\\1", "_ipp", "_tcp", "local"]
      assert {:ok, "My\\.Printer\\\\1._ipp._tcp.local"} = DnsName.join(labels)
      assert {:ok, ^labels} = DnsName.split("My\\.Printer\\\\1._ipp._tcp.local")
      assert {:ok, ^labels} = DnsName.split("My\\.Printer\\\\1._ipp._tcp.local.")
      assert :ok = DnsName.validate("My\\.Printer\\\\1._ipp._tcp.local.")
    end

    test "handles single label with and without trailing dot" do
      assert {:ok, "local"} = DnsName.join(["local"])
      assert {:ok, ["local"]} = DnsName.split("local")
      assert {:ok, ["local"]} = DnsName.split("local.")
      assert {:ok, ["a.b"]} = DnsName.split("a\\.b.")
    end

    test "enforces 255-byte RFC 1035 wire name length limit" do
      # 4 labels: 63 + 63 + 63 + 61 -> wire length = 64 + 64 + 64 + 62 + 1 = 255
      ok_labels = [
        String.duplicate("a", 63),
        String.duplicate("b", 63),
        String.duplicate("c", 63),
        String.duplicate("d", 61)
      ]

      assert DnsName.wire_length(ok_labels) == 255
      assert {:ok, joined} = DnsName.join(ok_labels)
      assert {:ok, ^ok_labels} = DnsName.split(joined)
      assert :ok = DnsName.validate(joined)

      # One byte longer -> wire length 256
      too_long_labels = [
        String.duplicate("a", 63),
        String.duplicate("b", 63),
        String.duplicate("c", 63),
        String.duplicate("d", 62)
      ]

      assert DnsName.wire_length(too_long_labels) == 256

      assert {:error, %Error{reason: :invalid_dns_name, detail: :name_too_long}} =
               DnsName.join(too_long_labels)

      too_long_str = Enum.join(too_long_labels, ".")

      assert {:error, %Error{reason: :invalid_dns_name, detail: :name_too_long}} =
               DnsName.split(too_long_str)

      assert {:error, %Error{reason: :invalid_dns_name, detail: :name_too_long}} =
               DnsName.validate(too_long_str)
    end

    test "rejects empty names, empty labels, and invalid inputs" do
      assert {:error, %Error{reason: :invalid_dns_name, detail: :empty_name}} = DnsName.join([])
      assert {:error, %Error{reason: :invalid_dns_name, detail: :empty_name}} = DnsName.split("")
      assert {:error, %Error{reason: :invalid_dns_name, detail: :empty_name}} = DnsName.split(".")

      assert {:error, %Error{reason: :invalid_dns_name, detail: :empty_label}} =
               DnsName.split(".local")

      assert {:error, %Error{reason: :invalid_dns_name, detail: :empty_label}} =
               DnsName.split("a..b")

      assert {:error, %Error{reason: :invalid_dns_name, detail: :empty_label}} =
               DnsName.split("local..")

      assert {:error, %Error{reason: :invalid_dns_name, detail: :dangling_escape}} =
               DnsName.split("local\\")

      assert {:error, %Error{reason: :invalid_dns_name, detail: :invalid_decimal_escape}} =
               DnsName.split("\\300.local")

      assert {:error, %Error{reason: :invalid_dns_name, detail: :invalid_input}} =
               DnsName.join(:not_a_list)

      assert {:error, %Error{reason: :invalid_dns_name, detail: :invalid_input}} =
               DnsName.join(["ok" | :improper])

      assert {:error, %Error{reason: :invalid_dns_name, detail: :invalid_input}} =
               DnsName.split(:not_a_binary)
    end
  end
end
