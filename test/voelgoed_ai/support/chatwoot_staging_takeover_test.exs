defmodule VoelgoedAi.Support.ChatwootStagingTakeoverTest do
  use ExUnit.Case, async: false

  alias Ecto.Adapters.SQL
  alias VoelgoedAi.{Repo, SupportDBCase}
  alias VoelgoedAi.Support.ChatwootAdapter.Message
  alias VoelgoedAi.Support.Workers.{ProcessEvent, ProcessRun}

  setup do
    SupportDBCase.setup(takeover_on_human: true)
  end

  test "a public human message cancels the active run and hands the session to the operator",
       ctx do
    Agent.update(ctx.fake, fn state ->
      %{
        state
        | history: state.history ++ [%Message{id: 900_001, sender: :human, visibility: :public}]
      }
    end)

    assert {:ok, %{id: receipt_id}} = SupportDBCase.signed_receipt(ctx)
    assert :ok = ProcessEvent.perform(%Oban.Job{args: %{"event_id" => receipt_id}})

    assert %{rows: [[run_id]]} =
             SQL.query!(
               Repo,
               """
               SELECT r.id::text
               FROM support_runs r
               JOIN support_sessions s ON s.id = r.session_id
               WHERE s.conversation_id = $1
               """,
               [ctx.event.conversation_id]
             )

    SupportDBCase.advance_clock(ctx, 2)
    assert :ok = ProcessRun.perform(%Oban.Job{args: %{"run_id" => run_id}})

    # The run is finished before the takeover commits, so no run stays active
    # against a session that the operator now owns.
    assert %{rows: [["cancelled", "awaiting_operator"]]} =
             SQL.query!(
               Repo,
               """
               SELECT r.state::text, r.reason_code::text
               FROM support_runs r
               WHERE r.id = $1
               """,
               [Ecto.UUID.dump!(run_id)]
             )

    assert %{rows: [["human_active", true]]} =
             SQL.query!(
               Repo,
               """
               SELECT s.state::text, s.human_inhibit
               FROM support_sessions s
               WHERE s.conversation_id = $1
               """,
               [ctx.event.conversation_id]
             )

    # Takeover prevents any fixed reply: no delivery intent and no Chatwoot write.
    assert %{rows: []} = SupportDBCase.delivery_rows(ctx, "id")
    assert [] = SupportDBCase.writes(ctx)
  end
end
