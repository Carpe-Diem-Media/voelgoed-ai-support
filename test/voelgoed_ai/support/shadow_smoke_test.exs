defmodule VoelgoedAi.Support.ShadowSmokeTest do
  use ExUnit.Case, async: false

  import VoelgoedAi.ShadowWorkflowFixture

  @moduletag :provider_smoke
  @moduletag :requires_pgvector

  # This matches the frozen single-slot reservation in Generation. The
  # operator must confirm the provider project's prices and separate cap.
  @cap_nano_usd 525_375_000

  test "owner-approved one-call smoke uses the governed proposal action" do
    assert System.get_env("VGAS_SMOKE_OWNER_APPROVED") == "yes"
    assert System.get_env("VGAS_SMOKE_CAP_NANO_USD") == Integer.to_string(@cap_nano_usd)
    assert System.get_env("TEST_DATABASE_HOST") == "127.0.0.1"
    assert System.get_env("TEST_DATABASE_PORT") == "55435"

    fixture_key = System.get_env("VGAS_SMOKE_OPENAI_API_KEY")

    assert is_binary(fixture_key) and byte_size(fixture_key) > 0,
           "the separate owner-approved smoke key must be injected by the authorized runner"

    latch = :atomics.new(1, [])
    owner = self()
    transport_ref = make_ref()
    ctx = setup_faq(:en, "grounded")
    id = queue(ctx, question(:en))

    configure(ctx,
      generation: fn request ->
        # GenerationTransport checks the HTTPS endpoint, exact model,
        # request schema, output ceiling and stateless options first.
        :ok = :atomics.compare_exchange(latch, 1, 0, 1)
        committed_before_wire(id, "generate")

        VoelgoedAi.Support.ShadowSmokeTransport.run(
          request,
          fixture_key,
          nil,
          owner,
          transport_ref
        )
      end
    )

    try do
      assert :ok = perform(id)
      assert Agent.get(ctx.hits, & &1) == %{embedding: 1, generation: 1}
      assert :atomics.get(latch, 1) == 1
      assert_no_writes(ctx)

      assert [
               ["query_embedding", "succeeded", _, _, "settled", _, _],
               ["generate", "succeeded", input, output, "settled", charge, @cap_nano_usd]
             ] = attempts(id)

      assert output <= 500
      assert charge <= @cap_nano_usd

      IO.puts("Smoke trusted usage input=#{input} output=#{output} charge_nano_usd=#{charge}")
    after
      # ExUnit runs this before fixture on_exit cleanup removes the durable evidence.
      emit_smoke_diagnostics(id, transport_ref)
    end
  end

  defp emit_smoke_diagnostics(id, transport_ref) do
    transport =
      receive do
        {^transport_ref, result} -> result
      after
        0 -> :not_captured
      end

    usage =
      try do
        case Enum.find(attempts(id), fn [purpose | _] -> purpose == "generate" end) do
          ["generate", state, input, output, reservation, _charge, _reserved] ->
            %{
              attempt_state: state,
              reservation_state: reservation,
              input_tokens_present: is_integer(input),
              output_tokens_present: is_integer(output),
              trusted_usage: is_integer(input) and is_integer(output)
            }

          nil ->
            :no_generation_evidence
        end
      rescue
        _ -> :unavailable
      end

    IO.puts("Smoke diagnostic transport=#{inspect(transport)} usage=#{inspect(usage)}")
  end
end

defmodule VoelgoedAi.Support.ShadowSmokeTransport do
  @moduledoc false

  def run(request, api_key, endpoint, owner, ref) do
    timeout = min(15_000, request.options.receive_timeout)

    request =
      request
      |> Req.Request.put_header("authorization", "Bearer " <> api_key)
      |> Req.merge(
        receive_timeout: timeout,
        finch: [
          pool_timeout: timeout,
          protocols: [:http1],
          conn_opts: [transport_opts: [timeout: timeout]]
        ]
      )
      |> maybe_set_endpoint(endpoint)

    send(owner, {ref, {:finch_options, safe_options(request)}})

    try do
      result = Req.Finch.run(request)
      send(owner, {ref, transport_result(result)})
      result
    rescue
      exception ->
        send(owner, {ref, {:adapter_exception, exception.__struct__, safe_reason(exception)}})
        reraise exception, __STACKTRACE__
    end
  end

  defp maybe_set_endpoint(request, nil), do: request
  defp maybe_set_endpoint(request, endpoint), do: Req.merge(request, url: endpoint)

  defp safe_options(request) do
    finch = request.options[:finch] || []
    conn_opts = Keyword.get(finch, :conn_opts, [])
    transport_opts = Keyword.get(conn_opts, :transport_opts, [])

    %{
      receive_timeout: request.options[:receive_timeout],
      pool_timeout: Keyword.get(finch, :pool_timeout),
      protocols: Keyword.get(finch, :protocols),
      connect_timeout: Keyword.get(transport_opts, :timeout),
      has_connect_options: Map.has_key?(request.options, :connect_options),
      redirect: request.options[:redirect],
      retry: request.options[:retry],
      max_retries: request.options[:max_retries]
    }
  end

  defp transport_result({_request, %Req.Response{status: 200}}), do: {:http_response, 200}

  defp transport_result({_request, %Req.Response{status: status}}) when status in 100..599,
    do: {:http_rejection, status}

  defp transport_result({_request, exception}) when is_exception(exception),
    do: {:adapter_error, exception.__struct__, safe_reason(exception)}

  defp transport_result(_), do: :unclassified_adapter_result

  defp safe_reason(%ArgumentError{message: "cannot set both :finch and :connect_options"}),
    do: :incompatible_finch_options

  defp safe_reason(%ArgumentError{}), do: :argument_error
  defp safe_reason(%Req.TransportError{reason: :timeout}), do: :timeout
  defp safe_reason(%Req.TransportError{}), do: :transport_error
  defp safe_reason(%Req.HTTPError{}), do: :http_error
  defp safe_reason(_), do: :unclassified
