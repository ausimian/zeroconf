defmodule Zeroconf.Record do
  @moduledoc """
  Layer 0 raw DNS resource record struct and portable RR type/class mappings.

  ## TTL semantics

    * **Published records** (`Zeroconf.register_record/3`) require a positive
      32-bit unsigned TTL in `1..0xFFFF_FFFF`. The struct defaults to `ttl: 120`
      for convenient construction.
    * **Observed records** (delivered by `Zeroconf.watch_record/4` and
      `Zeroconf.query_record/4`, or passed back to `Zeroconf.reconfirm_record/2`)
      carry either a daemon-reported TTL in `0..0xFFFF_FFFF` or `nil` when the
      underlying daemon does not expose observed record TTLs (for example
      Avahi's D-Bus `RecordBrowser`).
  """

  use Zeroconf.Boundary, top_level?: true, deps: [], exports: []

  @max_u16 65_535

  @type rr_type :: :a | :aaaa | :txt | :ptr | :srv | :cname | 1..65_535
  @type rr_class :: :in | 1..65_535

  @type t :: %__MODULE__{
          name: String.t(),
          type: rr_type(),
          class: rr_class(),
          rdata: binary(),
          ttl: non_neg_integer() | nil,
          interface_index: non_neg_integer()
        }

  @enforce_keys [:name, :type, :rdata]
  defstruct [
    :name,
    :type,
    :rdata,
    class: :in,
    ttl: 120,
    interface_index: 0
  ]

  @doc """
  Converts a symbolic or numeric DNS RR type to its wire code (`1..65_535`).
  """
  @spec rr_type_to_code(term()) :: {:ok, 1..65_535} | :error
  def rr_type_to_code(:a), do: {:ok, 1}
  def rr_type_to_code(:cname), do: {:ok, 5}
  def rr_type_to_code(:ptr), do: {:ok, 12}
  def rr_type_to_code(:txt), do: {:ok, 16}
  def rr_type_to_code(:aaaa), do: {:ok, 28}
  def rr_type_to_code(:srv), do: {:ok, 33}

  def rr_type_to_code(code) when is_integer(code) and code >= 1 and code <= @max_u16 do
    {:ok, code}
  end

  def rr_type_to_code(_other), do: :error

  @doc """
  Converts a numeric DNS RR type wire code (`1..65_535`) to its symbolic atom
  when known, or returns the numeric code unchanged.
  """
  @spec code_to_rr_type(term()) :: {:ok, rr_type()} | :error
  def code_to_rr_type(1), do: {:ok, :a}
  def code_to_rr_type(5), do: {:ok, :cname}
  def code_to_rr_type(12), do: {:ok, :ptr}
  def code_to_rr_type(16), do: {:ok, :txt}
  def code_to_rr_type(28), do: {:ok, :aaaa}
  def code_to_rr_type(33), do: {:ok, :srv}

  def code_to_rr_type(code) when is_integer(code) and code >= 1 and code <= @max_u16 do
    {:ok, code}
  end

  def code_to_rr_type(_other), do: :error

  @doc """
  Converts a symbolic or numeric DNS RR class to its wire code (`1..65_535`).
  """
  @spec rr_class_to_code(term()) :: {:ok, 1..65_535} | :error
  def rr_class_to_code(:in), do: {:ok, 1}

  def rr_class_to_code(code) when is_integer(code) and code >= 1 and code <= @max_u16 do
    {:ok, code}
  end

  def rr_class_to_code(_other), do: :error

  @doc """
  Converts a numeric DNS RR class wire code (`1..65_535`) to `:in` when `1`,
  or returns the numeric code unchanged.
  """
  @spec code_to_rr_class(term()) :: {:ok, rr_class()} | :error
  def code_to_rr_class(1), do: {:ok, :in}

  def code_to_rr_class(code) when is_integer(code) and code >= 1 and code <= @max_u16 do
    {:ok, code}
  end

  def code_to_rr_class(_other), do: :error
end
