defmodule VoelgoedAi.Support.ChatwootStaging do
  @moduledoc """
  Default-off Chatwoot v4.20 staging adapter for one configured account and
  Website inbox. The history token is used only for GET; the Agent Bot token is
  used only for a single public reply POST.
  """

  @behaviour VoelgoedAi.Support.ChatwootAdapter

  alias VoelgoedAi.Support.ChatwootAdapter.{
    Destination,
    History,
    Message,
    Observation
  }

  @max_id 2_147_483_647
  @history_limit 20
  @max_response_bytes 1_048_576
  @max_reply_bytes 4_096
  @request_limit_ms 500
  @staging_enabled "VGAS_CHATWOOT_STAGING_ENABLED"

  defmodule Config do
    @moduledoc false
    @enforce_keys [
      :base_url,
      :installation_ref,
      :account_id,
      :inbox_id,
      :bot_id,
      :credential_ref,
      :handoff_team_id,
      :batch_size,
      :inbox_message_limit,
      :global_message_limit,
      :bot_token,
      :history_token,
      :signing_secret,
      :fixed_reply,
      :template_version
    ]
    defstruct @enforce_keys ++ [request_options: []]
  end

  @type t :: %Config{}

  @doc false
  def load(environment \\ System.get_env()) when is_map(environment) do
    case Map.get(environment, @staging_enabled) do
      nil -> :disabled
      "false" -> :disabled
      "true" -> build_config(environment)
      _ -> {:error, :invalid_configuration}
    end
  end

  @doc false
  def in_scope?(%Config{} = config, row) when is_map(row) do
    account = field(row, :external_account_id, :account)
    inbox = field(row, :external_inbox_id, :inbox)
    installation = field(row, :installation_ref, :installation)
    conversation = field(row, :conversation_id, :conversation)

    installation == config.installation_ref and account == config.account_id and
      inbox == config.inbox_id and
      (is_nil(conversation) or conversation in 1..@max_id) and
      optional_match?(row, :credential_ref, config.credential_ref) and
      optional_match?(row, :handoff_team_id, config.handoff_team_id)
  end

  def in_scope?(_, _), do: false

  @impl true
  def conversation(%Config{} = config, %Destination{} = destination, budget) do
    with :ok <- qualify_read_destination(config, destination),
         {:ok, status, body} <-
           request(config, :get, conversation_path(destination), nil, budget),
         {:ok, response} <- json_response(status, body, :read),
         {:ok, observation} <- qualify_observation(response, destination, config) do
      {:ok, observation}
    end
  end

  @impl true
  def history(%Config{} = config, %Destination{} = destination, limit, budget) do
    with true <- limit == @history_limit,
         :ok <- qualify_read_destination(config, destination),
         {:ok, status, body} <-
           request(
             config,
             :get,
             messages_path(destination),
             nil,
             budget,
             query: %{"filter_internal_messages" => "true"}
           ),
         {:ok, response} <- json_response(status, body, :read),
         {:ok, history} <- qualify_history(response, destination, config) do
      {:ok, history}
    else
      false -> {:error, :unavailable}
      {:error, _} = error -> error
    end
  end

  @impl true
  def decision_history(_, _, _, _), do: {:error, :unavailable}

  @impl true
  def reply(%Config{} = config, %Destination{} = destination, text, operation, budget) do
    with :ok <- qualify_destination(config, destination),
         true <- valid_reply?(config, text) and valid_operation?(operation),
         {:ok, status, body} <-
           request(
             config,
             :post,
             messages_path(destination),
             %{
               "content" => text,
               "message_type" => "outgoing",
               "private" => false,
               "content_type" => "text",
               "source_id" => operation
             },
             budget
           ),
         {:ok, response} <- json_response(status, body, :write),
         {:ok, id} <- qualify_reply(response, destination, operation, config) do
      {:ok, destination, id}
    else
      false -> {:error, {:not_issued, :scope_denied}}
      {:error, {:not_issued, _}} = error -> error
      _ -> {:error, :uncertain}
    end
  end

  @impl true
  def open_for_handoff(_config, _destination, _operation, _budget),
    do: {:error, {:not_issued, :disabled}}

  @doc false
  def request_options(%Config{request_options: options}) when is_list(options), do: options
  def request_options(_), do: []

  defp build_config(environment) do
    with {:ok, base_url} <- https_origin(environment, "VGAS_CHATWOOT_BASE_URL"),
         {:ok, installation_ref} <- bounded_ref(environment, "VGAS_CHATWOOT_INSTALLATION_REF"),
         {:ok, account_id} <- positive_id(environment, "VGAS_CHATWOOT_ACCOUNT_ID"),
         {:ok, inbox_id} <- positive_id(environment, "VGAS_CHATWOOT_INBOX_ID"),
         {:ok, bot_id} <- positive_id(environment, "VGAS_CHATWOOT_BOT_ID"),
         {:ok, credential_ref} <- bounded_ref(environment, "VGAS_CHATWOOT_CREDENTIAL_REF"),
         {:ok, handoff_team_id} <- positive_id(environment, "VGAS_CHATWOOT_HANDOFF_TEAM_ID"),
         {:ok, batch_size} <- bounded_limit(environment, "VGAS_CHATWOOT_STAGING_BATCH_SIZE", 20),
         {:ok, inbox_message_limit} <-
           bounded_limit(environment, "VGAS_CHATWOOT_STAGING_INBOX_MESSAGES_PER_MINUTE", 10_000),
         {:ok, global_message_limit} <-
           bounded_limit(environment, "VGAS_CHATWOOT_STAGING_GLOBAL_MESSAGES_PER_MINUTE", 10_000),
         {:ok, bot_token} <- secret(environment, "VGAS_CHATWOOT_BOT_TOKEN", 1),
         {:ok, history_token} <- secret(environment, "VGAS_CHATWOOT_HISTORY_TOKEN", 1),
         {:ok, signing_secret} <- secret(environment, "VGAS_CHATWOOT_SIGNING_SECRET", 32),
         {:ok, fixed_reply} <- fixed_reply(environment),
         {:ok, template_version} <- template_version(environment) do
      {:ok,
       %Config{
         base_url: base_url,
         installation_ref: installation_ref,
         account_id: account_id,
         inbox_id: inbox_id,
         bot_id: bot_id,
         credential_ref: credential_ref,
         handoff_team_id: handoff_team_id,
         batch_size: batch_size,
         inbox_message_limit: inbox_message_limit,
         global_message_limit: global_message_limit,
         bot_token: bot_token,
         history_token: history_token,
         signing_secret: signing_secret,
         fixed_reply: fixed_reply,
         template_version: template_version
       }}
    else
      _ -> {:error, :invalid_configuration}
    end
  end

  defp https_origin(environment, key) do
    case Map.get(environment, key) do
      value when is_binary(value) and byte_size(value) <= 2_048 ->
        uri = URI.parse(value)

        if uri.scheme == "https" and is_binary(uri.host) and uri.host != "" and
             is_nil(uri.userinfo) and is_nil(uri.query) and is_nil(uri.fragment) and
             uri.path in [nil, "", "/"] and (is_nil(uri.port) or uri.port in 1..65_535) do
          {:ok, String.trim_trailing(value, "/")}
        else
          {:error, :invalid_configuration}
        end

      _ ->
        {:error, :invalid_configuration}
    end
  end

  defp bounded_ref(environment, key) do
    case Map.get(environment, key) do
      value when is_binary(value) and byte_size(value) in 1..64 ->
        if Regex.match?(~r/\A[A-Za-z0-9][A-Za-z0-9._-]*\z/, value),
          do: {:ok, value},
          else: {:error, :invalid_configuration}

      _ ->
        {:error, :invalid_configuration}
    end
  end

  defp positive_id(environment, key) do
    case Map.get(environment, key) do
      value when is_binary(value) and byte_size(value) <= 10 ->
        case Integer.parse(value) do
          {number, ""} when number in 1..@max_id -> {:ok, number}
          _ -> {:error, :invalid_configuration}
        end

      _ ->
        {:error, :invalid_configuration}
    end
  end

  defp bounded_limit(environment, key, maximum) do
    case Map.get(environment, key) do
      value when is_binary(value) and byte_size(value) <= 5 ->
        case Integer.parse(value) do
          {number, ""} when number in 1..maximum//1 -> {:ok, number}
          _ -> {:error, :invalid_configuration}
        end

      _ ->
        {:error, :invalid_configuration}
    end
  end

  defp secret(environment, key, minimum_bytes) do
    case Map.get(environment, key) do
      value
      when is_binary(value) and byte_size(value) >= minimum_bytes and byte_size(value) <= 4_096 ->
        if String.trim(value) == "", do: {:error, :invalid_configuration}, else: {:ok, value}

      _ ->
        {:error, :invalid_configuration}
    end
  end

  defp fixed_reply(environment) do
    case Map.get(environment, "VGAS_CHATWOOT_FIXED_REPLY") do
      value when is_binary(value) and byte_size(value) in 1..@max_reply_bytes ->
        if String.trim(value) == "", do: {:error, :invalid_configuration}, else: {:ok, value}

      _ ->
        {:error, :invalid_configuration}
    end
  end

  defp template_version(environment) do
    case Map.get(environment, "VGAS_CHATWOOT_TEMPLATE_VERSION") do
      value when is_binary(value) and byte_size(value) in 1..64 ->
        if Regex.match?(~r/\A[A-Za-z0-9][A-Za-z0-9._-]*\z/, value),
          do: {:ok, value},
          else: {:error, :invalid_configuration}

      _ ->
        {:error, :invalid_configuration}
    end
  end

  defp field(row, :installation_ref, :installation),
    do: Map.get(row, :installation_ref, Map.get(row, :installation))

  defp field(row, :external_account_id, :account),
    do: Map.get(row, :external_account_id, Map.get(row, :account))

  defp field(row, :external_inbox_id, :inbox),
    do: Map.get(row, :external_inbox_id, Map.get(row, :inbox))

  defp field(row, :conversation_id, :conversation),
    do: Map.get(row, :conversation_id, Map.get(row, :conversation))

  defp optional_match?(row, key, expected),
    do: not Map.has_key?(row, key) or Map.get(row, key) == expected

  defp qualify_destination(config, destination) do
    if in_scope?(config, destination), do: :ok, else: {:error, {:not_issued, :scope_denied}}
  end

  defp qualify_read_destination(config, destination) do
    if in_scope?(config, destination), do: :ok, else: {:error, :scope_denied}
  end

  defp conversation_path(destination),
    do: "/api/v1/accounts/#{destination.account}/conversations/#{destination.conversation}"

  defp messages_path(destination), do: conversation_path(destination) <> "/messages"

  defp request(config, method, path, json, budget, options \\ []) do
    timeout = min(budget, @request_limit_ms)
    expires_at = System.monotonic_time(:millisecond) + timeout

    if timeout > 0 do
      url = config.base_url <> path <> query_string(Keyword.get(options, :query, %{}))
      token = if method == :post, do: config.bot_token, else: config.history_token

      request_options = [
        method: method,
        url: url,
        headers: [{"api_access_token", token}, {"accept", "application/json"}],
        json: json,
        retry: false,
        max_retries: 0,
        redirect: false,
        max_redirects: 0,
        compressed: false,
        decode_body: false,
        into: &collect_bounded/2,
        finch: [
          pool_timeout: timeout,
          receive_timeout: timeout,
          request_timeout: timeout,
          protocols: [:http1],
          conn_opts: [transport_opts: [timeout: timeout]]
        ]
      ]

      options = Keyword.merge(request_options(config), request_options)

      bounded_request(options, expires_at)
    else
      {:error, :deadline}
    end
  end

  # Finch's HTTP/1 pool, connect and receive timers apply to separate phases.
  # Run the synchronous request in a linked task so expiry or owner exit ends
  # local wire work, including a queued checkout. Bytes already sent may have
  # reached Chatwoot, so a timed-out POST is still uncertain.
  defp bounded_request(options, expires_at) do
    task =
      Task.async(fn ->
        if remaining(expires_at) > 0, do: request_once(options), else: {:error, :deadline}
      end)

    case Task.yield(task, max(remaining(expires_at), 0)) do
      {:ok, result} ->
        if remaining(expires_at) > 0, do: result, else: {:error, :deadline}

      nil ->
        Task.shutdown(task, :brutal_kill)
        {:error, :deadline}
    end
  end

  defp remaining(expires_at), do: expires_at - System.monotonic_time(:millisecond)

  defp request_once(options) do
    case Req.request(options) do
      {:ok, response} ->
        if Map.get(response.private, :staging_response_too_large, false) do
          {:error, :response_too_large}
        else
          {:ok, response.status, Map.get(response.private, :staging_response_body, "")}
        end

      {:error, %Req.TransportError{reason: :timeout}} ->
        {:error, :deadline}

      _ ->
        {:error, :unavailable}
    end
  rescue
    _ -> {:error, :unavailable}
  end

  defp collect_bounded({:data, chunk}, {request, response}) do
    body = Map.get(response.private, :staging_response_body, "")

    if byte_size(body) + byte_size(chunk) > @max_response_bytes do
      response = %{
        response
        | private: Map.put(response.private, :staging_response_too_large, true)
      }

      {:halt, {request, response}}
    else
      response = %{
        response
        | private: Map.put(response.private, :staging_response_body, body <> chunk)
      }

      {:cont, {request, response}}
    end
  end

  defp query_string(query) when map_size(query) == 0, do: ""
  defp query_string(query), do: "?" <> URI.encode_query(query)

  defp json_response(status, body, _kind) when status in 200..299 do
    case Jason.decode(body) do
      {:ok, response} when is_map(response) -> {:ok, response}
      _ -> {:error, :unavailable}
    end
  end

  defp json_response(401, _body, :read), do: {:error, :scope_denied}
  defp json_response(403, _body, :read), do: {:error, :scope_denied}
  defp json_response(404, _body, :read), do: {:error, :scope_denied}
  defp json_response(429, _body, :read), do: {:error, :rate_limited}
  defp json_response(_, _, :read), do: {:error, :unavailable}
  defp json_response(_, _, :write), do: {:error, :uncertain}

  defp qualify_observation(
         %{
           "id" => conversation,
           "account_id" => account,
           "inbox_id" => inbox,
           "status" => status,
           "can_reply" => can_reply,
           "meta" => %{"sender" => %{"id" => contact}} = meta
         },
         %Destination{conversation: conversation, account: account, inbox: inbox} = destination,
         %Config{} = config
       )
       when contact in 1..@max_id and is_boolean(can_reply) do
    with {:ok, status} <- status(status),
         {:ok, assignee} <- assignee(meta, config),
         {:ok, team} <- team(meta) do
      {:ok,
       %Observation{
         destination: destination,
         status: status,
         assignee: assignee,
         contact: contact,
         can_reply: can_reply,
         team: team
       }}
    else
      _ -> {:error, :scope_denied}
    end
  end

  defp qualify_observation(_, _, _), do: {:error, :scope_denied}

  defp status("pending"), do: {:ok, :pending}
  defp status("open"), do: {:ok, :open}
  defp status("resolved"), do: {:ok, :resolved}
  defp status(_), do: {:error, :scope_denied}

  defp assignee(
         %{"assignee_type" => "AgentBot", "assignee" => %{"id" => id} = assignee},
         %Config{bot_id: id}
       ) do
    if optional_type?(assignee, "agent_bot"), do: {:ok, :bot}, else: {:error, :scope_denied}
  end

  defp assignee(%{"assignee_type" => "User", "assignee" => %{"id" => id} = assignee}, _)
       when id in 1..@max_id do
    if optional_type?(assignee, "user"), do: {:ok, :human}, else: {:error, :scope_denied}
  end

  defp assignee(%{"assignee_type" => type}, _)
       when type in [nil, ""],
       do: {:ok, :unassigned}

  defp assignee(meta, _) when not is_map_key(meta, "assignee_type"),
    do: {:ok, :unassigned}

  defp assignee(_, _), do: {:error, :scope_denied}

  defp optional_type?(assignee, expected) do
    case Map.get(assignee, "type") do
      nil -> true
      ^expected -> true
      _ -> false
    end
  end

  defp team(%{"team" => %{"id" => id}}) when id in 1..@max_id, do: {:ok, id}
  defp team(%{"team" => nil}), do: {:ok, nil}
  defp team(meta) when not is_map_key(meta, "team"), do: {:ok, nil}
  defp team(_), do: {:error, :scope_denied}

  defp qualify_history(
         %{
           "meta" => %{"contact" => %{"id" => contact}},
           "payload" => messages
         },
         destination,
         %Config{} = config
       )
       when contact in 1..@max_id and is_list(messages) and length(messages) < @history_limit do
    with {:ok, projected} <- project_messages(messages, destination, config, contact),
         :ok <- strictly_ordered(projected) do
      {:ok, %History{destination: destination, messages: projected, contact: contact}}
    else
      _ -> {:error, :scope_denied}
    end
  end

  # Chatwoot's v4.20.0 latest page is capped at 20 with no total count.
  # A full page is therefore not proof of complete history.
  defp qualify_history(_, _, _), do: {:error, :scope_denied}

  defp project_messages(messages, destination, config, contact) do
    messages
    |> Enum.reduce_while({:ok, []}, fn message, {:ok, acc} ->
      case project_message(message, destination, config, contact) do
        {:ok, projected} -> {:cont, {:ok, [projected | acc]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, projected} -> {:ok, Enum.reverse(projected)}
      error -> error
    end
  end

  defp project_message(
         %{
           "id" => id,
           "inbox_id" => inbox,
           "conversation_id" => conversation,
           "message_type" => type,
           "private" => false,
           "created_at" => created_at,
           "source_id" => source_id,
           "sender" => %{"id" => sender_id, "type" => sender_type}
         } = message,
         %Destination{inbox: inbox, conversation: conversation} = _destination,
         %Config{} = config,
         contact
       )
       when id in 1..@max_id and created_at in 0..9_223_372_036_854_775_807 do
    with {:ok, kind} <- message_sender(type, sender_type, sender_id, contact, config),
         true <- valid_source_id?(source_id),
         true <-
           Map.get(message, "attachments", []) == [] and
             is_list(Map.get(message, "attachments", [])) do
      {:ok,
       %Message{
         id: id,
         sender: kind,
         visibility: :public,
         operation: source_id,
         created_at: created_at,
         attachments?: false,
         edited?: false
       }}
    else
      _ -> {:error, :scope_denied}
    end
  end

  defp project_message(_, _, _, _), do: {:error, :scope_denied}

  defp message_sender(0, "contact", id, id, _), do: {:ok, :contact}
  defp message_sender(1, "agent_bot", id, _, %Config{bot_id: id}), do: {:ok, :bot}
  defp message_sender(1, "user", id, _, _) when id in 1..@max_id, do: {:ok, :human}
  defp message_sender(_, _, _, _, _), do: {:error, :scope_denied}

  defp strictly_ordered(messages) do
    timestamps = Enum.map(messages, & &1.created_at)
    ids = Enum.map(messages, & &1.id)

    if length(ids) == MapSet.size(MapSet.new(ids)) and
         Enum.all?(Enum.chunk_every(timestamps, 2, 1, :discard), fn [left, right] ->
           left < right
         end),
       do: :ok,
       else: {:error, :scope_denied}
  end

  defp valid_source_id?(nil), do: true
  defp valid_source_id?(source_id), do: is_binary(source_id) and byte_size(source_id) <= 128

  defp qualify_reply(
         %{
           "id" => id,
           "inbox_id" => inbox,
           "conversation_id" => conversation,
           "message_type" => 1,
           "private" => false,
           "source_id" => operation,
           "sender" => %{"id" => bot_id, "type" => "agent_bot"}
         },
         %Destination{inbox: inbox, conversation: conversation},
         operation,
         %Config{bot_id: bot_id}
       )
       when id in 1..@max_id,
       do: {:ok, id}

  defp qualify_reply(_, _, _, _), do: {:error, :uncertain}

  defp valid_reply?(config, text),
    do:
      is_binary(text) and byte_size(text) in 1..@max_reply_bytes and
        String.trim(text) != "" and text == config.fixed_reply

  defp valid_operation?(operation),
    do:
      is_binary(operation) and byte_size(operation) in 1..64 and
        Regex.match?(~r/\A[A-Za-z0-9._-]+\z/, operation)
end

defimpl Inspect, for: VoelgoedAi.Support.ChatwootStaging.Config do
  import Inspect.Algebra

  def inspect(config, opts) do
    redacted =
      config
      |> Map.from_struct()
      |> Map.update!(:bot_token, fn _ -> "[REDACTED]" end)
      |> Map.update!(:history_token, fn _ -> "[REDACTED]" end)
      |> Map.update!(:signing_secret, fn _ -> "[REDACTED]" end)
      |> Map.put(:request_options, [])

    concat(["#ChatwootStaging.Config<", to_doc(redacted, opts), ">"])
  end
end
