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

    send(owner, {ref, :finch_options, safe_options(request)})

    try do
      result = Req.Finch.run(request)
      send(owner, {ref, :transport_result, transport_result(result)})
      result
    rescue
      exception ->
        send(
          owner,
          {ref, :transport_result,
           {:adapter_exception, exception.__struct__, safe_reason(exception)}}
        )

        reraise exception, __STACKTRACE__
    end
  end

  def collect(ref) do
    %{
      finch_options: receive_evidence(ref, :finch_options),
      transport_result: receive_evidence(ref, :transport_result)
    }
  end

  defp maybe_set_endpoint(request, nil), do: request
  defp maybe_set_endpoint(request, endpoint), do: Req.merge(request, url: endpoint)

  defp receive_evidence(ref, tag) do
    receive do
      {^ref, ^tag, evidence} -> evidence
    after
      0 -> :not_captured
    end
  end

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
