defmodule VoelgoedAi.Support.EditFenceTest do
  # Edited-message fencing after the pre-dispatch point, and settlement of a
  # POST that is in flight when the edit lands. The pre-dispatch case is in
  # workflow_test.exs.
  use ExUnit.Case, async: false

  alias Ecto.Adapters.SQL
  alias VoelgoedAi.{Repo, SupportDBCase}
  alias VoelgoedAi.Support
  alias VoelgoedAi.Support.{Delivery, Ingress, Recovery}

  setup do
    SupportDBCase.setup()
  end

  test "an edit after dispatch authorization and before the POST prevents the write", ctx do
    id = SupportDBCase.prepare_reply(ctx)
    parent = self()
    Agent.update(ctx.fake, &Map.put(&1, :authorization_barrier, parent))
    task = Task.async(fn -> Delivery.deliver(id) end)
    assert_receive {:delivery_authorized, worker}, 1_000

    assert {:ok, _} = Ingress.accept(edit(ctx))

    send(worker, :resume_delivery_authorization)
    assert :ok = Task.await(task, 5_000)

    # An authorized attempt may already be on the wire, so the fence records it
    # as UNKNOWN for reconciliation instead of cancelling it. No POST is made.
    assert %{rows: [["unknown", "history_changed"]]} =
             SupportDBCase.delivery_rows(ctx, "state, uncertainty_reason")

    assert [] = SupportDBCase.writes(ctx)
    assert [] = bot_messages(ctx)
  end

  test "an edit after an uncertain write leaves the delivery UNKNOWN and never redispatches",
       ctx do
    id = SupportDBCase.prepare_reply(ctx)
    SupportDBCase.write_mode(ctx, :timeout)

    assert :ok = Delivery.deliver(id)
    assert %{rows: [["unknown", 1]]} = SupportDBCase.delivery_rows(ctx, "state, attempt_count")

    assert {:ok, _} = Ingress.accept(edit(ctx))
    assert :ok = Delivery.deliver(id)

    assert %{rows: [["unknown", 1, "ambiguous_write"]]} =
             SupportDBCase.delivery_rows(ctx, "state, attempt_count, uncertainty_reason")

    assert [{:reply, _destination, "Synthetic fixture", _operation}] = SupportDBCase.writes(ctx)
    assert [] = bot_messages(ctx)
  end

  test "an edit during an in-flight accepted write settles SENT for that one attempt", ctx do
    id = SupportDBCase.prepare_reply(ctx)
    settle_in_flight_edit(ctx, id, :accepted)

    # The original fence reason and the single attempt stay as audit evidence.
    assert %{rows: [["sent", 1, "history_changed", true]]} =
             SupportDBCase.delivery_rows(
               ctx,
               "state, attempt_count, uncertainty_reason, external_message_id IS NOT NULL"
             )

    assert [{:reply, _destination, "Synthetic fixture", _operation}] = SupportDBCase.writes(ctx)
    assert [%{sender: :bot}] = bot_messages(ctx)
  end

  test "an edit during an ambiguous in-flight POST stays UNKNOWN and never redispatches", ctx do
    id = SupportDBCase.prepare_reply(ctx)
    settle_in_flight_edit(ctx, id, :timeout)

    assert %{rows: [["unknown", 1, "history_changed"]]} =
             SupportDBCase.delivery_rows(ctx, "state, attempt_count, uncertainty_reason")

    assert :ok = Delivery.deliver(id)

    assert %{rows: [["unknown", 1, "history_changed"]]} =
             SupportDBCase.delivery_rows(ctx, "state, attempt_count, uncertainty_reason")

    assert [_] = SupportDBCase.writes(ctx)
    assert [] = bot_messages(ctx)
  end

  test "malformed acceptance evidence cannot settle an in-flight fenced attempt", ctx do
    id = SupportDBCase.prepare_reply(ctx)
    settle_in_flight_edit(ctx, id, :malformed_success)

    assert %{rows: [["unknown", 1, "history_changed"]]} =
             SupportDBCase.delivery_rows(ctx, "state, attempt_count, uncertainty_reason")

    assert [_] = SupportDBCase.writes(ctx)
    assert [] = bot_messages(ctx)
  end

  test "duplicate acceptance settlement is idempotent", ctx do
    id = SupportDBCase.prepare_reply(ctx)
    settle_in_flight_edit(ctx, id, :accepted)

    Recovery.perform_reconciliation(id)
    assert :ok = Delivery.deliver(id)

    assert %{rows: [["sent", 1, "history_changed"]]} =
             SupportDBCase.delivery_rows(ctx, "state, attempt_count, uncertainty_reason")

    assert [_] = SupportDBCase.writes(ctx)
    assert [_] = bot_messages(ctx)
  end

  test "reconciliation that reads the accepted reply first leaves one SENT outcome", ctx do
    id = SupportDBCase.prepare_reply(ctx)
    SupportDBCase.block_next_write(ctx, self())
    task = Task.async(fn -> Delivery.deliver(id) end)
    assert_receive {:chatwoot_write, worker}, 1_000

    assert {:ok, _} = Ingress.accept(edit(ctx))

    # The accepted bot message is already in remote history while the worker
    # is still blocked, so reconciliation settles the attempt first.
    Recovery.perform_reconciliation(id)

    assert %{rows: [["sent", 1, "history_changed"]]} =
             SupportDBCase.delivery_rows(ctx, "state, attempt_count, uncertainty_reason")

    send(worker, :resume_chatwoot_write)
    assert :ok = Task.await(task, 5_000)

    assert %{rows: [["sent", 1, "history_changed"]]} =
             SupportDBCase.delivery_rows(ctx, "state, attempt_count, uncertainty_reason")

    assert [_] = SupportDBCase.writes(ctx)
    assert [_] = bot_messages(ctx)
  end

  test "terminal abandonment is not reversed by a late accepted reply", ctx do
    id = SupportDBCase.prepare_reply(ctx)
    SupportDBCase.block_next_write(ctx, self())
    task = Task.async(fn -> Delivery.deliver(id) end)
    assert_receive {:chatwoot_write, worker}, 1_000

    assert {:ok, _} = Ingress.accept(edit(ctx))
    assert {:ok, _} = Support.abandon_delivery(ctx.operator, id, :acknowledge_uncertainty)

    send(worker, :resume_chatwoot_write)
    assert :ok = Task.await(task, 5_000)

    assert %{rows: [["abandoned", "manual_closure", false]]} =
             SupportDBCase.delivery_rows(
               ctx,
               "state, reason_code, external_message_id IS NOT NULL"
             )

    assert [_] = SupportDBCase.writes(ctx)
  end

  test "a valid acceptance for the wrong destination cannot settle or count as circuit success",
       ctx do
    id = SupportDBCase.prepare_reply(ctx)
    binding = Ecto.UUID.dump!(ctx.binding_id)

    # One transient failure is on record. A success recorded for this binding
    # would reset it to zero, so the unchanged count shows nothing was recorded.
    SQL.query!(
      Repo,
      """
      INSERT INTO support_binding_circuits (binding_id, generation, failures)
      VALUES ($1, 0, 1)
      ON CONFLICT (binding_id) DO UPDATE SET generation = 0, failures = 1
      """,
      [binding]
    )

    SupportDBCase.write_mode(ctx, :wrong_destination)
    SupportDBCase.block_next_write(ctx, self())
    task = Task.async(fn -> Delivery.deliver(id) end)
    assert_receive {:chatwoot_write, worker}, 1_000

    assert {:ok, _} = Ingress.accept(edit(ctx))
    send(worker, :resume_chatwoot_write)
    Task.await(task, 5_000)

    # The qualified id belongs to another conversation, so the fenced attempt
    # keeps its original UNKNOWN state and reason, and no bot message lands here.
    assert %{rows: [["unknown", 1, "history_changed"]]} =
             SupportDBCase.delivery_rows(ctx, "state, attempt_count, uncertainty_reason")

    assert %{rows: [[1]]} =
             SQL.query!(
               Repo,
               "SELECT failures FROM support_binding_circuits WHERE binding_id = $1",
               [binding]
             )

    assert [_] = SupportDBCase.writes(ctx)
    assert [] = bot_messages(ctx)
  end

  # Runs one POST whose attempt an edit fences to UNKNOWN while the write is in
  # flight, then lets the write return the given outcome.
  defp settle_in_flight_edit(ctx, id, mode) do
    SupportDBCase.write_mode(ctx, mode)
    SupportDBCase.block_next_write(ctx, self())
    task = Task.async(fn -> Delivery.deliver(id) end)
    assert_receive {:chatwoot_write, worker}, 1_000

    assert {:ok, _} = Ingress.accept(edit(ctx))

    assert %{rows: [["unknown", "history_changed"]]} =
             SupportDBCase.delivery_rows(ctx, "state, uncertainty_reason")

    send(worker, :resume_chatwoot_write)
    assert :ok = Task.await(task, 5_000)
  end

  defp edit(ctx) do
    Map.merge(ctx.event, %{
      event_type: :message_updated,
      kind: :observation,
      edited_contact_message?: true
    })
  end

  defp bot_messages(%{fake: fake}) do
    Agent.get(fake, &Enum.filter(&1.history, fn message -> message.sender == :bot end))
  end
end
