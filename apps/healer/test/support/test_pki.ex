defmodule Healer.TestPKI do
  @moduledoc "A throwaway certificate authority for mTLS tests. Test use only."

  alias X509.Certificate
  alias X509.Certificate.Extension

  @doc "Writes a CA and a healer server certificate (`localhost`, `spiffe://heals.dev/healer`) into `dir`."
  @spec ca(Path.t()) :: map()
  def ca(dir) do
    File.mkdir_p!(dir)
    key = X509.PrivateKey.new_ec(:secp384r1)
    cert = Certificate.self_signed(key, "/CN=heals test CA", template: :root_ca, hash: :sha384)
    File.write!(Path.join(dir, "ca.crt"), Certificate.to_pem(cert))

    pki = %{dir: dir, ca: cert, ca_key: key, cacertfile: Path.join(dir, "ca.crt")}
    # Probes require the healer's identity as a URI SAN (HealProtocol.TLS).
    server =
      leaf(pki, "healer", [
        "localhost",
        {:uniformResourceIdentifier, ~c"spiffe://heals.dev/healer"}
      ])

    Map.put(pki, :server, server)
  end

  @doc """
  A client certificate whose SAN is `uri` (or none), signed by `pki`'s CA, or
  by another CA (`foreign_ca: true`); `validity:` as `X509.Certificate.new/5`
  takes it (default a year).
  """
  @spec client(map(), String.t(), String.t() | nil, keyword()) :: keyword()
  def client(pki, name, uri, opts \\ []) do
    sans =
      if uri,
        do: [{:uniformResourceIdentifier, String.to_charlist(uri)}],
        else: ["client.invalid"]

    signer =
      if opts[:foreign_ca] do
        k = X509.PrivateKey.new_ec(:secp384r1)

        %{
          pki
          | ca: Certificate.self_signed(k, "/CN=someone else", template: :root_ca, hash: :sha384),
            ca_key: k
        }
      else
        pki
      end

    leaf(signer, name, sans, opts[:validity]) |> Keyword.put(:cacertfile, pki.cacertfile)
  end

  defp leaf(pki, name, sans, validity \\ nil) do
    key = X509.PrivateKey.new_ec(:secp384r1)

    cert =
      key
      |> X509.PublicKey.derive()
      |> Certificate.new(
        "/CN=#{name}",
        pki.ca,
        pki.ca_key,
        [
          template: :server,
          hash: :sha384,
          extensions: [
            subject_alt_name: Extension.subject_alt_name(sans),
            ext_key_usage: Extension.ext_key_usage([:serverAuth, :clientAuth])
          ]
        ] ++ if(validity, do: [validity: validity], else: [])
      )

    certfile = Path.join(pki.dir, "#{name}.crt")
    keyfile = Path.join(pki.dir, "#{name}.key")
    File.write!(certfile, Certificate.to_pem(cert))
    File.write!(keyfile, X509.PrivateKey.to_pem(key))

    [
      certfile: certfile,
      keyfile: keyfile,
      cacertfile: pki.cacertfile,
      der: Certificate.to_der(cert)
    ]
  end
end
