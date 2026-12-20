defmodule GoodBase.Storage.CleanupPending do
  @moduledoc """
  Sweeps unconfirmed `pending` rows in `stored_files` older than
  `storage:pending_ttl_hours`, issuing an idempotent `DeleteObject` in case the
  browser uploaded bytes without confirming, then deleting the rows in batches.
  """

  import Ecto.Query

  require Logger

  alias GoodBase.Repo
  alias GoodBase.Storage.{Adapter, Config, StoredFile}

  @batch 500

  @doc "Runs one cleanup pass. Returns `%{\"deleted\" => count}`."
  @spec run(keyword()) :: map()
  def run(opts \\ []) do
    config = Config.resolve()
    now = Keyword.get(opts, :now, DateTime.utc_now())
    cutoff = DateTime.add(now, -config.pending_ttl_hours * 3_600, :second)

    deleted = sweep_batches(cutoff, 0)

    if deleted > 0 do
      Logger.info("storage pending cleanup deleted=#{deleted}")
    end

    %{"deleted" => deleted}
  end

  defp sweep_batches(cutoff, total) do
    files =
      from(f in StoredFile,
        where: f.status == "pending" and f.inserted_at < ^cutoff,
        order_by: [asc: f.inserted_at],
        limit: @batch
      )
      |> Repo.all()

    case files do
      [] -> total
      batch -> continue_sweep(batch, cutoff, total)
    end
  end

  defp continue_sweep(batch, cutoff, total) do
    count = delete_batch(batch)

    if length(batch) < @batch or count == 0 do
      total + count
    else
      sweep_batches(cutoff, total + count)
    end
  end

  defp delete_batch(batch) do
    deleted_ids =
      for file <- batch, delete_remote_objects(file) == :ok, do: file.id

    case deleted_ids do
      [] ->
        0

      ids ->
        {count, _} = Repo.delete_all(from f in StoredFile, where: f.id in ^ids)
        count
    end
  end

  defp delete_remote_objects(%StoredFile{} = file) do
    file_config = Config.resolve(provider: file.storage_provider, bucket: file.bucket || "")

    Enum.reduce_while(StoredFile.all_keys(file), :ok, fn key, :ok ->
      case Adapter.delete_key(file_config, key, %{
             uploader: file.uploader,
             phase: :cleanup_pending
           }) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end
end
