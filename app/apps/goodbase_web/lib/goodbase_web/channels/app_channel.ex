defmodule GoodBaseWeb.AppChannel do
  @moduledoc """
  Rebase-safe dispatcher for downstream product channels on `GoodBaseWeb.ApiSocket`.

  Downstream applications register their own Phoenix Channels in config without
  editing `GoodBaseWeb.Endpoint` or `GoodBaseWeb.ApiSocket`:

      config :goodbase_web, :api_channels, %{
        "widgets" => MyAppWeb.WidgetChannel
      }

  Topics of the form `"app:<name>"` or `"app:<name>:<subtopic>"` are dispatched
  to the configured channel module for `<name>`.
  """
  use GoodBaseWeb, :channel
  alias GoodBase.{Authorization, Plugins}
  alias GoodBase.Plugins.{Access, Registration}
  alias GoodBaseWeb.{ApiSocket, RouterRegistry}
  alias Phoenix.PubSub

  @doc """
  Default delegates declare a permission and private events. Installation-only
  policies grant `%{authorize: Policy}`. Policy.authorize(topic, socket) must
  resolve the resource server-side and return {:ok, account_id, permission}
  only while accessible. Use private PubSub messages for delivery since public
  topic broadcasts bypass the channel through Phoenix fastlane.
  """
  @spec validate!(Registration.t()) :: :ok
  def validate!(%Registration{kind: :channel, options: %{module: mod, policy: _}} = row) do
    policy = Registration.policy!(row, :authorize)

    unless is_atom(policy) and Code.ensure_loaded?(policy) and
             function_exported?(policy, :authorize, 2) and function_exported?(mod, :join, 3),
           do: raise(ArgumentError, "invalid channel authorization policy")

    :ok
  end

  def validate!(%Registration{kind: :channel, options: %{module: mod}} = row) do
    unless function_exported?(mod, :join, 3) and function_exported?(mod, :permission, 0) and
             function_exported?(mod, :outbound_events, 0) and is_binary(mod.permission()) and
             is_list(mod.outbound_events()) and
             Enum.all?(mod.outbound_events(), &(is_binary(&1) and &1 != "")) and
             Enum.uniq(mod.outbound_events()) == mod.outbound_events(),
           do:
             raise(
               ArgumentError,
               "#{row.plugin_id}.channel requires join, permission and outbound_events"
             )

    :ok
  end

  @doc "Reject unknown permissions and conflicting namespaces before publication."
  @spec validate_catalog!(Plugins.Catalog.t()) :: :ok
  def validate_catalog!(catalog) do
    RouterRegistry.validate_catalog!(catalog)

    for row <- Registration.list(catalog, :channel), is_nil(row.policy_actions) do
      Authorization.Catalog.fetch!(row.options.module.permission())
    end

    :ok
  end

  @doc """
  Publish only via this function for app:<namespace>:<account_id> plugin topics.
  The public Phoenix topic has a fastlane that bypasses channel authorization.
  """
  @spec publish(String.t(), String.t(), map()) :: :ok | {:error, :unavailable}
  def publish(topic, event, payload) when is_map(payload) do
    with {row, _} <- native(topic), true <- event in row.options.module.outbound_events() do
      PubSub.broadcast(
        GoodBase.PubSub,
        private_topic(row, topic),
        {__MODULE__, row, event, payload}
      )
    else
      _ -> {:error, :unavailable}
    end
  end

  defp private_topic(row, topic), do: "goodbase:plugin:#{row.plugin_id}:#{topic}"

  defp native(topic) do
    with ["app", name, id] <- String.split(topic, ":"),
         {:ok, ^id} <- Ecto.UUID.cast(id),
         row when not is_nil(row) <-
           Enum.find(
             RouterRegistry.registrations(:channel),
             &(&1.options.namespace == name and is_nil(&1.policy_actions))
           ) do
      {row, id}
    else
      _ -> nil
    end
  end

  # Phoenix generates a static __intercepts__/0 for each channel. The
  # downstream modules become available only after this app compiles.
  defmodule Dispatch do
    @moduledoc "Installs runtime intercept lookup after Phoenix generates its defaults."
    @doc "Delegates intercept lookup to the configured application channels."
    defmacro __before_compile__(_) do
      quote do
        defoverridable __intercepts__: 0
        @doc "Intercepted events on the active downstream channels."
        @spec __intercepts__() :: [String.t()]
        defdelegate __intercepts__(), to: __MODULE__, as: :intercepts
      end
    end
  end

  @before_compile Dispatch

  @doc false
  def intercepts do
    host =
      for {_, mod} <- channels(),
          is_atom(mod) and mod not in [nil, false],
          Code.ensure_loaded?(mod),
          function_exported?(mod, :__intercepts__, 0),
          event <- mod.__intercepts__(),
          do: event

    native =
      for row <- RouterRegistry.registrations(:channel),
          event <- outbound_events(row),
          do: event

    Enum.uniq(host ++ native)
  end

  defp outbound_events(%{policy_actions: nil} = row), do: row.options.module.outbound_events()

  defp outbound_events(row) do
    mod = row.options.module
    if function_exported?(mod, :__intercepts__, 0), do: mod.__intercepts__(), else: []
  end

  @impl true
  def handle_out(event, payload, socket) do
    if socket.assigns[:plugin_session],
      do: {:noreply, socket},
      else: authorized(socket, fn -> deliver(event, payload, socket) end)
  end

  defp deliver(event, payload, socket) do
    mod = socket.assigns.delegate_channel

    if function_exported?(mod, :handle_out, 3) and
         (not function_exported?(mod, :__intercepts__, 0) or event in mod.__intercepts__()) do
      mod.handle_out(event, payload, socket)
    else
      push(socket, event, payload)
      {:noreply, socket}
    end
  end

  @impl true
  def join("app:" <> rest = topic, params, socket) do
    name = rest |> String.split(":", parts: 2) |> hd()

    case delegated(name) do
      nil ->
        case host_channel(name) do
          nil -> join_native(topic, params, socket)
          mod -> delegate_join(mod, topic, params, socket)
        end

      row ->
        join_resource(row, topic, params, socket)
    end
  end

  # The host policy resolves a resource from the topic and authenticated socket.
  # Client join parameters never select the account or permission.
  defp join_resource(row, topic, params, socket) do
    with {:ok, id, permission} <- resolve_resource(row, topic, socket),
         {:ok, scope} <- ApiSocket.authorize_account(socket, id, nil),
         {:ok, pin} <- Access.authorize(scope, row, permission),
         :ok <- PubSub.subscribe(GoodBase.PubSub, "goodbase:plugins"),
         :ok <- Authorization.subscribe(id) do
      session = {row, topic, id, permission, scope.account_user.id, pin}
      socket = socket |> assign(:current_scope, scope) |> assign(:plugin_resource, session)

      if current_resource?(socket, session),
        do: delegate_join(row.options.module, topic, params, socket),
        else: {:error, %{reason: "not_found"}}
    else
      _ -> {:error, %{reason: "not_found"}}
    end
  end

  defp resolve_resource(row, topic, socket) do
    policy = Registration.policy!(row, :authorize)

    case policy.authorize(topic, socket) do
      {:ok, id, permission} when is_binary(id) and is_binary(permission) -> {:ok, id, permission}
      _ -> :error
    end
  rescue
    _ -> :error
  end

  defp current_resource?(socket, {row, topic, id, permission, member, pin}) do
    with ^row <- delegated(row.options.namespace),
         {:ok, ^id, ^permission} <- resolve_resource(row, topic, socket),
         {:ok, %{account_user: %{id: ^member}}} <-
           ApiSocket.authorize_account(socket, id, nil),
         true <- Access.current?(pin) do
      true
    else
      _ -> false
    end
  end

  defp join_native(topic, params, socket) do
    with {row, id} <- native(topic),
         :ok <- PubSub.subscribe(GoodBase.PubSub, "goodbase:plugins"),
         :ok <- PubSub.subscribe(GoodBase.PubSub, Authorization.permissions_topic(id)),
         {:ok, scope} <- ApiSocket.authorize_account(socket, id, nil),
         {:ok, ref} <- Access.authorize(scope, row, row.options.module.permission()),
         :ok <- PubSub.subscribe(GoodBase.PubSub, private_topic(row, topic)) do
      socket = socket |> assign(:current_scope, scope) |> assign(:plugin_session, {row, id, ref})
      delegate_join(row.options.module, topic, params, socket)
    else
      _ -> {:error, %{reason: "not_found"}}
    end
  end

  defp delegate_join(mod, topic, params, socket) do
    case mod.join(topic, params, socket) do
      {:ok, next_socket} -> {:ok, assign(next_socket, :delegate_channel, mod)}
      {:ok, reply, next_socket} -> {:ok, reply, assign(next_socket, :delegate_channel, mod)}
      other -> other
    end
  end

  defp authorized(%{assigns: %{plugin_resource: session}} = socket, fun) do
    if current_resource?(socket, session), do: fun.(), else: {:stop, :normal, socket}
  end

  defp authorized(socket, fun) do
    case socket.assigns[:plugin_session] do
      nil ->
        fun.()

      {_row, id, ref} ->
        if match?({:ok, _}, ApiSocket.authorize_account(socket, id, nil)) and Access.current?(ref),
          do: fun.(),
          else: {:stop, :normal, socket}
    end
  end

  @impl true
  def handle_in(event, payload, socket) do
    authorized(socket, fn -> inbound(event, payload, socket) end)
  end

  defp inbound(event, payload, socket) do
    mod = socket.assigns.delegate_channel

    if function_exported?(mod, :handle_in, 3) do
      mod.handle_in(event, payload, socket)
    else
      {:noreply, socket}
    end
  end

  @impl true
  def handle_info(
        {__MODULE__, row, event, payload},
        %{assigns: %{plugin_session: {row, _, _}}} = socket
      ) do
    authorized(socket, fn -> deliver(event, payload, socket) end)
  end

  def handle_info(
        {:binding_changed, account, plugin, _},
        %{assigns: %{plugin_session: {row, id, _}}} = socket
      ) do
    if account == id and plugin == row.plugin_id,
      do: authorized(socket, fn -> {:noreply, socket} end),
      else: {:noreply, socket}
  end

  def handle_info({:permissions_changed, id}, %{assigns: %{plugin_session: {_, id, _}}} = socket),
    do: authorized(socket, fn -> {:noreply, socket} end)

  def handle_info(msg, socket) do
    authorized(socket, fn -> delegate_info(msg, socket) end)
  end

  defp delegate_info(msg, socket) do
    mod = socket.assigns[:delegate_channel]

    if mod && function_exported?(mod, :handle_info, 2) do
      mod.handle_info(msg, socket)
    else
      {:noreply, socket}
    end
  end

  @impl true
  def terminate(reason, socket) do
    mod = socket.assigns[:delegate_channel]

    if mod && function_exported?(mod, :terminate, 2) do
      mod.terminate(reason, socket)
    else
      :ok
    end
  end

  defp channels do
    extra =
      :goodbase_web
      |> Application.get_env(:extra_api_channels, [])
      |> Enum.reduce(%{}, fn
        {key, mod}, acc when is_atom(mod) and mod not in [nil, false] ->
          Map.put(acc, to_string(key), mod)

        {key, disabled}, acc when disabled in [nil, false] ->
          Map.delete(acc, to_string(key))

        _, acc ->
          acc
      end)

    user =
      :goodbase_web
      |> Application.get_env(:api_channels, %{})
      |> Map.new(fn {key, mod} -> {to_string(key), mod} end)

    Map.merge(extra, user)
  end

  @doc "Resolves the current delegate so long-lived channels can detect route removal."
  @spec channel_module(String.t()) :: module() | nil
  def channel_module(name) do
    case delegated(name) do
      nil -> host_channel(name)
      row -> row.options.module
    end
  end

  defp delegated(name) do
    Enum.find(
      RouterRegistry.registrations(:channel),
      &(&1.options.namespace == name and not is_nil(&1.policy_actions))
    )
  end

  defp host_channel(name) do
    with {_, mod} when is_atom(mod) and mod not in [nil, false] <-
           Enum.find(channels(), fn {key, _} -> to_string(key) == name end),
         true <- Code.ensure_loaded?(mod) and function_exported?(mod, :join, 3) do
      mod
    else
      _ -> nil
    end
  end
end
