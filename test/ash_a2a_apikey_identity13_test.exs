defmodule AshA2A.ApiKeyIdentity13Test do
  use ExUnit.Case, async: true

  alias AshA2A.Protocol.Plug.SecurityValidators

  @keys ["key-alpha-0001", "key-beta-0002"]

  defp ok!(key) do
    assert {:ok, %{scheme_kind: :key, authenticated: true} = r} =
             SecurityValidators.validate_api_key(key, keys: @keys)

    r
  end

  test "different valid keys yield different ids" do
    a = ok!("key-alpha-0001")
    b = ok!("key-beta-0002")
    assert is_binary(a.id) and a.id == a.sub
    refute a.id == b.id
  end

  test "same key twice yields the same id" do
    assert ok!("key-alpha-0001").id == ok!("key-alpha-0001").id
  end

  test "id is 32 lowercase hex chars and never contains the key" do
    for k <- @keys do
      r = ok!(k)
      assert r.id =~ ~r/\A[0-9a-f]{32}\z/
      refute String.contains?(inspect(r), k)
    end
  end

  test "wrong key is refused" do
    assert {:error, %{code: :invalid_api_key}} =
             SecurityValidators.validate_api_key("nope", keys: @keys)
  end
end

defmodule AshA2A.ApiKeyIdentitySecret14Test do
  use ExUnit.Case, async: false

  alias AshA2A.Protocol.Plug.SecurityValidators

  @pt_key {AshA2A.Protocol.Plug.SecurityValidators, :api_key_identity_secret}

  setup do
    saved =
      for k <- [:api_key_identity_secret, :standing_ledger_key],
          do: {k, Application.get_env(:ash_a2a, k)}

    saved_pt = :persistent_term.get(@pt_key, nil)

    on_exit(fn ->
      for {k, v} <- saved do
        if is_nil(v),
          do: Application.delete_env(:ash_a2a, k),
          else: Application.put_env(:ash_a2a, k, v)
      end

      if saved_pt,
        do: :persistent_term.put(@pt_key, saved_pt),
        else: :persistent_term.erase(@pt_key)
    end)

    :ok
  end

  defp id(key) do
    {:ok, %{id: id}} = SecurityValidators.validate_api_key(key, keys: [key])
    id
  end

  test "configured secret gives a stable id independent of the per-VM secret" do
    Application.put_env(:ash_a2a, :api_key_identity_secret, String.duplicate("s", 32))
    :persistent_term.erase(@pt_key)
    a = id("key-stable-0001")
    :persistent_term.put(@pt_key, :crypto.strong_rand_bytes(32))
    assert id("key-stable-0001") == a
    refute id("key-stable-0002") == a
  end

  test "derived from the configured ledger key when no explicit secret" do
    Application.delete_env(:ash_a2a, :api_key_identity_secret)
    Application.put_env(:ash_a2a, :standing_ledger_key, String.duplicate("L", 32))
    :persistent_term.erase(@pt_key)
    a = id("key-derived-001")
    :persistent_term.put(@pt_key, :crypto.strong_rand_bytes(32))
    assert id("key-derived-001") == a
  end

  test "fallback race: 20 concurrent first calls agree on one id" do
    Application.delete_env(:ash_a2a, :api_key_identity_secret)
    Application.delete_env(:ash_a2a, :standing_ledger_key)
    :persistent_term.erase(@pt_key)

    ids =
      1..20
      |> Enum.map(fn _ -> Task.async(fn -> id("key-race-000001") end) end)
      |> Enum.map(&Task.await(&1, 5_000))

    assert ids |> Enum.uniq() |> length() == 1
  end

  test "introspection: missing exp refused by default, opt-out admits" do
    assert {:error, %{code: :missing_claim}} =
             SecurityValidators.introspection_verdict(%{"active" => true, "sub" => "u"}, [])

    assert {:ok, _} =
             SecurityValidators.introspection_verdict(%{"active" => true, "sub" => "u"},
               require_exp: false
             )
  end

  test "introspection: future nbf refused" do
    now = System.system_time(:second)

    assert {:error, %{code: :token_not_yet_valid}} =
             SecurityValidators.introspection_verdict(
               %{"active" => true, "exp" => now + 3600, "nbf" => now + 3600},
               []
             )

    assert {:ok, _} =
             SecurityValidators.introspection_verdict(
               %{"active" => true, "exp" => now + 3600, "nbf" => now - 5},
               []
             )
  end
end
