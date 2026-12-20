defmodule GoodBase.AccountProfiles.Source do
  @moduledoc "Register definition providers in :extra_profile_sources or GoodBase.AccountProfiles sources."
  @callback definitions() :: [GoodBase.AccountProfiles.Definition.t()]
end
