defmodule Snodo.OAuth.AuthorizationServer.Store.ContractTest do
  @moduledoc """
  Reusable ExUnit checks for a `Snodo.OAuth.AuthorizationServer.Store`
  implementation.

  Use this module in an `ExUnit.Case` and provide a fresh store reference
  as `:oauth_store` in each test's setup. The setup can use the case's
  supervision and cleanup facilities.

      defmodule MyApp.OAuthStoreContractTest do
        use ExUnit.Case, async: false
        use Snodo.OAuth.AuthorizationServer.Store.ContractTest

        setup do
          server = start_supervised!(MyApp.OAuthStore)
          %{oauth_store: {MyApp.OAuthStore, server}}
        end
      end

  The checks call the public store callbacks. The store reference must
  allow calls from the test process and its tasks. Use independent database
  connections for concurrent callers where available. Run backend-specific
  checks for specific transaction interleavings, restarts, and persistence
  alongside this suite.
  """

  alias Snodo.OAuth.AuthorizationServer.AuthorizationRequest
  alias Snodo.OAuth.AuthorizationServer.Client
  alias Snodo.OAuth.AuthorizationServer.Grant
  alias Snodo.OAuth.AuthorizationServer.Secret
  alias Snodo.OAuth.AuthorizationServer.Store

  @doc "Injects the shared authorization store tests into an ExUnit case."
  defmacro __using__(_opts) do
    blocks = [
      client_test(),
      registration_test(),
      request_test(),
      approval_test(),
      grant_test(),
      exchange_rollback_test(),
      revocation_test(),
      lapsed_revocation_test(),
      test_helpers()
    ]

    quote do
      (unquote_splicing(blocks))
    end
  end

  defp client_test do
    quote do
      test "stores client records and replaces them by client ID", %{oauth_store: store} do
        now = System.os_time(:second)

        client = %Client{
          client_id: "contract-client",
          client_name: "Contract client",
          client_secret_hash: Secret.hash("contract-client-secret"),
          token_endpoint_auth_method: "client_secret_basic",
          redirect_uris: ["https://client.example.test/callback"],
          grant_types: ["authorization_code", "refresh_token"],
          scope: ["mcp:read"],
          metadata: %{"software_id" => "contract"},
          source: :registration,
          issued_at: now
        }

        document = %Client{
          client_id: "https://client.example.test/client.json",
          token_endpoint_auth_method: "none",
          redirect_uris: client.redirect_uris,
          source: :metadata_document,
          issued_at: now,
          expires_at: now + 600
        }

        revised = %{client | client_name: "Updated contract client"}

        assert :error = Store.get_client(store, client.client_id)
        assert :ok = Store.put_client(store, client)
        assert :ok = Store.put_client(store, document)
        assert {:ok, ^client} = Store.get_client(store, client.client_id)
        assert :ok = Store.put_client(store, revised)
        assert {:ok, ^revised} = Store.get_client(store, client.client_id)
        assert {:ok, ^document} = Store.get_client(store, document.client_id)
      end
    end
  end

  defp registration_test do
    quote do
      test "admits only one registration at the last available slot", %{oauth_store: store} do
        now = System.os_time(:second)

        document = %Client{
          client_id: "https://client.example.test/client.json",
          source: :metadata_document,
          token_endpoint_auth_method: "none",
          redirect_uris: ["https://client.example.test/callback"],
          issued_at: now,
          expires_at: now + 600
        }

        configured = %{document | client_id: "configured", source: :configured, expires_at: nil}
        first = %{configured | client_id: "registered-first", source: :registration}
        second = %{first | client_id: "registered-second"}

        assert :ok = Store.put_client(store, document)
        assert :ok = Store.put_client(store, configured)

        clients = [first, second]

        operations =
          Enum.map(clients, fn client -> fn -> Store.register_client(store, client, 1) end end)

        results = oauth_store_run_together(operations)
        assert Enum.sort(results) == [:ok, {:error, :capacity}]

        for {client, result} <- Enum.zip(clients, results) do
          case result do
            :ok ->
              assert {:ok, ^client} = Store.get_client(store, client.client_id)
              duplicate = %{client | client_name: "Updated client"}
              assert {:error, :unavailable} = Store.register_client(store, duplicate, 2)
              assert {:ok, ^client} = Store.get_client(store, client.client_id)

            {:error, :capacity} ->
              assert :error = Store.get_client(store, client.client_id)
          end
        end

        assert {:ok, ^document} = Store.get_client(store, document.client_id)
        assert {:ok, ^configured} = Store.get_client(store, configured.client_id)
      end
    end
  end

  defp request_test do
    quote do
      defp oauth_store_request(now) do
        %AuthorizationRequest{
          client_id: "contract-client",
          client_name: "Contract client",
          redirect_uri: "https://client.example.test/callback",
          resource: "https://mcp.example.test/mcp",
          code_challenge: Secret.hash("contract-verifier"),
          browser_hash: Secret.hash("contract-browser"),
          state: "contract-state",
          scopes: ["mcp:read"],
          params: %{"prompt" => "consent"},
          created_at: now,
          expires_at: now + 600
        }
      end

      test "only one concurrent caller takes a pending authorization request", %{
        oauth_store: store
      } do
        now = System.os_time(:second)

        request = oauth_store_request(now)

        other_request = %{request | state: "other-contract-state"}
        missing_key = Secret.hash("contract-unknown-request")

        for round <- 1..3 do
          key = Secret.hash("contract-request-#{round}")
          other_key = Secret.hash("contract-other-request-#{round}")

          assert :ok = Store.put_request(store, key, request)
          assert :ok = Store.put_request(store, other_key, other_request)
          assert :error = Store.take_request(store, missing_key)

          take = fn -> Store.take_request(store, key) end
          results = oauth_store_run_together(List.duplicate(take, 4))
          assert Enum.frequencies(results) == %{{:ok, request} => 1, :error => 3}
          assert :error = Store.take_request(store, key)
          assert {:ok, ^other_request} = Store.take_request(store, other_key)
        end
      end
    end
  end

  defp approval_test do
    quote do
      test "commits one approval and preserves the pending request on failure", %{
        oauth_store: store
      } do
        grant = oauth_store_grant(:code)
        now = grant.issued_at
        request = oauth_store_request(now)
        request_key = Secret.hash("contract-approval-request")
        occupied = Secret.hash("contract-occupied-code")
        available = Secret.hash("contract-available-code")
        alternate = Secret.hash("contract-alternate-code")
        original = %{grant | subject: "existing-user"}

        assert :ok = Store.put_request(store, request_key, request)
        assert :ok = Store.put_grant(store, occupied, original)
        assert {:ok, ^request} = Store.get_request(store, request_key)

        assert {:error, :unavailable} =
                 Store.approve_request(store, request_key, request, {occupied, grant}, now)

        assert {:ok, ^request} = Store.get_request(store, request_key)
        assert {:ok, ^original} = Store.get_grant(store, occupied)

        assert {:error, :expired} =
                 Store.approve_request(
                   store,
                   request_key,
                   request,
                   {available, grant},
                   request.expires_at
                 )

        assert :error = Store.get_grant(store, available)

        keys = [available, alternate]

        operations =
          for code_key <- keys do
            fn -> Store.approve_request(store, request_key, request, {code_key, grant}, now) end
          end

        results = oauth_store_run_together(operations)
        assert Enum.sort(results) == [:ok, {:error, :unknown_request}]
        assert :error = Store.take_request(store, request_key)

        for {key, result} <- Enum.zip(keys, results) do
          if result == :ok,
            do: assert({:ok, ^grant} = Store.get_grant(store, key)),
            else: assert(:error = Store.get_grant(store, key))
        end
      end
    end
  end

  defp grant_test do
    quote do
      test "only one concurrent exchange commits its full set of replacement grants", %{
        oauth_store: store
      } do
        for type <- [:code, :refresh], round <- 1..3 do
          grant = oauth_store_grant(type)
          other = %{grant | subject: "other-contract-user"}
          key = Secret.hash("contract-grant-#{type}-#{round}")
          other_key = Secret.hash("contract-other-grant-#{type}-#{round}")

          assert :error = Store.get_grant(store, key)
          assert :ok = Store.put_grant(store, key, grant)
          assert :ok = Store.put_grant(store, other_key, other)
          assert {:ok, ^grant} = Store.get_grant(store, key)

          replacements =
            for attempt <- 1..4 do
              oauth_store_replacements(grant, "#{type}-#{round}-#{attempt}")
            end

          [sample | _rest] = replacements
          assert :error = Store.exchange_grant(store, key, other, sample, grant.issued_at)
          assert :error = Store.exchange_grant(store, key, grant, sample, grant.expires_at)

          results = oauth_store_exchange_together(store, key, grant, replacements)
          assert Enum.frequencies(results) == %{:ok => 1, :used => 3}

          attempts = Enum.zip(results, replacements)

          for {:ok, grants} <- attempts, {new_key, new_grant} <- grants do
            assert {:ok, ^new_grant} = Store.get_grant(store, new_key)
          end

          for {:used, grants} <- attempts, {new_key, _new_grant} <- grants do
            assert :error = Store.get_grant(store, new_key)
          end

          assert {:ok, ^grant} = Store.get_grant(store, key)
          assert :used = Store.exchange_grant(store, key, grant, sample, grant.issued_at)

          assert :ok = Store.delete_grant(store, key)
          assert :ok = Store.delete_grant(store, key)
          assert :error = Store.get_grant(store, key)
          assert :error = Store.exchange_grant(store, key, grant, sample, grant.issued_at)
          assert {:ok, ^other} = Store.get_grant(store, other_key)
        end
      end
    end
  end

  defp exchange_rollback_test do
    quote do
      test "a failed exchange leaves the source grant available and inserts no replacements", %{
        oauth_store: store
      } do
        grant = oauth_store_grant(:refresh)
        key = Secret.hash("contract-rollback-source")
        replacements = oauth_store_replacements(grant, "rollback")
        [{access_key, access}, {refresh_key, refresh}] = replacements
        existing = %{access | family: "unrelated-contract-family"}

        assert :ok = Store.put_grant(store, key, grant)
        assert :ok = Store.put_grant(store, refresh_key, existing)

        assert {:error, :unavailable} =
                 Store.exchange_grant(store, key, grant, replacements, grant.issued_at)

        assert :error = Store.get_grant(store, access_key)
        assert {:ok, ^existing} = Store.get_grant(store, refresh_key)
        assert {:ok, ^grant} = Store.get_grant(store, key)

        assert :ok = Store.delete_grant(store, refresh_key)
        assert :ok = Store.exchange_grant(store, key, grant, replacements, grant.issued_at)
        assert {:ok, ^access} = Store.get_grant(store, access_key)
        assert {:ok, ^refresh} = Store.get_grant(store, refresh_key)
      end
    end
  end

  defp revocation_test do
    quote do
      test "family revocation deletes only its grants and refuses new grants", %{
        oauth_store: store
      } do
        code = oauth_store_grant(:code)
        access = oauth_store_grant(:access)
        other = %{access | family: "other-contract-family"}
        replacements = oauth_store_replacements(code, "concurrent")

        code_key = Secret.hash("contract-revoked-code")
        access_key = Secret.hash("contract-revoked-access")
        other_key = Secret.hash("contract-unrelated-access")
        next_key = Secret.hash("contract-next-access")

        assert :ok = Store.put_grant(store, code_key, code)
        assert :ok = Store.put_grant(store, access_key, access)
        assert :ok = Store.put_grant(store, other_key, other)

        assert [exchange_result, :ok] =
                 oauth_store_run_together([
                   fn ->
                     Store.exchange_grant(store, code_key, code, replacements, code.issued_at)
                   end,
                   fn -> Store.revoke_family(store, code.family, code.expires_at) end
                 ])

        assert exchange_result in [:ok, :error, {:error, :revoked}]
        assert :error = Store.get_grant(store, code_key)
        assert :error = Store.get_grant(store, access_key)
        for {key, _replacement} <- replacements, do: assert(:error = Store.get_grant(store, key))
        assert {:ok, ^other} = Store.get_grant(store, other_key)
        assert {:error, :revoked} = Store.put_grant(store, next_key, access)
        assert :error = Store.get_grant(store, next_key)
      end

      test "an individual grant insert racing family revocation leaves no grant", %{
        oauth_store: store
      } do
        grant = oauth_store_grant(:access)
        key = Secret.hash("contract-revoked-concurrent-insert")

        assert [put_result, :ok] =
                 oauth_store_run_together([
                   fn -> Store.put_grant(store, key, grant) end,
                   fn -> Store.revoke_family(store, grant.family, grant.expires_at) end
                 ])

        assert put_result in [:ok, {:error, :revoked}]
        assert :error = Store.get_grant(store, key)
      end
    end
  end

  defp lapsed_revocation_test do
    quote do
      test "a lapsed family revocation allows new grants", %{oauth_store: store} do
        grant = oauth_store_grant(:access)
        key = Secret.hash("contract-access-after-revocation")

        assert :ok = Store.revoke_family(store, grant.family, 1_000_000_000)
        assert :ok = Store.put_grant(store, key, grant)
        assert {:ok, ^grant} = Store.get_grant(store, key)
      end
    end
  end

  defp test_helpers do
    quote do
      defp oauth_store_grant(type) do
        now = System.os_time(:second)
        code? = type == :code

        %Grant{
          type: type,
          family: "contract-family",
          client_id: "contract-client",
          subject: "contract-user",
          scopes: ["mcp:read"],
          resource: "https://mcp.example.test/mcp",
          claims: %{"role" => "reader"},
          issued_at: now,
          expires_at: now + 600,
          redirect_uri: if(code?, do: "https://client.example.test/callback"),
          code_challenge: if(code?, do: Secret.hash("contract-verifier"))
        }
      end

      defp oauth_store_replacements(grant, label) do
        access = %{grant | type: :access, redirect_uri: nil, code_challenge: nil}
        refresh = %{access | type: :refresh}

        [
          {Secret.hash("contract-access-#{label}"), access},
          {Secret.hash("contract-refresh-#{label}"), refresh}
        ]
      end

      defp oauth_store_exchange_together(store, key, grant, attempts) do
        operations =
          for replacements <- attempts do
            fn -> Store.exchange_grant(store, key, grant, replacements, grant.issued_at) end
          end

        oauth_store_run_together(operations)
      end

      defp oauth_store_run_together(operations) do
        owner = self()
        gate = make_ref()

        tasks =
          for operation <- operations do
            Elixir.Task.async(fn ->
              send(owner, {:ready, gate})

              receive do
                ^gate -> operation.()
              end
            end)
          end

        Enum.each(tasks, fn _task -> assert_receive {:ready, ^gate}, 5_000 end)
        Enum.each(tasks, fn task -> send(task.pid, gate) end)
        Elixir.Task.await_many(tasks, 15_000)
      end
    end
  end
end
