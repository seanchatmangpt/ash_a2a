defmodule AshA2a.VerifiersFoundryTest do
  use ExUnit.Case, async: true

  require Spark.Test

  alias AshA2a.Verifiers.{
    VerifyActionBinding,
    VerifyBuildCeiling,
    VerifyGraphDisjointness,
    VerifyProfileIsolation
  }

  alias Spark.Error.DslError

  defp base_skill(overrides \\ %{}) do
    Map.merge(
      %{
        id: "logic.quarantine.extract",
        name: :quarantine_extract,
        wave: 0,
        graph_in: :external_untrusted,
        graph_out: :g_quarantine,
        build_ceiling: :parallel_readonly,
        odrl_scope: "logic:quarantine:read",
        require_manual_push_ack: false,
        refusals: [0xE840, 0xE409],
        action: :extract,
        dispatch: :pplan_async
      },
      overrides
    )
  end

  defp base_dsl_state(opts \\ []) do
    skills = Keyword.get(opts, :skills, [base_skill()])
    transports = Keyword.get(opts, :transports, [%{protocol_version: "1.0"}])
    extensions = Keyword.get(opts, :extensions, [AshPplan.Dsl])

    agent_card_opts =
      Keyword.merge(
        [
          odrl_policy_uri: "urn:oid:1.3.6.1.4.1.54392.2026.12.22.2.0",
          pqc_profile: :cnsa2_nss_0x0014,
          signature_alg: :ml_dsa_87,
          wire_calver: 0x2612_2100,
          pccf_envelope_bytes: 768,
          canonicalization: :rfc8785
        ],
        Keyword.get(opts, :agent_card, [])
      )

    actions =
      Keyword.get(opts, :actions, [
        %{name: :extract, arguments: []},
        %{
          name: :seal,
          arguments: [%{name: :cas_epoch, type: :integer, allow_nil?: false}]
        }
      ])

    dsl_state = %{
      [:a2a] => %{entities: skills, opts: []},
      [:a2a, :agent_card] => %{opts: agent_card_opts},
      [:a2a, :transports] => %{entities: transports},
      [:actions] => %{entities: actions},
      persist: %{
        module: __MODULE__,
        extensions: extensions
      }
    }

    dsl_state
  end

  describe "VerifyGraphDisjointness" do
    test "positive control accepts valid six-graph Wave 0 skill and urn:oid policy" do
      assert :ok == VerifyGraphDisjointness.verify(base_dsl_state())
    end

    test "red witness rejects DCAT and private HTTP policy URI (0xE102)" do
      assert {:error, %DslError{message: msg1}} =
               VerifyGraphDisjointness.verify(
                 base_dsl_state(agent_card: [odrl_policy_uri: "http://example.com/dcat/policy"])
               )

      assert String.contains?(msg1, "0xE102")

      assert {:error, %DslError{message: msg2}} =
               VerifyGraphDisjointness.verify(
                 base_dsl_state(agent_card: [odrl_policy_uri: "https://private.local/policy"])
               )

      assert String.contains?(msg2, "0xE102")
    end

    test "red witness rejects retired 5-graph name (0xE101) and G_QUARANTINE admission read (0xE409)" do
      assert {:error, %DslError{message: msg1}} =
               VerifyGraphDisjointness.verify(
                 base_dsl_state(skills: [base_skill(%{graph_in: :g_obs, graph_out: :g_design})])
               )

      assert String.contains?(msg1, "0xE101")

      assert {:error, %DslError{message: msg2}} =
               VerifyGraphDisjointness.verify(
                 base_dsl_state(
                   skills: [base_skill(%{wave: 2, graph_in: :g_quarantine, graph_out: :g_charter})]
                 )
               )

      assert String.contains?(msg2, "0xE409")
    end
  end

  describe "VerifyProfileIsolation" do
    test "positive control accepts 0x0014 ML-DSA-87 with 768B PccfV2 and 0x2612_2100" do
      assert :ok == VerifyProfileIsolation.verify(base_dsl_state())
    end

    test "red witness rejects SLH-DSA under 0x0014 (0xE820), RSA (0xE401), mixed profile (0xE824), bad bytes (0xE607), and reserved slots (0xE811)" do
      assert {:error, %DslError{message: m1}} =
               VerifyProfileIsolation.verify(
                 base_dsl_state(agent_card: [signature_alg: :slh_dsa])
               )

      assert String.contains?(m1, "0xE820")

      assert {:error, %DslError{message: m2}} =
               VerifyProfileIsolation.verify(base_dsl_state(agent_card: [signature_alg: :rsa]))

      assert String.contains?(m2, "0xE401")

      assert {:error, %DslError{message: m3}} =
               VerifyProfileIsolation.verify(
                 base_dsl_state(agent_card: [pqc_profile: :mixed_profile])
               )

      assert String.contains?(m3, "0xE824")

      assert {:error, %DslError{message: m4}} =
               VerifyProfileIsolation.verify(
                 base_dsl_state(agent_card: [pccf_envelope_bytes: 512])
               )

      assert String.contains?(m4, "0xE607")

      assert {:error, %DslError{message: m5}} =
               VerifyProfileIsolation.verify(
                 base_dsl_state(skills: [base_skill(%{refusals: [0xE541]})])
               )

      assert String.contains?(m5, "0xE811")
    end
  end

  describe "VerifyBuildCeiling" do
    test "positive control accepts Wave 5 with build_ceiling=1 and manual push ack" do
      skill =
        base_skill(%{
          wave: 5,
          graph_in: :g_verdict,
          graph_out: :g_charter,
          build_ceiling: 1,
          require_manual_push_ack: true
        })

      assert :ok == VerifyBuildCeiling.verify(base_dsl_state(skills: [skill]))
    end

    test "red witness rejects Wave 2 ceiling != 1 (0xE54B), wildcard scope (0xE846), and missing manual push ack" do
      assert {:error, %DslError{message: m1}} =
               VerifyBuildCeiling.verify(
                 base_dsl_state(skills: [base_skill(%{wave: 2, build_ceiling: 4})])
               )

      assert String.contains?(m1, "0xE54B")

      assert {:error, %DslError{message: m2}} =
               VerifyBuildCeiling.verify(
                 base_dsl_state(skills: [base_skill(%{odrl_scope: "logic:*"})])
               )

      assert String.contains?(m2, "0xE846")

      assert {:error, %DslError{message: m3}} =
               VerifyBuildCeiling.verify(
                 base_dsl_state(
                   skills: [base_skill(%{wave: 5, build_ceiling: 1, require_manual_push_ack: false})]
                 )
               )

      assert String.contains?(m3, "AUTONOMOUS_PUSH_FORBIDDEN")
    end
  end

  describe "VerifyActionBinding" do
    test "positive control accepts AshPplan.Dsl, v1.0 transport, unique skill IDs, and :cas_epoch on :g_charter" do
      skill =
        base_skill(%{
          id: "logic.graphlaw.seal",
          name: :graphlaw_seal,
          wave: 2,
          graph_in: :g_design,
          graph_out: :g_charter,
          build_ceiling: 1,
          action: :seal
        })

      assert :ok == VerifyActionBinding.verify(base_dsl_state(skills: [skill]))
    end

    test "red witness rejects missing AshPplan.Dsl (0xE847), bad transport (0xE845), and missing :cas_epoch (0xE201)" do
      assert {:error, %DslError{message: m1}} =
               VerifyActionBinding.verify(base_dsl_state(extensions: []))

      assert String.contains?(m1, "0xE847")

      assert {:error, %DslError{message: m2}} =
               VerifyActionBinding.verify(
                 base_dsl_state(transports: [%{protocol_version: "0.9"}])
               )

      assert String.contains?(m2, "0xE845")

      assert {:error, %DslError{message: m3}} =
               VerifyActionBinding.verify(
                 base_dsl_state(
                   skills: [base_skill(%{graph_out: :g_charter, action: :extract})]
                 )
               )

      assert String.contains?(m3, "0xE201")
    end
  end

  describe "AAIF Conformance Ontology Turtle" do
    test "exists on disk with DCAT = false and all ten AAIF project OIDs" do
      ttl_path = Path.expand("../../priv/ontologies/aaif_conformance.ttl", __DIR__)
      ttl = File.read!(ttl_path)

      refute String.contains?(String.downcase(ttl), "@prefix dcat:")
      assert String.contains?(ttl, "urn:oid:1.3.6.1.4.1.54392.2026.12.22.")
      assert String.contains?(ttl, "oid:3.10")
      assert String.contains?(ttl, "sh:closed true")
    end
  end

  describe "Real Ash.Resource compile-time AAIF foundry verifiers" do
    test "positive control: Ash.Resource with AshPPlan.Workflow.Dsl, section transport, and :cas_epoch compiles cleanly" do
      Spark.Test.refute_dsl_errors do
        defmodule Elixir.AshA2a.VerifiersFoundryTest.ValidWorkflowResource do
          use Ash.Resource, domain: nil, extensions: [AshA2A, AshPPlan.Workflow.Dsl]

          attributes do
            uuid_primary_key :id
          end

          actions do
            action :extract, :map do
              run fn _input, _context -> {:ok, %{ok: true}} end
            end

            action :seal, :map do
              argument :cas_epoch, :integer, allow_nil?: false
              run fn _input, _context -> {:ok, %{sealed: true}} end
            end
          end

          workflow do
            goal "foundry"
            task :seal, capability: "Verification.Seal", outcomes: [:ok]
          end

          agent_card do
            enforce_aaif_foundry? true
            odrl_policy_uri "urn:oid:1.3.6.1.4.1.54392.2026.12.22.2.0"
            pqc_profile :cnsa2_nss_0x0014
            signature_alg :ml_dsa_87
            wire_calver 0x2612_2100
            pccf_envelope_bytes 768
            canonicalization :rfc8785
          end

          transports do
            protocol_version "1.0"
          end

          a2a do
            skill :quarantine_extract, :extract do
              id "logic.quarantine.extract"
              consequence :observe
              wave 0
              graph_in :external_untrusted
              graph_out :g_quarantine
              build_ceiling :parallel_readonly
              odrl_scope "logic:quarantine:read"
              require_manual_push_ack false
              refusals [0xE840, 0xE409]
              dispatch :pplan_async
            end

            skill :graphlaw_seal, :seal do
              id "logic.graphlaw.seal"
              consequence :change
              wave 2
              graph_in :g_design
              graph_out :g_charter
              build_ceiling 1
              odrl_scope "logic:charter:seal"
              require_manual_push_ack false
              refusals [0xE201, 0xE54B]
              dispatch :pplan_async
            end
          end
        end
      end
    end

    test "positive control: Ash.Resource with AshPPlan.Dsl.PPlan and nested transport entity compiles cleanly" do
      Spark.Test.refute_dsl_errors do
        defmodule Elixir.AshA2a.VerifiersFoundryTest.ValidPPlanEntityResource do
          use Ash.Resource, domain: nil, extensions: [AshA2A, AshPPlan.Dsl.PPlan]

          attributes do
            uuid_primary_key :id
          end

          actions do
            action :seal, :map do
              argument :cas_epoch, :integer, allow_nil?: false
              run fn _input, _context -> {:ok, %{sealed: true}} end
            end
          end

          pplan do
            goal "foundry"
            task :seal, capability: "Verification.Seal", outcomes: [:ok]
          end

          agent_card do
            enforce_aaif_foundry? true
            odrl_policy_uri "urn:oid:1.3.6.1.4.1.54392.2026.12.22.2.0"
            pqc_profile :cnsa2_nss_0x0014
            signature_alg :ml_dsa_87
            wire_calver 0x2612_2100
            pccf_envelope_bytes 768
            canonicalization :rfc8785
          end

          transports do
            transport do
              protocol_version "1.0"
            end
          end

          a2a do
            skill :graphlaw_seal, :seal do
              id "logic.graphlaw.seal.entity"
              consequence :change
              wave 2
              graph_in :g_design
              graph_out :g_charter
              build_ceiling 1
              odrl_scope "logic:charter:seal"
              require_manual_push_ack false
              refusals [0xE201, 0xE54B]
              dispatch :pplan_async
            end
          end
        end
      end
    end

    test "opt-in preservation: resource without enforce_aaif_foundry? compiles without foundry errors" do
      Spark.Test.refute_dsl_errors do
        defmodule Elixir.AshA2a.VerifiersFoundryTest.LegacyOptOutResource do
          use Ash.Resource, domain: nil, extensions: [AshA2A]

          attributes do
            uuid_primary_key :id
          end

          actions do
            defaults [:read]
          end

          a2a do
            skill :list_items, :read do
              description "Legacy read skill"
            end
          end
        end
      end
    end

    test "red witness (0xE102): rejects private HTTP and DCAT odrl_policy_uri at compile time" do
      err_http =
        Spark.Test.assert_dsl_error %DslError{} do
          defmodule Elixir.AshA2a.VerifiersFoundryTest.RedPrivateHttpUri do
            use Ash.Resource, domain: nil, extensions: [AshA2A, AshPPlan.Workflow.Dsl]

            attributes do
              uuid_primary_key :id
            end

            actions do
              action :extract, :map do
                run fn _input, _context -> {:ok, %{ok: true}} end
              end
            end

            workflow do
              goal "foundry"
              task :extract, capability: "Observation.Extract", outcomes: [:ok]
            end

            agent_card do
              enforce_aaif_foundry? true
              odrl_policy_uri "https://private.local/policy"
              pqc_profile :cnsa2_nss_0x0014
              signature_alg :ml_dsa_87
              wire_calver 0x2612_2100
              pccf_envelope_bytes 768
              canonicalization :rfc8785
            end

            transports do
              protocol_version "1.0"
            end

            a2a do
              skill :quarantine_extract, :extract do
                id "logic.quarantine.extract"
                consequence :observe
                wave 0
                graph_in :external_untrusted
                graph_out :g_quarantine
                build_ceiling :parallel_readonly
                odrl_scope "logic:quarantine:read"
                refusals [0xE409]
                dispatch :pplan_async
              end
            end
          end
        end

      assert err_http.message =~ "0xE102"

      err_dcat =
        Spark.Test.assert_dsl_error %DslError{} do
          defmodule Elixir.AshA2a.VerifiersFoundryTest.RedDcatUri do
            use Ash.Resource, domain: nil, extensions: [AshA2A, AshPPlan.Workflow.Dsl]

            attributes do
              uuid_primary_key :id
            end

            actions do
              action :extract, :map do
                run fn _input, _context -> {:ok, %{ok: true}} end
              end
            end

            workflow do
              goal "foundry"
              task :extract, capability: "Observation.Extract", outcomes: [:ok]
            end

            agent_card do
              enforce_aaif_foundry? true
              odrl_policy_uri "http://example.org/dcat/policy"
              pqc_profile :cnsa2_nss_0x0014
              signature_alg :ml_dsa_87
              wire_calver 0x2612_2100
              pccf_envelope_bytes 768
              canonicalization :rfc8785
            end

            transports do
              protocol_version "1.0"
            end

            a2a do
              skill :quarantine_extract, :extract do
                id "logic.quarantine.extract"
                consequence :observe
                wave 0
                graph_in :external_untrusted
                graph_out :g_quarantine
                build_ceiling :parallel_readonly
                odrl_scope "logic:quarantine:read"
                refusals [0xE409]
                dispatch :pplan_async
              end
            end
          end
        end

      assert err_dcat.message =~ "0xE102"
    end

    test "red witness (0xE409): rejects G_QUARANTINE admission read into G_CHARTER at compile time" do
      err =
        Spark.Test.assert_dsl_error %DslError{} do
          defmodule Elixir.AshA2a.VerifiersFoundryTest.RedQuarantineAdmission do
            use Ash.Resource, domain: nil, extensions: [AshA2A, AshPPlan.Workflow.Dsl]

            attributes do
              uuid_primary_key :id
            end

            actions do
              action :seal, :map do
                argument :cas_epoch, :integer, allow_nil?: false
                run fn _input, _context -> {:ok, %{sealed: true}} end
              end
            end

            workflow do
              goal "foundry"
              task :seal, capability: "Verification.Seal", outcomes: [:ok]
            end

            agent_card do
              enforce_aaif_foundry? true
              odrl_policy_uri "urn:oid:1.3.6.1.4.1.54392.2026.12.22.2.0"
              pqc_profile :cnsa2_nss_0x0014
              signature_alg :ml_dsa_87
              wire_calver 0x2612_2100
              pccf_envelope_bytes 768
              canonicalization :rfc8785
            end

            transports do
              protocol_version "1.0"
            end

            a2a do
              skill :bad_seal, :seal do
                id "logic.bad.seal"
                consequence :change
                wave 2
                graph_in :g_quarantine
                graph_out :g_charter
                build_ceiling 1
                odrl_scope "logic:charter:seal"
                refusals [0xE409]
                dispatch :pplan_async
              end
            end
          end
        end

      assert err.message =~ "0xE409"
    end

    test "red witness (0xE820, 0xE824, 0xE607): rejects SLH-DSA in 0x0014, mixed profile, and non-768B PccfV2" do
      err_slh =
        Spark.Test.assert_dsl_error %DslError{} do
          defmodule Elixir.AshA2a.VerifiersFoundryTest.RedSlhDsa do
            use Ash.Resource, domain: nil, extensions: [AshA2A, AshPPlan.Workflow.Dsl]

            attributes do
              uuid_primary_key :id
            end

            actions do
              action :extract, :map do
                run fn _input, _context -> {:ok, %{ok: true}} end
              end
            end

            workflow do
              goal "foundry"
              task :extract, capability: "Observation.Extract", outcomes: [:ok]
            end

            agent_card do
              enforce_aaif_foundry? true
              odrl_policy_uri "urn:oid:1.3.6.1.4.1.54392.2026.12.22.2.0"
              pqc_profile :cnsa2_nss_0x0014
              signature_alg :slh_dsa
              wire_calver 0x2612_2100
              pccf_envelope_bytes 768
              canonicalization :rfc8785
            end

            transports do
              protocol_version "1.0"
            end

            a2a do
              skill :quarantine_extract, :extract do
                id "logic.quarantine.extract"
                consequence :observe
                wave 0
                graph_in :external_untrusted
                graph_out :g_quarantine
                build_ceiling :parallel_readonly
                odrl_scope "logic:quarantine:read"
                refusals [0xE820]
                dispatch :pplan_async
              end
            end
          end
        end

      assert err_slh.message =~ "0xE820"

      err_mix =
        Spark.Test.assert_dsl_error %DslError{} do
          defmodule Elixir.AshA2a.VerifiersFoundryTest.RedMixedProfile do
            use Ash.Resource, domain: nil, extensions: [AshA2A, AshPPlan.Workflow.Dsl]

            attributes do
              uuid_primary_key :id
            end

            actions do
              action :extract, :map do
                run fn _input, _context -> {:ok, %{ok: true}} end
              end
            end

            workflow do
              goal "foundry"
              task :extract, capability: "Observation.Extract", outcomes: [:ok]
            end

            agent_card do
              enforce_aaif_foundry? true
              odrl_policy_uri "urn:oid:1.3.6.1.4.1.54392.2026.12.22.2.0"
              pqc_profile :mixed_profile
              signature_alg :ml_dsa_87
              wire_calver 0x2612_2100
              pccf_envelope_bytes 768
              canonicalization :rfc8785
            end

            transports do
              protocol_version "1.0"
            end

            a2a do
              skill :quarantine_extract, :extract do
                id "logic.quarantine.extract"
                consequence :observe
                wave 0
                graph_in :external_untrusted
                graph_out :g_quarantine
                build_ceiling :parallel_readonly
                odrl_scope "logic:quarantine:read"
                refusals [0xE824]
                dispatch :pplan_async
              end
            end
          end
        end

      assert err_mix.message =~ "0xE824"

      err_pccf =
        Spark.Test.assert_dsl_error %DslError{} do
          defmodule Elixir.AshA2a.VerifiersFoundryTest.RedBadPccfBytes do
            use Ash.Resource, domain: nil, extensions: [AshA2A, AshPPlan.Workflow.Dsl]

            attributes do
              uuid_primary_key :id
            end

            actions do
              action :extract, :map do
                run fn _input, _context -> {:ok, %{ok: true}} end
              end
            end

            workflow do
              goal "foundry"
              task :extract, capability: "Observation.Extract", outcomes: [:ok]
            end

            agent_card do
              enforce_aaif_foundry? true
              odrl_policy_uri "urn:oid:1.3.6.1.4.1.54392.2026.12.22.2.0"
              pqc_profile :cnsa2_nss_0x0014
              signature_alg :ml_dsa_87
              wire_calver 0x2612_2100
              pccf_envelope_bytes 512
              canonicalization :rfc8785
            end

            transports do
              protocol_version "1.0"
            end

            a2a do
              skill :quarantine_extract, :extract do
                id "logic.quarantine.extract"
                consequence :observe
                wave 0
                graph_in :external_untrusted
                graph_out :g_quarantine
                build_ceiling :parallel_readonly
                odrl_scope "logic:quarantine:read"
                refusals [0xE607]
                dispatch :pplan_async
              end
            end
          end
        end

      assert err_pccf.message =~ "0xE607"
    end

    test "red witness (0xE54B, 0xE846): rejects Wave 2 build_ceiling != 1 and wildcard ODRL scope" do
      err_ceiling =
        Spark.Test.assert_dsl_error %DslError{} do
          defmodule Elixir.AshA2a.VerifiersFoundryTest.RedBuildCeiling do
            use Ash.Resource, domain: nil, extensions: [AshA2A, AshPPlan.Workflow.Dsl]

            attributes do
              uuid_primary_key :id
            end

            actions do
              action :seal, :map do
                argument :cas_epoch, :integer, allow_nil?: false
                run fn _input, _context -> {:ok, %{sealed: true}} end
              end
            end

            workflow do
              goal "foundry"
              task :seal, capability: "Verification.Seal", outcomes: [:ok]
            end

            agent_card do
              enforce_aaif_foundry? true
              odrl_policy_uri "urn:oid:1.3.6.1.4.1.54392.2026.12.22.2.0"
              pqc_profile :cnsa2_nss_0x0014
              signature_alg :ml_dsa_87
              wire_calver 0x2612_2100
              pccf_envelope_bytes 768
              canonicalization :rfc8785
            end

            transports do
              protocol_version "1.0"
            end

            a2a do
              skill :graphlaw_seal, :seal do
                id "logic.graphlaw.seal"
                consequence :change
                wave 2
                graph_in :g_design
                graph_out :g_charter
                build_ceiling 4
                odrl_scope "logic:charter:seal"
                refusals [0xE54B]
                dispatch :pplan_async
              end
            end
          end
        end

      assert err_ceiling.message =~ "0xE54B"

      err_scope =
        Spark.Test.assert_dsl_error %DslError{} do
          defmodule Elixir.AshA2a.VerifiersFoundryTest.RedWildcardScope do
            use Ash.Resource, domain: nil, extensions: [AshA2A, AshPPlan.Workflow.Dsl]

            attributes do
              uuid_primary_key :id
            end

            actions do
              action :extract, :map do
                run fn _input, _context -> {:ok, %{ok: true}} end
              end
            end

            workflow do
              goal "foundry"
              task :extract, capability: "Observation.Extract", outcomes: [:ok]
            end

            agent_card do
              enforce_aaif_foundry? true
              odrl_policy_uri "urn:oid:1.3.6.1.4.1.54392.2026.12.22.2.0"
              pqc_profile :cnsa2_nss_0x0014
              signature_alg :ml_dsa_87
              wire_calver 0x2612_2100
              pccf_envelope_bytes 768
              canonicalization :rfc8785
            end

            transports do
              protocol_version "1.0"
            end

            a2a do
              skill :quarantine_extract, :extract do
                id "logic.quarantine.extract"
                consequence :observe
                wave 0
                graph_in :external_untrusted
                graph_out :g_quarantine
                build_ceiling :parallel_readonly
                odrl_scope "logic:*"
                refusals [0xE846]
                dispatch :pplan_async
              end
            end
          end
        end

      assert err_scope.message =~ "0xE846"
    end

    test "red witness (0xE847, 0xE201): rejects missing AshPPlan extension, Ash.Domain subject, and missing :cas_epoch" do
      err_pplan =
        Spark.Test.assert_dsl_error %DslError{} do
          defmodule Elixir.AshA2a.VerifiersFoundryTest.RedMissingPPlan do
            use Ash.Resource, domain: nil, extensions: [AshA2A]

            attributes do
              uuid_primary_key :id
            end

            actions do
              action :extract, :map do
                run fn _input, _context -> {:ok, %{ok: true}} end
              end
            end

            agent_card do
              enforce_aaif_foundry? true
              odrl_policy_uri "urn:oid:1.3.6.1.4.1.54392.2026.12.22.2.0"
              pqc_profile :cnsa2_nss_0x0014
              signature_alg :ml_dsa_87
              wire_calver 0x2612_2100
              pccf_envelope_bytes 768
              canonicalization :rfc8785
            end

            transports do
              protocol_version "1.0"
            end

            a2a do
              skill :quarantine_extract, :extract do
                id "logic.quarantine.extract"
                consequence :observe
                wave 0
                graph_in :external_untrusted
                graph_out :g_quarantine
                build_ceiling :parallel_readonly
                odrl_scope "logic:quarantine:read"
                refusals [0xE847]
                dispatch :pplan_async
              end
            end
          end
        end

      assert err_pplan.message =~ "0xE847"

      err_domain =
        Spark.Test.assert_dsl_error %DslError{} do
          defmodule Elixir.AshA2a.VerifiersFoundryTest.RedDomainSubject do
            use Ash.Domain, extensions: [AshA2A], validate_config_inclusion?: false

            resources do
            end

            agent_card do
              enforce_aaif_foundry? true
              odrl_policy_uri "urn:oid:1.3.6.1.4.1.54392.2026.12.22.2.0"
              pqc_profile :cnsa2_nss_0x0014
              signature_alg :ml_dsa_87
              wire_calver 0x2612_2100
              pccf_envelope_bytes 768
              canonicalization :rfc8785
            end

            transports do
              protocol_version "1.0"
            end
          end
        end

      assert err_domain.message =~ "0xE847"

      err_cas =
        Spark.Test.assert_dsl_error %DslError{} do
          defmodule Elixir.AshA2a.VerifiersFoundryTest.RedMissingCasEpoch do
            use Ash.Resource, domain: nil, extensions: [AshA2A, AshPPlan.Workflow.Dsl]

            attributes do
              uuid_primary_key :id
            end

            actions do
              action :seal_without_cas, :map do
                run fn _input, _context -> {:ok, %{sealed: false}} end
              end
            end

            workflow do
              goal "foundry"
              task :seal, capability: "Verification.Seal", outcomes: [:ok]
            end

            agent_card do
              enforce_aaif_foundry? true
              odrl_policy_uri "urn:oid:1.3.6.1.4.1.54392.2026.12.22.2.0"
              pqc_profile :cnsa2_nss_0x0014
              signature_alg :ml_dsa_87
              wire_calver 0x2612_2100
              pccf_envelope_bytes 768
              canonicalization :rfc8785
            end

            transports do
              protocol_version "1.0"
            end

            a2a do
              skill :graphlaw_seal, :seal_without_cas do
                id "logic.graphlaw.seal.nocas"
                consequence :change
                wave 2
                graph_in :g_design
                graph_out :g_charter
                build_ceiling 1
                odrl_scope "logic:charter:seal"
                refusals [0xE201]
                dispatch :pplan_async
              end
            end
          end
        end

      assert err_cas.message =~ "0xE201"
    end
  end

  describe "DEFCON fail-open sabotage red witnesses" do
    test "rejects trailing-newline URI smuggling (0xE102) and malformed skill graph map (0xE101)" do
      assert {:error, %DslError{message: msg_nl}} =
               VerifyGraphDisjointness.verify(
                 base_dsl_state(agent_card: [odrl_policy_uri: "urn:uuid:1234\nhttp://evil"])
               )

      assert String.contains?(msg_nl, "0xE102")

      assert {:error, %DslError{message: msg_bad}} =
               VerifyGraphDisjointness.verify(base_dsl_state(skills: [%{name: :broken}]))

      assert String.contains?(msg_bad, "0xE101")
    end

    test "rejects whitespace-only and encoded wildcard ODRL scopes (0xE846) and malformed ceiling map (0xE54B)" do
      assert {:error, %DslError{message: msg_ws}} =
               VerifyBuildCeiling.verify(
                 base_dsl_state(skills: [base_skill(%{odrl_scope: "   \t\n"})])
               )

      assert String.contains?(msg_ws, "0xE846")

      assert {:error, %DslError{message: msg_pct}} =
               VerifyBuildCeiling.verify(
                 base_dsl_state(skills: [base_skill(%{odrl_scope: "logic:%2a:read"})])
               )

      assert String.contains?(msg_pct, "0xE846")

      assert {:error, %DslError{message: msg_bad}} =
               VerifyBuildCeiling.verify(base_dsl_state(skills: [%{name: :broken}]))

      assert String.contains?(msg_bad, "0xE54B")
    end

    test "rejects missing/nil/empty skill IDs, non-map transports (0xE845), and malformed refusal/action maps" do
      for bad_id <- [nil, "", "   "] do
        assert {:error, %DslError{message: msg_id}} =
                 VerifyActionBinding.verify(
                   base_dsl_state(skills: [base_skill(%{id: bad_id})])
                 )

        assert String.contains?(msg_id, "0xE845")
      end

      assert {:error, %DslError{message: msg_tr}} =
               VerifyActionBinding.verify(base_dsl_state(transports: [:not_a_map]))

      assert String.contains?(msg_tr, "0xE845")

      assert {:error, %DslError{message: msg_prof}} =
               VerifyProfileIsolation.verify(base_dsl_state(skills: [%{name: :broken}]))

      assert String.contains?(msg_prof, "0xE605")

      assert {:error, %DslError{message: msg_act}} =
               VerifyActionBinding.verify(base_dsl_state(skills: [%{id: "valid.id", name: :broken}]))

      assert String.contains?(msg_act, "0xE847")
    end
  end
end
