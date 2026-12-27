# SPDX-License-Identifier: MPL-2.0
defmodule HttpCapabilityGateway.PolicyV2 do
  @moduledoc """
  A small, immutable HTTP exposure policy. Each literal path and method
  has exactly one owner. A request keeps its snapshot until completion.
  """

  alias HttpCapabilityGateway.{PolicyCompiler, SafeTrust}

  @enforce_keys [:rules, :digest]
  defstruct [:rules, :digest]

  @type rule :: %{
          id: String.t(),
          capability: String.t(),
          exposure: String.t(),
          verb: atom()
        }
  @type t :: %__MODULE__{rules: %{{String.t(), String.t()} => rule()}, digest: String.t()}
  @type decision ::
          {:allow, rule()} | {:deny, :insufficient_trust, rule()} | {:deny, :unmatched, nil}

  @label ~r/\A[a-z][a-z0-9_.:-]{0,63}\z/
  @segment ~r/\A[A-Za-z0-9_~.-]+\z/
  @reserved ["/health", "/ready", "/metrics", "/api/v1/minikaran"]
  @fields ~w(capability exposure id path verb)

  @spec compile(map()) :: {:ok, t()} | {:error, String.t()}
  def compile(
        %{"dsl_version" => "2", "governance" => %{"routes" => routes} = governance} = policy
      )
      when map_size(policy) == 2 and map_size(governance) == 1 and is_list(routes) and
             length(routes) <= 256 do
    with {:ok, rules, _ids} <- collect(routes, %{}, MapSet.new()) do
      # Fixed field order, no maps in the digest input. Binding order does
      # not affect a policy with unique method/path keys.
      entries =
        for {{path, verb}, rule} <- rules do
          {path, verb, rule.id, rule.capability, rule.exposure}
        end

      bytes = :erlang.term_to_binary({"hcg-policy-v2", Enum.sort(entries)}, [:deterministic])
      digest = :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
      {:ok, %__MODULE__{rules: rules, digest: "sha256:" <> digest}}
    end
  end

  def compile(_),
    do: {:error, "dsl_version 2 requires only governance.routes (list of at most 256 bindings)"}

  defp collect([], rules, ids), do: {:ok, rules, ids}

  defp collect([item | rest], rules, ids) do
    with {:ok, key, rule} <- parse_route(item),
         false <- MapSet.member?(ids, rule.id) or Map.has_key?(rules, key) do
      collect(rest, Map.put(rules, key, rule), MapSet.put(ids, rule.id))
    else
      true -> {:error, "duplicate id or method/path in governance.routes"}
      {:error, reason} -> {:error, "governance.routes[#{map_size(rules)}]: #{reason}"}
    end
  end

  defp parse_route(route) when is_map(route) do
    cond do
      Enum.sort(Map.keys(route)) != @fields ->
        {:error, "expected exactly id, path, verb, exposure and capability"}

      not label?(route["id"]) or not label?(route["capability"]) ->
        {:error, "invalid id or capability"}

      not valid_path?(route["path"]) ->
        {:error, "expected a literal, unreserved path"}

      not is_binary(route["verb"]) or is_nil(PolicyCompiler.safe_verb_atom(route["verb"])) ->
        {:error, "unsupported verb"}

      route["exposure"] not in ["public", "authenticated", "internal"] ->
        {:error, "invalid exposure"}

      true ->
        rule = %{
          id: route["id"],
          capability: route["capability"],
          exposure: route["exposure"],
          verb: PolicyCompiler.safe_verb_atom(route["verb"])
        }

        {:ok, {route["path"], route["verb"]}, rule}
    end
  end

  defp parse_route(_), do: {:error, "expected a route map"}

  defp label?(s), do: is_binary(s) and Regex.match?(@label, s)

  defp valid_path?("/"), do: true

  defp valid_path?("/" <> rest = path) when byte_size(path) <= 1024 and path not in @reserved do
    rest
    |> String.split("/")
    |> Enum.all?(&(&1 not in [".", ".."] and Regex.match?(@segment, &1)))
  end

  defp valid_path?(_), do: false

  @spec decide(t(), String.t(), String.t(), SafeTrust.trust_level()) :: decision()
  def decide(%__MODULE__{rules: rules}, path, method, trust) do
    case Map.get(rules, {path, method}) do
      nil ->
        {:deny, :unmatched, nil}

      rule ->
        if SafeTrust.satisfies?(trust, SafeTrust.parse_exposure(rule.exposure)),
          do: {:allow, rule},
          else: {:deny, :insufficient_trust, rule}
    end
  end
end
