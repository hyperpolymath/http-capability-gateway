# SPDX-License-Identifier: MPL-2.0
defmodule HttpCapabilityGateway.GovernanceV2 do
  @moduledoc """
  HTTP-only v2 pipeline. All access refusals share a single public projection.
  Capacity failures and backend responses remain distinguishable. One private
  receipt records the outcome of each completed non-probe request.
  """

  import Plug.Conn

  alias HttpCapabilityGateway.{
    CircuitBreaker,
    K9Contract,
    PolicyCompiler,
    PolicyV2,
    Proxy,
    RateLimiter,
    VeriSimDB
  }

  @event [:http_capability_gateway, :decision_receipt]

  @spec call(Plug.Conn.t(), PolicyV2.t()) :: Plug.Conn.t()
  def call(conn, snapshot) do
    case RateLimiter.call(conn, []) do
      %{halted: true} = limited ->
        finish(limited, snapshot, nil, :reject, :rate_limited)

      %{method: "GET", request_path: path} = probe when path in ["/health", "/ready"] ->
        status = if path == "/health", do: "healthy", else: "ready"

        probe
        |> put_resp_content_type("application/json")
        |> send_resp(200, Jason.encode!(%{status: status}))

      conn ->
        case PolicyV2.decide(snapshot, conn.request_path, conn.method, conn.assigns.trust_level) do
          {:deny, reason, rule} -> deny(conn, snapshot, rule, reason)
          {:allow, rule} -> preflight(conn, snapshot, rule)
        end
    end
  end

  defp deny(conn, snapshot, rule, reason) do
    conn |> send_resp(404, "") |> finish(snapshot, rule, :deny, reason)
  end

  defp preflight(conn, snapshot, rule) do
    contract = K9Contract.lookup(conn.request_path, rule.verb)

    check =
      if contract, do: K9Contract.enforce_pre_proxy(contract, conn.assigns.trust_level), else: :ok

    case check do
      {:error, :trust_insufficient} ->
        deny(conn, snapshot, rule, :contract_trust)

      {:error, :contract_rate_limited} ->
        conn
        |> put_resp_header("retry-after", "1")
        |> send_resp(429, "")
        |> finish(snapshot, rule, :reject, :contract_rate_limited)

      :ok ->
        dispatch(conn, snapshot, rule, contract)
    end
  end

  defp dispatch(conn, snapshot, rule, contract) do
    backend = if contract, do: contract.service, else: "default"
    url = Application.get_env(:http_capability_gateway, :backend_url)

    cond do
      not is_binary(url) or url == "" ->
        conn |> send_resp(503, "") |> finish(snapshot, rule, :reject, :no_backend)

      not CircuitBreaker.allow?(backend) ->
        conn |> send_resp(503, "") |> finish(snapshot, rule, :reject, :circuit_open)

      true ->
        result = Proxy.forward(conn, rule, contract)

        case result.private[:hcg_backend] do
          :responded ->
            if result.status >= 500,
              do: CircuitBreaker.record_failure(backend),
              else: CircuitBreaker.record_success(backend)

            finish(result, snapshot, rule, :allow, :backend_response)

          :attempted ->
            CircuitBreaker.record_failure(backend)
            finish(result, snapshot, rule, :allow, :transport_error)

          nil ->
            finish(result, snapshot, rule, :reject, :invalid_body)
        end
    end
  end

  defp finish(conn, snapshot, rule, action, reason) do
    receipt = %{
      schema: "hcg.decision.v2",
      request_id: conn.assigns.request_id,
      policy_digest: snapshot.digest,
      rule_id: rule && rule.id,
      capability: rule && rule.capability,
      verb: PolicyCompiler.safe_verb_atom(conn.method) || :unknown,
      trust: conn.assigns.trust_level,
      action: action,
      reason: reason,
      status: conn.status,
      backend: Map.get(conn.private, :hcg_backend, :not_attempted),
      backend_status: conn.private[:hcg_backend_status],
      breach: conn.private[:hcg_breach]
    }

    VeriSimDB.audit_receipt(receipt)
    :telemetry.execute(@event, %{count: 1}, receipt)
    conn
  end
end
