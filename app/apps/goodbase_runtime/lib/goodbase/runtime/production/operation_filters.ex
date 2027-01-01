defmodule GoodBase.Runtime.Production.OperationFilters do
  @moduledoc "Closed UTC minute windows shared by Runtime ingress and stored operation reads."

  alias GoodBase.Instrumentation
  alias GoodBase.Runtime.Production.{Fields, OperationDetail}

  @keys ~w(operation revision outcome build from to limit cursor)
  @week 7 * 24 * 60

  @doc """
  Normalize a bounded, half-open window without clipping it to retention.
  `outcome` and `build` are optional, and each example names its own.
  """
  @spec parse(map(), DateTime.t()) :: {:ok, map()} | {:error, :invalid_request}
  def parse(
        %{
          "operation" => name,
          "revision" => revision,
          "from" => first,
          "to" => last
        } = args,
        now
      )
      when map_size(args) <= 8 do
    limit = Map.get(args, "limit", 10)

    with true <- Map.drop(args, @keys) == %{},
         true <- Instrumentation.operation_name?(name) and revision?(revision),
         true <- not is_map_key(args, "build") or OperationDetail.build?(args["build"]),
         true <- not is_map_key(args, "outcome") or args["outcome"] in OperationDetail.outcomes(),
         true <- limit in 1..25,
         true <- valid_cursor?(args),
         {:ok, start} <- minute(first),
         {:ok, stop} <- minute(last),
         true <- DateTime.diff(stop, start, :minute) in 1..@week,
         false <- DateTime.after?(stop, now) do
      {:ok, Map.merge(args, %{"from" => start, "to" => stop, "limit" => limit})}
    else
      _ -> {:error, :invalid_request}
    end
  end

  def parse(_, _), do: {:error, :invalid_request}

  defp revision?(<<first, rest::binary>> = value) when first in ?1..?9 and byte_size(rest) < 10,
    do: rest =~ ~r/\A[0-9]*\z/ and String.to_integer(value) <= 2_147_483_647

  defp revision?(_), do: false

  defp minute(<<_::binary-size(16), ":00Z">> = value) do
    with {:ok, time, 0} <- DateTime.from_iso8601(value),
         true <- Fields.utc?(time) and DateTime.to_iso8601(time) == value do
      {:ok, time}
    end
  end

  defp minute(_), do: :error

  defp valid_cursor?(%{"cursor" => cursor}),
    do:
      is_binary(cursor) and byte_size(cursor) in 1..2048 and
        Regex.match?(~r/\A[A-Za-z0-9_-]+\z/, cursor)

  defp valid_cursor?(_), do: true
end
