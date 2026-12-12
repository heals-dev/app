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
  # Decides on the options Ecto will connect with: a URL's parts and its
  # query parameters (`?ssl=false`, `?hostname=`) are merged over the rest
  # first (as Ecto would after `init/2`), the URL is dropped, and `:ssl` is
  # set last, so nothing in the URL can undo it.
  @spec secure(keyword()) :: {:ok, keyword()}
  def secure(config) do
    {url, config} = Keyword.pop(config, :url)
    config = Keyword.merge(config, Ecto.Repo.Supervisor.parse_url(url || ""))
    hosts = hosts(config)

    cond do
      ca = config[:ssl_cacertfile] ->
        ssl =
          [
            cacertfile: ca,
            verify: :verify_peer,
            server_name_indication: String.to_charlist(hd(hosts))
          ] ++
            HealProtocol.TLS.ssl_opts()

        {:ok, config |> Keyword.delete(:ssl_cacertfile) |> Keyword.put(:ssl, ssl)}

      Enum.all?(hosts, &loopback?/1) ->
        {:ok, config}

      true ->
        host = Enum.find(hosts, &(not loopback?(&1)))

        raise ArgumentError,
              "database host #{host} is not loopback: set HEALS_DB_CA so the connection uses verified TLS"
    end
  end

  # Every host Postgrex may connect to: its endpoints, else its hostname
  # (each one given, when a URL's query names another).
  defp hosts(config) do
    case {config[:endpoints], Keyword.get_values(config, :hostname)} do
      {[_ | _] = endpoints, _} -> Enum.map(endpoints, &to_string(elem(&1, 0)))
      {_, []} -> ["localhost"]
      {_, names} -> Enum.map(names, &to_string/1)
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
