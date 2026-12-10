defmodule Healer.OtpFloorTest do
  use ExUnit.Case, async: true
  import ExUnit.CaptureLog

  alias Healer.Application, as: App

  test "the healer refuses a vulnerable OTP unless overridden" do
    assert App.check_otp(:ok, nil) == :ok

    assert_raise RuntimeError, ~r/28.5.0.9 lacks security fixes: upgrade to 28.5.0.10/, fn ->
      App.check_otp({:vulnerable, "28.5.0.9", "28.5.0.10"}, nil)
    end

    assert capture_log(fn ->
             assert App.check_otp({:vulnerable, "28.5.0.9", "28.5.0.10"}, "1") == :ok
           end) =~ "HEALS_ALLOW_VULNERABLE_OTP=1"
  end
end
