defmodule GoodBase.Search.PaidVectorsTest.Provider do
  @moduledoc false
  def embed_once(%{inputs: inputs}, _, id) do
    send(self(), {:sent, inputs, GoodBase.Repo.in_transaction?()})

    if action = Process.get(:during), do: action.()

    id = "provider-" <> id

    case Process.get(:response) do
      :offline ->
        {:unknown, nil}

      :malformed ->
        {:confirmed, [{0, nil}], %{"tokens" => 2}, id}

      :bad ->
        {:confirmed, [{0, [1.0]}], %{"tokens" => 2}, id}

      _ ->
        {:confirmed, Enum.with_index(inputs, fn _, i -> {i, [1.0, 2.0]} end), %{"tokens" => 2},
         id}
    end
  end
end
