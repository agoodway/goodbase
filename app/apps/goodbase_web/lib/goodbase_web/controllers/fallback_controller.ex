defmodule GoodBaseWeb.FallbackController do
  @moduledoc """
  Turns the error an API action returns into a JSON response.

      action_fallback GoodBaseWeb.FallbackController
  """
  use GoodBaseWeb, :controller

  @doc """
  Renders a changeset as 422 with its errors, and `:not_found`, `:forbidden`
  and `:unauthorized` as 404, 403 and 401.
  """
  def call(conn, {:error, %Ecto.Changeset{} = changeset}) do
    conn
    |> put_status(:unprocessable_entity)
    |> put_view(json: GoodBaseWeb.ChangesetJSON)
    |> render(:error, changeset: changeset)
  end

  # A context's own validation: one bad field, or a list of bad entries.
  def call(conn, {:error, {:invalid, field}}) when is_atom(field) do
    conn
    |> put_status(:unprocessable_entity)
    |> json(%{errors: %{field => ["is invalid"]}})
  end

  def call(conn, {:error, {:invalid, entries}}) when is_list(entries) do
    conn
    |> put_status(:unprocessable_entity)
    |> json(%{errors: %{entries: entries}})
  end

  def call(conn, {:error, :not_found}), do: error(conn, :not_found, :"404")
  def call(conn, {:error, :forbidden}), do: error(conn, :forbidden, :"403")
  def call(conn, {:error, :unauthorized}), do: error(conn, :unauthorized, :"401")

  defp error(conn, status, template) do
    conn |> put_status(status) |> put_view(json: GoodBaseWeb.ErrorJSON) |> render(template)
  end
end
