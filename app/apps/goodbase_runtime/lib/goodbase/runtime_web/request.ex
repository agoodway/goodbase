defmodule GoodBase.RuntimeWeb.Request do
  @moduledoc "Closed HTTP input for the production reads."
  import Plug.Conn
  alias GoodBase.Runtime.Production.Access.Gate
  alias GoodBase.Runtime.Production.{Fields, OperationFilters}
  alias GoodBaseWeb.BearerToken

  @reasons %{
    "incident" => :incident,
    "investigation" => :investigation,
    "verification" => :verification
  }
  @filters %{
    nodes: ~w(limit),
    observations: ~w(action limit cursor),
    incidents: ~w(action occurrence limit cursor),
    observation: [],
    incident: [],
    operation_examples: ~w(operation revision outcome build from to limit cursor)
  }

  @doc "Parse each value exactly once, without merging query and path parameters."
  @spec parse(Plug.Conn.t(), atom(), map()) :: {:ok, Gate.request(), map()} | {:error, integer()}
  def parse(%{scheme: :https, method: "GET"} = conn, operation, path) do
    with :ok <- credentials(conn),
         [deployment] <- get_req_header(conn, "x-runtime-deployment"),
         true <- Fields.label?(deployment),
         [purpose] <- get_req_header(conn, "x-runtime-reason"),
         {:ok, reason} <- Map.fetch(@reasons, purpose),
         true <- operation != :operation_examples or reason == :investigation,
         true <- bounded?(conn, deployment, purpose),
         true <- valid_path?(operation, path),
         {:ok, filters} <- query(conn.query_string, @filters[operation]),
         true <- valid_filters?(operation, filters) do
      request = %{
        deployment: deployment,
        reason: reason,
        operation: operation,
        runtime_id: path["node"]
      }

      {:ok, request, Map.merge(filters, Map.take(path, ["id"]))}
    else
      {:error, status} -> {:error, status}
      _ -> {:error, 400}
    end
  end

  def parse(_, _, _), do: {:error, 403}

  defp credentials(conn) do
    with {:ok, token} <- BearerToken.fetch(conn),
         [header] when byte_size(header) <= 512 <- get_req_header(conn, "authorization"),
         true <- token =~ ~r/\A[!-~]+\z/ do
      :ok
    else
      :missing -> :ok
      _ -> {:error, 401}
    end
  end

  defp bounded?(conn, deployment, purpose) do
    # ApiAccess answers a missing or unknown account, once the caller is known.
    accounts = get_req_header(conn, "x-goodbase-account")

    byte_size(conn.request_path) + byte_size(conn.query_string) + byte_size(deployment) +
      byte_size(purpose) + IO.iodata_length(accounts) <= 4096 and
      length(accounts) <= 1 and
      get_req_header(conn, "transfer-encoding") == [] and
      get_req_header(conn, "content-length") in [[], ["0"]] and
      Enum.all?(conn.req_headers, &known_header?/1)
  end

  defp known_header?({"x-runtime-" <> name, _}), do: name in ["deployment", "reason"]
  defp known_header?(_), do: true

  defp valid_path?(:observations, path), do: Fields.id?(path["node"], "ri_")

  defp valid_path?(:observation, path) do
    Fields.id?(path["node"], "ri_") and
      Regex.match?(~r/\Aobs_[0-9a-f]{32}_[0-9a-f]{32}\z/, path["id"])
  end

  defp valid_path?(:incident, path), do: Fields.id?(path["id"], "inc_")
  defp valid_path?(_, _), do: true

  # The read validates the original strings again, so discard the normalized window.
  defp valid_filters?(:operation_examples, filters),
    do: match?({:ok, _}, OperationFilters.parse(filters, DateTime.utc_now()))

  defp valid_filters?(_, _), do: true

  defp query(raw, allowed) do
    Enum.reduce_while(URI.query_decoder(raw), {:ok, %{}}, fn {key, value}, {:ok, args} ->
      with true <- key in allowed and not Map.has_key?(args, key),
           {:ok, parsed} <- filter(key, value) do
        {:cont, {:ok, Map.put(args, key, parsed)}}
      else
        _ -> {:halt, {:error, 400}}
      end
    end)
  end

  defp filter("limit", value) do
    if Regex.match?(~r/\A(?:[1-9]|1[0-9]|2[0-5])\z/, value), do: {:ok, String.to_integer(value)}
  end

  defp filter("cursor", value) do
    if Regex.match?(~r/\A[A-Za-z0-9_.-]{1,2048}\z/, value), do: {:ok, value}
  end

  defp filter("action", value), do: if(Fields.label?(value), do: {:ok, value})
  defp filter("occurrence", value), do: if(Fields.uuid?(value), do: {:ok, value})

  defp filter(key, value) when key in ~w(operation revision outcome build from to),
    do: {:ok, value}
end
