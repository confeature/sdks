# SPDX-License-Identifier: MIT

defmodule ConfeatureTest do
  use ExUnit.Case, async: true

  test "version/0 returns a semver string" do
    version = Confeature.version()
    assert is_binary(version)
    assert version == to_string(Application.spec(:confeature_client, :vsn))
    assert String.match?(version, ~r/\A\d+\.\d+\.\d+/)
  end
end
