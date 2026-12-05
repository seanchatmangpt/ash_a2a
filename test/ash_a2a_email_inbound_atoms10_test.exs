defmodule AshA2A.EmailInboundAtoms10Test do
  use ExUnit.Case, async: true

  alias AshA2A.Email.Inbound

  defp raw(extra_headers) do
    [
      "From: Vito <vito@example.com>",
      "To: bot@example.com",
      "Subject: hello",
      "Message-ID: <m1@example.com>",
      "Authentication-Results: mx.example.com; dkim=pass; spf=pass; dmarc=pass"
    ]
    |> Kernel.++(extra_headers)
    |> Enum.join("\r\n")
    |> Kernel.<>("\r\n\r\nbody text")
  end

  test "known headers parse as before" do
    assert {:ok, %Inbound{} = i} = Inbound.parse(raw([]))
    assert i.from == "vito@example.com"
    assert i.to == ["bot@example.com"]
    assert i.subject == "hello"
    assert i.message_id == "m1@example.com"
    assert i.auth_results == %{dkim: :pass, spf: :pass, dmarc: :pass}
  end

  test "1000 distinct attacker header names mint no atoms" do
    extra =
      for _ <- 1..1000 do
        name = "X-" <> Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
        name <> ": dkim=pass spf=pass"
      end

    before = :erlang.system_info(:atom_count)
    assert {:ok, %Inbound{} = i} = Inbound.parse(raw(extra))
    delta = :erlang.system_info(:atom_count) - before

    assert delta < 50
    assert i.auth_results == %{dkim: :pass, spf: :pass, dmarc: :pass}
  end

  test "webhook map with 1000 random auth_results keys mints no atoms" do
    keys = for _ <- 1..1000, do: Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
    auth = Map.new(keys, &{&1, "pass"}) |> Map.put("dkim", "pass")

    before = :erlang.system_info(:atom_count)

    assert {:ok, %Inbound{auth_results: %{dkim: :pass} = r}} =
             Inbound.parse(%{"from" => "a@example.com", "auth_results" => auth})

    assert :erlang.system_info(:atom_count) - before < 50
    assert Map.keys(r) == [:dkim]
  end
end
