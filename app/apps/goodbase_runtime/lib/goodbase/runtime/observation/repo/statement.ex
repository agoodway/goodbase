defmodule GoodBase.Runtime.Observation.Repo.Statement do
  @moduledoc false

  @leading ~r/\A[\x09-\x0d ]*(SELECT(?![\x09-\x0d ]*(?:;|\z))|INSERT|UPDATE|DELETE|BEGIN|COMMIT|ROLLBACK|SAVEPOINT|RELEASE)(?=[\x09-\x0d (]|;|\z)/i
  @ambiguous ~r/--|\/\*|\x00|;(?![\x09-\x0d ]*\z)/

  @doc """
  Returns a recognized leading SQL keyword in uppercase. Falls back to `"other"`
  for ambiguous or unsupported input and statements over 16 KiB.
  """
  @spec operation(term()) :: binary()
  def operation(sql) when is_binary(sql) and byte_size(sql) in 1..16_384 do
    with true <- String.valid?(sql),
         [token] <- Regex.run(@leading, sql, capture: :all_but_first),
         false <- Regex.match?(@ambiguous, sql) do
      :binary.copy(String.upcase(token, :ascii))
    else
      _ -> "other"
    end
  end

  def operation(_), do: "other"
end
