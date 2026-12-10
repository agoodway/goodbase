defmodule GoodBase.ViewsFixtures do
  @moduledoc "Test helpers for saved views: a fixture page type and its install."

  @doc "Adds `FixturePage` (a stand-in for a user app's page type) to the configured pages."
  @spec install_fixture_page() :: :ok
  def install_fixture_page do
    config = Application.get_env(:goodbase, GoodBase.Views, [])
    pages = Keyword.get(config, :pages, [])

    unless __MODULE__.FixturePage in pages do
      Application.put_env(
        :goodbase,
        GoodBase.Views,
        Keyword.put(config, :pages, pages ++ [__MODULE__.FixturePage])
      )
    end

    :ok
  end

  defmodule FixturePage do
    @moduledoc """
    Stands in for a user app's page type, opened with `fixture:view`. The
    `owner` filter names a user, who must be a member of the scope's account.
    """

    use GoodBase.Views.Page

    import Ecto.Query

    alias GoodBase.Accounts.AccountUser
    alias GoodBase.Views.Definition

    @impl true
    def key, do: "fixture"

    @impl true
    def permission, do: "fixture:view"

    @impl true
    def filters do
      [
        {"status", {:pattern, ~r/\Aeq\.(?:open|closed)\z/}},
        {"owner", :uuid},
        {"flagged", :boolean}
      ]
    end

    @impl true
    def columns, do: ~w(name status owner created)

    @impl true
    def required_columns, do: ["name"]

    @impl true
    def default_columns, do: ~w(name status)

    @impl true
    def sorts, do: ~w(name.asc name.desc created.desc)

    @impl true
    def built_in_views do
      [
        %{key: "all", label: "All", filters: %{}, columns: ~w(name status), sort: "name.asc"},
        %{
          key: "open",
          label: "Open",
          filters: %{"status" => "eq.open"},
          columns: ~w(name owner),
          sort: "created.desc"
        }
      ]
    end

    @impl true
    def validate_refs(scope, %{"owner" => "eq." <> user_id}) do
      if member?(scope.account.id, user_id),
        do: :ok,
        else: {:error, %{"owner" => ["is not a member of this account"]}}
    end

    def validate_refs(_scope, _filters), do: :ok

    @impl true
    def resolve(scope, definition) do
      {definition, dropped} = Definition.tolerate(__MODULE__, definition)

      case definition.filters do
        %{"owner" => "eq." <> user_id} ->
          if member?(scope.account.id, user_id),
            do: {definition, dropped},
            else:
              {%{definition | filters: Map.delete(definition.filters, "owner")},
               %{dropped | filters: Enum.sort(["owner" | dropped.filters])}}

        _filters ->
          {definition, dropped}
      end
    end

    defp member?(account_id, user_id) do
      GoodBase.Repo.exists?(
        from au in AccountUser,
          where: au.account_id == ^account_id and au.user_id == ^user_id
      )
    end
  end
end
