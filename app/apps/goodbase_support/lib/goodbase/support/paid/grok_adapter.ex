defmodule GoodBase.Support.Paid.GrokAdapter do
  @moduledoc "One bounded Grok completion per Spending claim."
  @behaviour GoodBase.Spending.Adapter
  alias GoodBase.{Repo, Spending}
  alias GoodBase.Spending.Access
  alias GoodBase.Support.Paid.{Authority, Turn}
  alias GoodBase.Support.Responders.Grok

  @impl true
  def authorize(scope, origin) do
    with %Turn{} = row <- Repo.get(Turn, origin),
         true <- row.account_id == scope.account.id and Turn.live?(row) do
      principal(scope, row)
    else
      _ -> {:error, :forbidden}
    end
  end

  defp principal(%{user: %{id: user}, execution: nil}, %{user_id: user}), do: :ok

  defp principal(%{execution: %{ref: ref, grant: grant}} = scope, %{id: ref, user_id: nil}),
    do: Authority.authorize_resource(scope, "support:paid_reply", nil, grant.constraints)

  defp principal(_, _), do: {:error, :forbidden}

  @doc "Rejects unbounded responses and transport overrides."
  def options(opts) do
    if is_integer(opts[:max_tokens]) and opts[:max_tokens] > 0 and
         Keyword.drop(Keyword.get(opts, :req_options, []), [:plug]) == [],
       do: :ok,
       else: {:error, :invalid_options}
  end

  @impl true
  def bound(body, %{model: model, overhead_tokens: overhead, tools: tools})
      when is_binary(body) and is_integer(overhead) and overhead > 0 do
    with {:ok,
          %{"model" => ^model, "tools" => schemas, "max_tokens" => n, "stream" => stream} =
            request} <- Jason.decode(body),
         true <- is_integer(n) and n > 0 and is_boolean(stream),
         true <- not stream or request["stream_options"] == %{"include_usage" => true},
         true <-
           Enum.sort(Enum.map(schemas, &get_in(&1, ["function", "name"]))) == Enum.sort(tools) do
      {:ok, %{"input_tokens" => byte_size(body) + overhead, "output_tokens" => n}}
    else
      _ -> {:error, :unpriced}
    end
  end

  def bound(_, _), do: {:error, :unpriced}

  @doc "Calls Spending with a stable encoded body and a round-specific effect."
  def dispatch(paid, round, body, context) do
    opts = context.opts
    request = Map.put(body, "max_tokens", opts[:max_tokens])

    request =
      if body["stream"],
        do: Map.put(request, "stream_options", %{"include_usage" => true}),
        else: request

    wire = Jason.encode!(request)
    key = "round:#{round}"

    Turn.step(paid, round, key, fn ->
      Process.put(__MODULE__, {opts, context.on_chunk})

      try do
        case Spending.call(paid.scope, paid.execution_id, key, wire) do
          {:ok, %{} = outcome, _} -> {:ok, outcome}
          _ -> {:error, :unavailable}
        end
      after
        Process.delete(__MODULE__)
      end
    end)
  end

  @impl true
  def send_once(body, limits, id) do
    {opts, on_chunk} = Process.get(__MODULE__)

    with {:ok, quantities} <- bound(body, limits),
         true <-
           Enum.all?(quantities, fn {key, value} -> value <= Map.fetch!(limits.maximum, key) end),
         :ok <- options(opts) do
      case Grok.paid_request(body, opts, on_chunk, id, limits.timeout) do
        {:ok, result} ->
          settlement(result)

        _ ->
          {:unknown, nil}
      end
    else
      _ -> {:unknown, nil}
    end
  rescue
    _ -> {:unknown, nil}
  end

  defp settlement(
         %{
           id: id,
           complete: true,
           usage: %{"prompt_tokens" => input, "completion_tokens" => output}
         } = result
       )
       when is_integer(input) and input >= 0 and is_integer(output) and output >= 0 do
    if Access.label?(id) do
      outcome = outcome(result)

      {:confirmed, outcome, %{"input_tokens" => input, "output_tokens" => output}, id}
    else
      {:unknown, nil}
    end
  end

  defp settlement(_), do: {:unknown, nil}

  defp outcome(%{failed: true}), do: {:error, :unavailable}

  defp outcome(result),
    do: result |> Map.take([:content, :tool_calls, :usage]) |> Jason.encode!() |> Jason.decode!()
end
