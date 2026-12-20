defmodule GoodBase.SpendingConformance do
  @moduledoc """
  Assertions for recording transports. Capture final bytes and options at the
  transport, including every attempt. Return {adapter_result, recorded_sends}.
  """
  import ExUnit.Assertions

  @doc "Runs ambiguous provider scenarios with a new correlation ID per invocation."
  def assert_ambiguous(run, body) do
    for scenario <- [
          :timeout,
          :http_500,
          :gateway_timeout,
          :lost_response,
          :missing_evidence,
          :wrong_evidence
        ] do
      id = Ecto.UUID.generate()
      assert_attempt(run.(scenario, id), body, id, :unknown)
    end
  end

  @doc "Checks one bounded transport attempt against the exact expected result or :unknown."
  def assert_attempt({result, sends}, body, id, expected) do
    assert {:ok, ^id} = Ecto.UUID.cast(id)

    assert [%{body: ^body, call_id: ^id, retry: false, redirect: false, in_transaction?: false}] =
             sends

    case expected do
      :unknown -> assert match?({:unknown, _}, result)
      _ -> assert result == expected
    end
  end
end
