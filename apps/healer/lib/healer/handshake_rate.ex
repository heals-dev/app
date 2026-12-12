defmodule Healer.HandshakeRate do
  @moduledoc """
  The rate of new TLS handshakes a listener starts, taken before the
  handshake (`Healer.ProbeLink.Transport`, `Healer.HTTP.Listener.SSL`), when
  nothing yet proves who the client is. Each handshake makes the healer do
  a key exchange and sign, so without a rate anyone who can reach the port
  could make it do that as fast as it can connect.

  A new connection takes one token from its address's bucket
  (`handshakes_per_second_per_address`, default #{50}, in bursts of up to
  `handshakes_burst_per_address`, default #{1_000}; keyed as the listener
  counts the address's unfinished handshakes or connections, an IPv6
  address by its /64), then one from the listener's
  (`handshakes_per_second`, default #{500}, in bursts of up to
  `handshakes_burst`, default #{4_096}), each in the listener's config. A
  connection past either is closed before its handshake starts. A
  connection from a trusted proxy (`trusted_proxies`) takes only the
  listener's token: its clients share its address.

  The defaults leave a reconnect storm alone: after a healer restart, up to
  a thousand probes behind one SNAT address reconnect at once, and a full
  endpoint of #{16_384} probes (`max_connections`) is back within about
  half a minute, each probe that is refused retrying with its backoff. At
  the rates past the bursts, handshakes take a fraction of one core.
  """

  alias Healer.Ingest.Throttle

  @doc """
  Takes the tokens of one new handshake on `listener` (its config key) from
  `address` (a key, or nil for one the listener doesn't hold to a share):
  whether it may start.
  """
  @spec take(atom(), term() | nil) :: boolean()
  def take(listener, address) do
    cfg = Application.get_env(:healer, listener, [])

    mine? =
      is_nil(address) or
        Throttle.take(
          {:handshakes, listener, address},
          1,
          Keyword.get(cfg, :handshakes_per_second_per_address, 50),
          Keyword.get(cfg, :handshakes_burst_per_address, 1_000),
          :open
        ) == 1

    # The listener's bucket has one fixed key no client makes.
    mine? and
      Throttle.take(
        {:handshakes, listener},
        1,
        Keyword.get(cfg, :handshakes_per_second, 500),
        Keyword.get(cfg, :handshakes_burst, 4_096),
        :principal
      ) == 1
  end
end
