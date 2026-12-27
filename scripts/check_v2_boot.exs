# SPDX-License-Identifier: MPL-2.0
# Exercise the application loader and actual HTTP listener in an isolated VM.
# The test environment keeps the audit transport local.
unless Mix.env() == :test, do: raise("run with MIX_ENV=test")
System.delete_env("BOJ_CARTRIDGES_ROOT")
app = :http_capability_gateway
Application.delete_env(app, :boj_cartridges_root)
Application.put_env(app, :policy_path, "config/policy-v2.example.yaml")
Application.put_env(app, :port, 0)
Application.put_env(app, :trusted_proxies, [])
Application.put_env(app, :backend_url, nil)

{:ok, _} = Application.ensure_all_started(app)
%HttpCapabilityGateway.PolicyV2{} = Application.fetch_env!(app, :policy_table)
port = :ranch.get_port(HttpCapabilityGateway.Gateway.HTTP)

for {path, expected} <- [{"/ready", 200}, {"/cartridges", 404}, {"/absent", 404}, {"/menu", 503}] do
  %{status: ^expected} =
    Req.get!("http://127.0.0.1:#{port}#{path}", retry: false, redirect: false, raw: true)
end

IO.puts("v2 startup, readiness, denial and missing-backend checks passed")
