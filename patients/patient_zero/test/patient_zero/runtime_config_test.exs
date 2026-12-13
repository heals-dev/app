defmodule PatientZero.RuntimeConfigTest do
  # Sets OS environment variables, so not async.
  use ExUnit.Case, async: false

  @runtime Path.expand("../../config/runtime.exs", __DIR__)
  @vars ~w(HEALS_HEALER HEALS_PATIENT HEALS_TLS_CERT HEALS_TLS_KEY HEALS_TLS_CA HEALS_HEALER_KEYS)

  setup do
    saved = Map.new(@vars, &{&1, System.get_env(&1)})
    Enum.each(@vars, &System.delete_env/1)

    on_exit(fn ->
      for {k, v} <- saved, do: if(v, do: System.put_env(k, v), else: System.delete_env(k))
    end)

    dir = Path.join(System.tmp_dir!(), "pz-runtime-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    %{dir: dir}
  end

  defp read(env \\ %{}) do
    System.put_env(env)
    @runtime |> Config.Reader.read!(env: :prod) |> Keyword.get(:patient_zero, [])
  end

  test "with nothing set, nothing changes" do
    assert read() == []
    assert read(%{"HEALS_HEALER" => " "}) == []
  end

  test "the healer, the patient, the certificate and the pinned keys", %{dir: dir} do
    keys = Path.join(dir, "healer.pub.json")
    File.write!(keys, "{}")

    config =
      read(%{
        "HEALS_HEALER" => "https://heals-healer.heals.svc:7443/",
        "HEALS_PATIENT" => "checkout",
        "HEALS_TLS_CERT" => "/p/patient-checkout.crt",
        "HEALS_TLS_KEY" => "/p/patient-checkout.key",
        "HEALS_TLS_CA" => "/p/ca.crt",
        "HEALS_HEALER_KEYS" => keys
      })

    assert config[:healer] == "heals-healer.heals.svc:7443"
    assert config[:patient] == "checkout"

    assert config[:tls] == [
             certfile: "/p/patient-checkout.crt",
             keyfile: "/p/patient-checkout.key",
             cacertfile: "/p/ca.crt"
           ]

    assert config[:insecure_loopback] == false
    assert config[:healer_keys] == [keys]

    assert read(%{"HEALS_HEALER" => "[::1]:7443"})[:healer] == "[::1]:7443"
  end

  test "refuses what would link wrongly or run no treatment" do
    for {env, message} <- [
          {%{"HEALS_HEALER" => "https://healer"}, "HEALS_HEALER must be host:port"},
          {%{"HEALS_TLS_CERT" => "/p/c.crt", "HEALS_TLS_CA" => "/p/ca.crt"},
           "all three, or none"},
          {%{"HEALS_HEALER_KEYS" => "/nonexistent/healer.pub.json"}, "HEALS_HEALER_KEYS: no file"}
        ] do
      Enum.each(@vars, &System.delete_env/1)
      assert_raise RuntimeError, ~r/#{message}/, fn -> read(env) end
    end
  end
end
