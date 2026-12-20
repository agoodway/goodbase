defmodule GoodBaseWeb.ServiceAccountPermissionsComponent do
  @moduledoc """
  What a service account may do: the table on its page and the form that
  changes it.

  A permission can work with the service account's credentials, in background work
  the installation runs as it, or both. The two are always shown apart, since
  one does not imply the other.

  The form offers only what the member may give: permissions the installation
  offers to service accounts and the member holds. Saving replaces the whole
  list, so the form names the permissions a save would take away because the
  member cannot give them.
  """
  use GoodBaseWeb, :html

  import GoodBaseWeb.ServiceAccountFormComponent,
    only: [change_fields: 1, conflict_notice: 1, form_error: 1]

  alias GoodBase.Accounts.Scope
  alias GoodBase.{Authorization, ServiceAccounts}
  alias Phoenix.LiveView.Rendered

  @doc "The permissions the member may give, grouped by feature."
  @spec offered(Scope.t()) :: [{module(), [Authorization.Permission.t()]}]
  def offered(scope) do
    delegable = ServiceAccounts.delegable_permissions()

    for {feature, permissions} <- Authorization.allowed_grouped(scope),
        kept =
          Enum.filter(permissions, fn %{name: name} ->
            MapSet.member?(delegable, name) and Authorization.can?(scope, name)
          end),
        kept != [],
        do: {feature, kept}
  end

  @doc "The names in `offered/1`."
  @spec offered_names(Scope.t()) :: [String.t()]
  def offered_names(scope),
    do:
      for(
        {_feature, permissions} <- offered(scope),
        permission <- permissions,
        do: permission.name
      )

  @doc "Renders the assigned permissions and where each one works now."
  @spec permissions_table(map()) :: Rendered.t()
  attr :service, :map, required: true

  def permissions_table(assigns) do
    ~H"""
    <.table
      id="service-account-permissions"
      rows={@service.assigned_permissions}
      row_id={&"service-permission-#{dom_name(&1)}"}
      empty={@service.assigned_permissions == []}
    >
      <:empty_state>
        <.empty_state
          id="service-account-permissions-empty"
          icon="hero-shield-check"
          title="No permissions"
        >
          This service account can sign in with its credentials but cannot read or change anything
          yet.
        </.empty_state>
      </:empty_state>
      <:col :let={name} label="Permission">
        <.tag>{name}</.tag>
      </:col>
      <:col :let={name} label="With credentials">
        <.usable
          id={"permission-external-#{dom_name(name)}"}
          usable={name in @service.external_effective_permissions}
        />
      </:col>
      <:col :let={name} label="In background work">
        <.usable
          id={"permission-internal-#{dom_name(name)}"}
          usable={name in @service.effective_permissions}
        />
      </:col>
    </.table>
    """
  end

  attr :id, :string, required: true
  attr :usable, :boolean, required: true

  defp usable(assigns) do
    ~H"""
    <.status_badge id={@id} kind={if @usable, do: "primary", else: "neutral"}>
      {if @usable, do: "Allowed", else: "Not allowed"}
    </.status_badge>
    """
  end

  @doc """
  Renders the permission checklist. `widening` lists the added permissions that
  active credentials would gain. `conflict` is the service account as stored
  now, after a save was refused as stale. Sends `change_permissions` and
  `save_permissions`.
  """
  @spec permissions_form(map()) :: Rendered.t()
  attr :form, :map, required: true
  attr :scope, :map, required: true
  attr :service, :map, required: true
  attr :selected, :list, required: true
  attr :widening, :list, default: []
  attr :conflict, :map, default: nil
  attr :error, :string, default: nil
  attr :patch, :string, required: true

  def permissions_form(assigns) do
    groups = offered(assigns.scope)
    names = for {_feature, permissions} <- groups, permission <- permissions, do: permission.name

    assigns =
      assign(assigns,
        groups: groups,
        dropped: assigns.service.assigned_permissions -- names,
        external: ServiceAccounts.external_permissions(),
        internal: ServiceAccounts.safe_permissions()
      )

    ~H"""
    <.form
      for={@form}
      id="service-account-permissions-form"
      phx-change="change_permissions"
      phx-submit="save_permissions"
    >
      <.form_error message={@error} />
      <.conflict_notice :if={@conflict}>
        {if @conflict.assigned_permissions == [],
          do: "It now has no permissions.",
          else: "It now has these permissions:"}
        <.names names={@conflict.assigned_permissions} />
      </.conflict_notice>
      <div id="service-account-widening-announcer" aria-live="polite" aria-atomic="true">
        <.notice :if={@widening != []} id="service-account-widening" kind="warning" class="mb-4">
          <:title>Existing credentials gain access</:title>
          This service account has active credentials. Everyone who holds one can use the added
          permissions as soon as you save{if @service.status == :suspended,
            do: " and the service account is resumed"}: <.names names={@widening} />
        </.notice>
      </div>
      <.notice :if={@dropped != []} id="service-account-dropped" kind="warning" class="mb-4">
        <:title>Saving removes permissions you cannot give</:title>
        You do not hold these permissions, or they are no longer offered to service accounts.
        Cancel to keep them: <.names names={@dropped} />
      </.notice>
      <p :if={@groups == []} id="service-account-no-permissions" class="mb-4 text-sm text-muted">
        You hold no permission that can be given to a service account.
      </p>
      <.choice_group
        :for={{feature, permissions} <- @groups}
        id={"service-permissions-#{feature.key()}"}
        legend={feature.name()}
        name="permissions[names][]"
        options={Enum.map(permissions, &option(&1, @external, @internal))}
        selected={@selected}
      />
      <.change_fields form={@form} />
      <.dialog_actions>
        <.button patch={@patch} variant="ghost">Cancel</.button>
        <.button variant="primary" phx-disable-with="Saving...">Save permissions</.button>
      </.dialog_actions>
    </.form>
    """
  end

  @doc "Renders permission names as tags."
  @spec names(map()) :: Rendered.t()
  attr :names, :list, required: true

  def names(assigns) do
    ~H"""
    <span class="mt-2 flex flex-wrap gap-1"><.tag :for={name <- @names}>{name}</.tag></span>
    """
  end

  defp option(permission, external, internal) do
    %{
      id: "service-grant-#{dom_name(permission.name)}",
      value: permission.name,
      label: permission.description,
      description:
        "#{permission.name} · " <>
          where(
            MapSet.member?(external, permission.name),
            MapSet.member?(internal, permission.name)
          )
    }
  end

  defp where(true, true), do: "Credentials and background work"
  defp where(true, false), do: "Credentials only"
  defp where(false, _), do: "Background work only"

  defp dom_name(name), do: String.replace(name, ~r/[^A-Za-z0-9]+/, "-")
end