end

defmodule VoelgoedAi.Support.ShadowSmokeFinchRegressionTest do
  use ExUnit.Case, async: false

  alias VoelgoedAi.Intelligence.GenerationTransport
  alias VoelgoedAi.Support.ShadowSmokeTransport

  @timeout 1_000

  test "governed generation options reach a loopback HTTP/1 Finch server once" do
    owner = self()
    ref = make_ref()
    now = DateTime.utc_now()

    attempt = %{
      id: Ash.UUIDv7.generate(),
      dispatch_fence: Ash.UUIDv7.generate(),
      deadline_at: DateTime.add(now, 5, :second)
    }

    options =
      GenerationTransport.options(
        attempt,
        {owner, ref},
        fn request -> {request, Req.Response.new(status: 200, body: "unused")} end,
        %{},
        @timeout,
        fn -> {:ok, DateTime.add(now, 5, :second)} end
      )

    assert Keyword.get(options, :redirect) == false
    assert Keyword.get(options, :retry) == false
    assert Keyword.get(options, :max_retries) == 0

    {endpoint, listener, server} = start_loopback("{}", owner)

    request_options =
      [url: "https://api.openai.com/v1/responses", method: :post, body: "synthetic loopback"] ++
        Keyword.take(options, [
          :redirect,
          :retry,
          :max_retries,
          :receive_timeout,
          :finch,
          :connect_options
        ])

    request = Req.new(request_options)

    try do
      result =
        try do
          {:ok,
           ShadowSmokeTransport.run(
             request,
             "synthetic-loopback-key",
             endpoint,
             owner,
             ref
           )}
        rescue
          exception ->
            {:adapter_exception, exception.__struct__}
        end

      assert_receive {^ref, {:finch_options, safe_options}}, 1_000
      assert_receive {^ref, transport_result}, 1_000
      assert {:http_response, 200} = transport_result
      assert {:ok, {_request, %Req.Response{status: 200}}} = result

      assert_receive {:loopback_request, "POST /v1/responses HTTP/1.1"}, 1_000
      assert_receive {:loopback_complete, 1}, 1_000
      refute_received {:loopback_request, _}

      assert safe_options == %{
               receive_timeout: @timeout,
               pool_timeout: @timeout,
               protocols: [:http1],
               connect_timeout: @timeout,
               has_connect_options: false,
               redirect: false,
               retry: false,
               max_retries: 0
             }
    after
      :gen_tcp.close(listener)
      Task.shutdown(server, 1_000)
    end
  end

  defp start_loopback(body, owner) do
    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, :inet, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

    {:ok, {_address, port}} = :inet.sockname(listener)
    server = Task.async(fn -> accept_loopback(listener, body, owner, 0) end)
    {"http://127.0.0.1:#{port}/v1/responses", listener, server}
  end

  defp accept_loopback(listener, body, owner, count) do
    timeout = if count == 0, do: 2_000, else: 200

    case :gen_tcp.accept(listener, timeout) do
      {:ok, socket} ->
        with {:ok, request} <- read_request(socket) do
          request_line = request |> String.split("\r\n", parts: 2) |> hd()
          send(owner, {:loopback_request, request_line})

          response =
            [
              "HTTP/1.1 200 OK\r\n",
              "content-type: application/json\r\n",
              "content-length: #{byte_size(body)}\r\n",
              "connection: close\r\n\r\n",
              body
            ]

          :ok = :gen_tcp.send(socket, response)
          :gen_tcp.close(socket)
          accept_loopback(listener, body, owner, count + 1)
        else
          _ ->
            :gen_tcp.close(socket)
            send(owner, {:loopback_error, :invalid_request})
        end

      {:error, :timeout} ->
        send(owner, {:loopback_complete, count})

      {:error, _} ->
        send(owner, {:loopback_error, :listener_failure})
    end
  end

  defp read_request(socket, data \\ <<>>) do
    case :binary.match(data, "\r\n\r\n") do
      {header_end, 4} ->
        header = binary_part(data, 0, header_end)
        body_start = header_end + 4
        body_length = content_length(header)

        if byte_size(data) - body_start >= body_length do
          {:ok, data}
        else
          read_more(socket, data)
        end

      :nomatch ->
        read_more(socket, data)
    end
  end

  defp read_more(socket, data) do
    case :gen_tcp.recv(socket, 0, 1_000) do
      {:ok, chunk} -> read_request(socket, data <> chunk)
      error -> error
    end
  end

  defp content_length(header) do
    case Regex.run(~r/(?:\A|\r\n)content-length:\s*(\d+)/i, header) do
      [_, value] -> String.to_integer(value)
      nil -> 0
    end
  end
end
