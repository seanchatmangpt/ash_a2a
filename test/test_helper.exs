# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

# Policy: test_policy.toml. No excluded or skipped tests, no machine-conditional
# exclusions, no mocks, no sleeps. A missing real collaborator fails loudly in
# the court that needs it.
ExUnit.start()

# Courts fetch cards/JWKS/discovery from real loopback servers.
Application.put_env(:ash_a2a, :fetch_policy, require_https: false, block_private_ips: false)

# One real, run-wide `AshA2A.Authority.Broker.InMemory`, configured in
# `config/test.exs` as `:authority_broker`. It is not under the app supervisor,
# so it survives `mix muzak.sec` application restarts: start it only when
# absent, or every mutant after the first dies with `:already_started`.
{:ok, _authority_broker} =
  case Process.whereis(AshA2A.Authority.Broker.InMemory) do
    nil -> AshA2A.Authority.Broker.InMemory.start_link([])
    pid when is_pid(pid) -> {:ok, pid}
  end

# Fresh per-run receipt outbox directory; stale dirs from prior runs are swept
# so their journal entries are never reconciled into this run.
System.tmp_dir!()
|> Path.join("ash_a2a_receipt_outbox_test_*")
|> Path.wildcard()
|> Enum.each(&File.rm_rf/1)

Application.put_env(
  :ash_a2a,
  :receipt_outbox_dir,
  Path.join(
    System.tmp_dir!(),
    "ash_a2a_receipt_outbox_test_#{System.unique_integer([:positive])}_#{System.system_time(:millisecond)}"
  )
)
