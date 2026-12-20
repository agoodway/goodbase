defmodule GoodBase.Plugins.Adapter do
  @moduledoc """
  Trusted, host-side service policy. Reject unapproved handler/service pairs and
  derive identity from the invocation or committed event. A service grant alone
  never authorizes a write. Bump contract_version/0 when callback semantics change.
  """
  alias GoodBase.Hooks.{Event, Invocation}

  @callback services() :: [String.t()]
  @callback call(Invocation.t() | Event.t(), String.t(), String.t(), map()) ::
              :ok | {:ok, term()} | {:error, term()}
  @doc """
  Declares optional capabilities. For example, return
  `%{inbound_webhooks: [%{id: "receive_events", handler: AcmeEvents.Inbound, version: 1}]}`.
  Bump the declaration version when handler semantics change. The host admission
  chooses activation independently of the handler's data scope.
  """
  @callback extensions() :: map()
  @callback contract_version() :: pos_integer()
  @optional_callbacks extensions: 0, contract_version: 0
end

defmodule GoodBase.Plugins.HostServices do
  @moduledoc """
  Opt-in read services for host-granted plugins. The bridge checks the
  manifest grant before dispatch. All action handlers and event consumers
  of a granted plugin can read the active account's time zone.
  """
  @behaviour GoodBase.Plugins.Adapter
  alias GoodBase.Accounts
  alias GoodBase.Hooks.{Context, Event, Invocation}

  @impl true
  def services, do: ["account.time_zone"]

  @impl true
  def call(
        %Invocation{kind: :action, handler_id: handler, context: %Context{account_id: id}},
        handler,
        "account.time_zone",
        args
      )
      when map_size(args) == 0, do: zone(id)

  def call(%Event{account_id: id}, _, "account.time_zone", args) when map_size(args) == 0,
    do: zone(id)

  def call(_, _, _, _), do: {:error, :forbidden}

  defp zone(id) when is_binary(id) do
    case Accounts.get_account(id) do
      %{status: :active, time_zone: zone} -> {:ok, zone}
      _ -> {:error, :unavailable}
    end
  end

  defp zone(_), do: {:error, :forbidden}
end
