defmodule Healer.ReleaseSteps do
  @moduledoc false
  # Release steps shared by the healer's two builds: apps/healer (the
  # default image) and heals-dev/agents (the image with the agents), which
  # loads this file from its app checkout.

  # The healer refuses an OTP without known security fixes, and reads the
  # full OTP version (28.5.0.10, not just 28) from
  # releases/<major>/OTP_VERSION under its root (HealProtocol.Runtime),
  # which a release doesn't copy on its own.
  def otp_version(release) do
    major = System.otp_release()
    file = Path.join(["releases", major, "OTP_VERSION"])
    target = Path.join(release.path, file)
    File.mkdir_p!(Path.dirname(target))
    File.cp!(Path.join(:code.root_dir(), file), target)
    release
  end

  # bin/healer passes the cookie as --cookie to every node it starts, so
  # `ps` shows it to anyone on the host. The flag is taken out (each node
  # reads the cookie file rel/env.sh.eex makes instead), and so is the
  # cookie made at build time. A script this doesn't recognise stops the
  # build rather than ship the flag.
  def no_cookie_argument(release) do
    bin = Path.join([release.path, "bin", to_string(release.name)])

    script =
      bin
      |> File.read!()
      |> String.replace(~r/^[ \t]*--cookie "\$RELEASE_COOKIE" \\\n/m, "")
      |> String.replace(~s(--hidden --cookie "$RELEASE_COOKIE"), "--hidden")

    if script =~ "--cookie", do: Mix.raise("#{bin} still passes --cookie")
    File.write!(bin, script)
    File.rm_rf!(Path.join([release.path, "releases", "COOKIE"]))
    release
  end
end
