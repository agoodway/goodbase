%Doctor.Config{
  ignore_modules: [
    ~r/.*Test$/,
    ~r/.*Fixtures$/,
    ~r/^GoodBaseWeb.Telemetry$/,
    ~r/^GoodBaseWeb.Endpoint$/,
    ~r/^GoodBase.RateLimit.Store$/,
    ~r/^GoodBase.DataCase$/,
    # Doctor counts the defaults `__using__` / `__before_compile__` inject as undocumented functions.
    ~r/^GoodBase.Repo.RawSQL$/,
    ~r/^GoodBase.Views.Page$/,
    ~r/^GoodBase.Search.Resource$/,
    ~r/^GoodBase.Search.Collection$/,
    ~r/^GoodBaseWeb.ConnCase$/
  ],
  ignore_paths: [
    ~r/test\//,
    ~r/priv\//
  ],
  min_module_doc_coverage: 80,
  min_module_spec_coverage: 0,
  min_overall_doc_coverage: 80,
  min_overall_moduledoc_coverage: 100,
  min_overall_spec_coverage: 0,
  raise: false,
  reporter: Doctor.Reporters.Full,
  struct_type_spec_required: false,
  umbrella: true
}
