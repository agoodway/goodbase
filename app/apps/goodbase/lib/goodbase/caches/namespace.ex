defmodule GoodBase.Caches.Namespace do
  @moduledoc """
  A logical group of keys within a registered cache (`GoodBase.Caches.Spec`).

  Used to break down entry counts, filter the admin entry browser, clear a
  subset of keys at once, or redact values in a sensitive namespace.

  `:match` accepts:

    * an atom — matches a key equal to the atom or any tuple whose first
      element is that atom (e.g. `:feature_flag` matches `{:feature_flag, name}`)
    * a binary — matches any string key starting with that prefix (e.g.
      `"brand:"` matches `"brand:name"`)
    * a `{module, function}` tuple — calls `apply(module, function, [key]) == true`
      (safe for compile-time config and release `sys.config`)
    * a 1-arity function — matches keys for which the function returns `true`
  """

  @enforce_keys [:id, :label, :match]
  defstruct [
    :id,
    :label,
    :description,
    :match,
    redact_values?: false
  ]

  @type matcher :: atom() | String.t() | {module(), atom()} | (term() -> boolean())

  @type t :: %__MODULE__{
          id: String.t(),
          label: String.t(),
          description: String.t() | nil,
          match: matcher(),
          redact_values?: boolean()
        }

  @doc "Whether `key` belongs to `namespace`."
  @spec matches?(t(), term()) :: boolean()
  def matches?(%__MODULE__{match: matcher}, key) when is_function(matcher, 1) do
    matcher.(key) == true
  end

  def matches?(%__MODULE__{match: {mod, fun}}, key) when is_atom(mod) and is_atom(fun) do
    apply(mod, fun, [key]) == true
  end

  def matches?(%__MODULE__{match: matcher}, key) when is_atom(matcher) do
    key == matcher or (is_tuple(key) and tuple_size(key) >= 1 and elem(key, 0) == matcher)
  end

  def matches?(%__MODULE__{match: matcher}, key) when is_binary(matcher) do
    is_binary(key) and String.starts_with?(key, matcher)
  end
end
