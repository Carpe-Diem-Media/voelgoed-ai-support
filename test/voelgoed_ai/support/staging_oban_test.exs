defmodule VoelgoedAi.Support.StagingObanTest do
  @moduledoc """
  Runs a real scheduled support job through the stager and the support queue.

  The Oban keyword list mirrors the merged staging Oban keys: the base config's
  `plugins: false` is overridden to `plugins: []` by `config/runtime.exs`, since
  `plugins: false` isolates the peer and nothing is ever promoted. It runs as its
  own named instance because the shared test instance is in manual mode and never
  executes jobs.
  """
  use ExUnit.Case, async: false

  alias Ecto.Adapters.SQL
  alias VoelgoedAi.Repo

  defmodule Probe do
    @moduledoc false
    use Oban.Worker, queue: :support, max_attempts: 1

    @impl Oban.Worker
    def perform(%Oban.Job{args: %{"token" => token}}) do
      send(VoelgoedAi.Support.StagingObanTest, {:executed, token})
      :ok
    end
  end

  @instance __MODULE__.Oban

  setup do
    Process.register(self(), __MODULE__)

    # Jobs from other tests stay available in manual mode. The staging instance
    # would otherwise execute them against data those tests already removed.
    SQL.query!(
      Repo,
      "DELETE FROM oban_jobs WHERE queue = 'support' AND state IN ('available', 'scheduled', 'retryable')",
      []
    )

    start_supervised!(
      {Oban,
       name: @instance,
       repo: Repo,
       queues: [support: 2],
       stager: {Oban.Stager, []},
       peer: {Oban.Peers.Database, []},
       plugins: []}
    )

    :ok
  end

  test "a scheduled support job is promoted by the stager and executed" do
    token = Ash.UUIDv7.generate()

    assert {:ok, %Oban.Job{state: "scheduled"}} =
             Oban.insert(@instance, Probe.new(%{"token" => token}, schedule_in: 1))

    assert_receive {:executed, ^token}, 10_000
    await_completed(token, 100)
  end

  # The probe signals before Oban acknowledges the job, so the row is read
  # after it settles rather than at the moment of the signal.
  defp await_completed(token, attempts) do
    case SQL.query!(Repo, "SELECT state FROM oban_jobs WHERE args->>'token' = $1", [token]).rows do
      [["completed"]] ->
        :ok

      _rows when attempts > 0 ->
        Process.sleep(50)
        await_completed(token, attempts - 1)

      rows ->
        flunk("expected a completed job, found #{inspect(rows)}")
    end
  end
end
