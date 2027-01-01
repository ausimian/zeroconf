defmodule Zeroconf.Codec.DnsName do
  @moduledoc """
  Pure DNS / DNS-SD label escaping, unescaping, splitting, joining, and length validation.

  Follows RFC 1035 §2.3.4 & §5.1 and RFC 6763 §4.3:

    * Each raw DNS label must be between 1 and 63 bytes.
    * Total wire length (sum of `byte_size(label) + 1` across labels, plus 1 for the root
      zero octet) must not exceed 255 bytes.
    * Escaping encodes `.` as `\\.`, `\\` as `\\\\`, and ASCII control bytes (`0x00..0x1F`,
      `0x7F`) as three-digit decimal escapes (`\\DDD`, `000`..`255`), preserving printable
      ASCII and UTF-8 bytes (`0x80..0xFF`) verbatim.
    * Unescaping accepts `\\DDD` (`000`..`255`) and `\\X` for any non-digit byte `X`.
  """

  alias Zeroconf.Error

  @max_label_bytes 63
  @max_wire_bytes 255

  @doc """
  Returns `true` if `label` is a binary between 1 and 63 bytes in length.
  """
  @spec valid_label?(term()) :: boolean()
  def valid_label?(label)
      when is_binary(label) and byte_size(label) >= 1 and byte_size(label) <= @max_label_bytes do
    true
  end

  def valid_label?(_other), do: false

  @doc """
  Returns the RFC 1035 wire byte length of a list of raw labels, including each
  label's 1-byte length prefix and the 1-byte root terminator.
  """
  @spec wire_length([binary()]) :: pos_integer()
  def wire_length(labels) when is_list(labels) do
    wire_length_acc(labels, 1)
  end

  @doc """
  Escapes a single raw DNS label (`1..63` bytes) into DNS presentation form.
  """
  @spec escape_label(binary()) :: {:ok, String.t()} | {:error, Error.t()}
  def escape_label(label) when is_binary(label) do
    size = byte_size(label)

    cond do
      size == 0 -> {:error, Error.new(:invalid_dns_name, :empty_label)}
      size > @max_label_bytes -> {:error, Error.new(:invalid_dns_name, :label_too_long)}
      true -> {:ok, escape_bytes(label)}
    end
  end

  def escape_label(_other) do
    {:error, Error.new(:invalid_dns_name, :invalid_input)}
  end

  @doc """
  Unescapes a single escaped DNS label into its raw bytes (`1..63` bytes).

  Rejects unescaped `.`, dangling `\\`, malformed or out-of-range (`> 255`)
  `\\DDD` escapes, empty labels, and labels exceeding 63 raw bytes.
  """
  @spec unescape_label(String.t()) :: {:ok, binary()} | {:error, Error.t()}
  def unescape_label(<<>>), do: {:error, Error.new(:invalid_dns_name, :empty_label)}

  def unescape_label(escaped) when is_binary(escaped) do
    unescape_bytes(escaped, 0)
  end

  def unescape_label(_other) do
    {:error, Error.new(:invalid_dns_name, :invalid_input)}
  end

  @doc """
  Escapes and joins a non-empty list of raw DNS labels into a dot-separated DNS name,
  enforcing per-label (`<= 63` bytes) and full wire name (`<= 255` bytes) limits.
  """
  @spec join([binary()]) :: {:ok, String.t()} | {:error, Error.t()}
  def join([]), do: {:error, Error.new(:invalid_dns_name, :empty_name)}

  def join([_ | _] = labels) do
    join_labels(labels, 1)
  end

  def join(_other) do
    {:error, Error.new(:invalid_dns_name, :invalid_input)}
  end

  @doc """
  Splits and unescapes an escaped DNS name into its list of raw labels.

  Accepts an optional single trailing unescaped `.` (root terminator). Rejects
  empty names, empty labels (`".local"`, `"a..b"`, `"local.."`), invalid escapes,
  labels exceeding 63 raw bytes, and names exceeding 255 wire bytes.
  """
  @spec split(String.t()) :: {:ok, [binary()]} | {:error, Error.t()}
  def split(<<>>), do: {:error, Error.new(:invalid_dns_name, :empty_name)}
  def split("."), do: {:error, Error.new(:invalid_dns_name, :empty_name)}

  def split(name) when is_binary(name) do
    split_labels(name, 1, [])
  end

  def split(_other) do
    {:error, Error.new(:invalid_dns_name, :invalid_input)}
  end

  @doc """
  Validates an escaped DNS name against RFC 1035 escape and length rules.
  """
  @spec validate(term()) :: :ok | {:error, Error.t()}
  def validate(name) do
    case split(name) do
      {:ok, _labels} -> :ok
      {:error, _} = err -> err
    end
  end

  defp wire_length_acc([], acc), do: acc

  defp wire_length_acc([label | rest], acc) when is_binary(label) do
    wire_length_acc(rest, acc + byte_size(label) + 1)
  end

  defp escape_bytes(<<>>), do: <<>>

  defp escape_bytes(<<?., rest::binary>>) do
    tail = escape_bytes(rest)
    <<?\\, ?., tail::binary>>
  end

  defp escape_bytes(<<?\\, rest::binary>>) do
    tail = escape_bytes(rest)
    <<?\\, ?\\, tail::binary>>
  end

  defp escape_bytes(<<byte, rest::binary>>) when byte < 0x20 or byte == 0x7F do
    d1 = div(byte, 100) + ?0
    d2 = div(rem(byte, 100), 10) + ?0
    d3 = rem(byte, 10) + ?0
    tail = escape_bytes(rest)
    <<?\\, d1, d2, d3, tail::binary>>
  end

  defp escape_bytes(<<byte, rest::binary>>) do
    tail = escape_bytes(rest)
    <<byte, tail::binary>>
  end

  defp unescape_backslash(<<d1, d2, d3, rest::binary>>)
       when d1 >= ?0 and d1 <= ?9 and d2 >= ?0 and d2 <= ?9 and d3 >= ?0 and d3 <= ?9 do
    value = (d1 - ?0) * 100 + (d2 - ?0) * 10 + (d3 - ?0)

    if value <= 255 do
      {:ok, value, rest}
    else
      {:error, Error.new(:invalid_dns_name, :invalid_decimal_escape)}
    end
  end

  defp unescape_backslash(<<d1, _rest::binary>>) when d1 >= ?0 and d1 <= ?9 do
    {:error, Error.new(:invalid_dns_name, :invalid_decimal_escape)}
  end

  defp unescape_backslash(<<byte, rest::binary>>), do: {:ok, byte, rest}
  defp unescape_backslash(<<>>), do: {:error, Error.new(:invalid_dns_name, :dangling_escape)}

  defp unescape_bytes(<<>>, _count), do: {:ok, <<>>}

  defp unescape_bytes(<<?., _rest::binary>>, _count) do
    {:error, Error.new(:invalid_dns_name, :unescaped_dot)}
  end

  defp unescape_bytes(_bin, count) when count >= @max_label_bytes do
    {:error, Error.new(:invalid_dns_name, :label_too_long)}
  end

  defp unescape_bytes(<<?\\, rest::binary>>, count) do
    case unescape_backslash(rest) do
      {:ok, byte, next} -> prepend_unescaped(byte, unescape_bytes(next, count + 1))
      {:error, _} = err -> err
    end
  end

  defp unescape_bytes(<<byte, rest::binary>>, count) do
    prepend_unescaped(byte, unescape_bytes(rest, count + 1))
  end

  defp prepend_unescaped(byte, {:ok, tail}), do: {:ok, <<byte::8, tail::binary>>}
  defp prepend_unescaped(_byte, {:error, _} = err), do: err

  defp join_labels([label], wire_len) do
    case escape_label(label) do
      {:ok, escaped} ->
        if wire_len + byte_size(label) + 1 > @max_wire_bytes do
          {:error, Error.new(:invalid_dns_name, :name_too_long)}
        else
          {:ok, escaped}
        end

      {:error, _} = err ->
        err
    end
  end

  defp join_labels([label | rest], wire_len) do
    case escape_label(label) do
      {:ok, escaped} ->
        next_wire = wire_len + byte_size(label) + 1

        if next_wire > @max_wire_bytes do
          {:error, Error.new(:invalid_dns_name, :name_too_long)}
        else
          join_tail(escaped, rest, next_wire)
        end

      {:error, _} = err ->
        err
    end
  end

  defp join_labels(_other, _wire_len) do
    {:error, Error.new(:invalid_dns_name, :invalid_input)}
  end

  defp join_tail(escaped, rest, next_wire) do
    case join_labels(rest, next_wire) do
      {:ok, tail} -> {:ok, <<escaped::binary, ?., tail::binary>>}
      {:error, _} = err -> err
    end
  end

  defp split_labels(bin, wire_len, acc) do
    case take_label(bin, 0) do
      {:ok, label, :done} ->
        if wire_len + byte_size(label) + 1 > @max_wire_bytes do
          {:error, Error.new(:invalid_dns_name, :name_too_long)}
        else
          {:ok, :lists.reverse([label | acc])}
        end

      {:ok, label, {:more, rest}} ->
        next_wire = wire_len + byte_size(label) + 1

        if next_wire > @max_wire_bytes do
          {:error, Error.new(:invalid_dns_name, :name_too_long)}
        else
          split_labels(rest, next_wire, [label | acc])
        end

      {:error, _} = err ->
        err
    end
  end

  defp take_label(<<>>, count) when count > 0, do: {:ok, <<>>, :done}
  defp take_label(<<>>, _count), do: {:error, Error.new(:invalid_dns_name, :empty_label)}
  defp take_label(<<?.>>, count) when count > 0, do: {:ok, <<>>, :done}
  defp take_label(<<?., rest::binary>>, count) when count > 0, do: {:ok, <<>>, {:more, rest}}

  defp take_label(<<?., _rest::binary>>, _count) do
    {:error, Error.new(:invalid_dns_name, :empty_label)}
  end

  defp take_label(_bin, count) when count >= @max_label_bytes do
    {:error, Error.new(:invalid_dns_name, :label_too_long)}
  end

  defp take_label(<<?\\, rest::binary>>, count) do
    case unescape_backslash(rest) do
      {:ok, byte, next} -> prepend_taken(byte, take_label(next, count + 1))
      {:error, _} = err -> err
    end
  end

  defp take_label(<<byte, rest::binary>>, count) do
    prepend_taken(byte, take_label(rest, count + 1))
  end

  defp prepend_taken(byte, {:ok, tail, status}), do: {:ok, <<byte::8, tail::binary>>, status}
  defp prepend_taken(_byte, {:error, _} = err), do: err
end
