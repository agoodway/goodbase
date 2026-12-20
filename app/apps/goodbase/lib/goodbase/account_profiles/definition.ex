defmodule GoodBase.AccountProfiles.Definition do
  @moduledoc """
  A product capability, setting or usage limit. Values use their JSON representation,
  including the string "unlimited". Only absence means inheritance.
  """
  alias GoodBase.AccountProfiles.Operation
  @enforce_keys [:key, :kind, :default]
  defstruct [
    :key,
    :kind,
    :default,
    :label,
    :type,
    :provider,
    :group,
    :operation,
    meter: :consumption,
    mode: :hard,
    period: :month
  ]

  @type t :: %__MODULE__{key: String.t(), kind: :capability | :setting | :limit}

  @doc "An exposure capability for a single operation."
  @spec operation(Operation.t()) :: t()
  def operation(op) do
    %{access(Operation.key(op)) | operation: op, group: op.group, label: op.label || op.id}
  end

  @doc "An exposure capability for a group or surface."
  @spec access(String.t()) :: t()
  def access(key),
    do: %__MODULE__{key: key, label: key, kind: :capability, type: :exposure, default: "allow"}

  @doc "Checks a raw value against the declaration."
  @spec valid?(t(), term()) :: boolean()
  def valid?(%{kind: :limit}, v), do: v == "unlimited" or (is_integer(v) and v >= 0)
  def valid?(%{kind: :capability, type: :exposure}, v), do: v in ~w(allow deny read_only)
  def valid?(%{kind: :capability, type: t}, v) when t in [nil, :boolean], do: is_boolean(v)
  def valid?(%{kind: :setting, type: t}, v), do: typed?(t, v)
  def valid?(_, _), do: false

  defp typed?(:usd_nanos, v),
    do: v == "unlimited" or (is_integer(v) and v in 0..9_007_199_254_740_991)

  defp typed?(:boolean, v), do: is_boolean(v)
  defp typed?(:string, v), do: is_binary(v)
  defp typed?(:integer, v), do: is_integer(v)
  defp typed?(:map, v), do: is_map(v) and not is_struct(v)
  defp typed?({:enum, values}, v) when is_list(values), do: is_binary(v) and v in values
  defp typed?(_, _), do: false
end
