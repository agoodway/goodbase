defmodule GoodBase.Support.Responders.GrokTest do
  use GoodBase.Support.DataCase, async: false

  import GoodBase.SupportFixtures

  alias GoodBase.Support
  alias GoodBase.Support.Responders.Grok
  alias GoodBase.Support.{TestResponderContext, VisitorToken}

  setup do
    prev_provider = Application.fetch_env(:goodbase_support, :responder_context_provider)

    on_exit(fn ->
      case prev_provider do
        {:ok, val} -> Application.put_env(:goodbase_support, :responder_context_provider, val)
        :error -> Application.delete_env(:goodbase_support, :responder_context_provider)
      end
    end)

    Application.delete_env(:goodbase_support, :responder_context_provider)
    :ok
  end

  defp base_context(session, messages, extra_opts) do
    parent = self()

    %{
      session: session,
      messages: messages,
      tickets: [],
      account: nil,
      user: nil,
      on_chunk: fn delta ->
        send(parent, {:chunk, delta})
        :ok
      end,
      opts:
        Keyword.merge(
          [
            api_key: "xai-test-key",
            base_url: "https://api.x.ai/v1",
            model: "grok-4-fast-non-reasoning",
            stream: true,
            max_tool_rounds: 3
          ],
          extra_opts
        )
    }
  end

  test "streams SSE deltas across chunk boundaries and returns {:ok, {:reply, ...}}" do
    plug = fn conn ->
      assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer xai-test-key"]

      sse =
        """
        data: {"choices":[{"delta":{"content":"Hi "}}]}

        data: {"choices":[{"delta":{"content":"there!"}}]}

        data: {"choices":[],"usage":{"prompt_tokens":10,"completion_tokens":4}}

        data: [DONE]
        """

      conn
      |> Plug.Conn.put_resp_content_type("text/event-stream")
      |> Plug.Conn.send_resp(200, sse)
    end

    session = session_fixture(%{responder_mode: :bot})
    msg = message_fixture(session, %{body: "Hello"})

    assert {:ok,
            {:reply, "Hi there!", %{"model" => "grok-4-fast-non-reasoning", "usage" => usage}}} =
             Grok.respond(msg, base_context(session, [msg], req_options: [plug: plug]))

    assert usage["prompt_tokens"] == 10
    assert_receive {:chunk, "Hi "}
    assert_receive {:chunk, "there!"}
  end

  test "returns email_required when anonymous visitor asks for a ticket, then captures email and queues ticket" do
    step = :counters.new(1, [])

    plug = fn conn ->
      {:ok, raw_body, conn} = Plug.Conn.read_body(conn)
      decoded = Jason.decode!(raw_body)
      n = :counters.get(step, 1) + 1
      :counters.put(step, 1, n)

      resp_body =
        case n do
          1 ->
            %{
              "choices" => [
                %{
                  "message" => %{
                    "content" => nil,
                    "tool_calls" => [
                      %{
                        "id" => "call_1",
                        "type" => "function",
                        "function" => %{
                          "name" => "create_support_ticket",
                          "arguments" =>
                            Jason.encode!(%{
                              "subject" => "Export issue",
                              "description" => "Fails on PDF"
                            })
                        }
                      }
                    ]
                  }
                }
              ]
            }

          2 ->
            # Confirm tool result told Grok email is required
            last_tool = List.last(decoded["messages"])
            assert Jason.decode!(last_tool["content"])["reason"] == "email_required"

            %{
              "choices" => [
                %{
                  "message" => %{
                    "content" => nil,
                    "tool_calls" => [
                      %{
                        "id" => "call_2",
                        "type" => "function",
                        "function" => %{
                          "name" => "capture_visitor_email",
                          "arguments" =>
                            Jason.encode!(%{"email" => "pat@example.com", "name" => "Pat"})
                        }
                      },
                      %{
                        "id" => "call_3",
                        "type" => "function",
                        "function" => %{
                          "name" => "create_support_ticket",
                          "arguments" =>
                            Jason.encode!(%{
                              "subject" => "Export issue",
                              "description" => "Fails on PDF",
                              "priority" => "high"
                            })
                        }
                      }
                    ]
                  }
                }
              ]
            }

          3 ->
            %{
              "choices" => [
                %{
                  "message" => %{"content" => "All set! I opened a high-priority ticket for you."}
                }
              ]
            }
        end

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, Jason.encode!(resp_body))
    end

    token = VisitorToken.generate()

    session =
      session_fixture(%{
        responder_mode: :bot,
        visitor_email: nil,
        visitor_token_hash: VisitorToken.hash(token)
      })

    msg = message_fixture(session, %{body: "Please open a ticket, my email is pat@example.com"})

    assert {:ok,
            {:create_ticket,
             %{subject: "Export issue", description: "Fails on PDF", priority: "high"},
             "All set! I opened a high-priority ticket for you.", _meta}} =
             Grok.respond(
               msg,
               base_context(session, [msg],
                 stream: false,
                 max_tool_rounds: 4,
                 req_options: [plug: plug]
               )
             )

    assert {:ok, updated} = Support.get_customer_session(%{visitor_token: token}, session.id)
    assert updated.visitor_email == "pat@example.com"
    assert updated.visitor_name == "Pat"
  end

  test "supports escalate_to_human and ResponderContext addendum + extra_tools" do
    Application.put_env(:goodbase_support, :responder_context_provider, TestResponderContext)
    step = :counters.new(1, [])

    plug = fn conn ->
      {:ok, raw_body, conn} = Plug.Conn.read_body(conn)
      decoded = Jason.decode!(raw_body)
      n = :counters.get(step, 1) + 1
      :counters.put(step, 1, n)

      if n == 1 do
        system_msg = hd(decoded["messages"])
        assert system_msg["content"] =~ "Product name is AcmeCloud."
        assert Enum.any?(decoded["tools"], &(get_in(&1, ["function", "name"]) == "lookup_status"))
      end

      resp_body =
        case n do
          1 ->
            %{
              "choices" => [
                %{
                  "message" => %{
                    "content" => nil,
                    "tool_calls" => [
                      %{
                        "id" => "call_status",
                        "type" => "function",
                        "function" => %{"name" => "lookup_status", "arguments" => "{}"}
                      },
                      %{
                        "id" => "call_handoff",
                        "type" => "function",
                        "function" => %{
                          "name" => "escalate_to_human",
                          "arguments" => Jason.encode!(%{"reason" => "Needs billing refund"})
                        }
                      }
                    ]
                  }
                }
              ]
            }

          2 ->
            %{
              "choices" => [
                %{"message" => %{"content" => "Transferring you to a human now."}}
              ]
            }
        end

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, Jason.encode!(resp_body))
    end

    session = session_fixture(%{responder_mode: :bot})
    msg = message_fixture(session, %{body: "I need a refund from a person"})

    assert {:ok, {:handoff, "Needs billing refund", "Transferring you to a human now.", _meta}} =
             Grok.respond(
               msg,
               base_context(session, [msg], stream: false, req_options: [plug: plug])
             )
  end

  test "keeps reported context fields out of the bot prompt by default" do
    parent = self()

    plug = fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(parent, {:req_body, Jason.decode!(body)})

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(
        200,
        Jason.encode!(%{"choices" => [%{"message" => %{"content" => "How can I help?"}}]})
      )
    end

    session =
      session_fixture(%{
        responder_mode: :bot,
        visitor_context: %{
          "start_path" => "/dashboard/accounts/:account_slug/secret-billing",
          "latest_path" => "/dashboard/accounts/:account_slug/invoices",
          "account_roles" => ["Owner"],
          "browser" => "Chrome",
          "os" => "macOS",
          "diagnostic_id" => "diag-do-not-leak-999"
        }
      })

    msg = message_fixture(session, %{body: "Hello"})

    assert {:ok, {:reply, "How can I help?", _meta}} =
             Grok.respond(
               msg,
               base_context(session, [msg], stream: false, req_options: [plug: plug])
             )

    assert_receive {:req_body, %{"messages" => [%{"role" => "system", "content" => prompt} | _]}}
    refute prompt =~ "secret-billing"
    refute prompt =~ "invoices"
    refute prompt =~ "diag-do-not-leak-999"
    refute prompt =~ "Chrome"
  end
end
