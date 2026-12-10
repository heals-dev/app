defmodule HealProtocol.Runtime do
  @moduledoc """
  The oldest Erlang/OTP patch on each release line that heals accepts.

  The floor is the release with the fixes for the OTP security advisories of
  9 December 2026 (among them GHSA-c27v-55x7-wfvf, name constraints, and
  GHSA-2h93-86rm-vw2c, TLS certificate-chain DoS), which also contains the
  24 November fixes (GHSA-7mff-v332-665j and the binary_to_term ones).
  Release lines older than 27 get no fixes and are refused.
  """

  @floors %{27 => [27, 3, 4, 21], 28 => [28, 5, 0, 10], 29 => [29, 2]}
  @oldest_line 27

  @doc "The running OTP version, e.g. `\"28.5.0.10\"`."
  @spec otp_version() :: String.t()
  def otp_version do
    release = :erlang.system_info(:otp_release) |> to_string()

    case File.read(Path.join([:code.root_dir(), "releases", release, "OTP_VERSION"])) do
      {:ok, version} -> String.trim(version)
      {:error, _} -> release
    end
  end

  @doc "Whether `version` (default: the running one) has every known OTP security fix."
  @spec check(String.t()) :: :ok | {:vulnerable, String.t(), String.t()}
  def check(version \\ otp_version()) do
    parts = parse(version)
    [line | _] = parts

    floor =
      cond do
        line < @oldest_line -> nil
        Map.has_key?(@floors, line) -> @floors[line]
        true -> []
      end

    cond do
      floor == nil -> {:vulnerable, version, "an OTP release line ≥ #{@oldest_line}"}
      parts >= floor -> :ok
      true -> {:vulnerable, version, Enum.join(floor, ".")}
    end
  end

  defp parse(version) do
    version
    |> String.split(".")
    |> Enum.map(fn part -> part |> Integer.parse() |> elem(0) end)
  end
end
