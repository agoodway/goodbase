defmodule GoodBase.AccountProfiles.Operation do
  @moduledoc "Stable account operation supplied by an installed interface."
  @enforce_keys [:surface, :id, :group, :write]
  defstruct [:surface, :id, :group, :write, :label, :method, :path, scopes: []]

  @type t :: %__MODULE__{
          surface: :api | :mcp,
          id: String.t(),
          group: String.t(),
          write: boolean()
        }
  @callback operations() :: [t()]

  @doc "The stable configuration key for a single operation."
  def key(op), do: "#{op.surface}.operation.#{op.id}"

  @doc "A review marker bound to the complete operation descriptor."
  def fingerprint(op),
    do: :crypto.hash(:sha256, :erlang.term_to_binary(op, [:deterministic])) |> Base.encode16()
end

defmodule GoodBase.AccountProfiles.Command do
  @moduledoc "A proposed operator change. IDs and actions are strings, dates are UTC."
  @enforce_keys [:action]
  defstruct [
    :action,
    :profile_id,
    :account_id,
    :key,
    :value,
    :label,
    :reason,
    :expires_at,
    :replacement_id,
    :retain_keys,
    account_ids: [],
    internal: false,
    values: nil,
    page: 1
  ]

  @type t :: %__MODULE__{action: String.t()}

  @doc "Action identifiers accepted by this request type."
  def actions,
    do:
      ~w(create edit reset duplicate archive restore recover delete assign bulk_assign clear_assignment mark_reviewed set_global reset_global set_group set_operation reset_policy set_permanent set_temporary replace_temporary cancel_temporary reset_override update_alert_policy)
end

defmodule GoodBase.AccountProfiles.Query do
  @moduledoc "Paged operator inspection or account projection."
  @enforce_keys [:action]
  defstruct [
    :action,
    :profile_id,
    :account_id,
    :key,
    :search,
    page: 1,
    page_size: 50,
    unreviewed: false
  ]

  @type t :: %__MODULE__{action: String.t()}

  @doc "Safe account reads shared by the dashboard, API and MCP."
  def account_actions,
    do: ~w(read_effective_profile read_usage read_usage_history list_visible_expirations)

  @doc "Action identifiers accepted by this request type."
  def actions,
    do:
      ~w(list inspect list_assignments list_operations list_overrides inspect_sources inspect_history read_alert_policy) ++
        account_actions()
end
