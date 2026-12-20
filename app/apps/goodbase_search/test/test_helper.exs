ExUnit.start()
GoodBase.TestEnv.isolate_host_plugins()
Ecto.Adapters.SQL.Sandbox.mode(GoodBase.Repo, :manual)

GoodBase.TestEnv.merge_keyword_env(:goodbase, :extra_hook_providers,
  search: GoodBase.SearchWeb.Palette
)

GoodBase.TestEnv.merge_keyword_env(:goodbase_web, :extra_command_palette_providers,
  search: {:hook, "search.palette"}
)

GoodBase.Hooks.validate!()

GoodBase.TestEnv.merge_keyword_env(:goodbase_web, :extra_browser_routers,
  search: GoodBase.SearchWeb.Router,
  search_example: GoodBase.SearchExample.Router
)

GoodBase.TestEnv.merge_keyword_env(:goodbase, :extra_view_pages,
  search_example: [
    GoodBase.SearchExample.CustomersPage,
    GoodBase.SearchExample.UnsavedCustomersPage
  ]
)

GoodBase.TestEnv.merge_keyword_env(:goodbase_web, :extra_api_routers,
  search: GoodBase.SearchWeb.ApiRouter
)
