defmodule HealProtocol.TLS do
  @moduledoc """
  The TLS profile for probe links, shared by the healer and every BEAM probe.

  Follows NSA's "Immediate Actions to Push Toward Post-Quantum" (PP-26-4956)
  and CNSA 2.0 / 1.0 (see `heals-dev/docs: 15-cryptography.md`):

    * **TLS 1.3 only.** Both ends are ours, so there is no TLS 1.2 fallback.
    * **Cipher suite `TLS_AES_256_GCM_SHA384` only** (AES-256, SHA-384).
    * **Key exchange: `secp384r1mlkem1024` first** (P-384 + ML-KEM-1024 hybrid,
      RFC 10024), **then pure `mlkem1024`** (ML-KEM-1024 alone, the CNSA 2.0
      algorithm; what the Rust SDK negotiates, since rustls has no
      P-384 hybrid), **then `secp384r1`** (CNSA 1.0, for clients without
      ML-KEM, such as a database server). Weaker curves (X25519, P-256),
      ML-KEM-512/768 and finite-field groups are not offered. Every accepted
      group is CNSA-approved.
    * **Probes check the healer's identity.** Beyond the CA chain and the host
      name, the healer's certificate must carry the URI SAN
      `spiffe://heals.dev/healer` (`verify_healer/1`), so another certificate
      from the same CA can't stand in for the healer.
    * **Probes offer ML-KEM-1024 only.** `probe_ssl_opts/0` offers only the
      hybrid, so a BEAM probe never falls back to classical P-384 (CNSA 2.0).
    * **Signatures: ML-DSA-87 first** (CNSA 2.0, FIPS 204), then ECDSA P-384
      with SHA-384, or RSA-PSS with SHA-384 for RSA-3072 certificates.

  Certificates are ML-DSA-87, or P-384 (or RSA-3072) signed with SHA-384 while
  a PKI can't issue ML-DSA yet. ML-DSA certificates need Erlang/OTP 28.5.0.10
  or later (GHSA-89j7-9chq-5cc9; see `HealProtocol.Runtime`).
  """

  require Record

  Record.defrecordp(
    :otp_cert,
    :OTPCertificate,
    Record.extract(:OTPCertificate, from_lib: "public_key/include/public_key.hrl")
  )

  Record.defrecordp(
    :tbs,
    :OTPTBSCertificate,
    Record.extract(:OTPTBSCertificate, from_lib: "public_key/include/public_key.hrl")
  )

  Record.defrecordp(
    :extension,
    :Extension,
    Record.extract(:Extension, from_lib: "public_key/include/public_key.hrl")
  )

  @healer_id "spiffe://heals.dev/healer"
  @subject_alt_name {2, 5, 29, 17}

  @groups [:secp384r1mlkem1024, :mlkem1024, :secp384r1]
  @probe_groups [:secp384r1mlkem1024]
  @signature_algs [:mldsa87, :ecdsa_secp384r1_sha384, :rsa_pss_pss_sha384, :rsa_pss_rsae_sha384]

  @doc "The groups offered for key exchange, preferred first."
  @spec groups() :: [atom()]
  def groups, do: @groups

  @doc "SSL options for this profile, to merge with certificate options."
  @spec ssl_opts() :: keyword()
  def ssl_opts do
    [
      versions: [:"tlsv1.3"],
      ciphers: ciphers(),
      supported_groups: @groups,
      signature_algs: @signature_algs
    ]
  end

  @doc "SSL options for a probe's client side: the profile, ML-KEM-1024 only."
  @spec probe_ssl_opts() :: keyword()
  def probe_ssl_opts, do: Keyword.put(ssl_opts(), :supported_groups, @probe_groups)

  @doc "The identity a healer's certificate carries, as a URI SAN."
  @spec healer_id() :: String.t()
  def healer_id, do: @healer_id

  @doc """
  SSL options that make a probe accept the server only if its certificate
  carries `expected` as a URI SAN, after the usual chain and host name checks.
  """
  @spec verify_healer(String.t()) :: keyword()
  def verify_healer(expected \\ @healer_id),
    do: [verify_fun: {&__MODULE__.verify_identity/3, expected}]

  @doc false
  def verify_identity(_cert, {:bad_cert, _} = reason, _expected), do: {:fail, reason}
  def verify_identity(_cert, {:extension, _}, expected), do: {:unknown, expected}
  def verify_identity(_cert, :valid, expected), do: {:valid, expected}

  def verify_identity(cert, :valid_peer, expected) do
    if expected in uris(cert),
      do: {:valid, expected},
      else: {:fail, {:bad_cert, :not_the_healer}}
  end

  @doc "The URI SANs of a certificate (OTP form)."
  @spec uris(tuple()) :: [String.t()]
  def uris(cert) do
    otp_cert(tbsCertificate: tbs(extensions: exts)) = cert

    for extension(extnID: @subject_alt_name, extnValue: names) <- List.wrap(exts),
        is_list(names),
        {:uniformResourceIdentifier, uri} <- names,
        do: to_string(uri)
  end

  @doc "The one TLS 1.3 cipher suite allowed."
  @spec ciphers() :: [:ssl.erl_cipher_suite()]
  def ciphers do
    :ssl.filter_cipher_suites(:ssl.cipher_suites(:all, :"tlsv1.3"),
      cipher: &(&1 == :aes_256_gcm),
      mac: &(&1 == :aead),
      prf: &(&1 == :sha384),
      key_exchange: &(&1 == :any)
    )
  end
end
