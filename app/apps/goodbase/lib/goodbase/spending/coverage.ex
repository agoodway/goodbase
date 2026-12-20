defmodule GoodBase.Spending.Coverage do
  @moduledoc "Server-owned cutover list for enforcing paid paths."
  @doc "Returns whether an account must refuse unclassified providers."
  @spec required?(Ecto.UUID.t() | nil) :: boolean()
  def required?(account_id) do
    ids = configured!()
    not is_nil(account_id) and uuid!(account_id) in ids
  end

  @doc "Validates the entire configured account list, even before the first dispatch."
  @spec validate!() :: :ok
  def validate! do
    configured!()
    :ok
  end

  defp configured! do
    ids =
      Application.get_env(:goodbase, GoodBase.Spending, [])
      |> Keyword.get(:covered_account_ids, [])

    unless is_list(ids), do: raise(ArgumentError, "covered_account_ids must be a list")
    Enum.map(ids, &uuid!/1)
  end

  defp uuid!(id) do
    with true <- is_binary(id) and byte_size(id) == 36,
         {:ok, uuid} <- Ecto.UUID.cast(id) do
      uuid
    else
      _ -> raise ArgumentError, "expected a spending account UUID"
    end
  end
end
