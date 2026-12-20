defmodule GoodBase.Spending.Operation do
  @moduledoc "Static validation for server-owned operations. Gate checks quote time on the primary."
  alias GoodBase.Spending.{Access, Categories, Price}

  @doc "Validates a registration and assigns a category to legacy maps."
  @spec normalize(term(), term()) :: {:ok, map()} | {:error, :unpriced}
  def normalize(name, op) when is_map(op) do
    category = Map.get(op, :category, legacy_category(name))

    if category in Categories.all() and identity?(name, op) and price?(op) and
         adapter?(op[:adapter]) and authority?(op[:authority]) do
      {:ok, Map.put(op, :category, category)}
    else
      {:error, :unpriced}
    end
  end

  def normalize(_, _), do: {:error, :unpriced}

  @doc "Combines registration maps without overwriting names or inferring categories."
  @spec merge!([map()]) :: map()
  def merge!(maps) do
    Enum.reduce(maps, %{}, fn registry, acc ->
      unless is_map(registry), do: raise(ArgumentError, "expected an operation map")
      Enum.reduce(registry, acc, &register!/2)
    end)
  end

  defp register!({name, op}, acc) do
    if Map.has_key?(acc, name), do: raise(ArgumentError, "duplicate spending operation")

    unless Access.label?(name) and is_map(op) and Categories.valid_slug?(Map.get(op, :category)),
      do: raise(ArgumentError, "expected an operation name and explicit category")

    Map.put(acc, name, op)
  end

  defp legacy_category("agent." <> _), do: "agent"
  defp legacy_category(_), do: "other"

  defp identity?(
         name,
         %{rule: rule, policy: %{classification: class, redaction: redaction, tools: tools}} = op
       ) do
    Enum.all?(
      [
        name,
        op[:provider],
        op[:project],
        op[:sku],
        op[:version],
        op[:permission],
        class,
        redaction
      ],
      &Access.label?/1
    ) and
      (is_nil(rule) or Access.label?(rule)) and tools?(tools) and
      op[:timeout] in 1..3600 and
      is_binary(op[:secret]) and byte_size(op.secret) >= 32
  end

  defp identity?(_, _), do: false

  defp tools?(tools),
    do:
      is_list(tools) and length(tools) <= 128 and Enum.all?(tools, &Access.label?/1) and
        Enum.uniq(tools) == tools

  defp price?(op) do
    is_integer(op[:starts]) and is_integer(op[:ends]) and op.starts < op.ends and
      Price.limits?(op[:lifetime]) and is_integer(op[:price_ceiling]) and op.price_ceiling >= 0 and
      match?({:ok, _}, Price.charge(op[:lines], op[:maximum]))
  end

  defp adapter?(mod) do
    is_atom(mod) and Code.ensure_loaded?(mod) and function_exported?(mod, :authorize, 2) and
      function_exported?(mod, :bound, 2) and function_exported?(mod, :send_once, 3)
  end

  defp authority?(nil), do: true

  defp authority?(mod),
    do:
      is_atom(mod) and Code.ensure_loaded?(mod) and
        function_exported?(mod, :authorize_spending, 4)
end
