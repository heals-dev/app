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
  is only claimed then, and certificates aren't secret. So a connection
  counts against the limit only once its handshake is done
  (`finished/1`, run by `Healer.ProbeLink.Transport` when the server's
  handshake returns, after the client's Finished): it proved the key. It
  registers then, counts, and is closed if past the limit (concurrent ones
  can't all see room). The `verify_fun` refuses early a certificate whose
  share is already taken by proven connections. Stalled handshakes with a
  copy of another probe's certificate never count, and can't lock that
  probe out; a connection closed right after its handshake counted while
  it was open.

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

  # Refused early when proven connections already take the share; else
  # registered (the registration is this connection's TLS process's, for
  # `count/1` and `close/1`; it is proven only in `finished/1`).
  defp admit(key, der) do
    if proven(key) >= max() do
      false
    else
      {:ok, _} = Registry.register(Healer.ConnectionRegistry, key, {:claimed, hash(der)})
      true
    end
  end

  @doc """
  Counts a connection whose handshake is done (the client proved its key)
  against its certificate's share, in the calling process (the connection's,
  which lives as long as it): `{:error, :too_many_connections}` past it.
  """
  @spec finished(:ssl.sslsocket()) :: :ok | {:error, :too_many_connections}
  def finished(socket) do
    with {:ok, der} <- :ssl.peercert(socket),
         {_, _} = key <- der |> :public_key.pkix_decode_cert(:otp) |> otp_der() |> peer() do
      proven = {:proven, key}
      {:ok, _} = Registry.register(Healer.ConnectionRegistry, proven, nil)

      if length(Registry.lookup(Healer.ConnectionRegistry, proven)) > max() do
        Registry.unregister(Healer.ConnectionRegistry, proven)
        {:error, :too_many_connections}
      else
        :ok
      end
    else
      :denied -> {:error, :too_many_connections}
      _ -> :ok
    end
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

  # As the handshake sees it: the certificate OTP decoded, encoded again.
  defp otp_der(cert), do: :public_key.pkix_encode(:OTPCertificate, cert, :otp)
  defp otp_hash(cert), do: hash(otp_der(cert))

  defp hash(der), do: :crypto.hash(:sha256, der)

  # Connections of `key` that finished their handshake.
  defp proven(key), do: length(Registry.lookup(Healer.ConnectionRegistry, {:proven, key}))

  @doc "The connections `key`'s certificate holds now."
  @spec count(term()) :: non_neg_integer()
  def count(key), do: length(Registry.lookup(Healer.ConnectionRegistry, key))

  defp max do
    :healer
    |> Application.fetch_env!(:probe_link)
    |> Keyword.get(:max_connections_per_peer, 1_100)
  end
end
