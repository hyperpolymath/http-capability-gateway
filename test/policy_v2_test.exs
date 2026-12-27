# SPDX-License-Identifier: MPL-2.0
defmodule HttpCapabilityGateway.PolicyV2Test do
  use ExUnit.Case, async: false

  alias HttpCapabilityGateway.{PolicyCompiler, PolicyLoader, PolicyV2, PolicyValidator}

  @route %{
    "id" => "menu",
    "capability" => "catalog.read",
    "path" => "/menu",
    "verb" => "GET",
    "exposure" => "public"
  }

  defp policy(routes), do: %{"dsl_version" => "2", "governance" => %{"routes" => routes}}

  test "the checked-in policy has a deterministic digest and no legacy fallback" do
    assert {:ok, raw} = PolicyLoader.load_from_file("config/policy-v2.example.yaml")
    assert :ok = PolicyValidator.validate(raw)
    assert {:ok, snap} = PolicyCompiler.compile(raw, atomic_swap: false)
    assert {:ok, ^snap} = PolicyV2.compile(policy(Enum.reverse(raw["governance"]["routes"])))
    assert %{exact_routes: 3, global_rules: 0, regex_routes: 0} = PolicyCompiler.stats(snap)
    assert {:error, :no_match} = PolicyCompiler.lookup(snap, "/menu", :GET)

    assert {:allow, %{capability: "catalog.read"}} =
             PolicyV2.decide(snap, "/menu", "GET", :untrusted)

    assert {:deny, :unmatched, nil} = PolicyV2.decide(snap, "/menu", "HEAD", :internal)
  end

  test "the entire exposure and trust matrix follows the declared hierarchy" do
    for {exposure, allowed} <- [
          {"public", [:untrusted, :authenticated, :internal]},
          {"authenticated", [:authenticated, :internal]},
          {"internal", [:internal]}
        ],
        trust <- [:untrusted, :authenticated, :internal, :invalid] do
      {:ok, snap} = PolicyV2.compile(policy([%{@route | "exposure" => exposure}]))
      decision = PolicyV2.decide(snap, "/menu", "GET", trust)
      assert match?({:allow, _}, decision) == trust in allowed

      for verb <- ["POST", "OPTIONS", "get", "UNKNOWN"] do
        assert {:deny, :unmatched, nil} = PolicyV2.decide(snap, "/menu", verb, trust)
      end
    end
  end

  test "root sequences, multiple documents and malformed v2 shapes fail closed" do
    assert {:error, _} = PolicyLoader.load_policy("- dsl_version: '2'")
    assert {:error, _} = PolicyLoader.load_policy("dsl_version: '2'\ndsl_version: '1'")
    assert {:error, _} = PolicyLoader.load_policy("governance:\n  routes: []\n  routes: []")
    assert {:error, _} = PolicyLoader.load_policy("dsl_version: '2'\n---\ndsl_version: '1'")

    for invalid <- [
          Map.put(policy([]), "stealth", %{}),
          put_in(policy([]), ["governance", "global_verbs"], ["GET"]),
          policy([nil]),
          policy([Map.put(@route, "backend", "ignored")]),
          policy([Map.delete(@route, "capability")]),
          policy([%{@route | "verb" => "TRACE"}]),
          policy([%{@route | "verb" => 123}]),
          policy([%{@route | "exposure" => "internl"}]),
          policy([%{@route | "id" => "bad id"}]),
          policy([@route, %{@route | "id" => "other"}]),
          policy([@route, %{@route | "path" => "/other"}]),
          policy(for n <- 1..257, do: %{@route | "id" => "a#{n}", "path" => "/a#{n}"})
        ] do
      assert {:error, _} = PolicyValidator.validate(invalid)
      assert {:error, _} = PolicyCompiler.compile(invalid, atomic_swap: false)
    end

    for path <- [
          "/health",
          "/ready",
          "/metrics",
          "/api/v1/minikaran",
          "/.",
          "/a/../b",
          "/users/*",
          "/a%2Fb",
          "/a?b",
          "/a#b",
          "//a",
          "/b/",
          "^/menu$",
          nil
        ] do
      assert {:error, _} = PolicyV2.compile(policy([%{@route | "path" => path}]))
    end
  end

  test "invalid reload preserves the active snapshot and a valid swap preserves existing readers" do
    keys = [:policy_table, :policy_regex_table]
    saved = for key <- keys, do: {key, Application.fetch_env(:http_capability_gateway, key)}

    on_exit(fn ->
      for {key, value} <- saved do
        case value do
          :error -> Application.delete_env(:http_capability_gateway, key)
          {:ok, old} -> Application.put_env(:http_capability_gateway, key, old)
        end
      end
    end)

    {:ok, before_swap} = PolicyCompiler.compile(policy([@route]), delete_old: false)
    assert {:error, _} = PolicyCompiler.compile(policy([@route, @route]))
    assert Application.fetch_env!(:http_capability_gateway, :policy_table) == before_swap
    {:ok, after_swap} = PolicyCompiler.compile(policy([]))
    refute before_swap.digest == after_swap.digest
    assert {:deny, :unmatched, nil} = PolicyV2.decide(after_swap, "/menu", "GET", :internal)
    assert {:allow, _} = PolicyV2.decide(before_swap, "/menu", "GET", :untrusted)

    assert {:ok, _} =
             PolicyCompiler.compile(%{
               "dsl_version" => "1",
               "governance" => %{"global_verbs" => []}
             })
  end
end
