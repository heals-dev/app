defmodule Healer.Repo do
  @moduledoc """
  The healer's database.

  Plaintext connections are only allowed to a loopback host. For any other
  host the healer needs a CA to verify the server (`HEALS_DB_CA`, or
  `ssl_cacertfile` in config) and connects with the heals TLS profile
  (`HealProtocol.TLS`: TLS 1.3, AES-256-GCM; the server picks P-384 if it
  doesn't offer the hybrid post-quantum group). It refuses to start otherwise.

  Queries are not logged unless `log:` says so (dev does): Ecto logs each
  query with its parameters at `:debug`, which would put every patient's
  signal data and the approvers' token hashes and salts in the log, as fast
  as senders can send.
  """
  use Ecto.Repo, otp_app: :healer, adapter: Ecto.Adapters.Postgres

  @impl true
  def init(_context, config), do: config |> Keyword.put_new(:log, false) |> secure()

  @doc false
  @spec secure(keyword()) :: {:ok, keyword()}
  def secure(config) do
    # Ecto connects to the URL's host when there is a URL (it overrides
    # :hostname), so that's the host to check.
    host = hostname(config[:url]) || config[:hostname] || "localhost"

    cond do
      ca = config[:ssl_cacertfile] ->
        ssl =
          [cacertfile: ca, verify: :verify_peer, server_name_indication: String.to_charlist(host)] ++
            HealProtocol.TLS.ssl_opts()

        {:ok, config |> Keyword.delete(:ssl_cacertfile) |> Keyword.put(:ssl, ssl)}

      loopback?(host) ->
        {:ok, config}

      true ->
        raise ArgumentError,
              "database host #{host} is not loopback: set HEALS_DB_CA so the connection uses verified TLS"
    end
  end

  defp hostname(nil), do: nil

  defp hostname(url) do
    case URI.parse(url).host do
      host when is_binary(host) and host != "" -> host
      _ -> nil
    end
  end

  defp loopback?(host) when host in ["localhost", "::1"], do: true

  defp loopback?(host) do
    case :inet.parse_address(String.to_charlist(host)) do
      {:ok, ip} -> Healer.ProbeLink.TLS.loopback?(ip)
      _ -> false
    end
  end
end
