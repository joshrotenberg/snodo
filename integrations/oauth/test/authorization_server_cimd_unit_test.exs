defmodule Snodo.OAuth.AuthorizationServer.ClientMetadataDocumentUnitTest do
  use ExUnit.Case, async: true

  alias Snodo.OAuth.AuthorizationServer.ClientMetadataDocument

  test "public?/1 refuses special-purpose addresses" do
    for address <- [
          {0, 0, 0, 0},
          {10, 1, 2, 3},
          {100, 64, 0, 1},
          {127, 0, 0, 1},
          {169, 254, 169, 254},
          {172, 16, 0, 1},
          {172, 31, 255, 255},
          {192, 168, 1, 1},
          {192, 0, 2, 1},
          {198, 18, 0, 1},
          {224, 0, 0, 1},
          {255, 255, 255, 255},
          {0, 0, 0, 0, 0, 0, 0, 1},
          {0xFD00, 0, 0, 0, 0, 0, 0, 1},
          {0xFE80, 0, 0, 0, 0, 0, 0, 1},
          {0, 0, 0, 0, 0, 0xFFFF, 0x7F00, 0x0001}
        ] do
      refute ClientMetadataDocument.public?(address), inspect(address)
    end

    for address <- [
          {8, 8, 8, 8},
          {172, 32, 0, 1},
          {100, 128, 0, 1},
          {0x2606, 0x4700, 0, 0, 0, 0, 0, 0x1111},
          {0, 0, 0, 0, 0, 0xFFFF, 0x0808, 0x0808}
        ] do
      assert ClientMetadataDocument.public?(address), inspect(address)
    end
  end
end
