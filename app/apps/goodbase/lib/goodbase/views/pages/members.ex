defmodule GoodBase.Views.Pages.Members do
  @moduledoc """
  The account members list's page type (`GoodBase.Views.Page`, key
  `members`, opened with `members:view`).

  | parameter | value |
  |---|---|
  | `email` | `ilike.<text>` (contains, as LiveFilter writes it) or `eq.<email>` |
  | `role` | `eq.<role id>`, a role of the account |
  | `status` | `eq.active` or `eq.locked` |

  Columns are `email` (required, first), `roles`, `joined` and
  `confirmed`; orders are by email and by joined time, either way.
  `validate_refs/2` checks that a role belongs to the scope's account, and
  `resolve/2` drops a role that no longer does.
  """

  use GoodBase.Views.Page

  import Ecto.Query

  alias GoodBase.Authorization.Role
  alias GoodBase.Repo
  alias GoodBase.Views.Definition

  @impl true
  def key, do: "members"

  @impl true
  def permission, do: "members:view"

  @impl true
  def filters do
    [
      {"email", {:pattern, ~r/\A(?:eq|ilike)\.[^\x00-\x1f\x7f]{1,254}\z/u}},
      {"role", :uuid},
      {"status", {:pattern, ~r/\Aeq\.(?:active|locked)\z/}}
    ]
  end

  @impl true
  def columns, do: ~w(email roles joined confirmed)

  @impl true
  def default_columns, do: ~w(email roles joined)

  @impl true
  def required_columns, do: ["email"]

  @impl true
  def sorts, do: ~w(email.asc email.desc joined.desc joined.asc)

  @impl true
  def validate_refs(scope, %{"role" => "eq." <> role_id}) do
    if role?(scope, role_id),
      do: :ok,
      else: {:error, %{"role" => ["is not a role of this account"]}}
  end

  def validate_refs(_scope, _filters), do: :ok

  @impl true
  def resolve(scope, definition) do
    {definition, dropped} = Definition.tolerate(__MODULE__, definition)

    case definition.filters do
      %{"role" => "eq." <> role_id} ->
        if role?(scope, role_id),
          do: {definition, dropped},
          else:
            {%{definition | filters: Map.delete(definition.filters, "role")},
             %{dropped | filters: Enum.sort(["role" | dropped.filters])}}

      _filters ->
        {definition, dropped}
    end
  end

  defp role?(scope, role_id) do
    Repo.exists?(from r in Role, where: r.id == ^role_id and r.account_id == ^scope.account.id)
  end
end
