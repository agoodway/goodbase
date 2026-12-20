defmodule GoodBaseWeb.ViewStateTest do
  use ExUnit.Case, async: true

  alias GoodBase.ViewsFixtures.FixturePage, as: Page
  alias GoodBaseWeb.ViewState

  defmodule TextPage do
    @moduledoc false
    use GoodBase.Views.Page
    alias GoodBase.ViewsFixtures.FixturePage
    def key, do: "text"
    def permission, do: nil
    defdelegate filters, to: FixturePage
    defdelegate columns, to: FixturePage
    defdelegate default_columns, to: FixturePage
    defdelegate sorts, to: FixturePage
    defdelegate built_in_views, to: FixturePage
    def text_params, do: [{"q", {:text, 500}}]
  end

  defmodule SavedTextPage do
    @moduledoc false
    use GoodBase.Views.Page
    alias GoodBase.ViewsFixtures.FixturePage
    def key, do: "saved_text"
    def permission, do: nil
    defdelegate filters, to: FixturePage
    defdelegate columns, to: FixturePage
    defdelegate default_columns, to: FixturePage
    defdelegate sorts, to: FixturePage
    defdelegate built_in_views, to: FixturePage
    def text_params, do: [{"q", {:text, 500}}]
    def save_text?, do: true
  end

  @id "6f0c1a52-9d3e-4b7a-8c11-2f4e5d6a7b8c"
  @owner "eq.0b7e2a4c-1d2f-4e3a-9b8c-7d6e5f4a3b2c"
  @saved %{filters: %{"flagged" => "is.true"}, columns: ~w(name created), sort: "name.desc"}
  @none %{filters: [], columns: [], repaired: []}

  defp fetch(id) when id == @id, do: {:ok, @saved, @none}
  defp fetch(_id), do: :error

  defp load(params), do: ViewState.load(Page, params, &fetch/1)

  describe "load/3" do
    test "no parameters is the first built-in view, unmodified" do
      state = load(%{})
      assert state.view == {:built_in, "all"}
      assert {state.filters, state.columns, state.sort} == {%{}, ~w(name status), "name.asc"}
      refute state.modified?
      assert state.params == %{}
      assert state.replace == nil
    end

    test "a built-in view brings its fixed filters, columns and order" do
      state = load(%{"view" => "open"})
      assert state.filters == %{"status" => "eq.open"}
      assert state.columns == ~w(name owner)
      assert state.sort == "created.desc"
      refute state.modified?
      assert state.params == %{"view" => "open"}
    end

    test "naming the default view is repaired to the plain URL" do
      state = load(%{"view" => "all"})
      assert state.view == {:built_in, "all"}
      assert state.replace == %{}
    end

    test "a saved view's plain URL is only its id" do
      state = load(%{"view" => @id})
      assert state.view == {:saved, @id}
      assert ViewState.definition(state) == @saved
      refute state.modified?
      assert state.replace == nil
    end

    test "an edited saved view keeps its view and its full state" do
      params = %{
        "view" => @id,
        "edited" => "1",
        "status" => "eq.closed",
        "sort" => "created.desc"
      }

      state = load(params)

      assert state.view == {:saved, @id}
      assert state.modified?
      assert state.filters == %{"status" => "eq.closed"}
      assert state.columns == @saved.columns
      assert state.sort == "created.desc"
      assert state.replace == nil
    end

    test "an edited URL equal to its view is the plain URL again" do
      params = %{"view" => "open", "edited" => "1", "status" => "eq.open", "cols" => "name,owner"}
      state = load(params)
      refute state.modified?
      assert state.replace == %{"view" => "open"}
    end

    test "removing a built-in view's fixed filter is a modification with no filters" do
      state = load(%{"view" => "open", "edited" => "1"})
      assert state.filters == %{}
      assert state.modified?
      assert state.params == %{"view" => "open", "edited" => "1"}
      assert state.replace == nil
    end

    test "a hand-written filter without edited replaces the view's filters" do
      state = load(%{"owner" => @owner})
      assert state.filters == %{"owner" => @owner}
      assert state.modified?
      assert state.replace == %{"edited" => "1", "owner" => @owner}
    end

    test "values the page doesn't allow are left out; parameters it doesn't own pass through" do
      state =
        load(%{
          "edited" => "1",
          "status" => "eq.lost",
          "secret" => "eq.x",
          "flagged" => "is.true"
        })

      assert state.filters == %{"flagged" => "is.true"}
      assert state.replace == %{"edited" => "1", "flagged" => "is.true", "secret" => "eq.x"}
    end

    test "columns are repaired: known ones once, the required one first" do
      state = load(%{"cols" => "owner,bogus,name,owner"})
      assert state.columns == ~w(name owner)
      assert state.replace == %{"edited" => "1", "cols" => "name,owner"}

      assert load(%{"cols" => "bogus"}).columns == ~w(name status)
      assert load(%{"cols" => ""}).replace == %{}
    end

    test "list-shaped and unknown parameters never crash and are repaired" do
      state =
        load(%{
          "cols" => ["name"],
          "sort" => ["name.desc"],
          "view" => ["open"],
          "status" => ["eq.open"]
        })

      assert state.view == {:built_in, "all"}
      assert {state.columns, state.sort, state.filters} == {~w(name status), "name.asc", %{}}
      assert state.replace == %{}

      assert load(%{"sort" => "owner.asc"}).sort == "name.asc"
    end

    test "a view the member doesn't see falls back to the default, with a notice" do
      for view <- [Ecto.UUID.generate(), "not-a-view"] do
        state = load(%{"view" => view})
        assert state.view == {:built_in, "all"}

        assert state.notices ==
                 if(view == "not-a-view", do: [:view_missing], else: [:view_missing])

        assert state.replace == %{}
      end
    end

    test "parameters the state doesn't own pass through" do
      state = load(%{"view" => "open", "page" => "2"})
      assert state.params == %{"view" => "open", "page" => "2"}
      assert state.replace == nil
    end

    test "a saved view's dropped parts are kept for the notice" do
      dropped = %{filters: ["owner"], columns: [], repaired: []}
      state = ViewState.load(Page, %{"view" => @id}, fn _id -> {:ok, @saved, dropped} end)
      assert state.dropped == dropped
    end
  end

  describe "params/3" do
    test "a filter change marks the view edited with its full filters" do
      state = load(%{"view" => @id})

      assert ViewState.params(Page, state,
               filters: %{"status" => "eq.open", "flagged" => "is.true", "x" => "y"}
             ) ==
               %{"view" => @id, "edited" => "1", "status" => "eq.open", "flagged" => "is.true"}
    end

    test "changing back to the view's state is its plain URL" do
      state =
        load(%{"view" => @id, "edited" => "1", "sort" => "created.desc", "flagged" => "is.true"})

      assert ViewState.params(Page, state, sort: "name.desc") == %{"view" => @id}
    end

    test "columns are repaired and an unknown order is ignored" do
      state = load(%{})

      assert ViewState.params(Page, state, columns: ~w(created name created)) ==
               %{"edited" => "1", "cols" => "name,created"}

      assert ViewState.params(Page, state, sort: "bogus") == %{}
    end

    test "picking a view or resetting gives the plain view URL, keeping other parameters" do
      state = load(%{"view" => "open", "edited" => "1", "page" => "2", "tab" => "x"})
      assert ViewState.params(Page, state, view: {:saved, @id}) == %{"view" => @id, "tab" => "x"}
      assert ViewState.params(Page, state, view: {:built_in, "all"}) == %{"tab" => "x"}
      assert ViewState.params(Page, state, reset: true) == %{"view" => "open", "tab" => "x"}
    end

    test "a legacy state without text fields saves its filters only" do
      legacy = %{filters: %{"flagged" => "is.true"}, columns: ~w(name), sort: "name.asc"}
      assert ViewState.definition(legacy) == legacy
    end

    test "loading keeps a valid page and cursor, as Back needs" do
      state = load(%{"page" => "3", "cursor" => "abc"})
      assert state.params == %{"page" => "3", "cursor" => "abc"}
      assert state.replace == nil
    end

    test "every change drops the page and cursor" do
      state = load(%{"page" => "3", "cursor" => "abc", "tab" => "x"})

      assert ViewState.params(Page, state, sort: "name.desc") ==
               %{"edited" => "1", "sort" => "name.desc", "tab" => "x"}
    end
  end

  describe "text parameters" do
    @billing %{
      filters: %{"status" => "eq.open", "flagged" => "is.true", "q" => "billing"},
      columns: ~w(name status),
      sort: "created.desc"
    }

    defp text_load(page, params, saved \\ @billing),
      do: ViewState.load(page, params, fn _ -> {:ok, saved, @none} end)

    test "a page that saves text reopens a view with its text, filters and order" do
      state = text_load(SavedTextPage, %{"view" => @id})
      assert state.text == %{"q" => "billing"}
      assert state.filters == %{"status" => "eq.open", "flagged" => "is.true"}
      assert state.sort == "created.desc"
      refute state.modified?
      assert ViewState.definition(state) == @billing
    end

    test "clearing the last filter keeps only the text and the order" do
      state = text_load(SavedTextPage, %{"view" => @id})

      assert ViewState.params(SavedTextPage, state, filters: %{}) ==
               %{"view" => @id, "edited" => "1", "q" => "billing"}

      state = text_load(SavedTextPage, %{"view" => @id, "edited" => "1", "q" => "billing"})
      assert state.filters == %{}
      assert state.text == %{"q" => "billing"}
      assert state.sort == "created.desc"
    end

    test "a LiveFilter update cannot revive a cleared filter or drop the text" do
      state =
        text_load(SavedTextPage, %{
          "view" => @id,
          "edited" => "1",
          "q" => "billing",
          "status" => "eq.open"
        })

      params = ViewState.params(SavedTextPage, state, filters: %{"flagged" => "is.true"})
      assert params == %{"view" => @id, "edited" => "1", "q" => "billing", "flagged" => "is.true"}
    end

    test "a text change on a later page keeps filters and drops the page" do
      state = load_text(%{"status" => "eq.open", "q" => "old", "page" => "4"})

      assert ViewState.params(TextPage, state, text: %{"q" => "new"}) ==
               %{"edited" => "1", "status" => "eq.open", "q" => "new"}

      assert ViewState.params(TextPage, state, text: %{"q" => "  "}) ==
               %{"edited" => "1", "status" => "eq.open"}
    end

    test "without saving text, q stays in the URL but out of the view" do
      state = load_text(%{"q" => "billing"})
      refute state.modified?
      assert state.params == %{"q" => "billing"}
      assert ViewState.definition(state).filters == %{}

      assert ViewState.params(TextPage, state, filters: %{"flagged" => "is.true"}) ==
               %{"edited" => "1", "flagged" => "is.true", "q" => "billing"}
    end

    test "reset and switching views drop the text" do
      state = load_text(%{"view" => "open", "edited" => "1", "q" => "billing"})
      assert ViewState.params(TextPage, state, reset: true) == %{"view" => "open"}
      assert ViewState.params(TextPage, state, view: {:built_in, "all"}) == %{}

      state = text_load(SavedTextPage, %{"view" => "open", "edited" => "1", "q" => "billing"})
      assert ViewState.params(SavedTextPage, state, view: {:saved, @id}) == %{"view" => @id}
    end

    test "terms keep their characters and a too-long one stays for the page to refuse" do
      wide = String.duplicate("界", 201)
      assert load_text(%{"q" => wide}).text == %{"q" => wide}
      long = String.duplicate("a", 501)
      assert load_text(%{"q" => long}).params == %{"q" => long}
      assert load_text(%{"q" => " "}).replace == %{}
    end

    defp load_text(params), do: ViewState.load(TextPage, params, &fetch/1)
  end

  describe "sort_link/3" do
    test "names the direction and links to the other one" do
      state = load(%{})

      assert {:asc, %{"edited" => "1", "sort" => "name.desc"}} =
               ViewState.sort_link(Page, state, "name")

      assert {nil, %{"edited" => "1", "sort" => "created.desc"}} =
               ViewState.sort_link(Page, state, "created")

      assert ViewState.sort_link(Page, state, "status") == nil
    end

    test "a direction the page lacks keeps the current order" do
      state = load(%{"sort" => "created.desc"})
      assert {:desc, params} = ViewState.sort_link(Page, state, "created")
      assert params == state.params
    end
  end
end
