defmodule GoodBase.Support.Responders.Grok do
  @moduledoc """
  Built-in `GoodBase.Support.Responder` calling xAI's Grok API (or any
  OpenAI-compatible `/chat/completions` endpoint) over `Req`.

  Supports SSE token streaming (`on_chunk`), multi-round tool calling for
  `create_support_ticket`, `capture_visitor_email`, `escalate_to_human`, and
  product-provided tools from `GoodBase.Support.ResponderContext`, plus
  injectable `req_options` for `Req.Test`.
  """
  @behaviour GoodBase.Support.Responder

  alias GoodBase.Repo
  alias GoodBase.Support.{Message, ResponderContext, Session}

  @default_base_url "https://api.x.ai/v1"
  @default_model "grok-4-fast-non-reasoning"
  @default_max_tool_rounds 3
  @default_timeout_ms 30_000
  @default_history_limit 30

  @default_system_prompt """
  You are a concise, helpful customer support assistant.
  Answer questions clearly based on the conversation.
  If the customer asks to open a support ticket or reports an issue that needs
  follow-up, call `create_support_ticket`. For anonymous visitors without an
  email on file, ask for their email first and call `capture_visitor_email`
  before creating the ticket.
  If the customer asks to speak to a human or you cannot resolve the issue,
  call `escalate_to_human`.
  """

  @impl true
  @doc "Runs a Grok chat-completions turn with optional SSE streaming and tool calls."
  @spec respond(Message.t(), GoodBase.Support.Responder.context()) ::
          {:ok, GoodBase.Support.Responder.action()} | {:error, term()}
  def respond(_trigger_message, context) do
    opts = context.opts
    api_key = Keyword.get(opts, :api_key)

    if is_binary(api_key) and api_key != "" do
      extra_tools = ResponderContext.extra_tools(context.session, context.user, context.account)
      messages = build_messages(context)
      tools = built_in_tool_schemas() ++ Enum.map(extra_tools, &to_openai_tool/1)

      state = %{
        session: context.session,
        extra_tools: Map.new(extra_tools, &{&1.name, &1}),
        pending_action: nil,
        usage: %{}
      }

      max_rounds = Keyword.get(opts, :max_tool_rounds, @default_max_tool_rounds)
      run_loop(messages, tools, context, state, max_rounds)
    else
      {:error, :missing_api_key}
    end
  end

  defp run_loop(_messages, _tools, _context, %{pending_action: {:handoff, reason}} = state, 0) do
    {:ok, {:handoff, reason, "I've connected you with human support.", %{"usage" => state.usage}}}
  end

  defp run_loop(_messages, _tools, _context, _state, 0) do
    {:error, :max_tool_rounds_exceeded}
  end

  defp run_loop(messages, tools, context, state, rounds_left) do
    case call_api(messages, tools, context) do
      {:ok, %{content: content, tool_calls: [], usage: usage}} ->
        final_usage = merge_usage(state.usage, usage)
        finalize_response(content, state.pending_action, final_usage, context.opts)

      {:ok, %{content: content, tool_calls: tool_calls, usage: usage}} ->
        assistant_msg = %{
          "role" => "assistant",
          "content" => if(content == "", do: nil, else: content),
          "tool_calls" =>
            Enum.map(tool_calls, fn tc ->
              %{
                "id" => tc.id,
                "type" => "function",
                "function" => %{"name" => tc.name, "arguments" => tc.arguments}
              }
            end)
        }

        {tool_msgs, next_state} =
          Enum.map_reduce(tool_calls, %{state | usage: merge_usage(state.usage, usage)}, fn tc,
                                                                                            acc ->
            {result_map, acc} = execute_tool(tc, acc)

            tool_msg = %{
              "role" => "tool",
              "tool_call_id" => tc.id,
              "content" => Jason.encode!(result_map)
            }

            {tool_msg, acc}
          end)

        run_loop(
          messages ++ [assistant_msg | tool_msgs],
          tools,
          context,
          next_state,
          rounds_left - 1
        )

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp finalize_response(content, pending_action, usage, opts) do
    text = String.trim(content || "")
    meta = %{"model" => Keyword.get(opts, :model, @default_model), "usage" => usage}

    case pending_action do
      nil ->
        if text == "", do: {:ok, :noop}, else: {:ok, {:reply, text, meta}}

      {:create_ticket, ticket_attrs} ->
        reply =
          if text == "",
            do: "I've created a support ticket for you and our team will follow up shortly.",
            else: text

        {:ok, {:create_ticket, ticket_attrs, reply, meta}}

      {:handoff, reason} ->
        reply =
          if text == "",
            do: "I've handed this conversation over to a human support operator.",
            else: text

        {:ok, {:handoff, reason, reply, meta}}
    end
  end

  defp execute_tool(%{name: "capture_visitor_email", arguments: raw_args}, state) do
    with {:ok, args} <- decode_args(raw_args),
         email when is_binary(email) <- args["email"] do
      update_visitor_contact(state, email, args["name"])
    else
      _ -> {%{ok: false, reason: "invalid_email"}, state}
    end
  end

  defp execute_tool(%{name: "create_support_ticket", arguments: raw_args}, state) do
    with {:ok, args} <- decode_args(raw_args),
         subject when is_binary(subject) <- args["subject"],
         description when is_binary(description) <- args["description"] do
      queue_support_ticket(state, subject, description, args["priority"])
    else
      _ -> {%{ok: false, reason: "invalid_arguments"}, state}
    end
  end

  defp execute_tool(%{name: "escalate_to_human", arguments: raw_args}, state) do
    reason =
      case decode_args(raw_args) do
        {:ok, %{"reason" => r}} when is_binary(r) and r != "" -> r
        _ -> "Customer requested human support"
      end

    {%{ok: true, status: "handoff_queued"}, %{state | pending_action: {:handoff, reason}}}
  end

  defp execute_tool(%{name: name, arguments: raw_args}, state) do
    case Map.get(state.extra_tools, name) do
      %{execute: fun} -> run_extra_tool(fun, raw_args, state)
      nil -> {%{ok: false, error: "unknown_tool"}, state}
    end
  end

  defp update_visitor_contact(state, email, name) do
    changes = maybe_put_visitor_name(%{visitor_email: String.trim(email)}, name)

    case state.session |> Session.transition_changeset(changes) |> Repo.update() do
      {:ok, updated} -> {%{ok: true, email: updated.visitor_email}, %{state | session: updated}}
      {:error, _changeset} -> {%{ok: false, reason: "invalid_email"}, state}
    end
  end

  defp maybe_put_visitor_name(map, name) when is_binary(name) and name != "",
    do: Map.put(map, :visitor_name, String.trim(name))

  defp maybe_put_visitor_name(map, _), do: map

  defp queue_support_ticket(state, subject, description, priority) do
    has_contact? =
      not is_nil(state.session.user_id) or
        (is_binary(state.session.visitor_email) and state.session.visitor_email != "")

    if has_contact? do
      ticket_attrs = %{
        subject: String.trim(subject),
        description: String.trim(description),
        priority: priority || "normal"
      }

      {%{ok: true, status: "ticket_queued", subject: ticket_attrs.subject},
       %{state | pending_action: {:create_ticket, ticket_attrs}}}
    else
      {%{
         ok: false,
         reason: "email_required",
         message:
           "Ask the visitor for their email address, then call capture_visitor_email before creating a ticket."
       }, state}
    end
  end

  defp run_extra_tool(fun, raw_args, state) do
    with {:ok, args} <- decode_args(raw_args),
         {:ok, map} when is_map(map) <- fun.(args) do
      {map, state}
    else
      {:error, err} when is_atom(err) or is_binary(err) ->
        {%{ok: false, error: inspect(err)}, state}

      {:error, _} ->
        {%{ok: false, error: "invalid_json"}, state}

      other ->
        {%{ok: false, error: inspect(other)}, state}
    end
  end

  defp call_api(messages, tools, context) do
    opts = context.opts
    base_url = Keyword.get(opts, :base_url, @default_base_url) |> String.trim_trailing("/")
    model = Keyword.get(opts, :model, @default_model)
    api_key = Keyword.fetch!(opts, :api_key)
    timeout_ms = Keyword.get(opts, :timeout_ms, @default_timeout_ms)
    stream? = Keyword.get(opts, :stream, true)
    req_options = Keyword.get(opts, :req_options, [])

    body = %{
      "model" => model,
      "messages" => messages,
      "tools" => tools,
      "stream" => stream?
    }

    base_req =
      [
        url: base_url <> "/chat/completions",
        headers: [{"authorization", "Bearer #{api_key}"}],
        json: body,
        receive_timeout: timeout_ms,
        retry: false
      ] ++ req_options

    if stream? do
      call_streaming(base_req, context.on_chunk)
    else
      call_non_streaming(base_req)
    end
  end

  defp call_non_streaming(req_opts) do
    case Req.post(req_opts) do
      {:ok, %Req.Response{status: 200, body: %{"choices" => [choice | _]} = body}} ->
        msg = choice["message"] || %{}

        tool_calls =
          msg
          |> Map.get("tool_calls", [])
          |> List.wrap()
          |> Enum.map(fn tc ->
            %{
              id: tc["id"],
              name: get_in(tc, ["function", "name"]),
              arguments: get_in(tc, ["function", "arguments"]) || "{}"
            }
          end)

        {:ok,
         %{
           content: msg["content"] || "",
           tool_calls: tool_calls,
           usage: body["usage"] || %{}
         }}

      {:ok, %Req.Response{status: status, body: body}} ->
        {:error, {:http_error, status, body}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp call_streaming(req_opts, on_chunk) do
    acc_init = %{
      buffer: "",
      content_parts: [],
      tool_calls: %{},
      usage: %{},
      raw_body: []
    }

    into_fun = fn {:data, chunk}, {req, resp} ->
      acc = Req.Response.get_private(resp, :sse_acc, acc_init)

      next_acc =
        if resp.status == 200 do
          consume_sse(acc, chunk, on_chunk)
        else
          %{acc | raw_body: [chunk | acc.raw_body]}
        end

      {:cont, {req, Req.Response.put_private(resp, :sse_acc, next_acc)}}
    end

    case Req.post(Keyword.put(req_opts, :into, into_fun)) do
      {:ok, %Req.Response{status: 200} = resp} ->
        acc = Req.Response.get_private(resp, :sse_acc, acc_init)
        acc = flush_sse_buffer(acc, on_chunk)

        tool_calls =
          acc.tool_calls
          |> Enum.sort_by(fn {idx, _} -> idx end)
          |> Enum.map(fn {_idx, tc} -> tc end)

        {:ok,
         %{
           content: acc.content_parts |> Enum.reverse() |> IO.iodata_to_binary(),
           tool_calls: tool_calls,
           usage: acc.usage
         }}

      {:ok, %Req.Response{status: status} = resp} ->
        acc = Req.Response.get_private(resp, :sse_acc, acc_init)
        raw = acc.raw_body |> Enum.reverse() |> IO.iodata_to_binary()
        {:error, {:http_error, status, raw}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp consume_sse(acc, chunk, on_chunk) when is_binary(chunk) do
    combined = acc.buffer <> chunk
    lines = String.split(combined, ~r/\r?\n/)
    {complete, [remainder]} = Enum.split(lines, -1)

    next = Enum.reduce(complete, %{acc | buffer: remainder}, &process_sse_line(&1, &2, on_chunk))
    next
  end

  defp flush_sse_buffer(%{buffer: ""} = acc, _on_chunk), do: acc

  defp flush_sse_buffer(%{buffer: line} = acc, on_chunk) do
    process_sse_line(line, %{acc | buffer: ""}, on_chunk)
  end

  defp process_sse_line("data: [DONE]", acc, _on_chunk), do: acc

  defp process_sse_line("data: " <> json, acc, on_chunk) do
    case Jason.decode(String.trim(json)) do
      {:ok, payload} -> apply_sse_payload(acc, payload, on_chunk)
      {:error, _} -> acc
    end
  end

  defp process_sse_line(_other, acc, _on_chunk), do: acc

  defp apply_sse_payload(acc, payload, on_chunk) do
    acc =
      case payload["usage"] do
        %{} = usage -> %{acc | usage: usage}
        _ -> acc
      end

    case payload["choices"] do
      [%{"delta" => %{} = delta} | _] ->
        acc
        |> apply_content_delta(delta["content"], on_chunk)
        |> apply_tool_call_deltas(delta["tool_calls"])

      _ ->
        acc
    end
  end

  defp apply_content_delta(acc, chunk, on_chunk) when is_binary(chunk) and chunk != "" do
    on_chunk.(chunk)
    %{acc | content_parts: [chunk | acc.content_parts]}
  end

  defp apply_content_delta(acc, _chunk, _on_chunk), do: acc

  defp apply_tool_call_deltas(acc, deltas) when is_list(deltas) do
    tool_calls =
      Enum.reduce(deltas, acc.tool_calls, fn delta, map ->
        idx = delta["index"] || 0
        existing = Map.get(map, idx, %{id: nil, name: "", arguments: ""})
        func = delta["function"] || %{}

        updated = %{
          id: delta["id"] || existing.id,
          name: existing.name <> (func["name"] || ""),
          arguments: existing.arguments <> (func["arguments"] || "")
        }

        Map.put(map, idx, updated)
      end)

    %{acc | tool_calls: tool_calls}
  end

  defp apply_tool_call_deltas(acc, _), do: acc

  defp build_messages(context) do
    base_prompt = Keyword.get(context.opts, :system_prompt, @default_system_prompt)

    addendum =
      ResponderContext.system_prompt_addendum(context.session, context.user, context.account)

    system_content =
      [base_prompt, addendum, session_summary(context)]
      |> Enum.reject(&(is_nil(&1) or &1 == ""))
      |> Enum.join("\n\n")

    history_limit = Keyword.get(context.opts, :history_limit, @default_history_limit)

    history =
      context.messages
      |> Enum.take(-history_limit)
      |> Enum.flat_map(fn
        %Message{sender_type: :customer, body: body} ->
          [%{"role" => "user", "content" => body}]

        %Message{sender_type: type, body: body} when type in [:bot, :admin] ->
          [%{"role" => "assistant", "content" => body}]

        %Message{sender_type: :system, body: body} ->
          [%{"role" => "system", "content" => "Session event: #{body}"}]
      end)

    [%{"role" => "system", "content" => system_content} | history]
  end

  defp session_summary(%{session: session, user: user, account: account}) do
    parts = [
      if(user, do: "Signed-in user: #{user.email}", else: "Anonymous visitor"),
      if(account, do: "Account: #{account.name} (#{account.slug})"),
      if(session.visitor_email,
        do: "Email on file: #{session.visitor_email}",
        else: "No email on file"
      )
    ]

    "Session context: " <> (parts |> Enum.reject(&is_nil/1) |> Enum.join("; "))
  end

  defp built_in_tool_schemas do
    [
      %{
        "type" => "function",
        "function" => %{
          "name" => "create_support_ticket",
          "description" =>
            "Create a support ticket linked to this chat session when an issue needs follow-up by the support team.",
          "parameters" => %{
            "type" => "object",
            "properties" => %{
              "subject" => %{
                "type" => "string",
                "description" => "Short ticket subject (max 200 chars)"
              },
              "description" => %{
                "type" => "string",
                "description" => "Summary of the user's issue and relevant details"
              },
              "priority" => %{
                "type" => "string",
                "enum" => ["low", "normal", "high", "urgent"],
                "description" => "Ticket priority"
              }
            },
            "required" => ["subject", "description"]
          }
        }
      },
      %{
        "type" => "function",
        "function" => %{
          "name" => "capture_visitor_email",
          "description" =>
            "Store an anonymous visitor's email address (and optional name) on this chat session.",
          "parameters" => %{
            "type" => "object",
            "properties" => %{
              "email" => %{"type" => "string", "description" => "The visitor's email address"},
              "name" => %{"type" => "string", "description" => "Optional visitor name"}
            },
            "required" => ["email"]
          }
        }
      },
      %{
        "type" => "function",
        "function" => %{
          "name" => "escalate_to_human",
          "description" => "Transfer this chat session to a human support operator.",
          "parameters" => %{
            "type" => "object",
            "properties" => %{
              "reason" => %{"type" => "string", "description" => "Why human assistance is needed"}
            },
            "required" => ["reason"]
          }
        }
      }
    ]
  end

  defp to_openai_tool(%{name: name, description: desc, parameters: params}) do
    %{
      "type" => "function",
      "function" => %{
        "name" => name,
        "description" => desc,
        "parameters" => params
      }
    }
  end

  defp decode_args(raw) when is_binary(raw), do: Jason.decode(raw)
  defp decode_args(map) when is_map(map), do: {:ok, map}
  defp decode_args(_), do: {:error, :invalid}

  defp merge_usage(a, b) when is_map(a) and is_map(b) do
    Map.merge(a, b, fn
      _k, v1, v2 when is_integer(v1) and is_integer(v2) -> v1 + v2
      _k, _v1, v2 -> v2
    end)
  end
end
