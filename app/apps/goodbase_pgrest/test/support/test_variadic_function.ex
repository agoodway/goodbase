defmodule GoodBase.PgRest.TestVariadicFunction do
  @moduledoc false

  use GoodBase.PgRest.Function,
    schema: "public",
    name: "gb_rest_test_join_tags",
    params: [{"tags", "text[]", variadic: true}],
    returns: {:scalar, "text"},
    volatility: :volatile,
    scope: :write,
    permission: "pgrest_test:manage"
end
