defmodule GoodBase.OauthHelpers do
  @moduledoc """
  Test helpers for the `GoodBase.Oauth` config.
  """

  import ExUnit.Callbacks, only: [on_exit: 1]

  @doc """
  Merges `overrides` into the `GoodBase.Oauth` config for the current test and
  restores the previous config when the test exits.
  """
  @spec put_oauth_env(keyword()) :: :ok
  def put_oauth_env(overrides) when is_list(overrides) do
    previous = Application.get_env(:goodbase, GoodBase.Oauth)
    on_exit(fn -> Application.put_env(:goodbase, GoodBase.Oauth, previous) end)
    Application.put_env(:goodbase, GoodBase.Oauth, Keyword.merge(previous, overrides))
  end
end
