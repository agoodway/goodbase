defmodule GoodBase.Notifications.Sources.Members do
  @moduledoc """
  Notifications about the users of an account, sent by
  `GoodBase.Accounts.invite_user_to_account/3` and
  `GoodBase.Authorization.set_member_roles/3`.
  """

  @behaviour GoodBase.Notifications.Source

  alias GoodBase.Authorization
  alias GoodBase.Notifications.Kind

  @impl true
  @doc "Returns `\"members\"`."
  def key, do: "members"

  @impl true
  @doc "Returns the group heading."
  def name, do: "Members"

  @impl true
  @doc "Returns the member kinds."
  def kinds do
    [
      %Kind{
        name: "members:added",
        label: "You were added to an account",
        description: "Someone added you to this account.",
        # The invite flow already emails the new member.
        defaults: %{in_app: :immediate, email: :off, push: :immediate}
      },
      %Kind{
        name: "members:roles_changed",
        label: "Your roles changed",
        description: "Someone changed which roles you hold in this account.",
        defaults: %{in_app: :immediate, email: :digest, push: :immediate}
      },
      %Kind{
        name: "members:joined",
        label: "Someone joined the account",
        description: "A user was added to this account.",
        permission: "members:invite",
        defaults: %{in_app: :immediate, email: :digest}
      }
    ]
  end

  @impl true
  @doc "Renders a member notification for its reader."
  def render(%{kind: "members:added"}, scope) do
    %{title: "You were added to #{scope.account.name}", body: nil, path: dashboard(scope)}
  end

  def render(%{kind: "members:roles_changed", params: params}, scope) do
    body =
      case params do
        %{"roles" => []} -> "You now hold no roles."
        %{"roles" => [_ | _] = roles} -> "You now hold: #{Enum.join(roles, ", ")}."
        _ -> nil
      end

    %{title: "Your roles changed", body: body, path: dashboard(scope)}
  end

  def render(%{kind: "members:joined", params: params}, scope) do
    title =
      case params do
        %{"email" => email} when is_binary(email) -> "#{email} joined #{scope.account.name}"
        _ -> "Someone joined the account"
      end

    path =
      if Authorization.can?(scope, "members:view"),
        do: dashboard(scope) <> "/users"

    %{title: title, body: nil, path: path}
  end

  defp dashboard(scope), do: "/dashboard/accounts/#{scope.account.slug}"
end
