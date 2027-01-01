defmodule Zeroconf.Record do
  @moduledoc """
  Layer 0 raw DNS resource record struct.
  """

  use Zeroconf.Boundary, top_level?: true, deps: [], exports: []

  @type rr_type :: :a | :aaaa | :txt | :ptr | :srv | :cname | non_neg_integer()
  @type rr_class :: :in | non_neg_integer()

  @type t :: %__MODULE__{
          name: String.t(),
          type: rr_type(),
          class: rr_class(),
          rdata: binary(),
          ttl: non_neg_integer(),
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
end
