defmodule GoodBaseWeb.ConfiguredOnMount do
  @moduledoc "Runs named LiveView mount hooks in config order, respecting halts."
  @doc false
  def on_mount(key, params, session, socket) do
    Enum.reduce_while(hooks(key), {:cont, socket}, fn {module, arg}, {:cont, socket} ->
      case module.on_mount(arg, params, session, socket) do
        {:cont, socket} -> {:cont, {:cont, socket}}
        {:halt, socket} -> {:halt, {:halt, socket}}
      end
    end)
  end

  defp hooks(key) do
    for {_key, entry} <- Application.get_env(:goodbase_web, key, []),
        entry not in [nil, false] do
      case entry do
        {module, arg} -> {module, arg}
        module -> {module, :default}
      end
    end
  end
end
