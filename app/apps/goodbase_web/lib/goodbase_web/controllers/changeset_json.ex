defmodule GoodBaseWeb.ChangesetJSON do
  @moduledoc """
  Renders a changeset's errors as JSON: `%{errors: %{field => [messages]}}`.
  """

  @doc """
  Renders the errors, with each message's placeholders filled in.
  """
  def error(%{changeset: changeset}) do
    %{errors: Ecto.Changeset.traverse_errors(changeset, &message/1)}
  end

  defp message({message, opts}) do
    Enum.reduce(opts, message, fn {key, value}, acc ->
      String.replace(acc, "%{#{key}}", fn _ -> to_string(value) end)
    end)
  end
end
