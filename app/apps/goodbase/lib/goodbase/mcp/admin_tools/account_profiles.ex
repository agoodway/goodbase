defmodule GoodBase.MCP.AdminTools.AccountProfiles do
  @moduledoc """
  Operator profile tools. Read with a query object. For every write, preview
  a command and submit the identical object with its returned token.
  """

  use GoodBase.MCP.Tools
  alias GoodBase.{AccountProfiles, FeatureFlags}
  alias GoodBase.AccountProfiles.Input
  alias GoodBase.MCP.{Context, Result}

  access "query_account_profiles", scope: :read, superadmin: true

  tool "query_account_profiles",
       "Inspect profiles, assignments, policy, history, reviews and usage" do
    param(:query, :object,
      required: true,
      description:
        "Supply action (list, inspect, list_assignments, list_operations, list_overrides, inspect_sources, inspect_history, read_alert_policy, read_effective_profile, read_usage, read_usage_history or list_visible_expirations). Optional account_id, profile_id, key, page, page_size, unreviewed and search."
    )

    annotations(readOnlyHint: true)

    run(fn args, state ->
      scope = Context.current().scope

      result =
        with :ok <- FeatureFlags.authorize_superadmin(scope),
             {:ok, query} <- Input.query(args.query) do
          AccountProfiles.query(scope, query)
        end

      respond(result, state)
    end)
  end

  access "preview_account_profile_change", scope: :write, superadmin: true

  tool "preview_account_profile_change",
       "Preview one policy or lifecycle change and obtain an apply token" do
    param(:command, :object,
      required: true,
      description:
        "Use action create, edit, reset, duplicate, archive, restore, recover, delete, assign, bulk_assign, clear_assignment, mark_reviewed, set_global, reset_global, set_group, set_operation, reset_policy, set_permanent, set_temporary, replace_temporary, cancel_temporary, reset_override or update_alert_policy. Supply profile_id, account_id or account_ids as appropriate. Other fields include replacement_id, retain_keys, key, label, value, values, reason, internal, expires_at (ISO 8601) and page."
    )

    annotations(readOnlyHint: true)

    run(fn args, state ->
      result =
        with {:ok, command} <- Input.command(args.command) do
          AccountProfiles.preview(Context.current().scope, command)
        end

      respond(result, state)
    end)
  end

  access "apply_account_profile_change", scope: :write, superadmin: true

  tool "apply_account_profile_change",
       "Apply the previewed profile change. Obtain a new preview on stale_preview." do
    param(:command, :object,
      required: true,
      description: "The unchanged command from preview_account_profile_change."
    )

    param(:token, :string,
      required: true,
      description: "Opaque token returned by preview_account_profile_change."
    )

    run(fn args, state ->
      result =
        with {:ok, command} <- Input.command(args.command) do
          AccountProfiles.apply_change(Context.current().scope, command, args.token)
        end

      respond(result, state)
    end)
  end

  defp respond({:ok, data}, state), do: {:ok, Result.ok(data), state}
  defp respond({:error, {reason, _}}, state), do: respond({:error, reason}, state)

  defp respond({:error, reason}, state) do
    message = if is_atom(reason), do: Atom.to_string(reason), else: "invalid_input"

    {:ok, Arbor.MCP.Server.Result.error(message, structured_content: %{"error" => message}),
     state}
  end
end
