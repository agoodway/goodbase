defmodule GoodBase.Runtime.Contract.Request do
  @moduledoc """
  V1 local routing and inspection input. The second argument to validate/2
  comes from Identity.current/0, never the peer. Hello is transport-only.
  Authorization and the release-time generation check belong to dispatch.
  """

  alias GoodBase.Runtime.Contract.Fields

  @inspection ~w(overview health supervision processes process components component)
  @defaults %{
    "supervision" => %{"root" => "all", "depth" => 1, "limit" => 50},
    "processes" => %{"sort" => "queue", "limit" => 20}
  }

  @doc "Inspection verbs, excluding discovery and the hello probe."
  def operations, do: @inspection

  @doc "Translate facade options into the same validated request used by the listener."
  @spec local(term(), term(), term(), map()) :: {:ok, map()} | {:error, atom()}
  def local(operation, params, options, identity) do
    with true <-
           operation in @inspection or Map.has_key?(Map.get(identity, :features, %{}), operation),
         true <- Fields.list?(options, 3, &option?/1),
         true <- Keyword.keys(options) == Enum.uniq(Keyword.keys(options)) do
      validate(
        %{
          "version" => Keyword.get(options, :version, 1),
          "worktree_id" => identity.worktree_id,
          "runtime_id" => Keyword.get(options, :runtime_id, identity.runtime_id),
          "budget_ms" => Keyword.get(options, :budget_ms, 1000),
          "operation" => operation,
          "params" => params
        },
        identity
      )
    else
      _ -> {:error, :invalid_request}
    end
  end

  defp option?({key, _}), do: key in [:version, :runtime_id, :budget_ms]
  defp option?(_), do: false

  @doc "Validate all six wire fields, verify both routing handles and apply parameter defaults."
  @spec validate(term(), map()) :: {:ok, map()} | {:error, atom()}
  def validate(%{"version" => v}, _) when is_integer(v) and v != 1,
    do: {:error, :unsupported_version}

  def validate(
        %{
          "version" => 1,
          "worktree_id" => tree,
          "runtime_id" => runtime,
          "operation" => op,
          "params" => params,
          "budget_ms" => ms
        } = request,
        identity
      )
      when map_size(request) == 6 and ms in 1..1000 and is_map(params) do
    cond do
      not Fields.id?(:worktree, tree) or not Fields.id?(:runtime, runtime) ->
        {:error, :invalid_request}

      tree != identity.worktree_id ->
        {:error, :identity_mismatch}

      runtime != identity.runtime_id ->
        {:error, :stale_instance}

      true ->
        normalize(request, op, params, Map.get(identity, :features, %{}))
    end
  end

  def validate(_, _), do: {:error, :invalid_request}

  defp normalize(request, op, params, features) when not is_map_key(features, op),
    do: normalize(request, op, params)

  defp normalize(request, op, params, features) do
    {_, module} = Map.fetch!(features, op)

    with {:ok, values} <- module.normalize(op, params) do
      {:ok, %{request | "params" => values}}
    end
  catch
    _, _ -> {:error, :invalid_request}
  end

  defp normalize(request, op, params) when map_size(params) <= 3 do
    normalized = Map.merge(Map.get(@defaults, op, %{}), params)

    if valid?(op, normalized),
      do: {:ok, %{request | "params" => normalized}},
      else: {:error, :invalid_request}
  end

  defp normalize(_, _, _), do: {:error, :invalid_request}

  defp valid?(op, params) when op in ~w(hello overview health components),
    do: map_size(params) == 0

  defp valid?("supervision", params) do
    Fields.object?(params, %{
      "root" => &(&1 in ~w(all core web)),
      "depth" => &(&1 in 0..2),
      "limit" => &(&1 in 1..100)
    })
  end

  defp valid?("processes", params) do
    Fields.object?(params, %{
      "sort" => &(&1 in ~w(queue memory reductions)),
      "limit" => &(&1 in 1..100)
    })
  end

  defp valid?("process", params), do: Fields.object?(params, %{"id" => &Fields.id?(:process, &1)})

  defp valid?("component", params),
    do: Fields.object?(params, %{"id" => &Fields.id?(:component, &1)})

  defp valid?(_, _), do: false

  @doc "Local monotonic deadline for a validated request, capped by the caller's remaining time."
  def deadline(%{"budget_ms" => ms}, now_ms, remaining_ms)
      when ms in 1..1000 and is_integer(now_ms) and is_integer(remaining_ms) do
    now_ms + min(ms, max(0, remaining_ms))
  end
end
