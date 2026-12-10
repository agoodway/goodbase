defmodule GoodBase.PgRest.TestEchoFunction do
  @moduledoc false

  use GoodBase.PgRest.Function,
    schema: "public",
    name: "gb_rest_test_echo",
    params: [{"msg", "text"}],
    returns: {:scalar, "text"},
    volatility: :immutable,
    scope: :read,
    permission: "pgrest_test:view"
end
