defmodule GoodBase.CDC.Triggers.Evidence do
  @moduledoc false
  import GoodBase.CDC
  alias GoodBase.Audit

  @doc "Records the authorizing member and the original grant for a management action."
  def management(scope, action, id) do
    grant =
      case action do
        "replay" ->
          "SELECT grant_id FROM cdc_trigger_intents WHERE id=$1::text::uuid"

        op when op in ["backfill", "cancel_backfill"] ->
          "SELECT grant_id FROM cdc_trigger_backfills WHERE id=$1::text::uuid"

        _ ->
          "SELECT $1::text::uuid"
      end

    record(scope, scope.account.id, action, id, grant, %{actor_membership: scope.account_user.id})
  end

  @doc "Records an executor effect or system denial without copying workflow input."
  def worker(actor, row, action, extra \\ %{}) do
    details =
      Map.merge(
        %{intent: row["id"], execution_id: row["execution_id"], backfill: row["backfill"]},
        extra
      )

    record(actor, row["account_id"], action, row["grant_id"], "SELECT $1::text::uuid", details)
  end

  defp record(scope, account, action, id, grant, extra) do
    event = Ecto.UUID.generate()

    [[details]] =
      query(
        """
        INSERT INTO cdc_trigger_events(id,account_id,grant_id,action,actor,details)
        SELECT $3::text::uuid,g.account_id,g.id,$4,$5,
          jsonb_build_object('grant_id',g.id,'grant_generation',g.generation,'rule',g.rule,'version',g.version,
            'grantor',g.grantor,'service_account_id',g.service_account_id,'service_generation',g.service_generation,
            'membership',g.membership,'executor',g.executor,'subject',$1::text,'event_id',$3::text) || $6::jsonb
        FROM cdc_trigger_grants g WHERE g.id=(#{grant}) AND g.account_id=$2::text::uuid RETURNING details
        """,
        [id, account, event, action, actor(scope), extra]
      ).rows

    :ok = Audit.log(scope, "cdc.trigger." <> action, {"cdc_trigger", id}, metadata: details)
  end

  defp actor({:system, "cdc", _}), do: "system:cdc"
  defp actor(%{service_account: %{id: id}}), do: "service:" <> id
  defp actor(%{user: %{id: id}}), do: "user:" <> id
end
