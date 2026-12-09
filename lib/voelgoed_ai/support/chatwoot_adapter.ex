defmodule VoelgoedAi.Support.ChatwootAdapter do
  @moduledoc """
  Qualified Chatwoot operations in the local support workflow. All callbacks
  receive the remaining request budget in milliseconds. Only the delivery
  worker invokes write callbacks.
  """

  alias VoelgoedAi.Governance.EmergencyOverride
  alias VoelgoedAi.Repo
  alias VoelgoedAi.Support.{Delivery, OutboundDelivery}
  alias VoelgoedAi.Support.ChatwootStaging

  defmodule Destination do
    @moduledoc "Server-derived qualification for one Chatwoot conversation."
    @enforce_keys [:installation, :account, :inbox, :conversation]
    defstruct @enforce_keys

    @type t :: %__MODULE__{
            installation: String.t(),
            account: pos_integer(),
            inbox: pos_integer(),
            conversation: pos_integer()
          }
  end

  defmodule Observation do
    @moduledoc "Bounded conversation status, assignment and reply qualification."
    @enforce_keys [:destination, :status, :assignee, :contact, :can_reply]
    defstruct @enforce_keys ++ [:team]

    @type t :: %__MODULE__{
            destination: Destination.t(),
            status: :pending | :open | :resolved,
            assignee: :bot | :human | :unassigned,
            contact: pos_integer(),
            can_reply: boolean(),
            team: pos_integer() | nil
          }
  end

  defmodule Message do
    @moduledoc "One public message fact in verified history order."
    @enforce_keys [:id, :sender, :visibility]
    defstruct @enforce_keys ++
                [operation: nil, created_at: nil, attachments?: false, edited?: false]

    @type t :: %__MODULE__{
            id: pos_integer(),
            sender: :contact | :bot | :human,
            visibility: :public | :private,
            operation: String.t() | nil,
            created_at: non_neg_integer() | nil,
            attachments?: boolean(),
            edited?: boolean()
          }
  end

  defmodule History do
    @moduledoc "A bounded public-message projection qualified to one conversation."
    @enforce_keys [:destination, :messages]
    defstruct @enforce_keys ++ [contact: nil]

    @type t :: %__MODULE__{
            destination: Destination.t(),
            messages: [Message.t()],
            contact: pos_integer() | nil
          }
  end

  defmodule TextMessage do
    @moduledoc "Public text with verified sender and explicit edit and attachment facts."
    @enforce_keys [:id, :sender, :contact_id, :visibility, :edited?, :attachments?, :text]
    defstruct @enforce_keys

    @type t :: %__MODULE__{
            id: pos_integer(),
            sender: :contact | :bot | :human,
            contact_id: pos_integer() | nil,
            visibility: :public | :private,
            edited?: boolean(),
            attachments?: boolean(),
            text: String.t()
          }
  end

  defmodule TextHistory do
    @moduledoc "Ordered text qualified to one destination and its verified contact."
    @enforce_keys [:destination, :contact, :messages]
    defstruct @enforce_keys

    @type t :: %__MODULE__{
            destination: Destination.t(),
            contact: pos_integer(),
            messages: [TextMessage.t()]
          }
  end

  @doc false
  def in_scope?(row) do
    keys = [:installation_ref, :external_account_id, :external_inbox_id]

    case staging_config() do
      %ChatwootStaging.Config{} = config -> ChatwootStaging.in_scope?(config, row)
      nil -> Enum.any?(fixtures(), &(Map.take(&1, keys) == Map.take(row, keys)))
    end
  end

  @doc false
  def staging?, do: match?(%ChatwootStaging.Config{}, staging_config())

  @doc false
  def ingress_enabled?, do: staging?() or is_map(fixture())

  @doc false
  def staging_config do
    case Application.get_env(:voelgoed_ai, :chatwoot_adapter, :disabled) do
      {:staging, %ChatwootStaging.Config{} = config} -> config
      _ -> nil
    end
  end

  @doc false
  def webhook_scope(installation) when is_binary(installation) do
    case staging_config() do
      %ChatwootStaging.Config{installation_ref: ^installation} = config ->
        {:ok,
         %{
           installation_ref: config.installation_ref,
           external_account_id: config.account_id,
           external_inbox_id: config.inbox_id
         }, config.signing_secret}

      nil ->
        if Application.get_env(:voelgoed_ai, :chatwoot_adapter, :disabled) == :disabled do
          {:error, :disabled}
        else
          fixture_webhook_scope(installation)
        end

      # Unknown installations get the same 404 as an unconfigured endpoint.
      _ ->
        {:error, :disabled}
    end
  end

  def webhook_scope(_), do: {:error, :disabled}

  if Mix.env() == :test do
    defp fixture_webhook_scope(installation) do
      case fixture() do
        %{installation_ref: ^installation, signing_key: key} = fixture ->
          {:ok, Map.take(fixture, [:installation_ref, :external_account_id, :external_inbox_id]),
           key}

        _ ->
          {:error, :disabled}
      end
    end
  else
    defp fixture_webhook_scope(_), do: {:error, :disabled}
  end

  @type read_failure :: :scope_denied | :unavailable | :deadline | :rate_limited
  @type write_failure :: {:not_issued, :scope_denied | :unavailable | :deadline} | :uncertain

  @callback conversation(term(), Destination.t(), pos_integer()) ::
              {:ok, Observation.t()} | {:error, read_failure()}
  @callback history(term(), Destination.t(), pos_integer(), pos_integer()) ::
              {:ok, History.t()} | {:error, read_failure()}
  @callback decision_history(term(), Destination.t(), pos_integer(), pos_integer()) ::
              {:ok, TextHistory.t()} | {:error, read_failure()}
  @optional_callbacks decision_history: 4
  @callback reply(term(), Destination.t(), String.t(), String.t(), pos_integer()) ::
              {:ok, Destination.t(), pos_integer()} | {:error, write_failure()}
  @callback open_for_handoff(term(), Destination.t(), String.t(), pos_integer()) ::
              :ok | {:error, write_failure()}

  @doc false
  def now do
    case Enum.find(fixtures(), &Map.has_key?(&1, :clock)) do
      %{clock: clock} -> clock.()
      nil -> test_now()
    end
  end

  if Mix.env() == :test do
    defp test_now do
      case Application.get_env(:voelgoed_ai, :support_fixture) do
        %{clock: clock} when is_function(clock, 0) -> clock.()
        _ -> DateTime.utc_now()
      end
    end
  else
    defp test_now, do: DateTime.utc_now()
  end

  @doc false
  def destination(row) do
    %Destination{
      installation: row.installation_ref,
      account: row.external_account_id,
      inbox: row.external_inbox_id,
      conversation: row.conversation_id
    }
  end

  @doc false
  def write_fixture? do
    Enum.any?(fixtures(), fn settings ->
      match?(%{adapter: {_, _}}, settings) and
        not match?(%{response_policy: :shadow_decision}, settings)
    end)
  end

  @doc false
  def runtime_write_enabled? do
    staging?() or write_fixture?()
  end

  # A public human message hands the session to the operator in staging. TEST
  # fixtures opt in explicitly so the same decision branch runs without the
  # staging transport.
  @doc false
  def takeover_on_human_message?, do: staging?() or takeover_fixture?()

  @doc false
  def write(operation, destination, args, deadline, %OutboundDelivery{} = claim, generation)
      when operation in [:reply, :open_for_handoff] do
    with false <- Repo.in_transaction?(),
         %{adapter: {module, context}, staging?: staging?} <- configured_adapter(),
         true <- not staging? or operation == :reply,
         false <- EmergencyOverride.asserted?(),
         true <- Delivery.current_for_wire?(operation, destination, args, claim, generation),
         false <- EmergencyOverride.asserted?() do
      budget = min(500, DateTime.diff(deadline, now(), :millisecond))

      if budget > 0,
        do: apply(module, operation, [context, destination] ++ args ++ [budget]),
        else: {:error, {:not_issued, :deadline}}
    else
      _ -> {:error, {:not_issued, :disabled}}
    end
  end

  @doc false
  def call(operation, destination, args, deadline)
      when operation in [:conversation, :history, :decision_history] do
    budget = min(500, DateTime.diff(deadline, now(), :millisecond))

    with true <- budget > 0 and not Repo.in_transaction?(),
         %{adapter: {module, context}} <- configured_adapter() do
      apply(module, operation, [context, destination] ++ args ++ [budget])
    else
      _ -> {:error, :unavailable}
    end
  end

  defp configured_adapter do
    case staging_config() do
      %ChatwootStaging.Config{} = config ->
        %{adapter: {ChatwootStaging, config}, staging?: true, history_limit: 20}

      nil ->
        case Enum.find(fixtures(), &match?(%{adapter: {_, _}}, &1)) do
          %{adapter: _} = fixture -> Map.put(fixture, :staging?, false)
          _ -> nil
        end
    end
  end

  @doc false
  def observe(session, deadline) do
    destination = destination(session)

    case call(:conversation, destination, [], deadline) do
      {:ok, %Observation{destination: ^destination, contact: contact} = observation}
      when contact == session.contact_id ->
        {:ok, observation}

      {:error, _} = error ->
        error

      _ ->
        {:error, :scope_denied}
    end
  end

  @doc false
  def history(session, deadline) do
    limit = if staging?(), do: 20, else: fixture()[:history_limit]

    if is_integer(limit) and limit > 0 do
      destination = destination(session)

      case call(:history, destination, [limit], deadline) do
        {:ok, %History{destination: ^destination, messages: messages} = history}
        when is_list(messages) and length(messages) <= limit ->
          contact_matches? = history.contact == session.contact_id

          if contact_matches? and Enum.all?(messages, &public_message?/1),
            do: {:ok, messages},
            else: {:error, :scope_denied}

        {:error, _} = error ->
          error

        _ ->
          {:error, :scope_denied}
      end
    else
      {:error, :unavailable}
    end
  end

  if Mix.env() == :test do
    @doc false
    def decision_context(session, ids, deadline) do
      with {:ok, messages} <- text_history(session, deadline) do
        VoelgoedAi.Support.DecisionContext.project(messages, ids, session.contact_id)
      end
    end

    @doc false
    def receipt_text(event, deadline) do
      with %{shadow_evaluation: true} <- fixture(),
           {:ok, messages} <- text_history(event, deadline) do
        VoelgoedAi.Support.DecisionContext.receipt_text(messages, event.contact_id)
      else
        {:error, _} = error -> error
        _ -> {:error, :unavailable}
      end
    end

    defp text_history(session, deadline) do
      destination = destination(session)
      contact = session.contact_id

      with %{adapter: {module, _}} = settings <- fixture(),
           true <- settings[:shadow_evaluation] == true or settings[:evidence_fixture] == true,
           true <- function_exported?(module, :decision_history, 4),
           {:ok, %TextHistory{destination: ^destination, contact: ^contact, messages: messages}} <-
             call(:decision_history, destination, [15], deadline) do
        {:ok, messages}
      else
        {:ok, _} -> {:error, :scope_denied}
        {:error, _} = error -> error
        _ -> {:error, :unavailable}
      end
    end
  else
    @doc false
    def decision_context(_, _, _), do: {:error, :unavailable}
    @doc false
    def receipt_text(_, _), do: {:error, :unavailable}
  end

  def has_human_message?(messages) when is_list(messages),
    do: Enum.any?(messages, &match?(%Message{sender: :human, visibility: :public}, &1))

  def has_human_message?(_), do: false

  defp public_message?(%Message{visibility: :public, id: id, sender: sender}),
    do:
      is_integer(id) and id in 1..9_223_372_036_854_775_807 and sender in [:contact, :bot, :human]

  defp public_message?(_), do: false

  if Mix.env() == :test do
    @doc false
    def fixture do
      if Application.get_env(:voelgoed_ai, :chatwoot_adapter, :disabled) == :fixture do
        Application.get_env(:voelgoed_ai, :support_fixture)
      end
    end

    defp fixtures do
      case fixture() do
        %{} = configured -> [configured]
        _ -> []
      end
    end

    defp takeover_fixture?, do: match?(%{takeover_on_human: true}, fixture())
  else
    @doc false
    def fixture, do: nil
    # No Chatwoot adapter or trusted inbox is registered outside TEST.
    defp fixtures, do: []
    # Outside TEST the fixture is always nil, so no takeover opt-in exists.
    defp takeover_fixture?, do: false
  end
end
