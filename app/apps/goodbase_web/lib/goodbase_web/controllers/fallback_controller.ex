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
  def call(conn, {:error, _} = error) do
    result =
      case Application.get_env(:goodbase_web, :fallback_error_handler) do
        nil -> :unhandled
        {module, fun} -> apply(module, fun, [conn, error])
        module -> module.call(conn, error)
      end

    case result do
      :unhandled -> default(conn, error)
      %Plug.Conn{} = response -> response
    end
  end

  defp default(conn, {:error, %Ecto.Changeset{} = changeset}) do
    conn
    |> put_status(:unprocessable_entity)
    |> put_view(json: GoodBaseWeb.ChangesetJSON)
    |> render(:error, changeset: changeset)
  end

  # A context's own validation: one bad field, or a list of bad entries.
  defp default(conn, {:error, {:invalid, field}}) when is_atom(field) do
    conn
    |> put_status(:unprocessable_entity)
    |> json(%{errors: %{field => ["is invalid"]}})
  end

  defp default(conn, {:error, {:invalid, entries}}) when is_list(entries) do
    conn
    |> put_status(:unprocessable_entity)
    |> json(%{errors: %{entries: entries}})
  end

  defp default(conn, {:error, :not_found}), do: error(conn, :not_found, :"404")
  defp default(conn, {:error, :forbidden}), do: error(conn, :forbidden, :"403")
  defp default(conn, {:error, :unauthorized}), do: error(conn, :unauthorized, :"401")

  defp default(conn, {:error, :conflict}), do: error(conn, :conflict, :"409")
  defp default(conn, {:error, :payment_required}), do: error(conn, :payment_required, :"402")
  defp default(conn, {:error, :too_many_requests}), do: error(conn, :too_many_requests, :"429")

  defp error(conn, status, template) do
    conn
    |> put_status(status)
    |> put_view(json: GoodBaseWeb.ErrorView.for_format(:json))
    |> render(template)
  end
end
