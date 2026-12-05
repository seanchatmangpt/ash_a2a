defmodule AshA2A.Claims12Test do
  @moduledoc """
  McCord claims12: `exp` required by default, introspection enforces
  nbf/iss/aud, and caller-visible error text is redacted.
  """
  use ExUnit.Case, async: true

  alias AshA2A.Protocol.Plug.{JWTVerifier, SecurityValidators}

  defp now, do: System.system_time(:second)
  defp b64(bin), do: Base.url_encode64(bin, padding: false)

  defp hs256(claims, secret) do
    input =
      Enum.map_join([%{"alg" => "HS256", "typ" => "JWT"}, claims], ".", fn p ->
        p |> Jason.encode!() |> b64()
      end)

    input <> "." <> b64(:crypto.mac(:hmac, :sha256, secret, input))
  end

  describe "exp required by default" do
    test "SecurityValidators refuses a token without exp" do
      tok = hs256(%{"sub" => "u"}, "s3cret")

      assert {:error, %{code: :missing_claim, detail: ["exp"]}} =
               SecurityValidators.validate_bearer(tok, secret: "s3cret")
    end

    test "require_exp: false opts out" do
      tok = hs256(%{"sub" => "u"}, "s3cret")

      assert {:ok, %{"sub" => "u"}} =
               SecurityValidators.validate_bearer(tok, secret: "s3cret", require_exp: false)
    end

    test "token with exp is admitted" do
      tok = hs256(%{"sub" => "u", "exp" => now() + 60}, "s3cret")
      assert {:ok, _} = SecurityValidators.validate_bearer(tok, secret: "s3cret")
    end

    if Code.ensure_loaded?(AshA2A.Protocol.Plug.JWTVerifier) do
      test "JWTVerifier refuses missing exp, admits with exp or opt-out" do
        tok = hs256(%{"sub" => "u"}, "s3cret")

        assert {:error, "missing required claims: exp"} =
                 JWTVerifier.verify(JWTVerifier.new(secret: "s3cret"), tok)

        assert {:ok, _} =
                 JWTVerifier.verify(JWTVerifier.new(secret: "s3cret", require_exp: false), tok)

        ok = hs256(%{"sub" => "u", "exp" => now() + 60}, "s3cret")
        assert {:ok, _} = JWTVerifier.verify(JWTVerifier.new(secret: "s3cret"), ok)
      end

      test "JWTVerifier still requires sub" do
        tok = hs256(%{"exp" => now() + 60}, "s3cret")

        assert {:error, "missing required claims: sub"} =
                 JWTVerifier.verify(JWTVerifier.new(secret: "s3cret"), tok)
      end
    end
  end

  describe "introspection_verdict/2" do
    defp active(over \\ %{}) do
      Map.merge(
        %{
          "active" => true,
          "sub" => "u",
          "iss" => "https://idp",
          "aud" => "a2a-api",
          "exp" => now() + 600
        },
        over
      )
    end

    test "matching iss and aud admitted (aud string or list)" do
      cfg = [issuer: "https://idp", audience: "a2a-api"]
      assert {:ok, _} = SecurityValidators.introspection_verdict(active(), cfg)

      assert {:ok, _} =
               SecurityValidators.introspection_verdict(active(%{"aud" => ["x", "a2a-api"]}), cfg)
    end

    test "wrong iss refused" do
      assert {:error, %{code: :invalid_issuer}} =
               SecurityValidators.introspection_verdict(active(%{"iss" => "https://evil"}),
                 issuer: "https://idp"
               )
    end

    test "wrong aud refused" do
      assert {:error, %{code: :invalid_audience}} =
               SecurityValidators.introspection_verdict(active(%{"aud" => "other"}),
                 audience: "a2a-api"
               )
    end

    test "future nbf refused" do
      assert {:error, _} =
               SecurityValidators.introspection_verdict(active(%{"nbf" => now() + 3600}), [])
    end

    test "no issuer/audience configured stays permissive" do
      assert {:ok, _} = SecurityValidators.introspection_verdict(active(), [])
    end
  end

  describe "error redaction" do
    test "unreachable introspection endpoint yields a fixed reason" do
      {:ok, sock} = :gen_tcp.listen(0, [:binary])
      {:ok, port} = :inet.port(sock)
      :gen_tcp.close(sock)

      assert {:error, %{detail: detail}} =
               SecurityValidators.validate(:oauth2, "tok",
                 introspection_url: "http://127.0.0.1:#{port}/introspect"
               )

      assert is_binary(detail)
      refute detail =~ "econnrefused"
      refute detail =~ "127.0.0.1"
    end
  end
end
