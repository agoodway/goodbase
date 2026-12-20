defmodule GoodBaseWeb.Plugs.PlugCache do
  @moduledoc """
  Caches `plug.init/1` results in `:persistent_term` keyed by `{plug, opts}`.

  Dynamic plug runners (`GoodBaseWeb.Plugs.EndpointPlugs` and
  `GoodBaseWeb.Plugs.BrowserPlugs`) read plug configuration at request time so
  optional apps and user apps can register plugs via config. Caching `init/1`
  results avoids re-running expensive initialization (such as `Plug.Static.init/1`)
  on every request.
  """

  @miss :__goodbase_plug_cache_miss__

  @doc """
  Returns the cached result of `plug.init(opts)`, computing and storing it on
  the first call for `{plug, opts}`.
  """
  @spec fetch_init(module(), term()) :: term()
  def fetch_init(plug, opts) when is_atom(plug) do
    key = {__MODULE__, plug, opts}

    case :persistent_term.get(key, @miss) do
      @miss ->
        initialized = plug.init(opts)
        :persistent_term.put(key, initialized)
        initialized

      cached ->
        cached
    end
  end

  @doc """
  Removes all cached `plug.init/1` entries owned by this module from
  `:persistent_term`.
  """
  @spec clear() :: :ok
  def clear do
    for {{__MODULE__, _plug, _opts} = key, _value} <- :persistent_term.get() do
      :persistent_term.erase(key)
    end

    :ok
  end
end
