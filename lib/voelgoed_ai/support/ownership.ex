defmodule VoelgoedAi.Support.Ownership do
  @moduledoc """
  Serializes local ownership under the configuration and qualified session locks.
  A human inhibit survives delivery failure and a closed session generation.
  """

  use VoelgoedAi.Support.WorkStore, [:read, :create, :update]

  alias VoelgoedAi.Governance.EmergencyOverride
  alias VoelgoedAi.Repo
  alias VoelgoedAi.Support.{ChatwootAdapter, Configuration, InboundEvent, OutboundDelivery}
  alias VoelgoedAi.Support.{SupportRun, SupportSession}
  alias VoelgoedAi.Support.Workers.{Deliver, Sweep}

  @inbox [:installation_ref, :external_account_id, :external_inbox_id]
  @conversation [:conversation_id | @inbox]
  @active_runs [:queued, :running, :retry_wait]

  @doc false
  def locked_session(id, operation) do
    with {:ok, %SupportSession{} = candidate} <- get(SupportSession, id),
         true <- ChatwootAdapter.in_scope?(candidate),
         {:ok, config} <- Configuration.lock_inbox(Map.take(candidate, @inbox)),
         {:ok, %SupportSession{} = session} <- get(SupportSession, id, lock: true) do
      if session.binding_id == config.binding.id do
        operation.(config, session, ChatwootAdapter.now())
      else
        {:error, :scope_denied}
      end
    else
      {:ok, nil} -> {:error, :scope_denied}
      false -> {:error, :scope_denied}
      error -> error
    end
  end

  @doc false
  def lock_event(event) do
    with {:ok, config} <- Configuration.lock_inbox(Map.take(event, @inbox)),
         {:ok, session} <- ensure_session(config, event),
         {:ok, %InboundEvent{} = event} <- get(InboundEvent, event.id, lock: true) do
      {:ok, config, session, event, ChatwootAdapter.now()}
    end
  end

  @doc false
  def ensure_session(config, event) do
    where = Map.take(event, @conversation)

    with {:ok, latest} <- lock_latest(where) do
      case latest do
        %{state: state} = session when state != :closed -> {:ok, session}
        prior -> register(config, event, where, prior)
      end
    end
  end

  @doc false
  def lock_latest(session_or_identity) do
    where = Map.take(session_or_identity, @conversation)

    with {:ok, sessions} <-
           store_read(SupportSession, :by_conversation, %{}, where,
             many: true,
             sort: [generation: :desc],
             limit: 1,
             lock: true
           ) do
      {:ok, List.first(sessions)}
    end
  end

  defp register(config, event, where, prior) do
    attrs = %{
      binding_id: config.binding.id,
      generation: if(prior, do: prior.generation + 1, else: 1),
      ownership_epoch: if(prior, do: prior.ownership_epoch + 1, else: 0),
      human_inhibit: prior != nil and prior.human_inhibit,
      contact_id: event.contact_id,
      correlation_id: Ash.UUIDv7.generate()
    }

    store_create(SupportSession, :register, Map.merge(where, attrs))
  end

  @doc false
  def get(resource, id, opts \\ []),
    do: store_read(resource, :by_id, %{}, %{id: id}, opts)

  @doc false
  def permitted?(config) do
    ChatwootAdapter.in_scope?(config.binding) and config.binding.status == :enabled and
      config.assistant.status == :active and
      config.assistant.audience == :public
  end

  @doc false
  def write_enabled?(config) do
    mode = if ChatwootAdapter.staging?(), do: :staging, else: :fake

    not EmergencyOverride.blocked?(config.control) and permitted?(config) and
      config.binding.operating_mode == :automatic and
      config.control.status == :enabled and config.control.mode == mode and
      ChatwootAdapter.runtime_write_enabled?()
  end

  if Mix.env() == :test do
    @doc false
    def shadow_fixture?(binding) do
      ChatwootAdapter.in_scope?(binding) and
        (binding.operating_mode != :assisted or ChatwootAdapter.fixture()[:assisted_draft] == true) and
        match?(
          %{
            shadow_evaluation: true,
            response_policy: :shadow_decision,
            assistant_id: id,
            adapter: {_, _}
          }
          when id == binding.assistant_id,
          ChatwootAdapter.fixture()
        )
    end
  else
    @doc false
    def shadow_fixture?(_binding), do: false
  end

  @doc false
  def shadow_evaluation_enabled?(config) do
    not EmergencyOverride.blocked?(config.control) and permitted?(config) and
      config.binding.operating_mode in [:shadow, :assisted] and
      config.control.status == :enabled and config.control.mode == :shadow_test and
      shadow_fixture?(config.binding)
  end

  @doc false
  def epoch_snapshot(config, session) do
    %{
      ownership_epoch: session.ownership_epoch,
      assistant_epoch: config.assistant.security_epoch,
      binding_epoch: config.binding.security_epoch,
      control_epoch: config.control.security_epoch
    }
  end

  @doc false
  def current?(config, session, row) do
    epochs = epoch_snapshot(config, session)
    Map.take(row, Map.keys(epochs)) == epochs
  end

  @doc false
  def pending_input?(session, except_id \\ nil) do
    where =
      session
      |> Map.take([:contact_id | @conversation])
      |> Map.merge(%{kind: :input, state: :dispatched, disposition: :pending})

    where = if except_id, do: Map.put(where, :id, %{not_eq: except_id}), else: where

    with {:ok, rows} <- store_read(InboundEvent, :pending, %{}, where, many: true, limit: 1) do
      {:ok, rows != []}
    end
  end

  @doc false
  def active_run(session, opts \\ []),
    do:
      store_read(
        SupportRun,
        :active,
        %{},
        %{session_id: session.id, state: %{in: @active_runs}},
        opts
      )

  @doc false
  def blocking_delivery(session, opts \\ []) do
    # An UNKNOWN intent still blocks this conversation if the old generation closed.
    with {:ok, sessions} <-
           store_read(SupportSession, :by_conversation, %{}, Map.take(session, @conversation),
             many: true,
             sort: [:id]
           ) do
      opts = Keyword.merge([many: true, sort: [:id], limit: 1], opts)

      case store_read(
             OutboundDelivery,
             :for_session,
             %{},
             %{
               session_id: %{in: Enum.map(sessions, & &1.id)},
               state: %{in: [:pending, :sending, :unknown]}
             },
             opts
           ) do
        {:ok, rows} -> {:ok, List.first(rows)}
        error -> error
      end
    end
  end

  @doc false
  def observe(config, session, observation, now) do
    attrs = %{
      observed_status: observation.status,
      observed_assignee: observation.assignee,
      observed_at: now
    }

    cond do
      session.state == :closed ->
        {:ok, session}

      observation.status == :resolved ->
        close_locked(session, attrs, now)

      observation.assignee == :human ->
        human_takeover(session, attrs, now)

      eligible_bot?(config, session, observation) and session.state == :unverified ->
        store_update(
          session,
          :activate_bot,
          Map.merge(attrs, next_epoch(session))
        )

      true ->
        store_update(session, :verify_owner, attrs)
    end
  end

  @doc false
  def eligible_bot?(config, session, observation) do
    permitted?(config) and not session.human_inhibit and observation.status == :pending and
      observation.assignee == :bot and observation.can_reply and
      observation.team == config.binding.handoff_team_id
  end

  @doc false
  def human_takeover(%{state: state} = session, attrs, now)
      when state in [:unverified, :bot_active] do
    with :ok <- fence(session, now, :human_takeover),
         {:ok, updated} <-
           store_update(
             session,
             :observe_human_takeover,
             Map.merge(attrs, next_epoch(session))
           ) do
      {:ok, updated}
    end
  end

  def human_takeover(%{state: :closed, human_inhibit: false} = session, _attrs, _now),
    do: store_update(session, :inhibit_closed, %{})

  def human_takeover(%{state: :closed} = session, _attrs, _now), do: {:ok, session}

  def human_takeover(session, attrs, _now), do: store_update(session, :verify_owner, attrs)

  @doc false
  def signed_handoff_takeover_attributes(%{state: :handoff_pending} = session, now) do
    # Signed ingress fences the intent in the same transaction as takeover.
    # A consumed dispatch stays uncertain until independently reconciled.
    with :ok <- fence(session, now, :human_takeover) do
      {:ok, next_epoch(session)}
    end
  end

  @doc false
  def close_locked(session, observation, now) do
    with {:ok, attrs} <- close_attributes(session, now, :resolved) do
      store_update(session, :close, Map.merge(observation, attrs))
    end
  end

  @doc false
  def close_attributes(session, now, reason) do
    with {:ok, outstanding} <- blocking_delivery(session),
         :ok <- fence(session, now, reason) do
      inhibit = reason == :manual_closure or session.human_inhibit or outstanding != nil

      {:ok,
       Map.merge(next_epoch(session), %{
         closed_at: now,
         reason_code: reason,
         human_inhibit: inhibit
       })}
    end
  end

  @doc false
  def request_locked(config, %{state: :bot_active} = session, now) do
    cond do
      ChatwootAdapter.staging?() -> request_local_locked(config, session, now)
      write_enabled?(config) -> stage_handoff(config, session, now, :explicit_handoff)
      true -> request_local_locked(config, session, now)
    end
  end

  def request_locked(_, _, _), do: {:error, :invalid_transition}

  @doc false
  def request_local_locked(config, %{state: :bot_active} = session, now) do
    with true <- ChatwootAdapter.in_scope?(config.binding),
         :ok <- fence(session, now, :explicit_handoff),
         {:ok, session} <- store_update(session, :request_handoff, next_epoch(session)),
         {:ok, intent} <- create_intent(config, session, nil, :handoff_status, now),
         {:ok, _} <- store_update(intent, :cancel, %{reason_code: :explicit_handoff}) do
      {:ok, session}
    else
      false -> {:error, :scope_denied}
      error -> error
    end
  end

  def request_local_locked(_, _, _), do: {:error, :invalid_transition}

  @doc false
  def route_overdue_locked(
        config,
        %{
          state: :bot_active,
          human_inhibit: false,
          observed_status: :pending,
          observed_assignee: :bot
        } = session,
        now
      ) do
    cond do
      ChatwootAdapter.staging?() and write_enabled?(config) ->
        request_local_locked(config, session, now)

      write_enabled?(config) or
          (not ChatwootAdapter.staging?() and config.binding.operating_mode == :shadow and
             permitted?(config)) ->
        # Shadow records the intent and inhibit. Delivery still checks mode and
        # fresh remote ownership before permitting a status write.
        stage_handoff(config, session, now, :late_input)

      true ->
        {:ok, session}
    end
  end

  def route_overdue_locked(_, session, _), do: {:ok, session}

  @doc false
  def route_shadow_locked(config, session, observation, now, reason \\ :explicit_handoff)

  if Mix.env() == :test do
    def route_shadow_locked(config, session, observation, now, reason) do
      if session.state == :bot_active and not session.human_inhibit and
           shadow_evaluation_enabled?(config) and
           local_handoff_allowed?(config, session, observation) do
        stage_handoff(config, session, now, reason)
      else
        {:error, :scope_denied}
      end
    end

    # A transient read failure grants no remote authority. For the local
    # handoff use only the last verified bot ownership under the current locks.
    defp local_handoff_allowed?(_, session, :observation_unavailable),
      do: session.observed_status == :pending and session.observed_assignee == :bot

    defp local_handoff_allowed?(config, session, observation),
      do: eligible_bot?(config, session, observation)
  else
    def route_shadow_locked(_, _, _, _, _), do: {:error, :scope_denied}
  end

  defp stage_handoff(config, session, now, reason) do
    with :ok <- fence(session, now, reason),
         {:ok, session} <- store_update(session, :request_handoff, next_epoch(session)),
         {:ok, delivery} <- prepare(config, session, nil, :handoff_status, DateTime.add(now, 300)),
         :ok <- audit_local_route(delivery, reason) do
      {:ok, session}
    end
  end

  defp audit_local_route(delivery, reason)
       when reason in [:human_requested, :admission_limited, :budget_exhausted, :idle_triage] do
    with {:ok, _} <- VoelgoedAi.Support.SystemAudit.append(delivery, :local_handoff, reason),
         do: :ok
  end

  defp audit_local_route(_, _), do: :ok

  @doc false
  def confirm_locked(%{state: :handoff_pending} = session),
    do: store_update(session, :confirm_handoff, %{})

  def confirm_locked(session), do: {:ok, session}

  @doc false
  def prepare(config, session, run, purpose, deadline) do
    with {:ok, row} <- create_intent(config, session, run, purpose, deadline),
         {:ok, _} <- enqueue(Deliver, %{"delivery_id" => row.id}),
         {:ok, _} <- enqueue(Sweep, %{"delivery_id" => row.id}, scheduled_at: deadline) do
      {:ok, row}
    end
  end

  # A manual local route commits a cancelled intent without a delivery job.
  # The durable state remains terminal even if a stale delivery job reappears.
  defp create_intent(config, session, run, purpose, deadline) do
    {purpose, payload_digest} =
      case purpose do
        {:typed_reply, digest} -> {:public_reply, digest}
        other -> {other, nil}
      end

    delivery = %{
      session_id: session.id,
      payload_digest: payload_digest,
      purpose: purpose,
      visibility: if(purpose == :public_reply, do: :public, else: :operational),
      operation_ref: Ash.UUIDv7.generate(),
      correlation_id: session.correlation_id,
      deadline_at: deadline
    }

    with {:ok, attrs} <- template(delivery, config, run) do
      store_create(OutboundDelivery, :prepare, Map.merge(attrs, epoch_snapshot(config, session)))
    end
  end

  defp template(%{purpose: :handoff_status} = attrs, _config, _run), do: {:ok, attrs}

  defp template(%{payload_digest: digest} = attrs, config, %{decision: :typed_reply} = run)
       when is_binary(digest) do
    if write_enabled?(config),
      do: {:ok, Map.put(attrs, :run_id, run.id)},
      else: {:error, :stale_policy}
  end

  defp template(attrs, config, run) do
    with {:ok, revision} <- Configuration.current_revision(config.assistant),
         true <- revision.id == run.assistant_revision_id do
      {:ok,
       Map.merge(attrs, %{
         run_id: run.id,
         template_version: revision.template_version,
         template_hash: revision.config_hash
       })}
    else
      _ -> {:error, :stale_policy}
    end
  end

  @doc false
  def enqueue(worker, args, opts \\ []), do: Oban.insert(worker.new(args, opts))

  @doc false
  def in_transaction(fun), do: Repo.transact(fun)

  @doc false
  def fence_unincorporated_input(%{kind: kind} = event, now) when kind in [:input, :oversize] do
    with {:ok, session} <- lock_latest(event) do
      fence_unincorporated_input(event, session, now)
    end
  end

  def fence_unincorporated_input(_, _), do: :ok

  @doc false
  def fence_unincorporated_input(
        %{kind: kind, contact_id: contact} = event,
        %{contact_id: contact} = session,
        now
      )
      when kind in [:input, :oversize] do
    if Map.take(event, @conversation) == Map.take(session, @conversation) do
      # An expired pending reply has already lost permission to send. Leave it
      # to deadline recovery, while still settling ambiguity on sending claims.
      fence_work(session, now, :late_input, %{
        purpose: :public_reply,
        or: [%{state: :sending}, %{deadline_at: %{greater_than: now}}]
      })
    else
      :ok
    end
  end

  def fence_unincorporated_input(_, _, _), do: :ok

  @doc false
  def fence_message_update(event, now) do
    with {:ok, session} <- lock_latest(event) do
      if session && session.contact_id == event.contact_id &&
           Map.take(session, @conversation) == Map.take(event, @conversation) do
        fence_work(session, now, :history_changed, %{
          purpose: :public_reply,
          or: [%{state: :sending}, %{deadline_at: %{greater_than: now}}]
        })
      else
        :ok
      end
    end
  end

  defp fence(session, now, reason), do: fence_work(session, now, reason, %{})

  defp fence_work(session, now, reason, filter) do
    with {:ok, run} <- active_run(session, lock: true),
         :ok <- cancel_run(run, now, reason) do
      fence_deliveries(session, now, reason, filter)
    end
  end

  defp fence_deliveries(session, now, reason, filter) do
    where = Map.merge(filter, %{session_id: session.id, state: %{in: [:pending, :sending]}})

    with {:ok, rows} <-
           store_read(OutboundDelivery, :for_session, %{}, where,
             lock: true,
             many: true,
             sort: [:id]
           ) do
      Enum.reduce_while(rows, :ok, fn row, :ok ->
        case VoelgoedAi.Support.Delivery.fence(row, now, reason) do
          {:ok, _} -> {:cont, :ok}
          error -> {:halt, error}
        end
      end)
    end
  end

  defp cancel_run(nil, _, _), do: :ok

  defp cancel_run(run, now, reason) do
    case store_update(run, :cancel, %{
           finished_at: now,
           reason_code: reason
         }) do
      {:ok, _} -> :ok
      error -> error
    end
  end

  defp next_epoch(session), do: %{ownership_epoch: session.ownership_epoch + 1}
end
