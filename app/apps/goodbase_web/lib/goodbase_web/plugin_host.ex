defmodule GoodBaseWeb.PluginHost do
  @moduledoc "Browser boundary for the plugin projections. Only the host selects operations and channel."
  require Logger

  alias GoodBase.Plugins.{Administration, Surfaces}
  alias GoodBaseWeb.PluginPresentation

  @doc "Returns the pages visible to the current account member. Takes a scope or `member/2`."
  def visible(scope), do: call(PluginPresentation, :visible, [scope, :dashboard])

  @doc "Loads an admitted page using its server-selected read operation."
  def read(scope, page),
    do: call(PluginPresentation, :read, [scope, page.plugin_id, page.read, %{}, :page])

  @doc "Submits typed inputs for an action at the generation the member viewed."
  def write(scope, page, action, input),
    do:
      call(Surfaces, :write, [
        scope,
        page.plugin_id,
        action.operation,
        page.generation,
        input,
        :page
      ])

  @doc "Returns the account’s plugin summaries for the dashboard."
  def list(scope), do: call(PluginPresentation, :list, [scope])
  @doc "Returns deployment information for the administration page."
  def inventory(scope), do: call(PluginPresentation, :inventory, [scope])
  @doc "Loads one account plugin with its current settings and available actions."
  def get(scope, id), do: call(PluginPresentation, :get, [scope, id])

  @doc "Enables or reconfigures a plugin at the displayed revision."
  def save(scope, plugin, attrs),
    do:
      call(Administration, if(plugin.enabled, do: :configure, else: :enable), [
        scope,
        plugin.id,
        attrs,
        plugin.revision
      ])

  @doc "Disables the binding only at the displayed revision."
  def disable(scope, plugin),
    do: call(Administration, :disable, [scope, plugin.id, plugin.revision])

  if Mix.env() == :test do
    defp provider(module), do: Application.get_env(:goodbase_web, __MODULE__, module)
  else
    defp provider(module), do: module
  end

  defp call(module, function, args) do
    target = provider(module)

    if Code.ensure_loaded?(target) and function_exported?(target, function, length(args)) do
      case apply(target, function, args) do
        {:ok, _} = result -> result
        {:error, _} = error -> error
        _ -> {:error, :unavailable}
      end
    else
      {:error, :unavailable}
    end
  rescue
    _ -> {:error, :unavailable}
  catch
    :exit, _ -> {:error, :unavailable}
  end

  @doc "Checks that an identifier can be used as a single plugin route segment."
  def segment?(key),
    do: is_binary(key) and Regex.match?(~r/\A[A-Za-z0-9_-][A-Za-z0-9_.-]{0,255}\z/, key)

  @doc "Resolves the requested page from fresh discovery and requires a binding generation."
  def page(scope, id, key) do
    with true <- segment?(id) and segment?(key),
         {:ok, pages} <- visible(scope),
         %{generation: generation} = page when not is_nil(generation) <-
           Enum.find(pages, &(&1.plugin_id == id and &1.key == key)) do
      {:ok, page}
    else
      _ -> {:error, :unavailable}
    end
  end

  @doc """
  Loads what one render of the dashboard needs to decide which plugin links to
  show, or nil when the scope isn't a current member of `account`.
  """
  def member(%{account: %{id: id}} = scope, %{id: id}) do
    case Surfaces.member(scope) do
      {:ok, member} -> member
      _ -> nil
    end
  end

  def member(_, _), do: nil

  @doc "Groups authorized links by navigation slot in stable display order."
  def menus(nil, _), do: %{}

  def menus(member, account) do
    with {:ok, pages} <- visible(member) do
      links =
        Enum.flat_map(pages, fn page -> Enum.map(page.menu, &link(account.slug, page, &1)) end)

      ^links = Enum.uniq_by(links, fn {_, slot, {id, _}} -> {slot, id} end)

      links
      |> Enum.sort()
      |> Enum.group_by(&elem(&1, 1), &elem(&1, 2))
    else
      _ -> failed_menu()
    end
  rescue
    _ -> failed_menu()
  end

  defp failed_menu do
    Logger.debug("Plugin menu unavailable")
    %{}
  end

  defp link(slug, page, item) do
    true = segment?(page.plugin_id) and segment?(page.key) and segment?(item.key)
    true = is_binary(item.label) and is_integer(item.order)

    icon =
      case item.slot do
        :dashboard -> "hero-puzzle-piece"
        :user_menu -> "hero-puzzle-piece-mini"
      end

    id = "plugin:#{page.plugin_id}:#{item.key}"
    href = "/dashboard/accounts/#{slug}/plugins/#{page.plugin_id}/pages/#{page.key}"

    {{item.order, page.plugin_id, item.key}, item.slot,
     {id, [label: item.label, icon: icon, href: href, page: {page.plugin_id, page.key}]}}
  end
end
