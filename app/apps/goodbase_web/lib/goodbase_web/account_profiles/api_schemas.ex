defmodule GoodBaseWeb.AccountProfiles.ApiSchemas do
  @moduledoc "Shared OpenAPI inputs and responses for account profile controls."
  alias GoodBase.AccountProfiles.{Command, Query}
  alias GoodBaseWeb.Schemas.ErrorResponse
  alias OpenApiSpex.Schema

  @string %Schema{type: :string}
  @id %Schema{type: :string, format: :uuid}
  @object %Schema{type: :object, additionalProperties: true}
  @page %Schema{type: :integer, minimum: 1, maximum: 1_000_000}
  @size %Schema{type: :integer, minimum: 1, maximum: 100}
  @shared %{key: @string, profile_id: @id, account_id: @id, page: @page}
  @errors [
    unauthorized: {"Missing credential", "application/json", ErrorResponse},
    forbidden:
      {"Insufficient permission, scope or disabled operation", "application/json", ErrorResponse},
    not_found: {"Unknown target", "application/json", ErrorResponse},
    conflict: {"Stale preview, preview the change again", "application/json", ErrorResponse},
    unprocessable_entity: {"Invalid inputs", "application/json", ErrorResponse}
  ]

  @doc "Describe a paged operator query."
  def query do
    %Schema{
      type: :object,
      additionalProperties: false,
      required: [:action],
      properties:
        Map.merge(@shared, %{
          action: %Schema{type: :string, enum: Query.actions()},
          search: @string,
          page_size: @size,
          unreviewed: %Schema{type: :boolean}
        }),
      example: %{action: "list_operations", page_size: 10}
    }
  end

  @doc "Describe the command fields and require the preview token for application."
  def command(apply?) do
    properties =
      Map.merge(@shared, %{
        action: %Schema{type: :string, enum: Command.actions()},
        label: @string,
        reason: @string,
        account_ids: %Schema{type: :array, items: @id},
        replacement_id: @id,
        retain_keys: %Schema{type: :array, items: @string},
        internal: %Schema{type: :boolean},
        expires_at: %Schema{type: :string, format: :"date-time"},
        values: @object,
        value: %Schema{description: "JSON value matching the declared key"}
      })

    example = %{action: "set_global", key: "api", value: "read_only"}

    %Schema{
      type: :object,
      additionalProperties: false,
      properties: if(apply?, do: Map.put(properties, :token, @string), else: properties),
      required: if(apply?, do: [:action, :token], else: [:action]),
      example: if(apply?, do: Map.put(example, :token, "preview-token"), else: example)
    }
  end

  @doc "Declare the supported read actions, pagination and key filter."
  def parameters(actions) do
    [
      action: [
        in: :query,
        schema: %Schema{type: :string, enum: actions, default: hd(actions)},
        description: "View to return"
      ],
      page: [in: :query, schema: @page, description: "One-based page"],
      page_size: [in: :query, schema: @size, description: "Rows per page"],
      key: [in: :query, type: :string, description: "Filter by exact key"]
    ]
  end

  defmodule Page do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AccountProfilePage",
      type: :object,
      required: [:total, :items],
      properties: %{
        total: %Schema{type: :integer},
        items: %Schema{type: :array, items: %Schema{type: :object, additionalProperties: true}}
      }
    })
  end

  defmodule Preview do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AccountProfilePreview",
      type: :object,
      required: [:token, :diffs, :affected_count],
      properties: %{
        token: %Schema{type: :string},
        diffs: %Schema{type: :array, items: %Schema{type: :object, additionalProperties: true}},
        affected_count: %Schema{type: :integer},
        total: %Schema{type: :integer},
        warnings: %Schema{type: :array, items: %Schema{type: :string}}
      }
    })
  end

  defmodule Result do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AccountProfileResult",
      type: :object,
      additionalProperties: true
    })
  end

  @doc "Declare a named result schema and shared error responses."
  def responses(:page), do: responses(Page)
  def responses(:preview), do: responses(Preview)
  def responses(:object), do: responses(Result)
  def responses(schema), do: [ok: {"Result", "application/json", schema}] ++ @errors
end
