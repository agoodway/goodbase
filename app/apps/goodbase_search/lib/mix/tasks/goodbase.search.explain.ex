defmodule Mix.Tasks.Goodbase.Search.Explain do
  @shortdoc "Shows authorized keyword ranking and selected indexes"
  @moduledoc "Usage: `mix goodbase.search.explain KEY TERM --user UUID --account SLUG`"
  use Mix.Task
  alias GoodBase.{AccountContext, Accounts, Authorization}
  alias GoodBase.Accounts.Scope
  alias GoodBase.Search.Indexed
  alias GoodBase.Search.Tasks.Support

  @impl true
  def run(args) do
    Support.start!()

    with {opts, [key, term], []} <-
           OptionParser.parse(args, strict: [user: :string, account: :string]),
         %{} = user <- Accounts.get_user(opts[:user]),
         {:ok, account} <- AccountContext.get_account_for_user_by_slug(user, opts[:account]),
         {:ok, scope} <- Authorization.load_scope(Scope.for_user(user), account) do
      Support.print(Indexed.explain(scope, Support.target!(key).module, term))
    else
      _ -> Mix.raise("expected KEY TERM --user UUID --account SLUG with active membership")
    end
  end
end
