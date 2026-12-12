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
    if admit(peer(der)), do: {:valid, state}, else: {:fail, :too_many_connections}
  end

  # The certificate's identity when it has one, else the certificate itself.
  defp peer(der) do
    case Identity.from_der(der) do
      id when is_tuple(id) -> {:identity, id}
      _ -> {:cert, :crypto.hash(:sha256, der)}
    end
  end

  # Register first, then count, and take it back if over: concurrent
  # handshakes can't all see room.
  defp admit(key) do
    {:ok, _} = Registry.register(Healer.ConnectionRegistry, key, nil)

    if length(Registry.lookup(Healer.ConnectionRegistry, key)) > max() do
      Registry.unregister(Healer.ConnectionRegistry, key)
      false
    else
      true
    end
  end

  @doc "The connections `key`'s certificate holds now."
  @spec count(term()) :: non_neg_integer()
  def count(key), do: length(Registry.lookup(Healer.ConnectionRegistry, key))

  defp max do
    :healer
    |> Application.fetch_env!(:probe_link)
    |> Keyword.get(:max_connections_per_peer, 1_100)
  end
end
