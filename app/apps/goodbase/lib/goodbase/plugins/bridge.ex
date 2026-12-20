defmodule GoodBase.Plugins.Bridge do
  @moduledoc "Invokes admitted callbacks after Phase 1 selection and generation checks."
  @behaviour GoodBase.Hooks.Callback
  @behaviour GoodBase.Hooks.Observer
  alias GoodBase.Hooks.{Binding, Event, Invocation, Target}
  alias GoodBase.Plugins
  alias GoodBase.Plugins.Catalog

  @impl true
  def call(%Invocation{} = inv, data), do: call(Plugins.catalog(), inv, data)

  @impl true
  def handle(%Event{} = event, %Target{} = target), do: handle(Plugins.catalog(), event, target)

  @doc "Dispatches against the selecting runtime's catalog."
  def call(catalog, inv, data), do: invoke(catalog, inv, inv.context, inv, data)

  @doc "Resolves a delivery against the revalidating runtime's catalog."
  def handle(catalog, event, target), do: invoke(catalog, target, event, event, event.data)

  defp invoke(
         %Catalog{} = catalog,
         %{
           owner: {:plugin, id},
           handler_id: name,
           binding: %Binding{plugin_id: id, account_id: account}
         } = address,
         %{account_id: account} = ctx,
         trusted,
         data
       ) do
    with {:ok, p} <- Catalog.fetch(catalog, id),
         {:ok, h} <- Catalog.fetch_handler(catalog, id, name),
         true <- matches?(address, trusted, h) do
      projection = %{
        "account_id" => account,
        "correlation_id" => ctx.correlation_id,
        "event_id" => Map.get(ctx, :id)
      }

      token = make_ref()
      Process.put(token, true)

      try do
        service = fn key, args ->
          if Process.get(token) && h.kind in [:action, :emit] && key in p.grants &&
               is_non_struct_map(args) do
            p.adapter.call(trusted, name, key, args)
          else
            {:error, :forbidden}
          end
        end

        result = p.entry.handle(name, projection, data, service)
        normalize(result, h, p)
      after
        Process.delete(token)
      end
    else
      _ -> {:error, :unknown_handler}
    end
  catch
    :throw, {DBConnection, _, _} = rollback -> throw(rollback)
    _, _ -> {:error, :plugin_failed}
  end

  defp invoke(_, _, _, _, _), do: {:error, :invalid_binding}

  defp matches?(%Invocation{} = i, _, h),
    do: i.key == h.key and i.version == h.version and i.kind == h.kind and h.kind != :emit

  defp matches?(%Target{} = t, e, h),
    do: e.key == h.key and e.version == h.version and h.kind == :emit and t.mode == h.mode

  defp normalize({:ok, patch} = ok, %{kind: :filter, id: id}, p) when is_non_struct_map(patch) do
    declaration = Enum.find(p.manifest["handlers"], &(&1["id"] == id))
    if Map.keys(patch) -- declaration["fields"] == [], do: ok, else: {:error, :invalid_patch}
  end

  defp normalize({:error, _} = error, _, _), do: error
  defp normalize(:ok, %{kind: kind}, _) when kind in [:emit, :action, :check], do: :ok
  defp normalize({:ok, _} = ok, %{kind: kind}, _) when kind in [:resolve, :contribute], do: ok
  defp normalize(_, _, _), do: {:error, :invalid_return}
end
