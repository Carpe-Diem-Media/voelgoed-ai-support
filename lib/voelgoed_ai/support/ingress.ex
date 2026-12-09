defmodule VoelgoedAi.Support.Ingress do
  @moduledoc """
  Persists authenticated receipts and processing jobs on the same Repo
  transaction. The original timestamp survives replay.
  """

  use VoelgoedAi.Support.WorkStore, [:read, :create, :update]

  alias VoelgoedAi.Repo

  alias VoelgoedAi.Support.{
    ChatwootAdapter,
    Configuration,
    InboundEvent,
    Ownership,
    SupportRun
  }

  @inbox [:installation_ref, :external_account_id, :external_inbox_id]
  @identity [:installation_ref, :external_account_id, :event_type]

  @doc false
  def accept(event) do
    scope = Map.take(event, @inbox)

    accept_in_scope(event, scope, &receipt_transaction/2)
  rescue
    # Oban's storage may raise, including when PostgreSQL aborts an insert.
    # The transaction has rolled back before the HTTP boundary sees failure.
    _ in [Ecto.ConstraintError, Postgrex.Error, DBConnection.ConnectionError] ->
      {:error, :receipt_storage}
  end

  defp accept_in_scope(event, scope, persist) do
    if ChatwootAdapter.ingress_enabled?() and ChatwootAdapter.in_scope?(scope),
      do: persist.(event, scope),
      else: {:error, :scope_denied}
  end

  defp receipt_transaction(event, scope) do
    Repo.transact(fn ->
      with {:ok, config} <- Configuration.lock_inbox(scope),
           {:ok, existing} <- find_receipt(event) do
        case existing do
          nil -> register(event, config)
          receipt -> acknowledge(receipt, event)
        end
      end
    end)
  end

  defp find_receipt(%{message_id: id} = event) when is_integer(id),
    do: store_read(InboundEvent, :by_identity, %{}, Map.take(event, [:message_id | @identity]))

  defp find_receipt(%{stable_event_key: key} = event) when is_binary(key),
    do:
      store_read(
        InboundEvent,
        :by_identity,
        %{},
        Map.take(event, [:stable_event_key | @identity])
      )

  defp find_receipt(_event), do: {:ok, nil}

  defp acknowledge(%{state: state} = receipt, event)
       when state in [:dispatched, :ignored, :quarantined] do
    if receipt.conversation_id == event.conversation_id and
         receipt.external_inbox_id == event.external_inbox_id do
      {:ok, receipt.id}
    else
      {:error, :scope_denied}
    end
  end

  defp acknowledge(_, _), do: {:error, :receipt_storage}

  # The INSERT allocates registration order while the configuration lock is held.
  # The lock stays held through commit, so another receipt cannot overtake it.
  defp register(event, config) do
    attrs =
      event
      |> Map.delete(:edited_contact_message?)
      |> Map.put(:correlation_id, Ash.UUIDv7.generate())

    with :ok <- fence_edited_message(event),
         {:ok, context} <- signed_human_inhibit(event, config),
         {:ok, event} <- store_create(InboundEvent, :register, attrs),
         {:ok, event} <- finish_receipt(event, context) do
      {:ok, event.id}
    end
  end

  defp fence_edited_message(%{edited_contact_message?: true} = event),
    do: Ownership.fence_message_update(event, ChatwootAdapter.now())

  defp fence_edited_message(_), do: :ok

  defp finish_receipt(%{kind: :ignored} = event, _context),
    do: store_update(event, :ignore, %{processed_at: ChatwootAdapter.now()})

  defp finish_receipt(%{kind: :oversize} = event, _context),
    do: quarantine(event, %{}, :oversize)

  defp finish_receipt(event, session) do
    attrs = if session, do: %{session_id: session.id}, else: %{}

    with {:ok, receipts} <-
           store_read(
             InboundEvent,
             :pending,
             %{},
             %{state: :dispatched, disposition: :pending},
             many: true,
             limit: 100
           ),
         {:ok, runs} <-
           store_read(
             SupportRun,
             :active,
             %{},
             %{state: %{in: [:queued, :running, :retry_wait]}},
             many: true,
             limit: 100
           ) do
      if length(receipts) + length(runs) >= 100 do
        quarantine(event, attrs, :admission_limited)
      else
        dispatch(event, attrs)
      end
    end
  end

  defp quarantine(event, attrs, reason) do
    now = ChatwootAdapter.now()

    with :ok <- Ownership.fence_unincorporated_input(event, now) do
      store_update(
        event,
        :quarantine,
        Map.merge(attrs, %{reason_code: reason, processed_at: now})
      )
    end
  end

  defp signed_human_inhibit(%{kind: :human_outbound} = event, config) do
    with {:ok, session} <- Ownership.ensure_session(config, event),
         true <- session.contact_id == event.contact_id do
      apply_signed_human_reply(session, ChatwootAdapter.now())
    else
      false -> {:error, :scope_denied}
      error -> error
    end
  end

  defp signed_human_inhibit(_, _), do: {:ok, nil}

  defp apply_signed_human_reply(%{state: :handoff_pending} = session, now) do
    with {:ok, attrs} <- Ownership.signed_handoff_takeover_attributes(session, now) do
      store_update(session, :observe_signed_handoff_takeover, attrs)
    end
  end

  defp apply_signed_human_reply(session, now), do: Ownership.human_takeover(session, %{}, now)

  defp dispatch(event, attrs) do
    job =
      Oban.Job.new(%{"event_id" => event.id},
        worker: VoelgoedAi.Support.Workers.ProcessEvent,
        queue: :support,
        max_attempts: 1
      )

    with {:ok, event} <- store_update(event, :dispatch, attrs),
         {:ok, _job} <- Oban.insert(job) do
      {:ok, event}
    end
  end
end
