defmodule GoodBase.Notifications.RunLock do
  @moduledoc """
  One run at a time across nodes, for the notification sweep and digest
  dispatch: a session advisory lock held on one checked-out connection.
  """

  alias GoodBase.Repo

  @doc """
  Runs `fun` while holding the advisory lock `hashtext(name)`. A run that
  finds the lock taken returns `%{"skipped" => true}` without calling `fun`.
  """
  @spec run(String.t(), (-> map())) :: map()
  def run(name, fun) do
    Repo.checkout(fn ->
      if locked?("SELECT pg_try_advisory_lock(hashtext($1))", name) do
        try do
          fun.()
        after
          locked?("SELECT pg_advisory_unlock(hashtext($1))", name)
        end
      else
        %{"skipped" => true}
      end
    end)
  end

  defp locked?(sql, name), do: match?(%{rows: [[true]]}, Repo.query!(sql, [name]))
end
