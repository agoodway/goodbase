defmodule GoodBase.Notifications.Channels.SMS do
  @moduledoc "Renders an SMS template and calls the configured sender with the user and body."
  @behaviour GoodBase.Notifications.Channel
  alias GoodBase.Templates
  @impl true
  def key, do: :sms
  @impl true
  def label, do: "SMS"
  @impl true
  def allowed_deliveries, do: [:immediate, :off]
  @doc "Validates the SMS template and sender configuration."
  @spec validate!() :: :ok
  def validate! do
    config = Application.get_env(:goodbase, __MODULE__, [])

    with {mod, fun} when is_atom(mod) and is_atom(fun) <- config[:sender],
         true <-
           Code.ensure_loaded?(mod) and
             (function_exported?(mod, fun, 3) or function_exported?(mod, fun, 2)),
         {:ok, %{kind: "sms"}} <- Templates.Catalog.fetch(config[:template]) do
      :ok
    else
      _ -> raise ArgumentError, "SMS requires an SMS template and sender MFA"
    end
  end

  @impl true
  def deliver(notification, user, rendered, opts) do
    config = Application.fetch_env!(:goodbase, __MODULE__)
    {mod, fun} = Keyword.fetch!(config, :sender)
    key = Keyword.fetch!(config, :template)
    %{kind: "sms"} = Templates.Catalog.fetch!(key)

    vars =
      Map.put(
        notification.params,
        "notification",
        Map.new(rendered, fn {k, v} -> {to_string(k), v} end)
      )

    body = Templates.render_part(key, :body, vars, account_id: opts[:account_id])

    if function_exported?(mod, fun, 3),
      do: apply(mod, fun, [user, body, notification.id]),
      else: apply(mod, fun, [user, body])
  end
end
