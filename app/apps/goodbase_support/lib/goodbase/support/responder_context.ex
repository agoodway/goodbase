defmodule GoodBase.Support.ResponderContext do
  @moduledoc """
  Optional product-level hook for customizing the built-in Grok responder
  without editing `apps/goodbase_support`.

  Configure with:

      config :goodbase_support, :responder_context_provider, MyApp.SupportBotContext
  """

  alias GoodBase.Accounts.{Account, User}
  alias GoodBase.Support.Session

  @type tool_spec :: %{
          name: String.t(),
          description: String.t(),
          parameters: map(),
          execute: (map() -> {:ok, map()} | {:error, term()})
        }

  @doc "Optional extra instructions or product docs appended to the responder system prompt."
  @callback system_prompt_addendum(Session.t(), User.t() | nil, Account.t() | nil) ::
              String.t() | nil

  @doc "Optional read-only product tools exposed to the responder."
  @callback extra_tools(Session.t(), User.t() | nil, Account.t() | nil) :: [tool_spec()]

  @optional_callbacks system_prompt_addendum: 3, extra_tools: 3

  @doc "Returns the configured addendum string, or `nil`."
  @spec system_prompt_addendum(Session.t(), User.t() | nil, Account.t() | nil) :: String.t() | nil
  def system_prompt_addendum(session, user, account) do
    with mod when not is_nil(mod) <- provider(),
         true <- function_exported?(mod, :system_prompt_addendum, 3) do
      mod.system_prompt_addendum(session, user, account)
    else
      _ -> nil
    end
  end

  @doc "Returns configured extra tool specs, or `[]`."
  @spec extra_tools(Session.t(), User.t() | nil, Account.t() | nil) :: [tool_spec()]
  def extra_tools(session, user, account) do
    with mod when not is_nil(mod) <- provider(),
         true <- function_exported?(mod, :extra_tools, 3) do
      mod.extra_tools(session, user, account)
    else
      _ -> []
    end
  end

  defp provider do
    case Application.get_env(:goodbase_support, :responder_context_provider) do
      mod when is_atom(mod) and not is_nil(mod) and not is_boolean(mod) ->
        if Code.ensure_loaded?(mod), do: mod, else: nil

      _ ->
        nil
    end
  end
end
