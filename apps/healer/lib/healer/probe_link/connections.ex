defmodule Healer.ProbeLink.Connections do
  @moduledoc """
  Open probe link connections per client certificate, under TLS.

  A connection costs the healer a socket and its TLS state whether it ever
  opens a stream or not, so one certificate may hold at most
  `max_connections_per_peer` connections at a time (config `:probe_link`,
  default #{1_100}: a multi-patient probe opens one per patient, up to
  `max_sessions_per_sender`, plus those waiting for their Hello). A
  handshake past it fails.

  It is counted in the handshake itself (`verify/3`, the TLS `verify_fun`),
  which runs in the connection's own TLS process: the entry in
  `Healer.ConnectionRegistry` lives exactly as long as the connection. The
  certificate's own checks are OTP's, as without a `verify_fun`.

  In TLS 1.3 OTP runs the `verify_fun` on the client's Certificate message,
  before CertificateVerify proves the client holds the key: the certificate
  is only claimed then, and certificates aren't secret. So only connections
  that have lived past `handshake_proof_ms` (default #{6_000}, longer than
  `handshake_timeout_ms`, default #{3_000}, which ends any handshake not
  done by then, `Healer.ProbeLink.Transport`) count against the limit: those finished their handshake, so they
  proved the key. Stalled handshakes with a copy of another probe's
  certificate never count, and can't lock that probe out. A burst of
  handshakes all admitted before any of them was proven is counted again
  as each one becomes proven: one with `max_connections_per_peer` older
  proven connections of its certificate before it is closed then, so the
  newest connections past the limit go.

  A certificate on the deny list (`:denied`, `Healer.ProbeLink.Identity`)
  fails the handshake: it holds no connection at all. One that expires or is
  denied while its connections are open has them closed (`close/1`) when a
  stream on them is refused or closed for it (`Healer.ProbeLink.Server`).
  """

  alias Healer.ProbeLink.Identity

  @doc "The `verify_fun` for the probe link's TLS options."
  @spec verify_fun() :: {function(), nil}
  def verify_fun, do: {&verify/3, nil}

  @doc false
  def verify(_cert, {:bad_cert, _} = reason, _state), do: {:fail, reason}
  def verify(_cert, {:extension, _}, state), do: {:unknown, state}
  def verify(_cert, :valid, state), do: {:valid, state}

  def verify(cert, :valid_peer, state) do
    der = :public_key.pkix_encode(:OTPCertificate, cert, :otp)

    case peer(der) do
      :denied -> {:fail, :certificate_denied}
      key -> if admit(key, der), do: {:valid, state}, else: {:fail, :too_many_connections}
    end
  end

  # The certificate's identity when it has one, else the certificate itself;
  # `:denied` for one on the deny list.
  defp peer(der) do
    case Identity.from_der(der) do
      id when is_tuple(id) -> {:identity, id}
      :denied -> :denied
      _ -> {:cert, hash(der)}
    end
  end

  # Count the proven ones, then register (the registration is this
  # connection's, and is proven only later).
  defp admit(key, der) do
    if proven(key) >= max() do
      false
    else
      {:ok, _} = Registry.register(Healer.ConnectionRegistry, key, {now(), hash(der)})
      recount_when_proven(key, self())
      true
    end
  end

  # A burst of handshakes all see no proven connection, so the limit is
  # checked again once this one is proven: if older connections of `key`
  # already take the whole share, it is closed (the newest go first).
  defp recount_when_proven(key, conn) do
    ms = proof_ms()

    spawn(fn ->
      Process.sleep(ms)
      recount(key, conn)
    end)
  end

  defp recount(key, conn) do
    before = now() - proof_ms()

    older =
      Healer.ConnectionRegistry
      |> Registry.lookup(key)
      |> Enum.filter(fn {_pid, {at, _hash}} -> at <= before end)
      |> Enum.sort_by(fn {pid, {at, _hash}} -> {at, pid} end)
      |> Enum.find_index(fn {pid, _} -> pid == conn end)

    if older != nil and older >= max(), do: Process.exit(conn, :kill)
    :ok
  end

  @doc """
  Closes every connection that presented the DER certificate `der` (one
  that expired or was denied after its connections opened): a stream on
  them would only be refused.
  """
  @spec close(binary()) :: :ok
  def close(der) do
    hash = der |> :public_key.pkix_decode_cert(:otp) |> otp_hash()

    Healer.ConnectionRegistry
    |> Registry.select([{{:_, :"$1", {:_, :"$2"}}, [{:==, :"$2", {:const, hash}}], [:"$1"]}])
    |> Enum.each(&Process.exit(&1, :kill))
  rescue
    _ -> :ok
  end

  # As the handshake hashes it: the certificate OTP decoded, encoded again.
  defp otp_hash(cert), do: hash(:public_key.pkix_encode(:OTPCertificate, cert, :otp))

  defp hash(der), do: :crypto.hash(:sha256, der)

  # Connections of `key` older than the handshake timeout: they finished it.
  defp proven(key) do
    before = now() - proof_ms()

    Healer.ConnectionRegistry
    |> Registry.lookup(key)
    |> Enum.count(fn {_pid, {at, _hash}} -> at <= before end)
  end

  defp now, do: System.monotonic_time(:millisecond)

  @doc "The connections `key`'s certificate holds now."
  @spec count(term()) :: non_neg_integer()
  def count(key), do: length(Registry.lookup(Healer.ConnectionRegistry, key))

  defp proof_ms do
    :healer
    |> Application.fetch_env!(:probe_link)
    |> Keyword.get(:handshake_proof_ms, 6_000)
  end

  defp max do
    :healer
    |> Application.fetch_env!(:probe_link)
    |> Keyword.get(:max_connections_per_peer, 1_100)
  end
end
