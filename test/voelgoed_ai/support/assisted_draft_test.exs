defmodule VoelgoedAi.Support.AssistedDraftTest do
  use ExUnit.Case, async: false

  import Phoenix.ConnTest, only: [get: 2]
  import Phoenix.LiveViewTest
  import VoelgoedAi.ShadowWorkflowFixture
  import VoelgoedAi.StaffKnowledgeFixture, only: [read_page: 2]
  import VoelgoedAi.KnowledgeFixtures, only: [snapshot: 1]
  import VoelgoedAi.SupportFixtures, only: [invoke: 4]

  alias VoelgoedAi.{Accounts, Repo, StaffFixtures, SupportDBCase}
  alias VoelgoedAi.Knowledge.ArticleRevision
  alias VoelgoedAi.Support.{Operations, Retention, RunProcessing}

  @endpoint VoelgoedAiWeb.Endpoint
  @moduletag :requires_pgvector

  for locale <- [:en, :af] do
    test "#{locale} qualified assisted no-send drafts can be reviewed and expire" do
      locale = unquote(locale)
      ctx = setup_faq(locale, "exact", assisted: true)
      operator = operator(ctx)
      id = queue(ctx, question(locale))
      configure(ctx)

      assert :ok = perform(id)
      assert run(id).assisted_draft
      assert {:ok, draft} = RunProcessing.review_draft(operator, id)
      assert draft.text == approved(locale)
      assert draft.evidence == [ctx.target.id]
      assert {:error, :unavailable} = RunProcessing.review_draft(ctx.staff.admin, id)
      assert_no_writes(ctx)

      SupportDBCase.advance_clock(ctx.support, 45)
      assert {:error, :unavailable} = RunProcessing.review_draft(operator, id)
    end
  end

  test "a shadow answer is unavailable for review" do
    ctx = setup_faq(:en, "exact")
    operator = operator(ctx)
    id = queue(ctx, question(:en))
    configure(ctx)
    assert :ok = perform(id)
    refute run(id).assisted_draft
    assert {:error, :unavailable} = RunProcessing.review_draft(operator, id)
    assert projected_draft(ctx, operator) == nil
    assert_no_writes(ctx)
  end

  @tag :draft_freshness
  test "qualified pending input removes the draft from review and the projection" do
    {ctx, staff, id} = draft_fixture()
    register_next(ctx.support)

    assert_unavailable(ctx, staff, id)
  end

  test "a stale review control on a connected staff page cannot reveal the draft" do
    {ctx, staff, id} = draft_fixture()
    page = read_page(staff, "/staff/operations/#{SupportDBCase.session_id(ctx.support)}")
    session = %{"staff" => {staff.id, staff.generation, staff.expiry, staff.binding}}

    assert {:ok, view, _} =
             live(Plug.Conn.put_private(page, :live_view_connect_info, %{session: session}))

    button = "button[phx-click=review-draft]"
    assert has_element?(view, button)
    assert render_click(element(view, button)) =~ approved(:en)

    receipt = register_next(ctx.support)
    regress_registration_clock(receipt.id, id)
    assert_unavailable(ctx, staff, id)
    process_without_history(ctx.support, receipt.id, nil)
    assert disposition(receipt.id) == "history_changed"
    assert has_element?(view, button)

    html = render_click(element(view, button))
    refute html =~ approved(:en)
    assert html =~ "No current assisted draft is available."
    refute has_element?(view, button)
    assert_no_writes(ctx)
  end

  for {failure, reason} <- [
        {nil, "history_changed"},
        {:conversation_result, "unavailable"},
        {:history_result, "unavailable"}
      ] do
    @tag :draft_freshness
    test "#{failure || :missing_history} triage cannot revive an older assisted draft" do
      {ctx, staff, id} = draft_fixture()
      old_run = run(id)
      receipt = register_next(ctx.support)
      process_without_history(ctx.support, receipt.id, unquote(failure))
      assert disposition(receipt.id) == unquote(reason)

      assert_unavailable(ctx, staff, id)
      assert run(id) == old_run
      assert_no_writes(ctx)
    end
  end

  @tag :draft_freshness
  test "equal-time oversize quarantine with a lower UUID invalidates the draft" do
    {ctx, staff, id} = draft_fixture()
    incoming = next_support(ctx.support)
    oversize = &Map.put(&1, "content", String.duplicate("a", 3_001))

    assert SupportDBCase.signed_request(incoming, oversize).status == 204
    assert SupportDBCase.signed_request(incoming, oversize).status == 204

    assert %{rows: [[receipt_id, "quarantined", "triage", nil, order]]} =
             Repo.query!(
               "SELECT id, state, disposition, session_id, registration_order FROM inbound_events WHERE message_id = $1",
               [incoming.event.message_id]
             )

    # Oversize receipts have neither a job nor run membership.
    assert %{num_rows: 1} =
             Repo.query!(
               """
               UPDATE inbound_events e
               SET inserted_at = covered.inserted_at, id = $3
               FROM run_inputs i JOIN inbound_events covered ON covered.id = i.event_id
               WHERE e.id = $1 AND i.run_id = $2 AND $3 < covered.id
                 AND e.registration_order > covered.registration_order
               """,
               [receipt_id, uuid(id), uuid("00000000-0000-7000-8000-000000000001")]
             )

    assert SupportDBCase.signed_request(incoming, oversize).status == 204

    assert %{rows: [[^order]]} =
             Repo.query!("SELECT registration_order FROM inbound_events WHERE message_id = $1", [
               incoming.event.message_id
             ])

    assert_unavailable(ctx, staff, id)
  end

  test "legacy coverage alone cannot establish freshness for an assisted draft" do
    {ctx, staff, id} = draft_fixture()

    # The migration leaves predecessor receipts with no registration order.
    assert %{num_rows: 1} =
             Repo.query!(
               """
               UPDATE inbound_events e SET registration_order = NULL
               FROM run_inputs i WHERE i.run_id = $1 AND e.id = i.event_id
               """,
               [uuid(id)]
             )

    assert_unavailable(ctx, staff, id)
    newer = queue(ctx, question(:en), 1)
    assert :ok = perform(newer)
    assert_available(ctx, staff, newer)
    assert {:error, :unavailable} = RunProcessing.review_draft(staff, id)
  end

  @tag :draft_freshness
  test "covered input makes the old draft unavailable and the completed new draft is eligible" do
    {ctx, staff, id} = draft_fixture()
    fake = ctx.support.fake
    old_history = Agent.get(fake, & &1.history)
    old_run = run(id)
    newer = queue(ctx, question(:en), 1)
    current_history = Agent.get(fake, & &1.history)
    Agent.update(fake, &%{&1 | history: old_history})
    assert_unavailable(ctx, staff, id)
    assert run(id) == old_run

    Agent.update(fake, &%{&1 | history: current_history})
    assert :ok = perform(newer)
    assert_available(ctx, staff, newer)
    assert {:error, :unavailable} = RunProcessing.review_draft(staff, id)
  end

  @tag :draft_freshness
  test "the final locked review denies a receipt that commits after the context read" do
    {ctx, staff, id} = draft_fixture()

    # The review reads context before it calls conversation, and the fake
    # captures the observation before blocking this request outside the DB.
    SupportDBCase.block_next_conversation(ctx.support, self())
    task = Task.async(fn -> RunProcessing.review_draft(staff, id) end)

    try do
      assert_receive {:chatwoot_read, worker}, 1_000
      receipt = register_next(ctx.support)
      regress_registration_clock(receipt.id, id)
      assert :ok = RunProcessing.process_event(receipt.id)
      assert "history_changed" == disposition(receipt.id)
      send(worker, :resume_chatwoot_read)
      assert {:error, :unavailable} = Task.await(task)
    after
      Task.shutdown(task, :brutal_kill)
    end
  end

  @tag :draft_freshness
  test "other conversations, other contacts and non-input preserve the current draft" do
    {ctx, staff, id} = draft_fixture()
    support = ctx.support
    other_conversation = SupportDBCase.add_remote_conversation(support, 20)
    assert {:ok, %{id: _}} = SupportDBCase.signed_receipt(other_conversation)

    other_contact = %{
      support
      | event: %{support.event | contact_id: support.event.contact_id + 1}
    }

    denied = register_next(other_contact)
    assert :ok = RunProcessing.process_event(denied.id)
    assert "scope_denied" == disposition(denied.id)
    assert %{id: _} = register_next(next_support(other_contact))

    private = next_support(next_support(next_support(support)))
    assert SupportDBCase.signed_request(private, &Map.put(&1, "private", true)).status == 204
    assert_available(ctx, staff, id)
  end

  @tag :draft_freshness
  test "receipt rollback leaves the draft eligible and signed retry invalidates it once" do
    {ctx, staff, id} = draft_fixture()
    support = ctx.support
    incoming = next_support(support)

    assert {:error, :fixture_rollback} =
             Repo.transact(fn ->
               assert SupportDBCase.signed_request(incoming, & &1).status == 204
               {:error, :fixture_rollback}
             end)

    assert %{rows: [[0]]} =
             Repo.query!("SELECT count(*) FROM inbound_events WHERE message_id = $1", [
               incoming.event.message_id
             ])

    assert_available(ctx, staff, id)

    assert {:ok, %{id: receipt}} = SupportDBCase.signed_receipt(incoming)
    assert {:ok, %{id: ^receipt}} = SupportDBCase.signed_receipt(incoming)
    assert :ok = RunProcessing.process_event(receipt)
    assert :ok = RunProcessing.process_event(receipt)

    assert %{rows: [[1]]} =
             Repo.query!("SELECT count(*) FROM oban_jobs WHERE args->>'event_id' = $1", [
               receipt
             ])

    assert_unavailable(ctx, staff, id)
  end

  @tag :draft_freshness
  test "a new draft can be reviewed after the previous input was triaged" do
    {ctx, staff, id} = draft_fixture()
    receipt = register_next(ctx.support)
    assert :ok = RunProcessing.process_event(receipt.id)
    assert "history_changed" == disposition(receipt.id)
    assert_unavailable(ctx, staff, id)

    newer = queue(ctx, question(:en), 2)
    assert :ok = perform(newer)
    assert_available(ctx, staff, newer)
  end

  test "revoked evidence is denied by the authoritative review" do
    {ctx, staff, id} = draft_fixture()

    assert {:ok, %{status: :revoked}} =
             invoke(
               ArticleRevision,
               :revoke,
               Map.put(snapshot(ctx.target), :reason, :obsolete),
               ctx.staff.reviewer
             )

    assert {:error, :unavailable} = RunProcessing.review_draft(staff, id)
  end

  test "a held draft is unavailable to the operator" do
    ctx = setup_faq(:en, "grounded", assisted: true)
    staff = operator(ctx)
    id = queue(ctx, question(:en))
    configure(ctx, generation: &response(&1, ctx))
    assert :ok = perform(id)
    assert {:ok, %{text: _}} = RunProcessing.review_draft(staff, id)
    assert projected_draft(ctx, staff) == id
    approval = Ash.UUIDv7.generate()
    admin = ctx.staff.admin

    Application.put_env(:voelgoed_ai, :retention_fixture, %{
      capability: Ash.UUIDv7.generate(),
      inbox:
        Map.take(ctx.support.event, [:installation_ref, :external_account_id, :external_inbox_id]),
      batch_size: 25,
      hold: %{token: approval, session: admin, target: id, occurrence: nil}
    })

    on_exit(fn -> Application.delete_env(:voelgoed_ai, :retention_fixture) end)
    assert {:ok, :held} = Retention.staff_transition(admin, :hold, id, approval)
    assert_unavailable(ctx, staff, id)
  end

  for reason <- ~w(unsafe human_requested account_specific conflicting_evidence) do
    @tag :vgas39
    test "a grounded response marked #{reason} settles once without a draft" do
      ctx = setup_faq(:en, "grounded", assisted: true)
      staff = operator(ctx)
      id = queue(ctx, question(:en))
      configure(ctx, generation: &response(&1, ctx, %{"reason_code" => unquote(reason)}))

      assert :ok = perform(id)
      assert :ok = perform(id)
      row = run(id)

      assert %{
               decision: "handoff",
               reason_code: "unavailable",
               reply_text: nil,
               evidence_revision_ids: []
             } = row.typed_decision

      refute row.assisted_draft
      assert_unavailable(ctx, staff, id)
      assert Agent.get(ctx.hits, & &1) == %{embedding: 1, generation: 1}

      assert attempts(id) == [
               ["query_embedding", "succeeded", 3, nil, "settled", 8, 81_920],
               ["generate", "failed", 10, 5, "settled", 8_750, 525_375_000]
             ]

      assert_no_writes(ctx)
    end
  end

  test "a qualified grounded draft is withheld after its input changes" do
    ctx = setup_faq(:en, "grounded", assisted: true)
    operator = operator(ctx)
    id = queue(ctx, question(:en))
    configure(ctx, generation: &response(&1, ctx))
    assert :ok = perform(id)
    assert {:ok, %{text: text}} = RunProcessing.review_draft(operator, id)
    assert text == paraphrase(:en)

    put_text(ctx, ctx.support.event.message_id, "Different synthetic input")
    assert {:error, :unavailable} = RunProcessing.review_draft(operator, id)

    capability = Ash.UUIDv7.generate()

    inbox =
      Map.take(ctx.support.event, [:installation_ref, :external_account_id, :external_inbox_id])

    Application.put_env(:voelgoed_ai, :retention_fixture, %{
      capability: capability,
      inbox: inbox,
      batch_size: 25
    })

    on_exit(fn -> Application.delete_env(:voelgoed_ai, :retention_fixture) end)
    SupportDBCase.advance_clock(ctx.support, 7 * 86_400)
    assert :ok = VoelgoedAi.Support.Workers.Retention.perform(job("capability", capability))
    assert run(id).retention_state == :purged
    assert {:error, :unavailable} = RunProcessing.review_draft(operator, id)
    assert_no_writes(ctx)
  end

  defp operator(ctx) do
    identity = StaffFixtures.identity("#{ctx.staff.slug}-operations")
    assert {:ok, row} = Accounts.provision(ctx.staff.admin, identity, [:support_operator])

    on_exit(fn ->
      VoelgoedAi.Repo.query!("DELETE FROM audit_events WHERE target_id = $1", [uuid(row.id)])
      VoelgoedAi.Repo.query!("DELETE FROM staff_users WHERE id = $1", [uuid(row.id)])
    end)

    assert {:ok, session} = StaffFixtures.authenticate(row.id)
    session
  end

  defp draft_fixture do
    ctx = setup_faq(:en, "exact", assisted: true)
    staff = operator(ctx)
    id = queue(ctx, question(:en))
    configure(ctx)
    assert :ok = perform(id)
    assert_available(ctx, staff, id)
    {ctx, staff, id}
  end

  defp assert_available(ctx, staff, id) do
    assert {:ok, %{text: text}} = RunProcessing.review_draft(staff, id)
    assert text == approved(:en)
    assert projected_draft(ctx, staff) == id
  end

  defp assert_unavailable(ctx, staff, id) do
    assert {:error, :unavailable} = RunProcessing.review_draft(staff, id)
    assert projected_draft(ctx, staff) == nil
  end

  defp projected_draft(ctx, staff) do
    assert {:ok, %{operator: %{detail: %{draft_id: id}}}} =
             Operations.snapshot(staff, SupportDBCase.session_id(ctx.support))

    id
  end

  defp register_next(support) do
    assert {:ok, row} = SupportDBCase.signed_receipt(next_support(support))
    row
  end

  defp next_support(support) do
    %{support | event: %{support.event | message_id: support.event.message_id + 1}}
  end

  defp process_without_history(support, id, failure) do
    if failure, do: Agent.update(support.fake, &Map.put(&1, failure, {:error, :unavailable}))

    try do
      assert :ok = RunProcessing.process_event(id)
    after
      if failure, do: Agent.update(support.fake, &Map.delete(&1, failure))
    end
  end

  defp regress_registration_clock(receipt_id, run_id) do
    assert %{num_rows: 1} =
             Repo.query!(
               """
               UPDATE inbound_events e SET inserted_at = covered.inserted_at - interval '1 second'
               FROM run_inputs i JOIN inbound_events covered ON covered.id = i.event_id
               WHERE e.id = $1 AND i.run_id = $2
               """,
               [uuid(receipt_id), uuid(run_id)]
             )
  end

  defp disposition(id) do
    assert %{rows: [[reason]]} =
             Repo.query!("SELECT reason_code FROM inbound_events WHERE id = $1", [uuid(id)])

    reason
  end
end
