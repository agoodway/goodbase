defmodule GoodBase.Search.Vectors.Job do
  @moduledoc """
  Drains one batch for the model active at execution time. The job reports
  new embeddings in this batch, not corpus coverage. PgFlow backs off on
  provider outages; use reembed to resume after retries are exhausted.
  """
  use PgFlow.Job
  @behaviour GoodBase.PgFlow.PluginGroup
  require Logger
  alias GoodBase.Repo
  alias GoodBase.Search.Indexing.Target
  alias GoodBase.Search.Plugin
  alias GoodBase.Search.Vectors.{Batch, Model}

  @limit 32
  @job queue: :goodbase_search_embed, max_attempts: 5, base_delay: 5, timeout: 150

  @doc "Enqueues a content-free wakeup only after the outer publication transaction commits."
  def schedule do
    if map_size(Model.configured()) > 0 and GoodBase.PgFlow.enabled?() do
      Repo.after_commit(&enqueue/0)
    end
  end

  @doc "Wakes the worker once if a scheduled batch made missing embeddings eligible."
  def schedule_missing(document_ids) do
    if map_size(Model.configured()) > 0 and GoodBase.PgFlow.enabled?() do
      Repo.after_commit(fn -> enqueue_missing(document_ids) end)
    end
  end

  # Even an unchanged version may have been pending during the last embedding pass.
  defp enqueue_missing(document_ids) do
    external = for target <- Target.registered(), target.external_embedding, do: target.key

    result =
      Repo.query!(
        """
        SELECT 1 FROM search_documents d
        JOIN search_chunks c ON c.version_id=d.active_version_id
        JOIN search_embedding_models m ON m.state='active'
        WHERE d.id=ANY($1::bigint[]) AND d.requested_generation=d.satisfied_generation
          AND (NOT m.external OR d.resource=ANY($2::text[]))
          AND NOT EXISTS (SELECT 1 FROM search_embeddings e WHERE e.model_id=m.id AND e.chunk_id=c.id)
        LIMIT 1
        """,
        [document_ids, external],
        log: false
      )

    if result.num_rows > 0, do: enqueue()
  rescue
    _ -> enqueue()
  end

  defp enqueue do
    case PgFlow.enqueue(__MODULE__, %{}) do
      {:ok, _} -> :ok
      {:error, _} -> Logger.warning("Embedding queue unavailable; resume with reembed")
    end
  rescue
    _ -> Logger.warning("Embedding queue unavailable; resume with reembed")
  end

  @impl true
  def definitions,
    do: %{
      jobs: [],
      flows: [],
      dynamic: [{__MODULE__, [scope: :installation, max_concurrency: 2]}]
    }

  perform do
    &__MODULE__.execute_authorized/2
  end

  @doc "Declare the authorized PgFlow entry point."
  def __authorized_steps__, do: %{job: :execute_authorized}

  @doc "Check the deployment before processing a wakeup."
  def execute_authorized(input, context) do
    Plugin.execute(__MODULE__, input, context, &drain/0)
  end

  defp continue(%{wake_at: %DateTime{} = due}) do
    # PgFlow truncates scheduled delays to whole seconds.
    {:ok, _} = PgFlow.enqueue(__MODULE__, %{}, scheduled_at: DateTime.add(due, 1))
  end

  defp continue(batch) do
    if batch.claimed == @limit or batch.retry?, do: schedule()
  end

  defp drain do
    with true <- map_size(Model.configured()) > 0,
         [[true]] <-
           Repo.query!("SELECT to_regclass('search_embedding_failures') IS NOT NULL").rows,
         {:ok, %{rows: [[id, nil]]}} <-
           Repo.query("SELECT id,NULL::vector FROM search_embedding_models WHERE state='active'"),
         {:ok, model} <- Model.fetch(id, ["active"]),
         {:ok, batch} <- Batch.drain(model, @limit) do
      continue(batch)
      %{"embedded" => batch.embedded}
    else
      {:ok, %{rows: []}} ->
        %{"state" => "disabled"}

      false ->
        %{"state" => "disabled"}

      {:error, :embedding_provider_unavailable} ->
        raise "Embedding provider unavailable"

      {:error, reason} when is_atom(reason) ->
        %{"error" => Atom.to_string(reason)}

      _ ->
        %{"error" => "semantic_unavailable"}
    end
  end
end
