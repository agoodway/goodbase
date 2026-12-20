defmodule GoodBaseWeb.Admin.FeatureFlagsLive.Show do
  @moduledoc """
  One feature flag, its global switch, editable description, percentage rollout
  controls, targeting rules (accounts, users, and groups), and an evaluation
  simulator for testing any account and/or user scope.

  An unknown or malformed id answers 404.
  """
  use GoodBaseWeb, :live_view

  alias GoodBase.Accounts
  alias GoodBase.Accounts.{Account, Scope, User}
  alias GoodBase.Authorization
  alias GoodBase.FeatureFlags
  alias GoodBase.FeatureFlags.{Catalog, Definition, GroupCatalog, Rollout}

  @unauthorized_message "You are not authorized to change feature flags."
  @rollout_presets ~w(1 5 10 25 50 75)
  @group_override_options [
    {:inherit, "inherit", "Inherit"},
    {:allow, "allow", "Force on"},
    {:deny, "deny", "Force off"}
  ]

  @impl true
  def mount(%{"id" => id}, _session, socket) do
    case FeatureFlags.get_flag(id) do
      {:ok, flag} ->
        {:ok,
         socket
         |> assign(
           page_title: flag.name,
           flag: flag,
           definition: fetch_catalog_definition(flag.name),
           active_tab: "accounts",
           edit_description_form: nil,
           confirm_clear_overrides?: false,
           evaluation: nil
         )
         |> assign_rollout_form_from_flag(flag)
         |> assign_form("", default_override_mode(flag))
         |> assign_user_form("", default_override_mode(flag))
         |> assign_evaluate_form("", "")
         |> load_overrides()
         |> load_user_overrides()
         |> load_group_rows()}

      {:error, :not_found} ->
        raise GoodBaseWeb.NotFoundError
    end
  end

  defp fetch_catalog_definition(name) do
    case Catalog.fetch(name) do
      {:ok, definition} -> definition
      :error -> nil
    end
  end

  defp load_overrides(socket),
    do: assign(socket, :overrides, FeatureFlags.list_flag_account_overrides(socket.assigns.flag))

  defp load_user_overrides(socket),
    do:
      assign(socket, :user_overrides, FeatureFlags.list_flag_user_overrides(socket.assigns.flag))

  defp load_group_rows(socket) do
    db_overrides = FeatureFlags.list_flag_group_overrides(socket.assigns.flag)
    overrides_by_key = Map.new(db_overrides, &{&1.group_key, &1.enabled})

    catalog_rows =
      Enum.map(GroupCatalog.list(), fn group ->
        state =
          case Map.fetch(overrides_by_key, group.key) do
            {:ok, true} -> :allow
            {:ok, false} -> :deny
            :error -> :inherit
          end

        %{
          key: group.key,
          label: group.label,
          description: group.description,
          state: state,
          orphaned?: false
        }
      end)

    orphaned_rows =
      for %{group: nil, group_key: key, enabled: enabled} <- db_overrides do
        %{
          key: key,
          label: key,
          description:
            "This group is no longer registered in code and has no effect on evaluation.",
          state: if(enabled, do: :allow, else: :deny),
          orphaned?: true
        }
      end

    assign(socket, :group_rows, catalog_rows ++ orphaned_rows)
  end

  defp assign_rollout_form_from_flag(socket, flag) do
    percentage =
      if is_integer(flag.rollout_basis_points) do
        flag.rollout_basis_points |> Rollout.format_percentage() |> String.trim_trailing("%")
      else
        ""
      end

    assign_rollout_form(socket, Atom.to_string(flag.rollout_type), percentage)
  end

  defp assign_rollout_form(socket, rollout_type, percentage, errors \\ []) do
    assign(
      socket,
      :rollout_form,
      to_form(%{"rollout_type" => rollout_type, "percentage" => percentage},
        as: :rollout,
        errors: errors
      )
    )
  end

  defp assign_form(socket, slug, enabled, errors \\ []) do
    assign(
      socket,
      :form,
      to_form(%{"slug" => slug, "enabled" => enabled}, as: :account, errors: errors)
    )
  end

  defp assign_user_form(socket, email, enabled, errors \\ []) do
    assign(
      socket,
      :user_form,
      to_form(%{"email" => email, "enabled" => enabled}, as: :user, errors: errors)
    )
  end

  defp assign_evaluate_form(socket, slug, email, errors \\ []) do
    assign(
      socket,
      :evaluate_form,
      to_form(%{"slug" => slug, "email" => email}, as: :evaluate, errors: errors)
    )
  end

  defp default_override_mode(%{enabled: true}), do: "false"
  defp default_override_mode(%{enabled: false}), do: "true"

  defp normalize_override_mode("true", _flag), do: "true"
  defp normalize_override_mode("false", _flag), do: "false"
  defp normalize_override_mode(_other, flag), do: default_override_mode(flag)

  defp parse_rollout_type("none"), do: {:ok, :none}
  defp parse_rollout_type("accounts"), do: {:ok, :accounts}
  defp parse_rollout_type("users"), do: {:ok, :users}
  defp parse_rollout_type("time"), do: {:ok, :time}
  defp parse_rollout_type(_other), do: :error

  defp normalize_rollout_type_param(value, fallback_form) do
    case parse_rollout_type(to_string(value)) do
      {:ok, type} -> Atom.to_string(type)
      :error -> fallback_form[:rollout_type].value || "none"
    end
  end

  defp find_account_by_slug(""), do: nil

  defp find_account_by_slug(slug) do
    if String.contains?(slug, <<0>>) do
      nil
    else
      Accounts.get_account_by_slug(slug)
    end
  end

  defp find_user_by_email(""), do: nil

  defp find_user_by_email(email) do
    if String.contains?(email, <<0>>) do
      nil
    else
      Accounts.get_user_by_email(email)
    end
  end

  defp build_evaluation_scope(nil, nil), do: nil
  defp build_evaluation_scope(%Account{} = account, nil), do: %Scope{account: account}
  defp build_evaluation_scope(nil, %User{} = user), do: Scope.for_user(user)

  defp build_evaluation_scope(%Account{} = account, %User{} = user) do
    case Authorization.load_scope(Scope.for_user(user), account) do
      {:ok, scope} -> scope
      {:error, :unauthorized} -> %Scope{user: user, account: account}
    end
  end

  defp refresh_evaluation(%{assigns: %{evaluation: %{scope: scope} = eval, flag: flag}} = socket) do
    assign(socket, :evaluation, %{
      eval
      | result: FeatureFlags.evaluate(flag.name, scope)
    })
  end

  defp refresh_evaluation(socket), do: socket

  @impl true
  def handle_event("select_tab", %{"tab" => tab}, socket)
      when tab in ["accounts", "users", "groups"] do
    {:noreply, assign(socket, :active_tab, tab)}
  end

  def handle_event("set_enabled", %{"enabled" => enabled}, socket)
      when enabled in ["true", "false"] do
    enabled? = enabled == "true"

    case FeatureFlags.set_enabled(socket.assigns.current_scope, socket.assigns.flag, enabled?) do
      {:ok, updated} ->
        mode = default_override_mode(updated)

        {:noreply,
         socket
         |> assign(:flag, updated)
         |> assign_form("", mode)
         |> assign_user_form("", mode)
         |> refresh_evaluation()
         |> put_flash(
           :info,
           "#{updated.name} is now #{if(updated.enabled, do: "on", else: "off")} globally."
         )}

      {:error, :unauthorized} ->
        {:noreply, put_flash(socket, :error, @unauthorized_message)}

      {:error, %Ecto.Changeset{}} ->
        {:noreply, flag_gone(socket)}
    end
  end

  def handle_event("change_rollout", %{"rollout" => %{} = params}, socket) do
    rollout_type =
      normalize_rollout_type_param(params["rollout_type"], socket.assigns.rollout_form)

    percentage = params |> Map.get("percentage", "") |> to_string()
    {:noreply, assign_rollout_form(socket, rollout_type, percentage)}
  end

  def handle_event("select_rollout_preset", %{"percentage" => pct}, socket)
      when pct in @rollout_presets do
    current_type = socket.assigns.rollout_form[:rollout_type].value || "none"
    {:noreply, assign_rollout_form(socket, current_type, pct)}
  end

  def handle_event("save_rollout", %{"rollout" => %{} = params}, socket) do
    rollout_type_str = params |> Map.get("rollout_type", "none") |> to_string()
    percentage_str = params |> Map.get("percentage", "") |> to_string()

    case parse_rollout_type(rollout_type_str) do
      {:ok, :none} ->
        save_clear_rollout(socket)

      {:ok, type} ->
        save_percentage_rollout(socket, type, rollout_type_str, percentage_str)

      :error ->
        {:noreply,
         assign_rollout_form(socket, rollout_type_str, percentage_str,
           rollout_type: {"invalid rollout mode", []}
         )}
    end
  end

  def handle_event("open_edit_description", _params, socket) do
    form = socket.assigns.flag |> FeatureFlags.change_flag_update() |> to_form()
    {:noreply, assign(socket, :edit_description_form, form)}
  end

  def handle_event("cancel_edit_description", _params, socket) do
    {:noreply, assign(socket, :edit_description_form, nil)}
  end

  def handle_event("validate_description", %{"flag" => %{} = params}, socket) do
    form =
      socket.assigns.flag
      |> FeatureFlags.change_flag_update(params)
      |> Map.put(:action, :validate)
      |> to_form()

    {:noreply, assign(socket, :edit_description_form, form)}
  end

  def handle_event("save_description", %{"flag" => %{} = params}, socket) do
    case FeatureFlags.update_flag(socket.assigns.current_scope, socket.assigns.flag, params) do
      {:ok, updated} ->
        {:noreply,
         socket
         |> assign(flag: updated, edit_description_form: nil)
         |> put_flash(:info, "Description updated.")}

      {:error, :unauthorized} ->
        {:noreply, put_flash(socket, :error, @unauthorized_message)}

      {:error, %Ecto.Changeset{} = changeset} ->
        if Keyword.has_key?(changeset.errors, :id) do
          {:noreply, flag_gone(socket)}
        else
          {:noreply, assign(socket, :edit_description_form, to_form(changeset))}
        end
    end
  end

  def handle_event("add", %{"account" => %{"slug" => slug} = params}, socket)
      when is_binary(slug) do
    slug = String.trim(slug)
    enabled_param = normalize_override_mode(params["enabled"], socket.assigns.flag)
    enabled? = enabled_param == "true"

    with :ok <- FeatureFlags.authorize_superadmin(socket.assigns.current_scope),
         %Account{} = account <- find_account_by_slug(slug),
         {:ok, account} <-
           FeatureFlags.set_account_override(
             socket.assigns.current_scope,
             socket.assigns.flag,
             account,
             enabled?
           ) do
      {:noreply,
       socket
       |> assign(:active_tab, "accounts")
       |> assign_form("", default_override_mode(socket.assigns.flag))
       |> load_overrides()
       |> refresh_evaluation()
       |> put_flash(:info, override_flash(socket.assigns.flag.name, account.name, enabled?))}
    else
      nil ->
        {:noreply,
         socket
         |> assign(:active_tab, "accounts")
         |> assign_form(slug, enabled_param, slug: {"no account has this slug", []})}

      {:error, :unauthorized} ->
        {:noreply, put_flash(socket, :error, @unauthorized_message)}

      {:error, %Ecto.Changeset{}} ->
        {:noreply, flag_gone(socket)}
    end
  end

  def handle_event("flip_override", %{"id" => account_id, "enabled" => enabled}, socket)
      when is_binary(account_id) and enabled in ["true", "false"] do
    enabled? = enabled == "true"

    with %{account: account} <-
           Enum.find(socket.assigns.overrides, &(&1.account.id == account_id)),
         {:ok, _account} <-
           FeatureFlags.set_account_override(
             socket.assigns.current_scope,
             socket.assigns.flag,
             account,
             enabled?
           ) do
      {:noreply,
       socket
       |> assign(:active_tab, "accounts")
       |> load_overrides()
       |> refresh_evaluation()
       |> put_flash(:info, override_flash(socket.assigns.flag.name, account.name, enabled?))}
    else
      nil ->
        {:noreply, load_overrides(socket)}

      {:error, :unauthorized} ->
        {:noreply, put_flash(socket, :error, @unauthorized_message)}

      {:error, %Ecto.Changeset{}} ->
        {:noreply, flag_gone(socket)}
    end
  end

  def handle_event("remove", %{"id" => account_id}, socket) when is_binary(account_id) do
    case FeatureFlags.remove_account(
           socket.assigns.current_scope,
           socket.assigns.flag,
           account_id
         ) do
      :ok ->
        {:noreply,
         socket
         |> assign(:active_tab, "accounts")
         |> load_overrides()
         |> refresh_evaluation()}

      {:error, :unauthorized} ->
        {:noreply, put_flash(socket, :error, @unauthorized_message)}
    end
  end

  def handle_event("ask_clear_overrides", _params, socket) do
    {:noreply, assign(socket, :confirm_clear_overrides?, true)}
  end

  def handle_event("cancel_clear_overrides", _params, socket) do
    {:noreply, assign(socket, :confirm_clear_overrides?, false)}
  end

  def handle_event("clear_overrides", _params, socket) do
    socket = assign(socket, :confirm_clear_overrides?, false)

    case FeatureFlags.clear_account_overrides(socket.assigns.current_scope, socket.assigns.flag) do
      {:ok, count} ->
        noun = if count == 1, do: "override", else: "overrides"

        {:noreply,
         socket
         |> assign(:active_tab, "accounts")
         |> load_overrides()
         |> refresh_evaluation()
         |> put_flash(:info, "Cleared #{count} account #{noun}.")
         |> push_event("focus_targeting_action", %{id: "account_slug"})}

      {:error, :unauthorized} ->
        {:noreply, put_flash(socket, :error, @unauthorized_message)}
    end
  end

  def handle_event("add_user", %{"user" => %{"email" => email} = params}, socket)
      when is_binary(email) do
    email = String.trim(email)
    enabled_param = normalize_override_mode(params["enabled"], socket.assigns.flag)
    enabled? = enabled_param == "true"

    with :ok <- FeatureFlags.authorize_superadmin(socket.assigns.current_scope),
         %User{} = user <- find_user_by_email(email),
         {:ok, user} <-
           FeatureFlags.set_user_override(
             socket.assigns.current_scope,
             socket.assigns.flag,
             user,
             enabled?
           ) do
      {:noreply,
       socket
       |> assign(:active_tab, "users")
       |> assign_user_form("", default_override_mode(socket.assigns.flag))
       |> load_user_overrides()
       |> refresh_evaluation()
       |> put_flash(:info, override_flash(socket.assigns.flag.name, user.email, enabled?))}
    else
      nil ->
        {:noreply,
         socket
         |> assign(:active_tab, "users")
         |> assign_user_form(email, enabled_param, email: {"no user has this email", []})}

      {:error, :unauthorized} ->
        {:noreply, put_flash(socket, :error, @unauthorized_message)}

      {:error, %Ecto.Changeset{}} ->
        {:noreply, flag_gone(socket)}
    end
  end

  def handle_event("flip_user_override", %{"id" => user_id, "enabled" => enabled}, socket)
      when is_binary(user_id) and enabled in ["true", "false"] do
    enabled? = enabled == "true"

    with %{user: user} <-
           Enum.find(socket.assigns.user_overrides, &(&1.user.id == user_id)),
         {:ok, _user} <-
           FeatureFlags.set_user_override(
             socket.assigns.current_scope,
             socket.assigns.flag,
             user,
             enabled?
           ) do
      {:noreply,
       socket
       |> assign(:active_tab, "users")
       |> load_user_overrides()
       |> refresh_evaluation()
       |> put_flash(:info, override_flash(socket.assigns.flag.name, user.email, enabled?))}
    else
      nil ->
        {:noreply, load_user_overrides(socket)}

      {:error, :unauthorized} ->
        {:noreply, put_flash(socket, :error, @unauthorized_message)}

      {:error, %Ecto.Changeset{}} ->
        {:noreply, flag_gone(socket)}
    end
  end

  def handle_event("remove_user_override", %{"id" => user_id}, socket) when is_binary(user_id) do
    case FeatureFlags.remove_user_override(
           socket.assigns.current_scope,
           socket.assigns.flag,
           user_id
         ) do
      :ok ->
        {:noreply,
         socket
         |> assign(:active_tab, "users")
         |> load_user_overrides()
         |> refresh_evaluation()}

      {:error, :unauthorized} ->
        {:noreply, put_flash(socket, :error, @unauthorized_message)}
    end
  end

  def handle_event("set_group_override", %{"key" => key, "state" => "inherit"}, socket)
      when is_binary(key) do
    case FeatureFlags.remove_group_override(
           socket.assigns.current_scope,
           socket.assigns.flag,
           key
         ) do
      :ok ->
        {:noreply,
         socket
         |> assign(:active_tab, "groups")
         |> load_group_rows()
         |> refresh_evaluation()
         |> put_flash(:info, "#{socket.assigns.flag.name} reset to inherit for group #{key}.")}

      {:error, :unauthorized} ->
        {:noreply, put_flash(socket, :error, @unauthorized_message)}
    end
  end

  def handle_event("set_group_override", %{"key" => key, "state" => state}, socket)
      when is_binary(key) and state in ["allow", "deny"] do
    enabled? = state == "allow"

    case FeatureFlags.set_group_override(
           socket.assigns.current_scope,
           socket.assigns.flag,
           key,
           enabled?
         ) do
      {:ok, _link} ->
        {:noreply,
         socket
         |> assign(:active_tab, "groups")
         |> load_group_rows()
         |> refresh_evaluation()
         |> put_flash(:info, override_flash(socket.assigns.flag.name, "group #{key}", enabled?))}

      {:error, :unauthorized} ->
        {:noreply, put_flash(socket, :error, @unauthorized_message)}

      {:error, %Ecto.Changeset{} = changeset} ->
        if Keyword.has_key?(changeset.errors, :feature_flag_id) do
          {:noreply, flag_gone(socket)}
        else
          {:noreply,
           socket
           |> assign(:active_tab, "groups")
           |> load_group_rows()
           |> put_flash(:error, "Group #{key} is not registered.")}
        end
    end
  end

  def handle_event("remove_group_override", %{"key" => key}, socket) when is_binary(key) do
    case FeatureFlags.remove_group_override(
           socket.assigns.current_scope,
           socket.assigns.flag,
           key
         ) do
      :ok ->
        {:noreply,
         socket
         |> assign(:active_tab, "groups")
         |> load_group_rows()
         |> refresh_evaluation()
         |> put_flash(:info, "Cleared group rule for #{key}.")}

      {:error, :unauthorized} ->
        {:noreply, put_flash(socket, :error, @unauthorized_message)}
    end
  end

  def handle_event("evaluate", %{"evaluate" => %{} = params}, socket) do
    case FeatureFlags.authorize_superadmin(socket.assigns.current_scope) do
      :ok ->
        slug = params |> Map.get("slug", "") |> to_string() |> String.trim()
        email = params |> Map.get("email", "") |> to_string() |> String.trim()

        {account, slug_errors} = resolve_evaluation_account(slug)
        {user, email_errors} = resolve_evaluation_user(email)
        errors = slug_errors ++ email_errors

        if errors == [] do
          scope = build_evaluation_scope(account, user)
          result = FeatureFlags.evaluate(socket.assigns.flag.name, scope)

          {:noreply,
           socket
           |> assign_evaluate_form(slug, email)
           |> assign(:evaluation, %{account: account, user: user, scope: scope, result: result})}
        else
          {:noreply,
           socket
           |> assign_evaluate_form(slug, email, errors)
           |> assign(:evaluation, nil)}
        end

      {:error, :unauthorized} ->
        {:noreply, put_flash(socket, :error, @unauthorized_message)}
    end
  end

  # Forged or malformed events end here.
  def handle_event(_event, _params, socket), do: {:noreply, socket}

  defp save_clear_rollout(socket) do
    case FeatureFlags.clear_rollout(socket.assigns.current_scope, socket.assigns.flag) do
      {:ok, updated} ->
        {:noreply,
         socket
         |> assign(:flag, updated)
         |> assign_rollout_form_from_flag(updated)
         |> refresh_evaluation()
         |> put_flash(:info, "Rollout cleared.")}

      {:error, :unauthorized} ->
        {:noreply, put_flash(socket, :error, @unauthorized_message)}

      {:error, %Ecto.Changeset{}} ->
        {:noreply, flag_gone(socket)}
    end
  end

  defp save_percentage_rollout(socket, type, rollout_type_str, percentage_str) do
    with {:ok, bp} <- Rollout.parse_percentage(percentage_str),
         {:ok, updated} <-
           FeatureFlags.set_rollout(socket.assigns.current_scope, socket.assigns.flag, type, bp) do
      {:noreply,
       socket
       |> assign(:flag, updated)
       |> assign_rollout_form_from_flag(updated)
       |> refresh_evaluation()
       |> put_flash(:info, "Rollout set to #{Rollout.format_percentage(bp)} of #{type}.")}
    else
      {:error, :unauthorized} ->
        {:noreply, put_flash(socket, :error, @unauthorized_message)}

      {:error, msg} when is_binary(msg) ->
        {:noreply,
         assign_rollout_form(socket, rollout_type_str, percentage_str, percentage: {msg, []})}

      {:error, %Ecto.Changeset{} = changeset} ->
        if Keyword.has_key?(changeset.errors, :id) do
          {:noreply, flag_gone(socket)}
        else
          {:noreply,
           assign_rollout_form(socket, rollout_type_str, percentage_str,
             percentage: {"must be between 0.01 and 99.99", []}
           )}
        end
    end
  end

  defp resolve_evaluation_account(""), do: {nil, []}

  defp resolve_evaluation_account(slug) do
    case find_account_by_slug(slug) do
      %Account{} = account -> {account, []}
      nil -> {nil, [slug: {"no account has this slug", []}]}
    end
  end

  defp resolve_evaluation_user(""), do: {nil, []}

  defp resolve_evaluation_user(email) do
    case find_user_by_email(email) do
      %User{} = user -> {user, []}
      nil -> {nil, [email: {"no user has this email", []}]}
    end
  end

  defp flag_gone(socket) do
    socket
    |> put_flash(:error, "Flag not found.")
    |> push_navigate(to: ~p"/admin/feature-flags")
  end

  defp override_flash(flag_name, target_name, true),
    do: "#{flag_name} is forced on for #{target_name}."

  defp override_flash(flag_name, target_name, false),
    do: "#{flag_name} is forced off for #{target_name}."

  defp tab_label(name, 0), do: name
  defp tab_label(name, count), do: "#{name} (#{count})"

  defp rollout_badge_label(%{rollout_type: :none}), do: "None"

  defp rollout_badge_label(%{rollout_type: type, rollout_basis_points: bp})
       when is_integer(bp) do
    "#{Rollout.format_percentage(bp)} of #{type}"
  end

  defp rollout_badge_label(_flag), do: "None"

  defp evaluation_target_label(%{user: %User{email: email}, account: %Account{name: name}}),
    do: "#{email} in #{name}"

  defp evaluation_target_label(%{account: %Account{name: name}}), do: name
  defp evaluation_target_label(%{user: %User{email: email}}), do: email
  defp evaluation_target_label(_eval), do: "Global (no target)"

  defp evaluation_reason(:global), do: "Enabled globally"
  defp evaluation_reason(:default), do: "Off globally"
  defp evaluation_reason({:user_override, true}), do: "Forced on by user override"
  defp evaluation_reason({:user_override, false}), do: "Forced off by user override"
  defp evaluation_reason({:account_override, true}), do: "Forced on by account override"
  defp evaluation_reason({:account_override, false}), do: "Forced off by account override"
  defp evaluation_reason({:group, key, true}), do: "Forced on by group: #{key}"
  defp evaluation_reason({:group, key, false}), do: "Forced off by group: #{key}"

  defp evaluation_reason({:rollout, type, bp, score: score}) do
    "Included in #{Rollout.format_percentage(bp)} #{type} rollout (score #{Rollout.format_score(score)} < #{Rollout.format_percentage(bp)})"
  end

  defp evaluation_reason({:rollout_excluded, type, bp, score: score}) do
    "Excluded from #{Rollout.format_percentage(bp)} #{type} rollout (score #{Rollout.format_score(score)} >= #{Rollout.format_percentage(bp)})"
  end

  defp evaluation_reason({:rollout, :time, bp}),
    do: "Included in #{Rollout.format_percentage(bp)} time rollout"

  defp evaluation_reason({:rollout_excluded, :time, bp}),
    do: "Excluded from #{Rollout.format_percentage(bp)} time rollout"

  defp evaluation_reason(:missing), do: "Flag not found"

  defp past_sunset?(%Definition{sunset_on: %Date{} = sunset_on}) do
    Date.compare(sunset_on, Date.utc_today()) == :lt
  end

  defp past_sunset?(_definition), do: false

  defp format_source(source) when is_binary(source), do: source
  defp format_source(source) when is_atom(source), do: inspect(source)

  @impl true
  def render(assigns) do
    active_group_count = Enum.count(assigns.group_rows, &(&1.state != :inherit))
    assigns = assign(assigns, :active_group_count, active_group_count)

    ~H"""
    <Layouts.admin
      flash={@flash}
      current_scope={@current_scope}
      title="Feature flag"
      active={:feature_flags}
    >
      <:actions>
        <.button
          id="feature-flag-back"
          navigate={~p"/admin/feature-flags"}
          variant="ghost"
          size="sm"
          icon="hero-arrow-left-mini"
        >
          All flags
        </.button>
      </:actions>

      <div class="space-y-2">
        <div class="flex flex-wrap items-center justify-between gap-3">
          <div class="flex flex-wrap items-center gap-3">
            <span id="feature-flag-name" class="font-mono text-base font-medium">{@flag.name}</span>
            <.status_badge
              id="feature-flag-global-state"
              kind={if(@flag.enabled, do: "primary", else: "neutral")}
            >
              {if @flag.enabled, do: "On globally", else: "Off globally"}
            </.status_badge>
          </div>
          <div class="flex flex-wrap items-center gap-3">
            <.switch
              id="feature-flag-global-switch"
              checked={@flag.enabled}
              label={"#{@flag.name} global state"}
              phx-click="set_enabled"
              phx-value-enabled={to_string(not @flag.enabled)}
            />
            <.button
              id="edit-feature-flag-description-button"
              type="button"
              variant="ghost"
              size="sm"
              icon="hero-pencil-square-mini"
              phx-click="open_edit_description"
            >
              Edit description
            </.button>
          </div>
        </div>
        <p id="feature-flag-description" class="text-sm text-muted">
          {@flag.description || "No description."}
        </p>
      </div>

      <.catalog_meta :if={@definition} definition={@definition} />

      <.rollout_panel flag={@flag} rollout_form={@rollout_form} />

      <section
        id="feature-flag-targeting"
        phx-hook=".TargetingActionFocus"
        class="space-y-3"
      >
        <.tabs
          id="feature-flag-targeting-tabs"
          label="Targeting rules"
          selected={@active_tab}
        >
          <:tab id="accounts" label={tab_label("Accounts", length(@overrides))}>
            <.accounts_tab form={@form} overrides={@overrides} />
          </:tab>
          <:tab id="users" label={tab_label("Users", length(@user_overrides))}>
            <.users_tab user_form={@user_form} user_overrides={@user_overrides} />
          </:tab>
          <:tab id="groups" label={tab_label("Groups", @active_group_count)}>
            <.groups_tab group_rows={@group_rows} />
          </:tab>
        </.tabs>
      </section>
      <script :type={Phoenix.LiveView.ColocatedHook} name=".TargetingActionFocus">
        export default {
          mounted() {
            this.handleEvent("focus_targeting_action", ({ id }) => {
              requestAnimationFrame(() => document.getElementById(id)?.focus());
            });
          }
        };
      </script>

      <.evaluate_panel evaluate_form={@evaluate_form} evaluation={@evaluation} />

      <.editor_dialog
        :if={@edit_description_form}
        id="edit-feature-flag-description"
        title="Edit description"
        on_cancel="cancel_edit_description"
      >
        <.form
          for={@edit_description_form}
          id="edit-feature-flag-description-form"
          phx-change="validate_description"
          phx-submit="save_description"
        >
          <.input
            field={@edit_description_form[:description]}
            type="textarea"
            label="Description"
            rows="3"
            placeholder="What this flag switches"
          />
          <.dialog_actions>
            <.button type="button" variant="ghost" phx-click="cancel_edit_description">
              Cancel
            </.button>
            <.button
              id="save-feature-flag-description"
              variant="primary"
              phx-disable-with="Saving..."
            >
              Save description
            </.button>
          </.dialog_actions>
        </.form>
      </.editor_dialog>

      <.confirm_dialog
        :if={@confirm_clear_overrides?}
        id="clear-feature-flag-accounts"
        title="Clear all account overrides"
        confirm_label="Clear overrides"
        on_confirm="clear_overrides"
        on_cancel="cancel_clear_overrides"
      >
        Every account will inherit <strong>{@flag.name}</strong>'s remaining rules.
      </.confirm_dialog>
    </Layouts.admin>
    """
  end

  attr :definition, Definition, required: true

  defp catalog_meta(assigns) do
    assigns = assign(assigns, :past_sunset?, past_sunset?(assigns.definition))

    ~H"""
    <.notice :if={@past_sunset?} id="feature-flag-sunset-notice" kind="warning">
      This flag passed its sunset date ({Date.to_iso8601(@definition.sunset_on)}). Remove its code
      checks and delete the flag once it is no longer needed.
    </.notice>

    <.panel id="feature-flag-catalog-meta" title="Declared in code" icon="hero-code-bracket">
      <.list>
        <:item :if={@definition.source} title="Source">{format_source(@definition.source)}</:item>
        <:item :if={@definition.owner} title="Owner">{@definition.owner}</:item>
        <:item :if={@definition.sunset_on} title="Sunset">
          <span class="font-mono tabular-nums">{Date.to_iso8601(@definition.sunset_on)}</span>
        </:item>
      </.list>
    </.panel>
    """
  end

  attr :flag, :map, required: true
  attr :rollout_form, :any, required: true

  defp rollout_panel(assigns) do
    assigns =
      assign(assigns,
        presets: @rollout_presets,
        current_pct: to_string(assigns.rollout_form[:percentage].value || "")
      )

    ~H"""
    <.panel id="feature-flag-rollout" title="Percentage rollout" icon="hero-chart-bar">
      <:actions>
        <.status_badge
          id="feature-flag-rollout-badge"
          kind={if(@flag.rollout_type != :none and not @flag.enabled, do: "primary", else: "neutral")}
        >
          {rollout_badge_label(@flag)}
        </.status_badge>
      </:actions>

      <.notice
        :if={@flag.enabled and @flag.rollout_type != :none}
        id="feature-flag-rollout-paused-notice"
        kind="info"
        class="mb-4"
      >
        Rollout is paused while global state is On. Turn global state off for the {rollout_badge_label(
          @flag
        )} rollout to take effect.
      </.notice>

      <.form
        for={@rollout_form}
        id="feature-flag-rollout-form"
        phx-change="change_rollout"
        phx-submit="save_rollout"
        class="space-y-4"
      >
        <.choice_group
          id="feature-flag-rollout-type"
          type="radio"
          legend="Rollout mode"
          name="rollout[rollout_type]"
          selected={@rollout_form[:rollout_type].value}
          options={[
            %{
              id: "rollout-type-none",
              value: "none",
              label: "None",
              description: "Only explicit overrides, group rules, and global state apply."
            },
            %{
              id: "rollout-type-accounts",
              value: "accounts",
              label: "Percentage of accounts",
              description:
                "Deterministic sticky rollout per account; every member in an account sees the same state."
            },
            %{
              id: "rollout-type-users",
              value: "users",
              label: "Percentage of users",
              description: "Deterministic sticky rollout per individual user."
            },
            %{
              id: "rollout-type-time",
              value: "time",
              label: "Percentage of time",
              description:
                "Randomly enabled on the configured share of evaluations (useful for backend canaries)."
            }
          ]}
        />

        <div class="flex flex-col gap-3 sm:flex-row sm:items-start sm:justify-between">
          <div class="w-full sm:max-w-xs">
            <.input
              field={@rollout_form[:percentage]}
              type="text"
              inputmode="decimal"
              label="Percentage"
              placeholder="25"
              autocomplete="off"
              hint="0.01 to 99.99 (ignored when mode is None)"
            />
          </div>

          <div class="max-w-full space-y-1.5 overflow-x-auto sm:pt-6">
            <.button_group id="feature-flag-rollout-presets" label="Rollout percentage presets">
              <.button
                :for={pct <- @presets}
                id={"rollout-preset-#{pct}"}
                type="button"
                size="sm"
                variant={if(@current_pct == pct, do: "primary", else: "outline")}
                aria-pressed={to_string(@current_pct == pct)}
                phx-click="select_rollout_preset"
                phx-value-percentage={pct}
              >
                {"#{pct}%"}
              </.button>
            </.button_group>
          </div>
        </div>

        <.form_actions>
          <.button
            id="save-feature-flag-rollout"
            variant="primary"
            phx-disable-with="Saving..."
          >
            Save rollout
          </.button>
        </.form_actions>
      </.form>
    </.panel>
    """
  end

  attr :form, :any, required: true
  attr :overrides, :list, required: true

  defp accounts_tab(assigns) do
    ~H"""
    <div class="space-y-3">
      <.header>
        Account overrides
        <:subtitle>
          Per-account overrides force the flag on or off regardless of groups, global state, or
          percentage rollouts.
        </:subtitle>
        <:actions>
          <.button
            :if={@overrides != []}
            id="ask-clear-feature-flag-accounts"
            type="button"
            variant="ghost"
            size="sm"
            icon="hero-trash-mini"
            phx-click="ask_clear_overrides"
          >
            Clear all
          </.button>
        </:actions>
      </.header>

      <.panel id="feature-flag-add-account" title="Add an account override" icon="hero-plus">
        <.form
          for={@form}
          id="feature-flag-account-form"
          phx-submit="add"
          class="grid gap-x-3 sm:grid-cols-[minmax(0,20rem)_12rem_auto] sm:items-start"
        >
          <.input
            field={@form[:slug]}
            label="Account slug"
            placeholder="acme-corp"
            autocomplete="off"
          />
          <.input
            field={@form[:enabled]}
            type="select"
            label="Override"
            options={[{"Force on", "true"}, {"Force off", "false"}]}
          />
          <div class="mb-2 sm:pt-6">
            <.button id="add-feature-flag-account" variant="primary" phx-disable-with="Saving...">
              Set override
            </.button>
          </div>
        </.form>
      </.panel>

      <.table
        id="feature-flag-accounts"
        rows={@overrides}
        row_id={&"feature-flag-account-#{&1.account.id}"}
        empty={@overrides == []}
      >
        <:empty_state>
          <.empty_state
            id="feature-flag-accounts-empty"
            icon="hero-building-office"
            title="No account overrides"
          >
            Add an override above to force this flag on or off for a specific account.
          </.empty_state>
        </:empty_state>
        <:col :let={row} label="Account">
          <span class="font-medium">{row.account.name}</span>
        </:col>
        <:col :let={row} label="Slug">
          <span class="font-mono text-xs text-muted">{row.account.slug}</span>
        </:col>
        <:col :let={row} label="Override">
          <.status_badge
            id={"feature-flag-account-override-#{row.account.id}"}
            kind={if(row.enabled, do: "primary", else: "error")}
          >
            {if row.enabled, do: "Force on", else: "Force off"}
          </.status_badge>
        </:col>
        <:action :let={row}>
          <.button
            id={"flip-feature-flag-account-#{row.account.id}"}
            type="button"
            variant="ghost"
            size="sm"
            icon="hero-arrows-right-left-mini"
            phx-click="flip_override"
            phx-value-id={row.account.id}
            phx-value-enabled={to_string(not row.enabled)}
            aria-label={
              if(row.enabled,
                do: "Force off for #{row.account.name}",
                else: "Force on for #{row.account.name}"
              )
            }
          >
            Flip
          </.button>
          <.button
            id={"remove-feature-flag-account-#{row.account.id}"}
            type="button"
            variant="ghost"
            size="sm"
            icon="hero-x-mark-mini"
            phx-click="remove"
            phx-value-id={row.account.id}
            aria-label={"Clear override for #{row.account.name}"}
          >
            Clear
          </.button>
        </:action>
      </.table>
    </div>
    """
  end

  attr :user_form, :any, required: true
  attr :user_overrides, :list, required: true

  defp users_tab(assigns) do
    ~H"""
    <div class="space-y-3">
      <.header>
        User overrides
        <:subtitle>
          Per-user overrides take highest precedence, overriding account overrides, groups, global
          state, and percentage rollouts.
        </:subtitle>
      </.header>

      <.panel id="feature-flag-add-user" title="Add a user override" icon="hero-plus">
        <.form
          for={@user_form}
          id="feature-flag-user-form"
          phx-submit="add_user"
          class="grid gap-x-3 sm:grid-cols-[minmax(0,20rem)_12rem_auto] sm:items-start"
        >
          <.input
            field={@user_form[:email]}
            type="email"
            label="User email"
            placeholder="alice@example.com"
            autocomplete="off"
          />
          <.input
            field={@user_form[:enabled]}
            type="select"
            label="Override"
            options={[{"Force on", "true"}, {"Force off", "false"}]}
          />
          <div class="mb-2 sm:pt-6">
            <.button id="add-feature-flag-user" variant="primary" phx-disable-with="Saving...">
              Set override
            </.button>
          </div>
        </.form>
      </.panel>

      <.table
        id="feature-flag-users"
        rows={@user_overrides}
        row_id={&"feature-flag-user-#{&1.user.id}"}
        empty={@user_overrides == []}
      >
        <:empty_state>
          <.empty_state id="feature-flag-users-empty" icon="hero-user" title="No user overrides">
            Add an override above to force this flag on or off for a specific user.
          </.empty_state>
        </:empty_state>
        <:col :let={row} label="Email">
          <span class="font-mono text-xs">{row.user.email}</span>
        </:col>
        <:col :let={row} label="Override">
          <.status_badge
            id={"feature-flag-user-override-#{row.user.id}"}
            kind={if(row.enabled, do: "primary", else: "error")}
          >
            {if row.enabled, do: "Force on", else: "Force off"}
          </.status_badge>
        </:col>
        <:action :let={row}>
          <.button
            id={"flip-feature-flag-user-#{row.user.id}"}
            type="button"
            variant="ghost"
            size="sm"
            icon="hero-arrows-right-left-mini"
            phx-click="flip_user_override"
            phx-value-id={row.user.id}
            phx-value-enabled={to_string(not row.enabled)}
            aria-label={
              if(row.enabled,
                do: "Force off for #{row.user.email}",
                else: "Force on for #{row.user.email}"
              )
            }
          >
            Flip
          </.button>
          <.button
            id={"remove-feature-flag-user-#{row.user.id}"}
            type="button"
            variant="ghost"
            size="sm"
            icon="hero-x-mark-mini"
            phx-click="remove_user_override"
            phx-value-id={row.user.id}
            aria-label={"Clear override for #{row.user.email}"}
          >
            Clear
          </.button>
        </:action>
      </.table>
    </div>
    """
  end

  attr :group_rows, :list, required: true

  defp groups_tab(assigns) do
    assigns = assign(assigns, :group_override_options, @group_override_options)

    ~H"""
    <div class="space-y-3">
      <.header>
        Group rules
        <:subtitle>
          Groups match callers in memory against their scope. When a caller matches multiple groups,
          Force off wins over Force on.
        </:subtitle>
      </.header>

      <.table
        id="feature-flag-groups"
        rows={@group_rows}
        row_id={&"feature-flag-group-#{&1.key}"}
        empty={@group_rows == []}
      >
        <:empty_state>
          <.empty_state
            id="feature-flag-groups-empty"
            icon="hero-user-group"
            title="No groups registered"
          >
            Register a group source to target groups.
          </.empty_state>
        </:empty_state>
        <:col :let={row} label="Group">
          <div class="flex flex-wrap items-center gap-2">
            <span class="font-medium">{row.label}</span>
            <.tag>{row.key}</.tag>
            <.tag :if={row.orphaned?} id={"feature-flag-group-orphan-#{row.key}"}>
              Unknown group
            </.tag>
          </div>
        </:col>
        <:col :let={row} label="Description">
          <span class="text-muted">{row.description || "—"}</span>
        </:col>
        <:action :let={row}>
          <%= if row.orphaned? do %>
            <.button
              id={"remove-feature-flag-group-#{row.key}"}
              type="button"
              variant="ghost"
              size="sm"
              icon="hero-x-mark-mini"
              phx-click="remove_group_override"
              phx-value-key={row.key}
              aria-label={"Clear unknown group #{row.key}"}
            >
              Clear
            </.button>
          <% else %>
            <.button_group
              id={"feature-flag-group-rule-#{row.key}"}
              label={"Rule for #{row.label}"}
            >
              <.button
                :for={{state, value, label} <- @group_override_options}
                id={"feature-flag-group-#{value}-#{row.key}"}
                type="button"
                size="sm"
                variant={if(row.state == state, do: "primary", else: "outline")}
                aria-pressed={to_string(row.state == state)}
                phx-click="set_group_override"
                phx-value-key={row.key}
                phx-value-state={value}
              >
                {label}
              </.button>
            </.button_group>
          <% end %>
        </:action>
      </.table>
    </div>
    """
  end

  attr :evaluate_form, :any, required: true
  attr :evaluation, :map, default: nil

  defp evaluate_panel(assigns) do
    ~H"""
    <.panel id="feature-flag-evaluate" title="Evaluate targeting" icon="hero-magnifying-glass">
      <.form
        for={@evaluate_form}
        id="feature-flag-evaluate-form"
        phx-submit="evaluate"
        class="grid gap-x-3 sm:grid-cols-[minmax(0,16rem)_minmax(0,18rem)_auto] sm:items-start"
      >
        <.input
          field={@evaluate_form[:slug]}
          label="Account slug"
          placeholder="acme-corp"
          autocomplete="off"
        />
        <.input
          field={@evaluate_form[:email]}
          type="email"
          label="User email"
          placeholder="alice@example.com"
          autocomplete="off"
        />
        <div class="mb-2 sm:pt-6">
          <.button id="evaluate-feature-flag" variant="soft" phx-disable-with="Checking...">
            Check
          </.button>
        </div>
      </.form>

      <div aria-live="polite" aria-atomic="true">
        <div
          :if={@evaluation}
          id="feature-flag-evaluation-result"
          class="mt-3 flex flex-wrap items-center gap-3 border-t border-[var(--line-soft)] pt-3 text-sm"
        >
          <.status_badge
            id="feature-flag-evaluation-state"
            kind={if(@evaluation.result.enabled?, do: "primary", else: "neutral")}
          >
            {if @evaluation.result.enabled?, do: "On", else: "Off"}
          </.status_badge>
          <span class="font-medium">{evaluation_target_label(@evaluation)}</span>
          <.tag :if={@evaluation.scope && @evaluation.scope.owner?}>Owner</.tag>
          <span class="font-mono text-xs text-muted">
            {evaluation_reason(@evaluation.result.reason)}
          </span>
        </div>
      </div>
    </.panel>
    """
  end
end
