defmodule GoodBase.Payments.Stripe.ListenOutput do
  @moduledoc "Streams Stripe CLI output one line at a time so split secrets stay redacted."
  defstruct []

  defimpl Collectable do
    def into(output) do
      {"",
       fn
         pending, {:cont, chunk} ->
           write_lines(pending <> chunk)

         pending, :done ->
           write(pending)
           output

         _, :halt ->
           :ok
       end}
    end

    defp write_lines(data) do
      case :binary.split(data, "\n") do
        [pending] ->
          pending

        [line, rest] ->
          write(line <> "\n")
          write_lines(rest)
      end
    end

    defp write(line), do: IO.binwrite(Regex.replace(~r/whsec_\S+/, line, "[REDACTED]"))
  end
end
