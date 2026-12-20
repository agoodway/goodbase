defmodule GoodBase.Search.Vectors do
  @moduledoc """
  Optional embedding storage, ranking and model replacement. Model ids are
  immutable configuration versions. Only the serving threshold may change.
  `status/0` and `check/0` never invoke a provider. Install the reviewed
  migrations under `priv/vector_migrations` before configuring providers.
  """
  import GoodBase.Search.Indexing.Store, only: [query!: 2]
  alias GoodBase.Repo
  alias GoodBase.Search.Indexed
  alias GoodBase.Search.Vectors.{Batch, Lifecycle, Model, Paid, Ranking}

  @states Map.new([:active, :staged, :retired, :recovering], &{Atom.to_string(&1), &1})

  @doc "Ranks inputs returned by Indexed.prepare/3 without exposing consumer metadata."
  def retrieve(scope, inputs, text, strategy, limit, retry_key \\ nil)
  def retrieve(_, inputs, text, _, _, _) when inputs == [] or text == "", do: {:ok, [], nil}

  def retrieve(scope, inputs, text, :keyword, limit, _) do
    rows = Indexed.keyword(scope, inputs, text, limit)
    {:ok, Enum.map(rows, &%{&1 | metadata: %{}}), nil}
  end

  def retrieve(scope, inputs, text, strategy, limit, retry_key) do
    with {:ok, rows, coverage, _} <-
           retrieve_scoped(scope, inputs, text, strategy, limit, retry_key),
         do: {:ok, rows, coverage}
  end

  @doc "Carries live ranking permissions to the caller that assembles passages."
  def retrieve_scoped(scope, inputs, text, strategy, limit, retry_key)
      when strategy in [:hybrid, :semantic] do
    with :ok <- available(),
         {:ok, {rows, coverage}, fresh} <-
           Ranking.retrieve(scope, inputs, text, strategy, limit, retry_key) do
      {:ok,
       Enum.map(
         rows,
         &Map.merge(&1, %{resource: String.to_existing_atom(&1.resource), metadata: %{}})
       ), coverage, fresh}
    end
  end

  defp models_installed?,
    do: query!("SELECT to_regclass('search_embedding_models') IS NOT NULL", []).rows == [[true]]

  defp installed?,
    do:
      models_installed?() and Paid.installed?() and
        query!("SELECT to_regclass('search_embedding_failures') IS NOT NULL", []).rows == [[true]]

  defp enabled?, do: map_size(Model.configured()) > 0

  defp codec?, do: match?({:ok, _}, Repo.query("SELECT NULL::vector", [], log: false))

  defp available do
    cond do
      not enabled?() -> {:error, :disabled}
      not installed?() or not codec?() -> {:error, :semantic_unavailable}
      true -> :ok
    end
  end

  @doc "Reports configured and installed state separately, even with providers disabled."
  def status do
    installed = installed?()
    models = if installed, do: models(), else: []
    active = Enum.find_value(models, &(&1.state == :active && &1.id))
    %{installed: installed, enabled: enabled?(), active: active, models: models}
  end

  defp models do
    rows =
      query!(
        "SELECT id,state,protected_until,external FROM search_embedding_models ORDER BY id",
        []
      ).rows

    for [id, state, deadline, external] <- rows do
      Map.merge(Batch.counts(id, external), %{
        id: id,
        state: Map.fetch!(@states, state),
        protected_until: deadline,
        compatible: match?({:ok, _}, Model.fetch(id, [state]))
      })
    end
  end

  @doc "Checks configured model signatures against storage without making a paid call."
  def check do
    s = status()

    cond do
      not s.enabled ->
        :ok

      not s.installed ->
        {:error, :not_installed}

      not codec?() ->
        {:error, :missing_vector_codec}

      Enum.any?(Map.keys(Model.configured()), &match?({:error, _}, Model.config(&1))) ->
        {:error, :incompatible_model}

      Enum.any?(
        s.models,
        &(not &1.compatible and (&1.state != :retired or protected_deadline?(&1)))
      ) ->
        {:error, :incompatible_model}

      true ->
        :ok
    end
  end

  defp protected_deadline?(model), do: DateTime.after?(model.protected_until, DateTime.utc_now())

  @doc "Call before selecting prune candidates in the same transaction as deletion."
  def protected? do
    unless Repo.in_transaction?(), do: raise(ArgumentError, "pruning requires a transaction")
    Lifecycle.lock()
    models_installed?() and Paid.installed?() and Lifecycle.protected?()
  end

  @doc "Registers a configuration without changing the serving pointer."
  def stage(id) do
    with :ok <- available(), {:ok, m} <- Model.config(id) do
      Repo.transact(fn -> register(m) end)
    end
  end

  defp register(m) do
    Lifecycle.lock()

    query!(
      """
      INSERT INTO search_embedding_models(id,provider,model,dimensions,distance,external)
      VALUES ($1,$2,$3,$4,$5,$6) ON CONFLICT DO NOTHING
      """,
      Model.signature(m)
    )

    with {:ok, _} <- Model.fetch(m.id, ["staged", "active"]), do: {:ok, status()}
  end

  @doc "Fills one bounded batch of missing embeddings. Safe to resume."
  def reembed(id, opts \\ []) do
    with :ok <- available(),
         {:ok, m} <- Model.fetch(id, ["active", "staged"]),
         {:ok, _} <- Batch.run(m, Keyword.get(opts, :limit, 32), "reembed"),
         do: {:ok, status()}
  end

  @doc "Requires evaluation approval and a verified, fully covered replacement."
  def activate(id, opts) do
    with :ok <- available(),
         true <- opts[:evaluated] == true,
         {:ok, m} <- Model.fetch(id, ["staged"]),
         {:ok, before} <- Lifecycle.begin_activation(m) do
      if Batch.ready?(m), do: verify_and_switch(m, before, opts), else: {:error, :not_ready}
    else
      false -> {:error, :evaluation_required}
      error -> error
    end
  end

  @doc "Catch up a protected model one batch at a time. Repeat until active."
  def rollback(id, opts \\ []) do
    limit = Keyword.get(opts, :limit, 32)

    with :ok <- available(),
         true <- limit in 1..512,
         {:ok, m} <- Model.fetch(id, ["retired", "recovering"]),
         {:ok, before} <- Lifecycle.recover(m),
         {:ok, _} <- Batch.run(m, limit, "rollback") do
      if Batch.remove_retired(id, limit) < limit and Batch.ready?(m) do
        verify_and_switch(m, before, opts)
      else
        {:ok, status()}
      end
    else
      false -> {:error, :invalid_limit}
      error -> error
    end
  end

  @doc "Stop recovery without extending or clearing the original rollback deadline."
  def cancel(id) do
    with true <- installed?(), {:ok, :cancelled} <- Lifecycle.cancel(id) do
      {:ok, status()}
    else
      false -> {:error, :not_installed}
      error -> error
    end
  end

  defp verify_and_switch(m, before, opts) do
    seconds = Keyword.get(opts, :rollback_seconds, 86_400)

    with true <- seconds in 1..2_147_483_647,
         {:ok, _} <- Paid.probe(m),
         {:ok, :switched} <- Lifecycle.switch(m, before, seconds) do
      {:ok, status()}
    else
      false -> {:error, :invalid_deadline}
      error -> error
    end
  end
end
