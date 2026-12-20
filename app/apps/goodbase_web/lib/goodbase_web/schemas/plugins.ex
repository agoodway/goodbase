defmodule GoodBaseWeb.Schemas.Plugins do
  @moduledoc "Account-independent schemas for the plugin transport."
  alias OpenApiSpex.Schema

  @string %Schema{type: :string}
  @strings %Schema{type: :array, items: @string}
  @integer %Schema{type: :integer}
  @boolean %Schema{type: :boolean}
  @object %Schema{type: :object, additionalProperties: true}
  @fields %Schema{
    type: :object,
    additionalProperties: %Schema{type: :string, enum: ~w(string integer boolean)}
  }
  @values %Schema{
    type: :object,
    maxProperties: 32,
    additionalProperties: %Schema{
      oneOf: [%Schema{type: :string, maxLength: 4096}, @integer, @boolean]
    }
  }
  @generation %Schema{type: :string, minLength: 1, maxLength: 128}

  defp record(properties),
    do: %Schema{
      type: :object,
      properties: properties,
      required: Enum.sort(Map.keys(properties)),
      additionalProperties: false
    }

  defp array(schema), do: %Schema{type: :array, items: schema}

  @doc "Closed scalar types for dynamic query fields."
  @spec values() :: Schema.t()
  def values, do: @values

  @doc "Allowed API operations and the pages backed by them."
  @spec discovery() :: Schema.t()
  def discovery do
    page =
      record(%{key: @string, label: @string, order: @integer, read: @string, actions: @strings})

    operation =
      record(%{
        id: @string,
        kind: %Schema{type: :string, enum: ~w(read write)},
        version: @integer,
        input: @fields,
        output: @fields
      })

    plugin =
      record(%{
        id: @string,
        generation: @generation,
        reads: @strings,
        actions: @strings,
        pages: array(page),
        operations: array(operation)
      })

    record(%{data: array(plugin)})
  end

  @doc "Validated output and the binding generation used for dispatch."
  @spec result() :: Schema.t()
  def result, do: record(%{generation: @generation, data: @values})

  @doc "Write precondition and operation-specific input."
  @spec action() :: Schema.t()
  def action, do: record(%{generation: @generation, input: @values})

  @doc "A complete replacement or a disable without configuration."
  @spec change() :: Schema.t()
  def change do
    slot = %Schema{
      oneOf: [
        %Schema{type: :string, enum: ~w(keep clear)},
        record(%{replace: %Schema{type: :string, minLength: 1}})
      ]
    }

    config =
      record(%{
        contract_id: @string,
        settings_version: @integer,
        capabilities: @strings,
        settings: @object,
        secret_refs: %Schema{type: :object, additionalProperties: slot}
      })

    revision = %Schema{type: :integer, minimum: 0, description: "Use zero for an absent binding."}

    %Schema{
      oneOf: [
        record(%{
          revision: revision,
          change: %Schema{type: :string, enum: ~w(enable configure)},
          config: config
        }),
        record(%{revision: revision, change: %Schema{type: :string, enum: ["disable"]}})
      ]
    }
  end

  @doc "Inventory reads include configuration. Writes return a change receipt."
  @spec management(:installed | :show | :update) :: Schema.t()
  def management(action) do
    field = %Schema{
      type: :object,
      required: [:key, :label, :type, :optional, :value],
      additionalProperties: false,
      properties: %{
        key: @string,
        label: @string,
        type: %Schema{type: :string, enum: ~w(string integer boolean)},
        min: @integer,
        max: @integer,
        optional: @boolean,
        value: %Schema{oneOf: [%{@string | nullable: true}, @integer, @boolean]}
      }
    }

    credential =
      record(%{
        key: @string,
        label: @string,
        present: @boolean,
        required: @boolean,
        choices: array(record(%{label: @string, version: @string}))
      })

    state = %{
      plugin_id: @string,
      enabled: @boolean,
      revision: @integer,
      generation: %{@string | nullable: true},
      status: %Schema{type: :string, enum: ~w(disabled ready blocked)},
      contract_id: %{@string | nullable: true},
      settings_version: %{@integer | nullable: true},
      settings: @object,
      capabilities: @strings,
      secret_slots: @strings
    }

    installed =
      record(%{
        version: %{@string | nullable: true},
        contract_id: @string,
        settings_version: @integer,
        fields: @object,
        secret_slots: @object,
        capabilities: @strings,
        workers: array(@object),
        hooks: @strings,
        permissions: @object,
        operations: %{@object | nullable: true},
        missing: %{@object | nullable: true},
        ready: @boolean
      })

    detail =
      record(
        Map.merge(state, %{
          installed: %{installed | nullable: true},
          revision: %{@integer | nullable: true},
          mode: %Schema{type: :string, enum: ~w(account installation)},
          host_managed: @boolean,
          editable: @boolean,
          can_disable: @boolean,
          fields: array(field),
          credentials: array(credential)
        })
      )

    case action do
      :installed ->
        record(%{data: array(detail)})

      :show ->
        record(%{data: detail})

      :update ->
        record(%{data: record(Map.take(state, [:plugin_id, :enabled, :revision, :generation]))})
    end
  end
end
