defmodule GoodBase.Support.DataCase do
  @moduledoc """
  Test case for `apps/goodbase_support` database and context tests.
  """
  use ExUnit.CaseTemplate

  using do
    quote do
      alias GoodBase.Repo

      import Ecto
      import Ecto.Changeset
      import Ecto.Query
      import GoodBase.DataCase
      import GoodBase.Support.DataCase
    end
  end

  setup tags do
    GoodBase.DataCase.setup_sandbox(tags)
    :ok
  end
end
