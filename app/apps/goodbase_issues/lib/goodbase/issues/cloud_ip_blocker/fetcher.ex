defmodule GoodBase.Issues.CloudIPBlocker.Fetcher do
  @moduledoc """
  Fetches cloud IP CIDR snapshots from GoodIssues Cloud using snapshot-pinned
  pagination with bounded page and entry limits.
  """

  @per_page 5_000
  @max_pages 50
  @max_entries 100_000

  @doc """
  Fetches the current cloud IP range snapshot via `GoodissuesEx`. Returns
  `{:ok, %{snapshot_id: id, cidr_blocks: cidrs}}` or `{:error, reason}`.
  """
  @spec fetch(CanOpener.Client.t()) ::
          {:ok, %{snapshot_id: String.t(), cidr_blocks: [String.t()]}} | {:error, term()}
  def fetch(client) do
    with {:ok, snapshot_id} <- fetch_snapshot_id(client) do
      fetch_all_pages(client, snapshot_id, 1, [], 0)
    end
  end

  defp fetch_snapshot_id(client) do
    case GoodissuesEx.sync_state_cloud_ip_range(client) do
      {:ok, response} -> extract_snapshot_id(response)
      {:error, reason} -> {:error, {:sync_state_error, reason}}
    end
  end

  defp extract_snapshot_id(response) do
    case get_flex(response, :data) do
      %{"id" => id} when is_binary(id) -> {:ok, id}
      %{id: id} when is_binary(id) -> {:ok, id}
      _other -> {:error, :no_snapshot}
    end
  end

  defp fetch_all_pages(_client, _snapshot_id, page, _acc, _count) when page > @max_pages do
    {:error, {:pagination_limit, :max_pages_exceeded, @max_pages}}
  end

  defp fetch_all_pages(client, snapshot_id, page, acc, count) do
    params = [snapshot_id: snapshot_id, page: page, per_page: @per_page]

    case CanOpener.Client.request(client, :get, "/api/v1/cloud-ip-ranges", params: params) do
      {:ok, response} ->
        handle_page_response(client, snapshot_id, page, acc, count, response)

      {:error, reason} ->
        {:error, {:page_fetch_error, page, reason}}
    end
  end

  defp handle_page_response(client, snapshot_id, page, acc, count, response) do
    data = get_flex(response, :data) || []
    meta = get_flex(response, :meta) || %{}
    total_pages = get_flex(meta, :total_pages) || 1

    cidr_blocks =
      data
      |> Enum.map(&get_flex(&1, :cidr))
      |> Enum.filter(&is_binary/1)

    new_acc = [cidr_blocks | acc]
    total_entries = count + length(cidr_blocks)

    cond do
      total_entries > @max_entries ->
        {:error, {:pagination_limit, :max_entries_exceeded, @max_entries}}

      page < total_pages ->
        fetch_all_pages(client, snapshot_id, page + 1, new_acc, total_entries)

      true ->
        {:ok, %{snapshot_id: snapshot_id, cidr_blocks: List.flatten(Enum.reverse(new_acc))}}
    end
  end

  defp get_flex(map, key) when is_map(map) and is_atom(key) do
    case Map.get(map, Atom.to_string(key)) do
      nil -> Map.get(map, key)
      val -> val
    end
  end

  defp get_flex(_other, _key), do: nil
end
