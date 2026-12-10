defmodule HealProbe.OtpFloorTest do
  use ExUnit.Case, async: true
  import ExUnit.CaptureLog

  test "the probe only warns about a vulnerable OTP" do
    assert HealProbe.Supervisor.warn_if_vulnerable(:ok) == :ok

    assert capture_log(fn ->
             HealProbe.Supervisor.warn_if_vulnerable({:vulnerable, "27.3.4.20", "27.3.4.21"})
           end) =~ "upgrade to 27.3.4.21"
  end
end
