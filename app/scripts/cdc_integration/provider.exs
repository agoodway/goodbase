defmodule GoodBase.CdcIntegrationProvider do
  @moduledoc false
  alias GoodBase.Repo

  def authorize(_, _), do: :ok
  def bound(_, _), do: {:ok, %{"tokens" => 10}}
  def lookup(id), do: {:confirmed, :success, %{"tokens" => 10}, id}
  def send_once(_, _, _), do: raise("unexpected provider dispatch")

  def start(opts) do
    Logger.configure(level: :warning)
    for {key, val} <- opts, do: Application.put_env(:goodbase, key, val)
    {:ok, _} = Application.ensure_all_started(:ecto_sql)
    {:ok, _} = Application.ensure_all_started(:postgrex)
    {:ok, pid} = Repo.start_link()
    Process.unlink(pid)
    :ok
  end
end
