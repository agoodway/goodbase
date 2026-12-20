defmodule GoodBase.Runtime.History do
  @moduledoc "Local history.v1 operations over the generation's recorder and persisted debug log."

  alias GoodBase.Runtime.History.{Debug, Page, Store}
  alias GoodBase.Runtime.Local

  @doc "The complete set of local history reads."
  @spec operations() :: [String.t()]
  def operations, do: ~w(history.status history.page history.get history.context)

  @doc "Validate one source and its exact filter or handle schema."
  @spec normalize(term(), term()) :: {:ok, map()} | {:error, :invalid_request}
  defdelegate normalize(operation, params), to: Page

  @doc "Check the public projection before encoding a reply."
  @spec valid?(term(), term()) :: boolean()
  defdelegate valid?(operation, data), to: Page

  @doc "Read under the caller's dispatch deadline and report any known omissions."
  @spec handle(map(), String.t(), map()) :: {:ok, map(), list()} | {:error, atom()}
  def handle(
        %{
          profile: :dev_local,
          principal: principal,
          grants: %MapSet{} = grants,
          deadline_ms: deadline
        },
        op,
        params
      )
      when principal in [:same_uid, :in_vm] and is_integer(deadline) do
    with true <- Local.build?() and MapSet.member?(grants, "history.v1"),
         :ok <- check_time(deadline),
         {:ok, p} <- normalize(op, params),
         {:ok, data} <- read(op, reader(p["source"]), p, deadline),
         :ok <- check_time(deadline) do
      if matches?(op, p, data), do: {:ok, data, gaps(data)}, else: {:error, :invalid_projection}
    else
      false -> {:error, :access_denied}
      error -> error
    end
  catch
    :exit, {:timeout, _} -> {:error, :timeout}
    :exit, _ -> {:error, :unavailable}
  end

  def handle(_, _, _), do: {:error, :access_denied}

  defp check_time(deadline) do
    if deadline > System.monotonic_time(:millisecond), do: :ok, else: {:error, :timeout}
  end

  defp reader("debug"), do: Debug
  defp reader(_), do: Store

  defp read("history.status", _, _, deadline) do
    with {:ok, %{"sources" => sources}} <- Store.status(),
         {:ok, %{"sources" => [debug]}} <- Debug.status(deadline) do
      {:ok, %{"sources" => List.insert_at(sources, 1, debug)}}
    end
  end

  defp read("history.page", reader, p, deadline), do: reader.page(p, deadline)
  defp read("history.get", reader, p, deadline), do: reader.get(p["id"], deadline)

  defp read("history.context", reader, p, deadline),
    do: reader.context(p["anchor"], p["before"], p["after"], deadline)

  defp matches?("history.status", _, _), do: true
  defp matches?(_, %{"source" => source}, %{"source" => other}) when source != other, do: false
  defp matches?("history.get", p, data), do: p["id"] == data["record"]["id"]
  defp matches?("history.page", p, data), do: length(data["records"]) <= p["limit"]

  defp matches?("history.context", p, data) do
    p["anchor"] == data["anchor"]["id"] and data["before_count"] <= p["before"] and
      data["after_count"] <= p["after"]
  end

  defp gaps(%{"sources" => sources}) do
    for s <- sources,
        not s["available"] or (s["overwritten"] || 0) > 0 or (s["dropped"] || 0) > 0 or
          (s["evicted"] || 0) > 0,
        do: gap("unavailable")
  end

  defp gaps(%{"coverage" => %{"gaps" => gaps}}) do
    gaps |> Enum.map(&gap/1) |> Enum.uniq()
  end

  defp gaps(_), do: []

  defp gap(code) do
    %{
      "section" => "history",
      "code" => if(code == "byte_limit", do: code, else: "unavailable"),
      "count" => nil
    }
  end
end
