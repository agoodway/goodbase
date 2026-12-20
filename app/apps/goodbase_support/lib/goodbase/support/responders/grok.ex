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

  alias GoodBase.{Repo, Spending}
  alias GoodBase.Support.{Message, ResponderContext, Session}
  alias GoodBase.Support.Paid.{GrokAdapter, Turn}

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
  def respond(trigger, context) do
    case Turn.prepare(trigger, context) do
      {:ok, paid} ->
        respond_with(Map.merge(context, %{paid: paid, round: 0, trigger_id: trigger.id}))

      status when status in [:completed, :in_progress] ->
        {:ok, :noop}

      error ->
        error
    end
  end

  defp respond_with(context) do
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

      try do
        run_loop(messages, tools, context, state, max_rounds)
      catch
        :in_progress -> {:ok, :noop}
        :tool_unavailable -> {:error, :unavailable}
      end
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
      :in_progress ->
        {:ok, :noop}

      {:ok, %{failed: true}} ->
        {:error, :unavailable}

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
          Enum.map_reduce(
            Enum.with_index(tool_calls),
            %{state | usage: merge_usage(state.usage, usage)},
            fn {tc, index}, acc ->
              {result_map, acc} = tool_step(tc, index, context, acc)

              tool_msg = %{
                "role" => "tool",
                "tool_call_id" => tc.id,
                "content" => Jason.encode!(result_map)
              }

              {tool_msg, acc}
            end
          )

        run_loop(
          messages ++ [assistant_msg | tool_msgs],
          tools,
          %{context | round: context.round + 1},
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

  defp tool_step(tc, index, %{paid: nil} = context, state) do
    case Map.get(state.extra_tools, tc.name) do
      nil -> execute_tool(tc, state)
      spec -> free_tool(spec, tc, state, context.trigger_id, context.round, index, nil)
    end
  end

  defp tool_step(tc, index, %{paid: paid, round: round}, state) do
    key = "tool:#{paid.turn.id}:#{round}:#{index}"

    fun = fn ->
      {result, next} =
        dispatch_tool(Map.get(state.extra_tools, tc.name), tc, state, paid, round, index, key)

      {:ok, %{"result" => result, "pending" => encode_pending(next.pending_action)}}
    end

    case Turn.step(paid, round, key, fun) do
      :in_progress ->
        throw(:in_progress)

      {:ok, %{"result" => result, "pending" => pending}} ->
        {result,
         %{state | pending_action: decode_pending(pending), session: Repo.reload!(state.session)}}

      _ ->
        throw(:tool_unavailable)
    end
  end

  defp dispatch_tool(nil, tc, state, _, _, _, _), do: execute_tool(tc, state)

  defp dispatch_tool(%{billing: {:spending, name}}, tc, state, paid, _, _, key) do
    with true <- not is_nil(paid.turn.user_id) and name != paid.turn.operation,
         {:ok, args} <- decode_args(tc.arguments),
         {:ok, id} <- Spending.open(paid.scope, name, paid.turn.id),
         {:ok, {:ok, result}, _} when is_map(result) <- Spending.call(paid.scope, id, key, args) do
      {result, state}
    else
      _ -> throw(:tool_unavailable)
    end
  end

  defp dispatch_tool(spec, tc, state, paid, round, index, _) do
    scope = if paid.turn.user_id, do: paid.scope
    free_tool(spec, tc, state, paid.turn.id, round, index, scope)
  end

  defp free_tool(%{execute: fun} = spec, tc, state, turn_id, round, index, scope) do
    if Map.get(spec, :billing, :free) != :free, do: throw(:tool_unavailable)
    session = state.session

    ctx = %{
      turn_id: turn_id,
      round: round,
      ordinal: index,
      session_id: session.id,
      account_id: session.account_id,
      scope: scope
    }

    callback = if is_function(fun, 2), do: fn args -> fun.(args, ctx) end, else: fun
    run_extra_tool(callback, tc.arguments, state)
  end

  defp encode_pending(nil), do: nil
  defp encode_pending({:handoff, reason}), do: %{"handoff" => reason}
  defp encode_pending({:create_ticket, attrs}), do: %{"ticket" => attrs}
  defp decode_pending(nil), do: nil
  defp decode_pending(%{"handoff" => reason}), do: {:handoff, reason}
  defp decode_pending(%{"ticket" => attrs}), do: {:create_ticket, attrs}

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

  defp execute_tool(_, state), do: {%{ok: false, error: "unknown_tool"}, state}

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

    if context.paid do
      with {:ok, result} <- GrokAdapter.dispatch(context.paid, context.round, body, context) do
        calls =
          Enum.map(result["tool_calls"], &load_tool/1)

        {:ok, %{content: result["content"], usage: result["usage"], tool_calls: calls}}
      end
    else
      legacy_request(base_url, api_key, body, timeout_ms, req_options, stream?, context)
    end
  end

  defp load_tool(tc), do: %{id: tc["id"], name: tc["name"], arguments: tc["arguments"]}

  @doc "Sends the quoted request exactly once with a provider correlation header."
  def paid_request(body, opts, on_chunk, id, timeout) do
    url =
      String.trim_trailing(Keyword.get(opts, :base_url, @default_base_url), "/") <>
        "/chat/completions"

    req =
      Keyword.merge(Keyword.get(opts, :req_options, []),
        url: url,
        headers: [
          {"authorization", "Bearer #{opts[:api_key]}"},
          {"content-type", "application/json"},
          {"x-client-request-id", id}
        ],
        body: body,
        retry: false,
        redirect: false,
        receive_timeout: timeout * 1000,
        connect_options: [timeout: timeout * 1000]
      )

    if Keyword.get(opts, :stream, true),
      do: call_streaming(req, on_chunk, :paid),
      else: call_non_streaming(req, :paid)
  end

  defp legacy_request(base_url, api_key, body, timeout_ms, req_options, stream?, context) do
    base_req =
      [
        url: base_url <> "/chat/completions",
        headers: [{"authorization", "Bearer #{api_key}"}],
        json: body,
        receive_timeout: timeout_ms,
        retry: false
      ] ++ req_options

    if stream? do
      call_streaming(base_req, context.on_chunk, :legacy)
    else
      call_non_streaming(base_req, :legacy_json)
    end
  end

  defp call_non_streaming(req_opts, mode) do
    case Req.post(req_opts) do
      {:ok,
       %Req.Response{status: 200, body: %{"choices" => [%{"message" => msg} = choice]} = body}}
      when is_map(msg) ->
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
           id: body["id"],
           complete: true,
           failed:
             not is_nil(body["error"]) or
               not valid_finish?(choice["finish_reason"], tool_calls, mode),
           content: msg["content"] || "",
           tool_calls: tool_calls,
           usage: body["usage"] || %{}
         }}

      {:ok, %Req.Response{status: 200, body: %{"id" => id, "usage" => usage}}}
      when mode == :paid ->
        {:ok, %{id: id, usage: usage, complete: true, failed: true}}

      {:ok, %Req.Response{status: status, body: body}} ->
        {:error, {:http_error, status, body}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp call_streaming(req_opts, on_chunk, mode) do
    acc_init = %{
      id: nil,
      valid: true,
      done: false,
      terminal: false,
      failed: false,
      finish: nil,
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
           id: acc.id,
           complete: acc.valid and acc.done and acc.terminal,
           failed: acc.failed or not acc.done or not valid_finish?(acc.finish, tool_calls, mode),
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

  defp valid_finish?(nil, _, :legacy_json), do: true
  defp valid_finish?(nil, [], :legacy), do: true
  defp valid_finish?(reason, [], _), do: reason == "stop"
  defp valid_finish?(reason, _calls, _), do: reason == "tool_calls"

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

  defp process_sse_line("data: [DONE]", acc, _on_chunk),
    do: %{acc | done: true, valid: acc.valid and not acc.done}

  defp process_sse_line("data: " <> json, acc, on_chunk) do
    case Jason.decode(String.trim(json)) do
      {:ok, payload} -> apply_sse_payload(acc, payload, on_chunk)
      {:error, _} -> %{acc | valid: false, failed: true}
    end
  end

  defp process_sse_line(_other, acc, _on_chunk), do: acc

  defp valid_frame?(acc, id) do
    acc.valid and not acc.done and not acc.terminal and is_binary(id) and
      (is_nil(acc.id) or id == acc.id)
  end

  defp apply_sse_payload(acc, payload, on_chunk) do
    id = payload["id"]
    valid = valid_frame?(acc, id)

    acc = %{
      acc
      | valid: valid,
        id: id,
        failed: acc.failed or not is_nil(payload["error"]),
        terminal: payload["choices"] == [] and is_map(payload["usage"])
    }

    acc =
      case payload["usage"] do
        %{} = usage -> %{acc | usage: usage}
        _ -> acc
      end

    apply_choices(acc, payload["choices"], on_chunk)
  end

  defp apply_choices(acc, choices, on_chunk) do
    case choices do
      [choice] when is_map(choice) and is_nil(acc.finish) and not acc.done ->
        delta = choice["delta"] || %{}

        %{acc | finish: choice["finish_reason"]}
        |> apply_content_delta(delta["content"], on_chunk)
        |> apply_tool_call_deltas(delta["tool_calls"])

      [] when acc.terminal ->
        acc

      _ ->
        %{acc | failed: true}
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
