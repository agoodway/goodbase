defmodule GoodBaseWeb.RegistrationConflicts do
  @moduledoc "Validates route, operation, navigation and channel claims before publication."

  @doc "Host claims may overlap each other under the existing dispatch precedence."
  @spec validate!([map()]) :: :ok
  def validate!(claims) do
    _index =
      claims
      |> Enum.sort_by(&{!&1[:existing], &1.owner, &1})
      |> Enum.reduce({%{}, []}, &claim!/2)

    :ok
  end

  defp claim!(claim, seen) do
    Enum.reduce(keys(claim), seen, fn key, {index, routes} ->
      case index[key] do
        nil -> {Map.put(index, key, claim.owner), add_route!(key, claim, routes)}
        _ when claim.existing == true -> {index, routes}
        owner -> raise ArgumentError, "conflicting #{inspect(key)}: #{owner} and #{claim.owner}"
      end
    end)
  end

  defp add_route!({:route, method, path} = key, claim, routes) do
    unless claim[:existing] do
      for {{:route, verb, segments} = other, owner} <- routes,
          owner != claim.owner,
          method == verb or method == "*" or verb == "*",
          overlap?(path, segments) do
        raise ArgumentError,
              "conflicting #{inspect(other)} and #{inspect(key)}: #{owner} and #{claim.owner}"
      end
    end

    [{key, claim.owner} | routes]
  end

  defp add_route!(_, _, routes), do: routes

  defp overlap?([:glob], _), do: true
  defp overlap?(_, [:glob]), do: true
  defp overlap?([], []), do: true

  defp overlap?([a | left], [b | right]) when a == b or a == :param or b == :param,
    do: overlap?(left, right)

  defp overlap?(_, _), do: false

  defp keys(%{method: method, path: path} = c) do
    segments =
      path
      |> String.split("/", trim: true)
      |> Enum.map(fn
        ":" <> _ -> :param
        "{" <> _ -> :param
        "*" <> _ -> :glob
        segment -> URI.decode(segment)
      end)

    [{:route, String.upcase(to_string(method)), segments} | operation(c)]
  end

  defp keys(%{namespace: name}) do
    name =
      name
      |> String.downcase()
      |> String.replace_prefix("app:", "")
      |> String.replace_suffix(":*", "")

    [{:channel, name}]
  end

  defp keys(%{navigation: name}), do: [{:navigation, to_string(name)}]
  defp keys(%{operation_id: _} = c), do: operation(c)

  defp operation(%{operation_id: id}) when is_binary(id),
    do: [{:operation, String.downcase(String.trim(id))}]

  defp operation(_), do: []
end
