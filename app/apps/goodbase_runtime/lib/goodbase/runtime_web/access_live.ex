defmodule GoodBase.RuntimeWeb.AccessLive do
  @moduledoc """
  Where a superadmin lets an agent or the CLI read one account's Runtime data
  for an hour (`/admin/runtime`). It lists every superadmin login that can be
  approved, so nobody has to look up a login's ID.
  """
  use GoodBaseWeb, :live_view

  alias GoodBase.Runtime.Production.Access.Approvals
  alias GoodBase.Runtime.Production.Reads
  alias GoodBaseWeb.Format

  @refresh_ms 30_000

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket), do: Process.send_after(self(), :refresh, @refresh_ms)

    {:ok,
     socket
     |> assign(page_title: "Runtime access", approving: nil, revoking: nil)
     |> reset_form()
     |> load()}
  end

  defp reset_form(socket), do: assign(socket, slug: "", accounts: [], error: nil)

  defp load(socket) do
    assign(socket,
      logins: Approvals.logins(socket.assigns.current_scope),
      off?: is_nil(Process.whereis(Reads))
    )
  end

  # An approval ends by itself, so the list is read again.
  @impl true
  def handle_info(:refresh, socket) do
    Process.send_after(self(), :refresh, @refresh_ms)
    {:noreply, load(socket)}
  end

  @impl true
  def handle_event("ask_approve", %{"id" => id}, socket) do
    socket = load(socket)
    {:noreply, socket |> assign(:approving, find(socket, id)) |> reset_form()}
  end

  def handle_event("change", %{"account" => slug}, socket) when is_binary(slug) do
    case Approvals.accounts(socket.assigns.current_scope, slug) do
      {:ok, accounts} -> {:noreply, assign(socket, slug: slug, accounts: accounts, error: nil)}
      {:error, reason} -> {:noreply, assign(socket, slug: slug, error: explain(reason))}
    end
  end

  def handle_event(
        "approve",
        %{"account" => slug},
        %{assigns: %{approving: %{} = login}} = socket
      )
      when is_binary(slug) do
    scope = socket.assigns.current_scope

    with {:ok, account} <- Approvals.account(scope, String.trim(slug)),
         {:ok, approval} <- Approvals.approve(scope, login.grant_id, account.id) do
      {:noreply,
       socket
       |> assign(:approving, nil)
       |> load()
       |> put_flash(
         :info,
         "Approved for #{account.name} until #{Format.timestamp(approval.expires_at)}."
       )}
    else
      {:error, reason} -> {:noreply, assign(socket, slug: slug, error: explain(reason))}
    end
  end

  def handle_event("ask_revoke", %{"id" => id, "account" => account_id}, socket) do
    approval =
      with %{approvals: approvals} = login <- find(socket, id),
           %{} = approval <- Enum.find(approvals, &(&1.account_id == account_id)) do
        Map.put(approval, :email, login.email)
      end

    {:noreply, assign(socket, :revoking, approval)}
  end

  def handle_event("revoke", _params, %{assigns: %{revoking: %{} = approval}} = socket) do
    result =
      Approvals.revoke(socket.assigns.current_scope, approval.grant_id, approval.account_id)

    socket = socket |> assign(:revoking, nil) |> load()

    case result do
      {:ok, _} ->
        {:noreply, put_flash(socket, :info, "Access to #{approval.account} ended.")}

      {:error, :not_found} ->
        {:noreply, put_flash(socket, :info, "Access to #{approval.account} had already ended.")}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, explain(reason))}
    end
  end

  def handle_event("cancel", _params, socket),
    do: {:noreply, assign(socket, approving: nil, revoking: nil)}

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  defp find(%{assigns: %{logins: {:ok, logins}}}, id), do: Enum.find(logins, &(&1.grant_id == id))
  defp find(_socket, _id), do: nil

  defp explain(:disabled), do: "Runtime is off, so there is nothing to approve."
  defp explain(:forbidden), do: "You need superadmin access."
  defp explain(:not_recorded), do: "Runtime doesn't record an active account with this slug."

  defp explain(:not_superadmin_login),
    do: "This login ended, or its owner is no longer a superadmin."

  defp explain(:audit_unavailable), do: "The change couldn't be logged, so nothing changed."
  defp explain(_), do: "The database didn't answer. Try again."

  @impl true
  def render(assigns) do
    assigns =
      assign(assigns, :rows, with({:ok, rows} <- assigns.logins, do: rows, else: (_ -> [])))

    ~H"""
    <Layouts.admin
      flash={@flash}
      current_scope={@current_scope}
      title="Runtime access"
      active={:runtime}
    >
      <p class="max-w-3xl text-sm text-muted">
        Let an agent or the CLI read one account's Runtime data for an hour. Only a superadmin's read-only login can be approved, including your own. You don't need this to open examples on a unit's page.
      </p>

      <.notice :if={@off?} id="runtime-off">
        <:title>Runtime is off</:title>
        This server isn't recording, so an approved login has nothing to read.
      </.notice>

      <.notice :if={match?({:error, _}, @logins)} id="runtime-logins-error" kind="error">
        {explain(elem(@logins, 1))}
      </.notice>

      <.table
        :if={match?({:ok, _}, @logins)}
        id="runtime-logins"
        rows={@rows}
        row_id={&"login-#{&1.grant_id}"}
        empty={@rows == []}
      >
        <:empty_state>
          <.empty_state id="runtime-logins-empty" icon="hero-key" title="No logins to approve">
            Sign in as a superadmin with <.tag>goodbase login --scopes api:read</.tag>, then refresh this page.
          </.empty_state>
        </:empty_state>
        <:col :let={login} label="Superadmin"><span class="font-medium">{login.email}</span></:col>
        <:col :let={login} label="App">{login.client}</:col>
        <:col :let={login} label="Signed in">
          <span class="font-mono text-xs">{Format.timestamp(login.signed_in_at)}</span>
        </:col>
        <:col :let={login} label="Can read">
          <span :if={login.approvals == []} class="text-muted">Nothing</span>
          <ul :if={login.approvals != []} class="space-y-2">
            <li
              :for={approval <- login.approvals}
              id={"approval-#{login.grant_id}-#{approval.account_id}"}
              class="flex flex-wrap items-center gap-x-3 gap-y-1"
            >
              <span>
                <span class="font-medium">{approval.account}</span>
                <span class="block font-mono text-xs text-muted">
                  until {Format.timestamp(approval.expires_at)}
                </span>
                <span :if={approval.approved_by} class="block text-xs text-muted">
                  Approved by {approval.approved_by}
                </span>
              </span>
              <.button
                id={"revoke-#{login.grant_id}-#{approval.account_id}"}
                type="button"
                size="sm"
                variant="ghost"
                phx-click="ask_revoke"
                phx-value-id={login.grant_id}
                phx-value-account={approval.account_id}
                aria-label={"Revoke #{login.email}'s access to #{approval.account}"}
              >
                Revoke
              </.button>
            </li>
          </ul>
        </:col>
        <:action :let={login}>
          <.button
            id={"approve-#{login.grant_id}"}
            type="button"
            size="sm"
            variant="outline"
            phx-click="ask_approve"
            phx-value-id={login.grant_id}
            aria-label={"Approve #{login.email}'s login from #{Format.timestamp(login.signed_in_at)}"}
          >
            Approve
          </.button>
        </:action>
      </.table>
    </Layouts.admin>

    <.editor_dialog :if={@approving} id="approve-login" title="Approve login" on_cancel="cancel">
      <form id="approve-login-form" phx-change="change" phx-submit="approve">
        <p class="mb-4 text-sm">
          <strong>{@approving.email}</strong>'s login from {Format.timestamp(@approving.signed_in_at)} can read this account's Runtime data for one hour. It gets no other access to the account.
        </p>
        <.input
          id="approve-login-account"
          name="account"
          value={@slug}
          label="Account"
          list="approve-login-accounts"
          autocomplete="off"
          placeholder="Account slug"
          phx-debounce="200"
          errors={List.wrap(@error)}
          required
        />
        <datalist id="approve-login-accounts">
          <option :for={account <- @accounts} value={account.slug}>{account.name}</option>
        </datalist>
        <.dialog_actions>
          <.button type="button" variant="ghost" phx-click="cancel">Cancel</.button>
          <.button id="approve-login-submit" variant="primary" phx-disable-with="Approving...">
            Approve for one hour
          </.button>
        </.dialog_actions>
      </form>
    </.editor_dialog>

    <.confirm_dialog
      :if={@revoking}
      id="revoke-login"
      title="Revoke access"
      confirm_label="Revoke access"
      on_confirm="revoke"
      on_cancel="cancel"
    >
      <strong>{@revoking.email}</strong>'s login stops reading <strong>{@revoking.account}</strong>
      at once. You can approve it again.
    </.confirm_dialog>
    """
  end
end
