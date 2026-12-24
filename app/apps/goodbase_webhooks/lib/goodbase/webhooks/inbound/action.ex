defmodule GoodBase.Webhooks.Inbound.Action do
  @moduledoc """
  Makes a `Jido.Action` an inbound webhook handler. Add it after `use Jido.Action`
  and list the module under `config :goodbase_webhooks, GoodBase.Webhooks.Inbound,
  handlers: [...]` like any other handler:

      defmodule MyApp.Webhooks.CreateContact do
        use Jido.Action,
          name: "create_contact",
          description: "Create a contact",
          schema: [
            email: [type: :string, required: true],
            name: [type: :string, required: true]
          ]

        use GoodBase.Webhooks.Inbound.Action,
          key: "create_contact",
          scope: :account,
          verifier: :bearer,
          permissions: ["contacts:create"]

        @impl Jido.Action
        def run(params, context), do: MyApp.Contacts.create(context.scope, params)
      end

  Jido supplies `name/0` and `description/0` (required here). Options are those of
  `GoodBase.Webhooks.Inbound.Handler` except `:name` and `:description`, plus
  `:permissions`, the exact permissions an account event's service account grant
  must carry (required for `:account` and `:both`, rejected for `:installation`).

  By default the decoded JSON object's top-level keys that match the action's
  declared input fields become its params. Implement `transform/1` to reshape a
  provider payload instead. `context.scope` is the bound service account's scope
  for account events and `nil` for installation events; `context.webhook` holds
  the stored event's `event_id`, `endpoint_id`, `external_id`, `event_type` and
  `received_at`.

  Each attempt runs the action once, in the job process, with Jido retries
  disabled. The webhook retry policy applies to execution failures; input and
  authorization failures fail permanently. Jido directives are never executed.
  """

  alias GoodBase.Webhooks.Inbound.{ActionAuthority, Handler}

  @type field_map :: [{String.t(), atom() | String.t()}]

  @doc """
  Maps the stored event (with decoded `payload`) to action params, ignores it, or
  rejects it permanently. Keep it deterministic and free of writes and IO.
  """
  @callback transform(event :: map()) :: {:ok, map()} | :ignore | {:error, term()}
  @doc "See `c:GoodBase.Webhooks.Inbound.Handler.verify/3`."
  @callback verify(Plug.Conn.t(), binary(), [String.t()]) ::
              :ok | {:ok, map()} | {:error, atom()}
  @doc "See `c:GoodBase.Webhooks.Inbound.Handler.extract_metadata/2`."
  @callback extract_metadata(Plug.Conn.t(), map() | nil) :: map()
  @doc "See `c:GoodBase.Webhooks.Inbound.Handler.handle_challenge/3`."
  @callback handle_challenge(Plug.Conn.t(), binary(), map() | nil) ::
              Handler.challenge_result()

  @optional_callbacks transform: 1, verify: 3

  defmacro __using__(opts) do
    key = Keyword.fetch!(opts, :key)
    scope = Keyword.get(opts, :scope, :installation)
    verifier = Keyword.get(opts, :verifier, :standard_webhooks)
    permissions = Keyword.get(opts, :permissions, [])

    quote do
      @behaviour unquote(__MODULE__)

      @doc "Stable inbound webhook handler key stored on endpoints and events."
      def key, do: unquote(key)
      @doc "Inbound receiver scope: `:installation`, `:account` or `:both`."
      def scope, do: unquote(scope)
      @doc "Verification strategy pinned by this inbound action."
      def verifier, do: unquote(Macro.escape(verifier))
      @doc "Inbound action declaration read by the handler catalog."
      def __inbound_action__, do: %{permissions: unquote(permissions)}

      @impl unquote(__MODULE__)
      def extract_metadata(_conn, _payload), do: %{}

      @impl unquote(__MODULE__)
      def handle_challenge(_conn, _raw_body, _payload), do: :continue

      defoverridable extract_metadata: 2, handle_challenge: 3

      @doc "Runs this action for a stored inbound webhook event."
      def handle_event(event) do
        unquote(__MODULE__).handle_event(__MODULE__, event, &Jido.Exec.run/4)
      end
    end
  end

  @doc "True when `module` was declared with `use GoodBase.Webhooks.Inbound.Action`."
  @spec action?(module()) :: boolean()
  def action?(module) when is_atom(module) do
    Code.ensure_loaded?(module) and function_exported?(module, :__inbound_action__, 0)
  end

  @doc "The exact permissions the action declared for account events."
  @spec permissions(module()) :: [String.t()]
  def permissions(module), do: module.__inbound_action__().permissions

  @doc """
  Maps an action's top-level input schema to `[{json_key, declared_key}]`.
  Supports NimbleOptions keyword schemas, Zoi objects and structs with listed
  fields, and `[]`. Rejects wildcards, unions, opaque shapes, plain JSON Schema
  maps (Jido does not validate them at runtime) and keys declared both as an
  atom and as a string.
  """
  @spec fields(term()) :: {:ok, field_map()} | {:error, String.t()}
  def fields([]), do: {:ok, []}

  def fields(schema) when is_list(schema) do
    cond do
      not Keyword.keyword?(schema) -> {:error, "input schema is not a keyword list"}
      Keyword.has_key?(schema, :*) -> {:error, "wildcard input keys are not supported"}
      true -> pairs(Keyword.keys(schema))
    end
  end

  def fields(%{__struct__: Zoi.Types.Map, fields: fields}) when is_list(fields),
    do: pairs(Enum.map(fields, &elem(&1, 0)))

  def fields(%{__struct__: Zoi.Types.Map, fields: fields}) when is_map(fields),
    do: pairs(Map.keys(fields))

  def fields(%{__struct__: Zoi.Types.Struct, coerce: true, fields: fields}) when is_list(fields),
    do: pairs(Enum.map(fields, &elem(&1, 0)))

  def fields(%{__struct__: Zoi.Types.Struct, coerce: true, fields: fields}) when is_map(fields),
    do: pairs(Map.keys(fields))

  def fields(%{__struct__: Zoi.Types.Struct}),
    do: {:error, "Zoi.struct input schemas must set coerce: true"}

  def fields(%{__struct__: Zoi.Types.Union}),
    do: {:error, "top-level union input schemas are not supported"}

  def fields(%{"type" => _}),
    do: {:error, "plain JSON Schema inputs are not validated by Jido and are not supported"}

  def fields(_schema), do: {:error, "input schema has no enumerable top-level fields"}

  defp pairs(keys) do
    cond do
      not Enum.all?(keys, &(is_atom(&1) or is_binary(&1))) ->
        {:error, "input keys must be atoms or strings"}

      Enum.any?(keys, &(&1 in [:*, "*"])) ->
        {:error, "wildcard input keys are not supported"}

      true ->
        pairs = Enum.map(keys, &{to_string(&1), &1})
        names = Enum.map(pairs, &elem(&1, 0))

        case names -- Enum.uniq(names) do
          [] -> {:ok, pairs}
          [dup | _] -> {:error, "input key #{inspect(dup)} is declared more than once"}
        end
    end
  end

  @doc """
  Authorizes, maps and runs `module` for a stored `event` with `run`
  (`Jido.Exec.run/4` in production), translating the result into the
  `GoodBase.Webhooks.Inbound.Handler` contract.
  """
  @spec handle_event(module(), map(), function()) :: Handler.handle_result()
  def handle_event(module, event, run) do
    with {:ok, scope} <- ActionAuthority.scope_for(module, event),
         {:ok, params} <- params(module, event) do
      execute(module, params, context(scope, event), run)
    end
  end

  defp context(scope, event) do
    %{
      scope: scope,
      webhook: %{
        event_id: event.id,
        endpoint_id: event.endpoint_id,
        external_id: event.external_id,
        event_type: event.event_type,
        received_at: event.received_at
      }
    }
  end

  defp params(module, event) do
    {:ok, fields} = fields(module.schema())

    if function_exported?(module, :transform, 1) do
      event |> module.transform() |> transformed(fields)
    else
      project(event.payload, fields)
    end
  end

  defp project(_payload, []), do: {:ok, %{}}

  defp project(payload, fields) when is_map(payload) do
    {:ok,
     for {json, key} <- fields, Map.has_key?(payload, json), into: %{} do
       {key, Map.fetch!(payload, json)}
     end}
  end

  defp project(_payload, _fields),
    do: {:error, :permanent, "payload is not a JSON object"}

  defp transformed({:ok, params}, fields) when is_map(params) and not is_struct(params) do
    declared = MapSet.new(fields, &elem(&1, 1))

    case Enum.reject(Map.keys(params), &MapSet.member?(declared, &1)) do
      [] -> {:ok, params}
      extra -> {:error, :permanent, "transform returned undeclared keys #{inspect(extra)}"}
    end
  end

  defp transformed(:ignore, _fields), do: :ignore

  defp transformed({:error, reason}, _fields),
    do: {:error, :permanent, "transform rejected the event: #{inspect(reason)}"}

  defp transformed(other, _fields),
    do: {:error, :permanent, "transform returned an unsupported result: #{inspect(other)}"}

  @run_opts [max_retries: 0, timeout: 0, telemetry: :silent, log_level: :emergency]

  defp execute(module, params, context, run) do
    case run.(module, params, context, @run_opts) do
      {:ok, _result} ->
        :ok

      {:ok, _result, _directives} ->
        {:error, :permanent, "action returned directives, which inbound webhooks do not run"}

      {:error, reason, _directives} ->
        failure(reason)

      {:error, reason} ->
        failure(reason)

      other ->
        {:error, :permanent, "unexpected action result #{inspect(other, limit: 3)}"}
    end
  end

  # Jido's validation messages quote the rejected values, so only the field
  # name is kept for input errors.
  defp failure(%{__struct__: Jido.Action.Error.InvalidInputError} = error) do
    field = Map.get(error, :field)
    suffix = if field, do: " (field #{inspect(field)})", else: ""
    {:error, :permanent, "action input failed validation#{suffix}"}
  end

  defp failure(%{__struct__: Jido.Action.Error.ConfigurationError} = error),
    do: {:error, :permanent, Exception.message(error)}

  defp failure(%{__struct__: _} = error) when is_exception(error),
    do: {:error, Exception.message(error)}

  defp failure(reason), do: {:error, reason}
end
