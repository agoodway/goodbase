defmodule GoodBase.Storage.PurgeDeleted do
  @moduledoc """
  Purges soft-deleted `stored_files` rows whose `deleted_at` is older than
  `storage:deleted_retention_days`, removing the primary key and every variant
  key from the row's recorded provider and bucket before deleting the row.
  """

  import Ecto.Query

  require Logger

  alias GoodBase.Repo
  alias GoodBase.Storage.{Adapter, Config, StoredFile}

  @batch 500

  @doc "Runs one purge pass. Returns `%{\"purged\" => count}`."
  @spec run(keyword()) :: map()
  def run(opts \\ []) do
    config = Config.resolve()
    now = Keyword.get(opts, :now, DateTime.utc_now())
    cutoff = DateTime.add(now, -config.deleted_retention_days * 86_400, :second)

    purged = purge_batches(cutoff, 0)

    if purged > 0 do
      Logger.info("storage deleted purge purged=#{purged}")
    end

    %{"purged" => purged}
  end

  @doc "Immediately removes `file`'s stored object(s) and deletes its database row."
  @spec purge_one(StoredFile.t()) :: :ok | {:error, term()}
  def purge_one(%StoredFile{} = file) do
    file_config = Config.resolve(provider: file.storage_provider, bucket: file.bucket || "")

    with :ok <- delete_all_keys(file_config, file) do
      _ = Repo.delete_all(from f in StoredFile, where: f.id == ^file.id)
      :ok
    end
  end

  defp purge_batches(cutoff, total) do
    files =
      from(f in StoredFile,
        where: f.status == "deleted" and not is_nil(f.deleted_at) and f.deleted_at <= ^cutoff,
        order_by: [asc: f.deleted_at],
        limit: @batch
      )
      |> Repo.all()

    case files do
      [] -> total
      batch -> continue_purge(batch, cutoff, total)
    end
  end

  defp continue_purge(batch, cutoff, total) do
    count = purge_batch(batch)

    if length(batch) < @batch or count == 0 do
      total + count
    else
      purge_batches(cutoff, total + count)
    end
  end

  defp purge_batch(batch) do
    purged_ids =
      for file <- batch, delete_file_objects(file) == :ok, do: file.id

    case purged_ids do
      [] ->
        0

      ids ->
        {count, _} = Repo.delete_all(from f in StoredFile, where: f.id in ^ids)
        count
    end
  end

  defp delete_file_objects(%StoredFile{} = file) do
    file_config = Config.resolve(provider: file.storage_provider, bucket: file.bucket || "")
    delete_all_keys(file_config, file)
  end

  defp delete_all_keys(config, %StoredFile{} = file) do
    Enum.reduce_while(StoredFile.all_keys(file), :ok, fn key, :ok ->
      case Adapter.delete_key(config, key, %{uploader: file.uploader, phase: :purge_deleted}) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end
end
