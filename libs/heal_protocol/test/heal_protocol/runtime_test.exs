defmodule HealProtocol.RuntimeTest do
  use ExUnit.Case, async: true

  alias HealProtocol.Runtime

  test "the running OTP has every known fix" do
    assert Runtime.check() == :ok
    assert Runtime.otp_version() =~ ~r/^\d+(\.\d+)*$/
  end

  test "each release line has its own floor" do
    for ok <- ["28.5.0.10", "28.5.0.11", "28.6", "27.3.4.21", "29.2", "29.2.1", "30.0"] do
      assert Runtime.check(ok) == :ok, ok
    end

    assert Runtime.check("28.5.0.9") == {:vulnerable, "28.5.0.9", "28.5.0.10"}
    assert Runtime.check("28.5") == {:vulnerable, "28.5", "28.5.0.10"}
    assert Runtime.check("27.3.4.20") == {:vulnerable, "27.3.4.20", "27.3.4.21"}
    assert Runtime.check("29.1.3") == {:vulnerable, "29.1.3", "29.2"}
    assert {:vulnerable, "26.2.5", _} = Runtime.check("26.2.5")
  end
end
