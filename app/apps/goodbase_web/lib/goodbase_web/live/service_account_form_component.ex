defmodule GoodBaseWeb.ServiceAccountFormComponent do
  @moduledoc """
  The dialog bodies of the Service accounts page that create, edit, suspend,
  resume and revoke a service account.

  Function components only; the page owns the state and handles the events.
  Each form of an existing service account submits the `lock_version` it
  opened with, so a save over somebody else's change is refused.
  """
  use GoodBaseWeb, :html

  alias Phoenix.LiveView.Rendered

  @doc """
  Renders the name and purpose form. With `editing` it also asks for the
  reason of the change. `conflict` is the service account as stored now, after
  a save was refused as stale. Sends `change_service` and `save_service`.
  """
  @spec service_form(map()) :: Rendered.t()
  attr :form, :map, required: true
  attr :editing, :boolean, required: true
  attr :conflict, :map, default: nil
  attr :error, :string, default: nil
  attr :patch, :string, required: true

  def service_form(assigns) do
    ~H"""
    <.form
      for={@form}
      id="service-account-form"
      phx-change="change_service"
      phx-submit="save_service"
    >
      <.form_error message={@error} />
      <.conflict_notice :if={@conflict}>
        It is now named <strong>{@conflict.name}</strong>, with the purpose “{@conflict.purpose}”.
      </.conflict_notice>
      <.input field={@form[:name]} type="text" label="Name" required />
      <.input
        field={@form[:purpose]}
        type="textarea"
        label="Purpose"
        hint="What it does and who looks after it."
        required
      />
      <.change_fields :if={@editing} form={@form} />
      <.dialog_actions>
        <.button patch={@patch} variant="ghost">Cancel</.button>
        <.button variant="primary" phx-disable-with="Saving...">
          {if @editing, do: "Save changes", else: "Create service account"}
        </.button>
      </.dialog_actions>
    </.form>
    """
  end

  @doc """
  Renders the form that suspends, resumes or revokes `service`. Sends
  `change_lifecycle` and `save_lifecycle`; cancelling sends `cancel`.
  """
  @spec lifecycle_form(map()) :: Rendered.t()
  attr :form, :map, required: true
  attr :action, :string, required: true, values: ~w(suspend resume revoke)
  attr :service, :map, required: true
  attr :error, :string, default: nil

  def lifecycle_form(assigns) do
    ~H"""
    <.form
      for={@form}
      id="service-account-lifecycle-form"
      phx-change="change_lifecycle"
      phx-submit="save_lifecycle"
    >
      <.form_error message={@error} />
      <p class="mb-4 text-sm">
        <strong>{@service.name}</strong>: {consequence(@action)}
      </p>
      <.change_fields form={@form} />
      <.dialog_actions>
        <.button type="button" variant="ghost" phx-click="cancel">Cancel</.button>
        <.button
          id="service-account-lifecycle-confirm"
          variant={if @action == "resume", do: "primary", else: "danger"}
          phx-disable-with="Saving..."
        >
          {lifecycle_label(@action)}
        </.button>
      </.dialog_actions>
    </.form>
    """
  end

  @doc "The button label of a lifecycle action."
  @spec lifecycle_label(String.t()) :: String.t()
  def lifecycle_label("suspend"), do: "Suspend"
  def lifecycle_label("resume"), do: "Resume"
  def lifecycle_label("revoke"), do: "Revoke"

  defp consequence("suspend"),
    do:
      "its credentials and background work stop at once, and access tokens already issued " <>
        "end. Resuming it makes the credentials work again."

  defp consequence("resume"),
    do:
      "its unrevoked credentials work again, with the permissions it has now. OAuth clients " <>
        "need to request new access tokens."

  defp consequence("revoke"),
    do: "every credential stops for good and its permissions are removed. This cannot be undone."

  @doc "Renders the reason field and the hidden version every change submits."
  @spec change_fields(map()) :: Rendered.t()
  attr :form, :map, required: true

  def change_fields(assigns) do
    ~H"""
    <input
      type="hidden"
      id={@form[:lock_version].id}
      name={@form[:lock_version].name}
      value={@form[:lock_version].value}
    />
    <.input
      field={@form[:reason]}
      type="text"
      label="Reason"
      hint="Kept in the service account's history."
      required
    />
    """
  end

  @doc "Renders that a save was refused as stale, with what is stored now."
  @spec conflict_notice(map()) :: Rendered.t()
  slot :inner_block, required: true

  def conflict_notice(assigns) do
    ~H"""
    <.notice id="service-account-conflict" kind="warning" class="mb-4" role="alert">
      <:title>Not saved: it changed since you opened the form</:title>
      {render_slot(@inner_block)} Save again to replace that with what you entered below.
    </.notice>
    """
  end

  @doc "Renders why a form was refused, when that is not about one field."
  @spec form_error(map()) :: Rendered.t()
  attr :message, :string, required: true

  def form_error(assigns) do
    ~H"""
    <.notice :if={@message} id="service-account-form-error" kind="error" class="mb-4" role="alert">
      {@message}
    </.notice>
    """
  end
end
