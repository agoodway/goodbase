defmodule GoodBase.DebugLogFixtures do
  @moduledoc """
  Test helpers for creating debug log entries directly in the database.
  """

  alias GoodBase.DebugLog.{Entry, Registry}
  alias GoodBase.Repo

  @doc """
  Inserts an entry. Any field of `GoodBase.DebugLog.Entry` can be overridden.
  """
  def entry_fixture(attrs \\ %{}) do
    now = DateTime.utc_now()

    attrs =
      Enum.into(attrs, %{
        id: Ecto.UUID.generate(),
        event: "my_app.thing.stop",
        level: "info",
        occurred_at: now,
        inserted_at: now,
        data: %{"metadata" => %{"name" => "fixture"}}
      })

    Entry |> struct!(attrs) |> Repo.insert!()
  end

  @doc """
  Setup helper that empties the registry for one test and puts back what
  was registered before it, such as handlers an application registered at
  boot.

      setup :isolate_registry
  """
  def isolate_registry(_context \\ %{}) do
    saved = Registry.snapshot()
    Registry.reset()
    ExUnit.Callbacks.on_exit(fn -> Registry.restore(saved) end)
    :ok
  end
end
