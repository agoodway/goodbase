defmodule Notebook.Notes do
  import Ecto.Query

  def list(%GoodBase.Accounts.Scope{account: %{id: account_id}}) do
    GoodBase.Repo.all(
      from(n in "notebook_notes",
        where: n.account_id == ^account_id,
        order_by: n.id,
        select: %{id: n.id, title: n.title}
      )
    )
  end
end

defmodule Mix.Tasks.Notebook.Add do
  use Mix.Task

  @shortdoc "Adds a note: mix notebook.add ACCOUNT_SLUG LOCAL_ID TITLE"
  @requirements ["app.start"]

  @impl true
  def run([slug, id, title]) do
    account = GoodBase.Accounts.get_account_by_slug(slug) || Mix.raise("Unknown account")
    note = %{account_id: account.id, id: id, title: title}
    {1, nil} = GoodBase.Repo.insert_all("notebook_notes", [note])
    :ok
  end
end
