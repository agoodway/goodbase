defmodule GoodBaseWeb.SettingsSections do
  @moduledoc "Shared function and LiveComponent sections for account, user and admin settings."
  use GoodBaseWeb, :html

  @doc "Loads enabled sections in configuration order and checks optional permissions."
  @spec load(atom(), GoodBase.Accounts.Scope.t() | nil, [String.t()]) :: [map()]
  def load(key, scope, reserved \\ []) do
    case Application.get_env(:goodbase_web, key, []) do
      entries when is_list(entries) ->
        Enum.flat_map(entries, &parse_section_entry(&1, scope, reserved))

      _ ->
        []
    end
  end

  defp permitted?(_, nil), do: true

  defp permitted?(%GoodBase.Accounts.Scope{} = scope, permission) when is_binary(permission),
    do: GoodBase.Authorization.can?(scope, permission)

  defp permitted?(_, _), do: false

  defp parse_section_entry({key, entry}, scope, reserved) when is_atom(key) and is_list(entry) do
    section_key = Atom.to_string(key)

    with true <- Keyword.keyword?(entry),
         true <- section_key not in reserved,
         true <- permitted?(scope, entry[:permission]),
         label when is_binary(label) and label != "" <- entry[:label],
         {:ok, target} <- resolve_section_component(entry[:component]) do
      [Map.merge(%{key: section_key, label: label}, target)]
    else
      _invalid -> []
    end
  end

  defp parse_section_entry(_other, _, _), do: []

  defp resolve_section_component({mod, fun}) when is_atom(mod) and is_atom(fun) do
    if Code.ensure_loaded?(mod) and function_exported?(mod, fun, 1) do
      {:ok, %{kind: :function_component, fun: Function.capture(mod, fun, 1)}}
    else
      :error
    end
  end

  defp resolve_section_component(mod) when is_atom(mod) and not is_nil(mod) do
    if Code.ensure_loaded?(mod) and function_exported?(mod, :__live__, 0) and
         mod.__live__()[:kind] == :component do
      {:ok, %{kind: :live_component, module: mod}}
    else
      :error
    end
  end

  defp resolve_section_component(_other), do: :error

  @doc "Renders the configured panels with the current record and scope."
  def panels(assigns) do
    ~H"""
    <.panel :for={section <- load(@config, @current_scope)} title={section.label}>
      <.section
        section={section}
        data={Map.put(@record, :current_scope, @current_scope)}
        id={"#{@config}-#{section.key}"}
      />
    </.panel>
    """
  end

  @doc false
  def section(%{section: %{kind: :live_component}} = assigns) do
    ~H"""
    <.live_component module={@section.module} id={@id} {@data} />
    """
  end

  def section(assigns) do
    ~H"""
    {@section.fun.(Map.put(@data, :__changed__, nil))}
    """
  end
end
