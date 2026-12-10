defmodule GoodBaseWeb.ApiKeysLive do
  @moduledoc """
  The signed-in member's API keys for the current account.

  Needs `api_keys:use`. A member creates, sees and revokes their own keys: a
  key acts as the member who made it. A member who also holds
  `api_keys:manage` sees every member's keys below their own and can revoke
  any of them. A new key's token is shown once, right after it is created,
  and is never readable again. Creating a key is refused while the session
  impersonates: the key would outlive the impersonation as the target.
  """
  use GoodBaseWeb, :live_view

  alias GoodBase.Accounts
  alias GoodBase.Accounts.{ApiKey, Scope}
  alias GoodBase.Authorization

  on_mount {GoodBaseWeb.UserAuth, {:require_permission, "api_keys:use"}}

  @scope_options [
    {"api:read", "API read", "Call read endpoints"},
    {"api:write", "API write", "Call endpoints that change data"},
    {"mcp:read", "MCP read", "Call the MCP tools that read data"},
    {"mcp:write", "MCP write", "Call the MCP tools that change data"}
  ]

  @expiry_options [
    {"Never", ""},
    {"In 30 days", "30"},
    {"In 90 days", "90"},
    {"In 1 year", "365"}
  ]
  @expiry_days %{"" => nil, "30" => 30, "90" => 90, "365" => 365}

  @impl true
  def mount(_params, _session, socket) do
    {:ok, assign(socket, active_nav: :api_keys, new_token: nil, revoke_key: nil)}
  end

  @impl true
  def handle_params(_params, _url, socket) do
    path = keys_path(socket.assigns.current_account)
    socket = socket |> assign(:keys_path, path) |> load_keys()

    case socket.assigns.live_action do
      :index ->
        {:noreply, assign(socket, page_title: "API keys", breadcrumbs: [%{label: "API keys"}])}

      :new when socket.assigns.current_scope.impersonator != nil ->
        {:noreply,
         socket
         |> put_flash(:error, GoodBaseWeb.UserAuth.unavailable_while_impersonating())
         |> push_patch(to: path)}

      :new ->
        {:noreply,
         assign(socket,
           page_title: "New API key",
           breadcrumbs: [%{label: "API keys", to: path}, %{label: "New API key"}],
           form: to_form(ApiKey.changeset(%ApiKey{}, %{})),
           expires_in: "",
           scopes: ["api:read"]
         )}
    end
  end

  defp load_keys(socket) do
    account_keys =
      if Authorization.can?(socket.assigns.current_scope, "api_keys:manage"),
        do: Accounts.list_account_api_keys(socket.assigns.current_account)

    socket
    |> assign(:api_keys, Accounts.list_api_keys(membership(socket)))
    |> assign(:account_api_keys, account_keys)
  end

  defp membership(socket), do: socket.assigns.current_scope.account_user

  defp keys_path(account), do: ~p"/dashboard/accounts/#{account.slug}/api-keys"

  @impl true
  def handle_event("save", _params, socket)
      when socket.assigns.current_scope.impersonator != nil do
    {:noreply,
     socket
     |> put_flash(:error, GoodBaseWeb.UserAuth.unavailable_while_impersonating())
     |> push_patch(to: socket.assigns.keys_path)}
  end

  def handle_event("save", %{"api_key" => %{} = params}, socket) do
    expires_in = params["expires_in"] || ""
    scopes = checked_scopes(params["scopes"])

    with {:ok, days} <- Map.fetch(@expiry_days, expires_in),
         attrs = %{name: params["name"], scopes: scopes, expires_at: expires_at(days)},
         {:ok, {_api_key, token}} <- Accounts.create_api_key(membership(socket), attrs) do
      {:noreply, socket |> assign(:new_token, token) |> push_patch(to: socket.assigns.keys_path)}
    else
      {:error, %Ecto.Changeset{} = changeset} ->
        {:noreply,
         assign(socket, form: to_form(changeset), expires_in: expires_in, scopes: scopes)}

      # An expiry the form does not offer.
      :error ->
        {:noreply, socket}
    end
  end

  def handle_event("dismiss_token", _params, socket) do
    {:noreply, assign(socket, :new_token, nil)}
  end

  def handle_event("ask_revoke", %{"id" => id}, socket) when is_binary(id) do
    keys = socket.assigns.api_keys ++ (socket.assigns.account_api_keys || [])
    {:noreply, assign(socket, :revoke_key, Enum.find(keys, &(&1.id == id)))}
  end

  def handle_event("cancel_revoke", _params, socket) do
    {:noreply, assign(socket, :revoke_key, nil)}
  end

  def handle_event("revoke", %{"id" => id}, socket) do
    socket = assign(socket, :revoke_key, nil)

    with {:ok, api_key} <- fetch_revocable(socket, id),
         {:ok, _api_key} <-
           Accounts.revoke_api_key(api_key, socket.assigns.current_scope) do
      {:noreply, socket |> load_keys() |> put_flash(:info, "API key revoked.")}
    else
      _ -> {:noreply, put_flash(socket, :error, "API key not found.")}
    end
  end

  # Forged or malformed events end here.
  def handle_event(_event, _params, socket), do: {:noreply, socket}

  # The member's own key, or, re-checking `api_keys:manage` against the
  # database first, any key in the account.
  defp fetch_revocable(socket, id) do
    case Accounts.get_api_key(membership(socket), id) do
      {:ok, api_key} ->
        {:ok, api_key}

      {:error, :not_found} ->
        with {:ok, _resolved} <-
               Authorization.authorize(socket.assigns.current_scope, "api_keys:manage") do
          Accounts.get_account_api_key(socket.assigns.current_account, id)
        end
    end
  end

  # The checked boxes, in a fixed order. The form sends a blank value too, so
  # that unchecking both still sends the field.
  defp checked_scopes(scopes) when is_list(scopes),
    do:
      Enum.filter(ApiKey.scopes(), &(&1 in scopes)) ++
        Enum.reject(scopes, &(&1 in ["" | ApiKey.scopes()]))

  defp checked_scopes(_scopes), do: []

  # "API read and write, MCP read"
  defp access_label(scopes) do
    scopes
    |> Enum.map(&String.split(&1, ":", parts: 2))
    |> Enum.group_by(&hd/1, &List.last/1)
    |> Enum.sort_by(fn {channel, _kinds} -> channel end)
    |> Enum.map_join(", ", fn {channel, kinds} ->
      String.upcase(channel) <> " " <> (kinds |> Enum.sort() |> Enum.join(" and "))
    end)
  end

  defp expires_at(nil), do: nil
  defp expires_at(days), do: DateTime.add(DateTime.utc_now(:second), days, :day)

  defp status(%ApiKey{status: :revoked}), do: :revoked

  defp status(%ApiKey{expires_at: %DateTime{} = expires_at}) do
    if DateTime.compare(expires_at, DateTime.utc_now()) == :gt, do: :active, else: :expired
  end

  defp status(%ApiKey{}), do: :active

  defp format_time(nil), do: "Never"
  defp format_time(%DateTime{} = at), do: Calendar.strftime(at, "%Y-%m-%d %H:%M UTC")

  @impl true
  def render(assigns) do
    assigns = assign(assigns, expiry_options: @expiry_options, scope_options: @scope_options)

    ~H"""
    <div id="api-keys-page" class="space-y-6">
      <.header icon="hero-key">
        API keys
        <:subtitle>
          Your keys for calling the API as yourself in this account.
          <.text_link id="api-docs-link" href={~p"/api/v1/docs"}>API reference</.text_link>
        </:subtitle>
        <:actions>
          <.button
            :if={!Scope.impersonating?(@current_scope)}
            id="new-api-key"
            patch={"#{@keys_path}/new"}
            variant="primary"
            size="sm"
            icon="hero-plus-mini"
          >
            New key
          </.button>
        </:actions>
      </.header>

      <.table
        id="api-keys"
        rows={@api_keys}
        row_id={&"api-keys-#{&1.id}"}
        empty={@api_keys == []}
      >
        <:empty_state>
          <.empty_state id="api-keys-empty" icon="hero-key" title="No API keys yet">
            Create a key to call the API from scripts and services as yourself.
            <:actions :if={!Scope.impersonating?(@current_scope)}>
              <.button patch={"#{@keys_path}/new"} variant="primary" size="sm">New key</.button>
            </:actions>
          </.empty_state>
        </:empty_state>
        <:col :let={key} label="Name"><span class="font-medium">{key.name}</span></:col>
        <:col :let={key} label="Access">{access_label(key.scopes)}</:col>
        <:col :let={key} label="Key">
          <.tag>{key.token_prefix}…</.tag>
        </:col>
        <:col :let={key} label="Status">
          <.status_badge id={"api-key-status-#{key.id}"} kind={status_kind(status(key))}>
            {status_label(status(key))}
          </.status_badge>
        </:col>
        <:col :let={key} label="Last used">
          <span class="font-mono text-xs">{format_time(key.last_used_at)}</span>
        </:col>
        <:col :let={key} label="Expires">
          <span class="font-mono text-xs">{format_time(key.expires_at)}</span>
        </:col>
        <:action :let={key}>
          <.button
            :if={status(key) == :active}
            id={"revoke-#{key.id}"}
            type="button"
            variant="ghost"
            size="sm"
            icon="hero-no-symbol-mini"
            phx-click="ask_revoke"
            phx-value-id={key.id}
            aria-label={"Revoke #{key.name}"}
          >
            Revoke
          </.button>
        </:action>
      </.table>

      <section :if={@account_api_keys} id="account-api-keys-section" class="space-y-3 pt-4">
        <.header>
          Every key in this account
          <:subtitle>
            Keys made by any member. Revoking one stops it at once; its member is not asked.
          </:subtitle>
        </.header>
        <.table
          id="account-api-keys"
          rows={@account_api_keys}
          row_id={&"account-api-keys-#{&1.id}"}
          empty={@account_api_keys == []}
        >
          <:empty_state>
            <.empty_state id="account-api-keys-empty" icon="hero-key" title="No keys yet">
              No member has an API key in this account.
            </.empty_state>
          </:empty_state>
          <:col :let={key} label="Member">{key.account_user.user.email}</:col>
          <:col :let={key} label="Name"><span class="font-medium">{key.name}</span></:col>
          <:col :let={key} label="Access">{access_label(key.scopes)}</:col>
          <:col :let={key} label="Key">
            <.tag>{key.token_prefix}…</.tag>
          </:col>
          <:col :let={key} label="Status">
            <.status_badge id={"account-api-key-status-#{key.id}"} kind={status_kind(status(key))}>
              {status_label(status(key))}
            </.status_badge>
          </:col>
          <:col :let={key} label="Last used">
            <span class="font-mono text-xs">{format_time(key.last_used_at)}</span>
          </:col>
          <:action :let={key}>
            <.button
              :if={status(key) == :active}
              id={"revoke-any-#{key.id}"}
              type="button"
              variant="ghost"
              size="sm"
              icon="hero-no-symbol-mini"
              phx-click="ask_revoke"
              phx-value-id={key.id}
              aria-label={"Revoke #{key.name}"}
            >
              Revoke
            </.button>
          </:action>
        </.table>
      </section>
    </div>

    <.confirm_dialog
      :if={@revoke_key}
      id="revoke-key"
      title="Revoke API key"
      confirm_label="Revoke key"
      on_confirm={JS.push("revoke", value: %{id: @revoke_key.id})}
      on_cancel="cancel_revoke"
    >
      Anything using <strong>{@revoke_key.name}</strong> stops working at once. This cannot be undone.
    </.confirm_dialog>

    <.editor_dialog
      :if={@live_action == :new}
      id="api-key-modal"
      title="New API key"
      on_cancel={JS.patch(@keys_path)}
    >
      <.form for={@form} id="api-key-form" phx-submit="save">
        <.input field={@form[:name]} type="text" label="Name" placeholder="Deploy script" required />
        <.choice_group
          id="api-key-scopes"
          legend="Access"
          name="api_key[scopes][]"
          options={
            for {value, label, hint} <- @scope_options,
                do: %{
                  id: "api_key_scopes_#{String.replace(value, ":", "_")}",
                  value: value,
                  label: label,
                  description: hint
                }
          }
          selected={@scopes}
          allow_empty
          hint="API scopes are for /api/v1, MCP scopes for this account's MCP endpoint. The key also needs the permissions an endpoint or tool asks for, which come from your roles."
          errors={Enum.map(@form[:scopes].errors, &("Access " <> translate_error(&1)))}
        />
        <.input
          type="select"
          id="api_key_expires_in"
          name="api_key[expires_in]"
          label="Expires"
          options={@expiry_options}
          value={@expires_in}
        />
        <.dialog_actions>
          <.button patch={@keys_path} variant="ghost">Cancel</.button>
          <.button variant="primary" phx-disable-with="Creating...">Create key</.button>
        </.dialog_actions>
      </.form>
    </.editor_dialog>

    <.editor_dialog
      :if={@new_token}
      id="api-key-token-modal"
      title="Your new API key"
      on_cancel="dismiss_token"
    >
      <.notice kind="warning" class="mb-4">Copy it now. It is not shown again.</.notice>
      <div class="flex items-start gap-2">
        <div class="min-w-0 flex-1">
          <.input
            id="api-key-token"
            name="api_key_token"
            value={@new_token}
            readonly
            aria-label="API key"
            class="ui-input font-mono"
          />
        </div>
        <.copy_button
          id="copy-api-key-token"
          value={@new_token}
          label="Copy the key"
          class="mt-2"
        />
      </div>
      <.dialog_actions>
        <.button id="dismiss-api-key-token" variant="primary" phx-click="dismiss_token">
          Done
        </.button>
      </.dialog_actions>
    </.editor_dialog>
    """
  end

  defp status_kind(:active), do: "primary"
  defp status_kind(:revoked), do: "error"
  defp status_kind(:expired), do: "neutral"

  defp status_label(status), do: status |> Atom.to_string() |> String.capitalize()
end
