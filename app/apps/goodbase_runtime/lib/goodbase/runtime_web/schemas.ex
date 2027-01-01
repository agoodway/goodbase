defmodule GoodBase.RuntimeWeb.Schemas do
  @moduledoc "Production Runtime response and shared read parameters."
  alias GoodBase.Runtime.Production.OperationDetail
  alias OpenApiSpex.Schema

  defmodule Response do
    @moduledoc "Production envelope for a complete or partial authorized read."
    require OpenApiSpex

    @string %Schema{type: :string}
    @nullable %Schema{type: :string, nullable: true}
    @count %Schema{type: :integer, minimum: 0, nullable: true}
    @object %Schema{type: :object}
    @db %Schema{
      type: :object,
      nullable: true,
      description:
        "Samples are measured against observed_queries. Incomplete timing sums are null.",
      properties: %{
        observed_queries: @count,
        query_samples: @count,
        total_samples: @count,
        queue_samples: @count,
        decode_samples: @count,
        query_time_us: @count,
        total_time_us: @count,
        queue_time_us: @count,
        decode_time_us: @count,
        top_shape: @nullable,
        top_count: @count
      }
    }

    OpenApiSpex.schema(%{
      title: "RuntimeProductionResponse",
      type: :object,
      required:
        ~w(version ok operation profile schema redaction status request_id deployment runtime_id worktree_id captured_at duration_ms as_of coverage omitted next_cursor data error)a,
      properties: %{
        version: %Schema{type: :integer, enum: [1]},
        ok: %Schema{type: :boolean, enum: [true]},
        operation: %Schema{
          type: :string,
          enum: ~w(nodes observations observation incidents incident)
        },
        profile: %Schema{type: :string, enum: ["production"]},
        schema: %Schema{type: :string, enum: ["runtime.production.v1"]},
        redaction: %Schema{type: :string, enum: ["prod-v1"]},
        status: %Schema{type: :string, enum: ~w(complete partial)},
        request_id: @string,
        deployment: @string,
        runtime_id: @nullable,
        worktree_id: @nullable,
        captured_at: @string,
        duration_ms: %Schema{type: :integer},
        as_of: @string,
        coverage: %Schema{
          type: :object,
          required: [:scope, :complete, :truncated, :gaps],
          properties: %{
            scope: @string,
            complete: %Schema{type: :boolean},
            truncated: %Schema{type: :boolean},
            gaps: %Schema{type: :array, items: @object}
          }
        },
        omitted: %Schema{type: :array, items: @string},
        next_cursor: %Schema{type: :string, nullable: true, maxLength: 2048},
        data: %Schema{
          type: :object,
          properties: %{
            nodes: %Schema{
              type: :array,
              items: %Schema{
                type: :object,
                properties: %{runtime_id: @string, release_id: @string, last_seen: @string}
              }
            },
            observations: %Schema{
              type: :array,
              nullable: true,
              items: %Schema{
                type: :object,
                properties: %{observation_id: @string, action: @string}
              }
            },
            incidents: %Schema{
              type: :array,
              nullable: true,
              items: %Schema{
                type: :object,
                properties: %{incident_id: @string, action: @string, db: @db}
              }
            },
            runtime_id: @nullable,
            release_id: @string,
            observation_id: @string,
            incident_id: @nullable,
            action: @string,
            duration_us: @count,
            db: @db,
            events: %Schema{type: :array, items: @object}
          }
        },
        error: %Schema{type: :object, nullable: true}
      }
    })
  end

  defmodule OperationExamplesResponse do
    @moduledoc "Production envelope for retained examples of one operation."
    require OpenApiSpex

    @string %Schema{type: :string}
    @interval %Schema{type: :array, items: @string, minItems: 2, maxItems: 2}
    @operation %Schema{
      type: :object,
      required: ~w(status name revision build_id duration_us outcome completed_at)a,
      additionalProperties: false,
      properties: %{
        status: %Schema{type: :string, enum: ["complete"]},
        name: @string,
        revision: %Schema{type: :integer, minimum: 1},
        build_id: @string,
        duration_us: %Schema{type: :integer, minimum: 0},
        outcome: %Schema{
          type: :string,
          enum: OperationDetail.outcomes()
        },
        completed_at: @string
      }
    }
    @data %Schema{
      type: :object,
      required: [:requested, :searchable, :examples],
      additionalProperties: false,
      properties: %{
        requested: %{@interval | description: "Requested UTC window: from, to."},
        searchable: %{
          @interval
          | nullable: true,
            description: "Part of the requested UTC window that could be searched, or null."
        },
        examples: %Schema{
          type: :array,
          maxItems: 25,
          items: %Schema{
            type: :object,
            required: [:incident_id, :release_id, :action, :duration_us, :operation],
            additionalProperties: false,
            properties: %{
              incident_id: @string,
              release_id: @string,
              action: @string,
              duration_us: %Schema{
                type: :integer,
                minimum: 0,
                description: "Duration of the enclosing LiveView handler."
              },
              operation: @operation
            }
          }
        }
      }
    }

    @envelope Response.schema()
    @coverage @envelope.properties.coverage

    OpenApiSpex.schema(%{
      @envelope
      | title: "RuntimeOperationExamplesResponse",
        "x-struct": nil,
        properties:
          Map.merge(@envelope.properties, %{
            operation: %Schema{type: :string, enum: ["operation_examples"]},
            schema: %Schema{type: :string, enum: ["runtime.operation_examples.v1"]},
            redaction: %Schema{type: :string, enum: ["prod-operation-v1"]},
            coverage: %{
              @coverage
              | properties: %{
                  @coverage.properties
                  | scope: %Schema{type: :string, enum: ["production_incident"]}
                }
            },
            data: @data
          })
    })
  end

  @label %Schema{type: :string, maxLength: 96, pattern: "^[A-Za-z0-9][A-Za-z0-9_.-]*$"}
  @operation_name %Schema{
    type: :string,
    maxLength: 80,
    pattern: "^[a-z0-9_]+(\\.[a-z0-9_]+)*$"
  }
  @minute %Schema{
    type: :string,
    pattern: "^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:00Z$"
  }
  @headers [
    "X-Runtime-Deployment": [in: :header, required: true, schema: @label],
    "X-Runtime-Reason": [
      in: :header,
      required: true,
      schema: %Schema{type: :string, enum: ~w(incident investigation verification)}
    ],
    "X-Goodbase-Account": [
      in: :header,
      required: true,
      description: "Slug of the account to read.",
      schema: %Schema{type: :string}
    ]
  ]
  @limit [limit: [schema: %Schema{type: :integer, minimum: 1, maximum: 25, default: 10}]]
  @page @limit ++
          [
            action: [schema: @label],
            cursor: [
              schema: %Schema{
                type: :string,
                minLength: 1,
                maxLength: 2048,
                pattern: "^[A-Za-z0-9_.-]+$"
              }
            ]
          ]
  @node [
    node: [
      in: :path,
      required: true,
      schema: %Schema{type: :string, pattern: "^ri_[0-9a-f]{32}$"}
    ]
  ]

  @doc "Describe a read with its authentication and its exact filter set."
  @spec operation(atom(), String.t()) :: keyword()
  def operation(name, summary) do
    [
      summary: summary,
      description:
        "Requires HTTPS and a superadmin's OAuth access token with exactly api:read, whose login a superadmin has approved for this account. Everyone else is refused, including the account's owner, service accounts and admin API keys.",
      parameters: headers(name) ++ parameters(name),
      responses: [
        ok: {"Production read", "application/json", response(name)},
        bad_request: "Invalid request or cursor",
        unauthorized: "Invalid credentials",
        forbidden: "Read denied",
        not_found: "Unavailable resource",
        not_acceptable: "JSON required",
        conflict: "Incompatible version",
        too_many_requests: "Read limit reached",
        service_unavailable: "Production read unavailable",
        gateway_timeout: "Deadline expired"
      ]
    ]
  end

  defp response(:operation_examples), do: OperationExamplesResponse
  defp response(_), do: Response

  defp headers(:operation_examples) do
    put_in(@headers, [:"X-Runtime-Reason", :schema], %Schema{
      type: :string,
      enum: ["investigation"]
    })
  end

  defp headers(_), do: @headers

  defp parameters(:nodes), do: @limit
  defp parameters(:observations), do: @node ++ @page

  defp parameters(:observation),
    do:
      @node ++
        [
          id: [
            in: :path,
            required: true,
            schema: %Schema{type: :string, pattern: "^obs_[0-9a-f]{32}_[0-9a-f]{32}$"}
          ]
        ]

  defp parameters(:incidents),
    do: @page ++ [occurrence: [schema: %Schema{type: :string, format: :uuid}]]

  defp parameters(:incident),
    do: [
      id: [
        in: :path,
        required: true,
        schema: %Schema{type: :string, pattern: "^inc_[0-9a-f]{32}$"}
      ]
    ]

  defp parameters(:operation_examples) do
    @limit ++
      [
        operation: [
          required: true,
          description: "Operation name, such as members.invite.",
          schema: @operation_name
        ],
        revision: [
          required: true,
          schema: %Schema{type: :integer, minimum: 1, maximum: 2_147_483_647}
        ],
        outcome: [schema: %Schema{type: :string, enum: OperationDetail.outcomes()}],
        build: [
          description:
            "Core build label. Omit it to search every build. Percent-encode a plus sign as %2B.",
          schema: %Schema{type: :string, maxLength: 128, pattern: "^[A-Za-z0-9_.:@+-]+$"}
        ],
        from: [required: true, description: "Inclusive UTC minute.", schema: @minute],
        to: [
          required: true,
          description:
            "Exclusive UTC minute, at most seven days after from and not in the future.",
          schema: @minute
        ],
        cursor: [
          schema: %Schema{
            type: :string,
            minLength: 1,
            maxLength: 2048,
            pattern: "^[A-Za-z0-9_-]+$"
          }
        ]
      ]
  end
end
