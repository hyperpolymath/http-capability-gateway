# SPDX-License-Identifier: MPL-2.0
defmodule HttpCapabilityGateway.GovernanceV2WireTest do
  use ExUnit.Case, async: false

  alias HttpCapabilityGateway.{CircuitBreaker, Gateway, K9Contract, PolicyCompiler, VeriSimDB}

  @app :http_capability_gateway
  @path "/v2/fixture"
  @server "v2-fixture"
  @event [:http_capability_gateway, :decision_receipt]
  @rule %{
    "path" => @path,
    "id" => "read-fixture",
    "capability" => "fixture.read",
    "verb" => "GET",
    "exposure" => "internal"
  }

  defmodule Backend do
    import Plug.Conn
    def init(owner), do: owner

    def call(conn, owner) do
      send(owner, {:backend, conn.request_path, Map.new(conn.req_headers)})

      case conn.query_string do
        "slow" ->
          Process.sleep(25)
          send_resp(conn, 200, "fixture only")

        "wait" ->
          send(owner, {:waiting, self()})

          receive do
            :resume -> send_resp(conn, 200, "original revision")
          after
            5_000 -> send_resp(conn, 504, "test stalled")
          end

        "down" ->
          send_resp(conn, 502, "upstream failure")

        _ ->
          send_resp(conn, 200, "fixture only")
      end
    end
  end

  def capture(@event, %{count: 1}, receipt, owner), do: send(owner, {:receipt, receipt})

  defp listen(plug, opts) do
    ref = make_ref()
    {:ok, _} = Plug.Cowboy.http(plug, opts, port: 0, ip: {127, 0, 0, 1}, ref: ref)
    on_exit(fn -> Plug.Cowboy.shutdown(ref) end)
    "http://127.0.0.1:#{:ranch.get_port(ref)}"
  end

  setup do
    keys = [
      :policy_table,
      :circuit_breaker,
      :policy_regex_table,
      :backend_url,
      :trusted_proxies,
      :trust_level_header,
      :trust_level_source,
      :strip_trust_header
    ]

    saved = for key <- keys, do: {key, Application.fetch_env(@app, key)}
    handler = make_ref()
    :ok = :telemetry.attach(handler, @event, &__MODULE__.capture/4, self())

    on_exit(fn ->
      :telemetry.detach(handler)
      K9Contract.remove(@path, :GET)
      CircuitBreaker.reset(@server)

      for {key, value} <- saved do
        case value do
          :error -> Application.delete_env(@app, key)
          {:ok, old} -> Application.put_env(@app, key, old)
        end
      end
    end)

    Application.put_env(@app, :circuit_breaker, %{
      failure_threshold: 5,
      half_open_after_ms: 30_000
    })

    Application.put_env(@app, :backend_url, listen(Backend, self()))
    Application.delete_env(@app, :trusted_proxies)
    Application.put_env(@app, :trust_level_header, "x-trust-level")
    Application.put_env(@app, :trust_level_source, "header")
    Application.put_env(@app, :strip_trust_header, false)
    activate([@rule])
    {:ok, url: listen(Gateway, [])}
  end

  defp activate(routes) do
    policy = %{"dsl_version" => "2", "governance" => %{"routes" => routes}}
    {:ok, snapshot} = PolicyCompiler.compile(policy, delete_old: false)
    snapshot.digest
  end

  defp request(url, path, method \\ :get) do
    Req.request!(
      method: method,
      url: url <> path,
      headers: [
        {"x-trust-level", "internal"},
        {"x-request-id", "client-marker"},
        {"x-forwarded-for", "192.0.2.1"},
        {"authorization", "Bearer private-marker"}
      ],
      redirect: false,
      retry: false,
      raw: true
    )
  end

  defp observation(response) do
    {response.status, Map.delete(response.headers, "date"), response.body}
  end

  defp contract(opts) do
    attrs = %{
      service: @server,
      route_pattern: @path,
      verb: :GET,
      max_latency_ms: 500,
      rate_limit: 100,
      timeout_ms: 2_000,
      breach_policy: :log,
      trust_threshold: :internal
    }

    assert {:ok, _} = K9Contract.register(Map.merge(attrs, opts))
  end

  test "the same request in two policy worlds has one public projection and distinct private reasons",
       %{url: url} do
    path = @path <> "?token=query-marker"
    absent = activate([])
    first = request(url, path)

    assert_receive {:receipt,
                    %{policy_digest: ^absent, reason: :unmatched, rule_id: nil} = missing},
                   2_000

    protected = activate([@rule])
    second = request(url, path)

    assert_receive {:receipt,
                    %{
                      policy_digest: ^protected,
                      reason: :insufficient_trust,
                      rule_id: "read-fixture",
                      capability: "fixture.read"
                    } = denied},
                   2_000

    assert {404, headers, ""} = observation(first)
    assert observation(first) == observation(second)
    assert Enum.any?(headers["cache-control"], &String.contains?(&1, "no-store"))
    refute Map.has_key?(headers, "x-request-id")
    refute absent == protected
    refute denied.request_id == missing.request_id

    for receipt <- [missing, denied] do
      assert %{action: :deny, trust: :untrusted, status: 404, backend: :not_attempted} = receipt

      for secret <- ["client-marker", "private-marker", "query-marker", @path, "192.0.2.1"] do
        refute Jason.encode!(receipt) =~ secret
      end
    end

    refute_receive {:backend, _, _}
    refute_receive {:receipt, _}
  end

  test "a trusted edge can reach the same backend exactly once and receives a fresh identity",
       %{url: url} do
    Application.put_env(@app, :trusted_proxies, ["127.0.0.1"])
    assert %{status: 200, body: "fixture only"} = request(url, @path)
    assert_receive {:backend, @path, headers}, 2_000
    assert_receive {:receipt, %{action: :allow, backend: :responded, request_id: id}}, 2_000
    assert headers["x-trust-level"] == "internal"
    assert headers["x-request-id"] == id
    refute id == "client-marker"
    refute_receive {:backend, _, _}
    refute_receive {:receipt, _}
  end

  test "a K9 refusal is concealed even when the backend circuit is open", %{url: url} do
    missing = request(url, "/v2/absent")
    assert_receive {:receipt, %{reason: :unmatched}}, 2_000
    activate([%{@rule | "exposure" => "public"}])
    contract(%{})
    CircuitBreaker.trip(@server)
    :sys.get_state(CircuitBreaker)
    refute CircuitBreaker.allow?(@server)
    assert observation(request(url, @path)) == observation(missing)

    assert_receive {:receipt, %{action: :deny, reason: :contract_trust, backend: :not_attempted}},
                   2_000

    Application.put_env(@app, :trusted_proxies, ["127.0.0.1"])
    assert %{status: 503, body: ""} = request(url, @path)
    assert_receive {:receipt, %{action: :reject, reason: :circuit_open}}, 2_000
    refute_receive {:backend, _, _}
    refute_receive {:receipt, _}
  end

  test "the post-proxy fallback sends only the degraded response", %{url: url} do
    Application.put_env(@app, :trusted_proxies, ["127.0.0.1"])
    contract(%{max_latency_ms: 1, breach_policy: :fallback})
    assert %{status: 503, body: ""} = request(url, @path <> "?slow")
    assert_receive {:backend, @path, _}, 2_000

    assert_receive {:receipt,
                    %{breach: :fallback, status: 503, backend: :responded, backend_status: 200}},
                   2_000

    refute_receive {:receipt, _}
  end

  test "only the exact health and readiness probes bypass policy", %{url: url} do
    for path <- ["/health", "/ready"] do
      assert %{status: 200} = request(url, path)
    end

    for path <- ["/metrics", "/api/v1/minikaran", "/health/", "/v2/fixture/"] do
      assert %{status: 404, body: ""} = request(url, path)
      assert_receive {:receipt, %{reason: :unmatched}}, 2_000
    end

    assert %{status: 404, body: ""} = request(url, @path, :post)
    assert_receive {:receipt, %{verb: :POST, reason: :unmatched}}, 2_000
    refute_receive {:backend, _, _}
    refute_receive {:receipt, _}
  end

  test "a reload during a backend call affects only subsequent admissions", %{url: url} do
    old = activate([%{@rule | "exposure" => "public"}])
    in_flight = Task.async(fn -> request(url, @path <> "?wait") end)
    assert_receive {:backend, @path, _}, 2_000
    assert_receive {:waiting, backend}, 2_000
    new = activate([])
    assert %{status: 404} = request(url, @path)
    assert_receive {:receipt, %{reason: :unmatched, policy_digest: ^new}}, 2_000
    send(backend, :resume)
    assert %{status: 200, body: "original revision"} = Task.await(in_flight)
    assert_receive {:receipt, %{action: :allow, policy_digest: ^old}}, 2_000
    refute_receive {:backend, _, _}
    refute_receive {:receipt, _}
  end

  test "failures close admission for authorised callers without exposing circuit state to others",
       %{url: url} do
    contract(%{})
    Application.put_env(@app, :trusted_proxies, ["127.0.0.1"])
    CircuitBreaker.reset(@server)

    for _ <- 1..5 do
      assert %{status: 502} = request(url, @path <> "?down")
      assert_receive {:backend, @path, _}, 2_000
      assert_receive {:receipt, %{backend: :responded, status: 502}}, 2_000
    end

    :sys.get_state(CircuitBreaker)
    assert %{state: :open} = CircuitBreaker.status(@server)
    assert %{status: 503} = request(url, @path)
    assert_receive {:receipt, %{reason: :circuit_open, backend: :not_attempted}}, 2_000

    Application.put_env(@app, :trusted_proxies, [])
    assert %{status: 404} = request(url, @path)
    assert_receive {:receipt, %{reason: :insufficient_trust}}, 2_000
    CircuitBreaker.reset(@server)
    assert %{status: 404} = request(url, @path)
    assert_receive {:receipt, %{reason: :insufficient_trust}}, 2_000
    refute_receive {:backend, _, _}
    Application.put_env(@app, :trusted_proxies, ["127.0.0.1"])
    assert %{status: 200} = request(url, @path)
    assert_receive {:receipt, %{action: :allow, status: 200}}, 2_000
  end

  test "unknown methods yield a bounded receipt in the audit buffer" do
    :sys.get_state(VeriSimDB)
    :ets.delete_all_objects(:capgw_verisimdb_buffer)
    conn = Plug.Test.conn("EXTENSION", @path) |> Gateway.call([])
    assert conn.status == 404 and conn.resp_body == ""
    assert_receive {:receipt, %{verb: :unknown, request_id: id}}, 2_000
    :sys.get_state(VeriSimDB)

    assert [{_, %{schema: "hcg.decision.v2", request_id: ^id, action: :deny}}] =
             :ets.tab2list(:capgw_verisimdb_buffer)
  end
end
