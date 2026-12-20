defmodule GoodBase.PgFlow.ProducerFlow do
  use PgFlow.Flow

  @flow queue: :producer_echo

  step :echo do
    fn input, _ctx -> input end
  end

  def start_repo(opts) do
    {:ok, pid} = GoodBase.Repo.start_link(opts)
    # The peer call exits before the next request. The VM owns the repo until shutdown.
    Process.unlink(pid)
  end
end
