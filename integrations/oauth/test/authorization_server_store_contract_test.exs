defmodule Snodo.OAuth.AuthorizationServer.Store.MemoryContractTest do
  use ExUnit.Case, async: true
  use Snodo.OAuth.AuthorizationServer.Store.ContractTest

  alias Snodo.OAuth.AuthorizationServer.Store.Memory

  setup do
    server = start_supervised!({Memory, []})
    %{oauth_store: {Memory, server}}
  end
end
