defmodule Zeroconf.Codec.Txt do
  @moduledoc """
  Pure RFC 6763 DNS-SD TXT record encoder and decoder.

  TXT records are represented as ordered lists of `[String.t() | {String.t(), binary()}]`,
  preserving entry order and key case:

    * `"flag"` encodes and decodes a valueless boolean key (no `=`).
    * `{"key", ""}` encodes `"key="` and decodes back to `{"key", ""}`.
    * `{"key", value}` splits on the first `=` and preserves arbitrary binary values verbatim.
    * Per RFC 6763 §6.4, keys must be non-empty printable US-ASCII (`0x20..0x7E`) excluding `=`.
    * Per RFC 6763 §6.1 and §6.4, an empty TXT record encodes to the canonical single zero byte
      (`<<0>>`), while decoding treats `<<>>`, `<<0>>`, empty segments, `"=..."` segments, and
      segments with non-printable-ASCII keys as ignored entries.
  """

  alias Zeroconf.Error
  alias Zeroconf.Service

  @max_entry_bytes 255

  @doc """
  Encodes a list of TXT entries into RFC 6763 length-prefixed wire RDATA.

  An empty list encodes as the canonical single zero byte `<<0>>`.
  """
  @spec encode(Service.txt()) :: {:ok, binary()} | {:error, Error.t()}
  def encode([]), do: {:ok, <<0>>}

  def encode([_ | _] = entries) do
    encode_wire(entries)
  end

  def encode(_other) do
    {:error, Error.new(:invalid_txt, :invalid_input)}
  end

  @doc """
  Decodes RFC 6763 length-prefixed wire RDATA into a list of TXT entries.

  Total on all inputs: returns `{:error, %Zeroconf.Error{reason: :invalid_txt}}`
  for non-binaries or truncated records and never raises.
  """
  @spec decode(binary()) :: {:ok, Service.txt()} | {:error, Error.t()}
  def decode(binary) when is_binary(binary) do
    decode_wire(binary, [])
  end

  def decode(_other) do
    {:error, Error.new(:invalid_txt, :invalid_input)}
  end

  @doc """
  Encodes a list of TXT entries into raw entry binaries without length prefixes
  (as used by Avahi's `aay` TXT representation).
  """
  @spec encode_entries(Service.txt()) :: {:ok, [binary()]} | {:error, Error.t()}
  def encode_entries([]), do: {:ok, []}

  def encode_entries([entry | rest]) do
    case encode_entry(entry) do
      {:ok, raw} ->
        case encode_entries(rest) do
          {:ok, tail} -> {:ok, [raw | tail]}
          {:error, _} = err -> err
        end

      {:error, _} = err ->
        err
    end
  end

  def encode_entries(_other) do
    {:error, Error.new(:invalid_txt, :invalid_input)}
  end

  @doc """
  Decodes a list of raw entry binaries (without length prefixes) into TXT entries.

  Empty strings, strings beginning with `=`, and entries with non-printable-ASCII
  keys are silently ignored per RFC 6763 §6.4.
  """
  @spec decode_entries([binary()]) :: {:ok, Service.txt()} | {:error, Error.t()}
  def decode_entries(entries) when is_list(entries) do
    decode_raw_entries(entries, [])
  end

  def decode_entries(_other) do
    {:error, Error.new(:invalid_txt, :invalid_input)}
  end

  @doc """
  Encodes a single TXT entry (`"flag"` or `{key, value}`) into its raw binary form
  (without leading length byte).
  """
  @spec encode_entry(Service.txt_entry()) :: {:ok, binary()} | {:error, Error.t()}
  def encode_entry(flag) when is_binary(flag) do
    size = byte_size(flag)

    cond do
      size == 0 -> {:error, Error.new(:invalid_txt, :empty_key)}
      size > @max_entry_bytes -> {:error, Error.new(:invalid_txt, :entry_too_long)}
      valid_key_bytes?(flag) -> {:ok, flag}
      true -> {:error, Error.new(:invalid_txt, :invalid_key)}
    end
  end

  def encode_entry({key, value}) when is_binary(key) and is_binary(value) do
    key_size = byte_size(key)
    total_size = key_size + 1 + byte_size(value)

    cond do
      key_size == 0 -> {:error, Error.new(:invalid_txt, :empty_key)}
      not valid_key_bytes?(key) -> {:error, Error.new(:invalid_txt, :invalid_key)}
      total_size > @max_entry_bytes -> {:error, Error.new(:invalid_txt, :entry_too_long)}
      true -> {:ok, <<key::binary, ?=, value::binary>>}
    end
  end

  def encode_entry(_other) do
    {:error, Error.new(:invalid_txt, :invalid_entry)}
  end

  @doc """
  Decodes a single raw TXT entry binary (without leading length byte).

  Returns `:ignore` for empty binaries, binaries beginning with `=`, and entries
  with non-printable-ASCII keys.
  """
  @spec decode_entry(binary()) :: {:ok, Service.txt_entry()} | :ignore | {:error, Error.t()}
  def decode_entry(<<>>), do: :ignore

  def decode_entry(raw) when is_binary(raw) do
    if byte_size(raw) > @max_entry_bytes do
      {:error, Error.new(:invalid_txt, :entry_too_long)}
    else
      parse_entry(raw)
    end
  end

  def decode_entry(_other) do
    {:error, Error.new(:invalid_txt, :invalid_input)}
  end

  @doc """
  Returns `true` if `key` is a valid RFC 6763 TXT key: a non-empty binary of
  printable US-ASCII bytes (`0x20..0x7E`) excluding `=` (`0x3D`).
  """
  @spec valid_key?(term()) :: boolean()
  def valid_key?(key) when is_binary(key) and byte_size(key) > 0 do
    valid_key_bytes?(key)
  end

  def valid_key?(_other), do: false

  defp encode_wire([]), do: {:ok, <<>>}

  defp encode_wire([entry | rest]) do
    case encode_entry(entry) do
      {:ok, raw} ->
        case encode_wire(rest) do
          {:ok, tail} ->
            len = byte_size(raw)
            {:ok, <<len::8, raw::binary, tail::binary>>}

          {:error, _} = err ->
            err
        end

      {:error, _} = err ->
        err
    end
  end

  defp encode_wire(_other) do
    {:error, Error.new(:invalid_txt, :invalid_input)}
  end

  defp decode_wire(<<>>, acc), do: {:ok, :lists.reverse(acc)}

  defp decode_wire(<<0, rest::binary>>, acc) do
    decode_wire(rest, acc)
  end

  defp decode_wire(<<len::8, rest::binary>>, acc) do
    if byte_size(rest) < len do
      {:error, Error.new(:invalid_txt, :truncated)}
    else
      <<raw::binary-size(len), tail::binary>> = rest

      case parse_entry(raw) do
        :ignore -> decode_wire(tail, acc)
        {:ok, entry} -> decode_wire(tail, [entry | acc])
      end
    end
  end

  defp decode_raw_entries([], acc), do: {:ok, :lists.reverse(acc)}

  defp decode_raw_entries([raw | rest], acc) do
    case decode_entry(raw) do
      :ignore -> decode_raw_entries(rest, acc)
      {:ok, entry} -> decode_raw_entries(rest, [entry | acc])
      {:error, _} = err -> err
    end
  end

  defp decode_raw_entries(_other, _acc) do
    {:error, Error.new(:invalid_txt, :invalid_input)}
  end

  defp parse_entry(<<?=, _rest::binary>>), do: :ignore

  defp parse_entry(raw) do
    case find_eq(raw, 0) do
      :not_found ->
        if valid_key_bytes?(raw), do: {:ok, raw}, else: :ignore

      {:found, idx} ->
        <<key::binary-size(idx), ?=, value::binary>> = raw
        if valid_key_bytes?(key), do: {:ok, {key, value}}, else: :ignore
    end
  end

  defp find_eq(<<>>, _idx), do: :not_found
  defp find_eq(<<?=, _rest::binary>>, idx), do: {:found, idx}
  defp find_eq(<<_byte, rest::binary>>, idx), do: find_eq(rest, idx + 1)

  defp valid_key_bytes?(<<>>), do: true

  defp valid_key_bytes?(<<byte, rest::binary>>)
       when byte >= 0x20 and byte <= 0x7E and byte != ?= do
    valid_key_bytes?(rest)
  end

  defp valid_key_bytes?(_other), do: false
end
