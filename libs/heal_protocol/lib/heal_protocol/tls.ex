defmodule HealProtocol.TLS do
  @moduledoc """
  The TLS profile for probe links, shared by the healer and every BEAM probe.

  Follows NSA's "Immediate Actions to Push Toward Post-Quantum" (PP-26-4956)
  and CNSA 2.0 / 1.0 (see `heals-dev/docs: 15-cryptography.md`):

    * **TLS 1.3 only.** Both ends are ours, so there is no TLS 1.2 fallback.
    * **Cipher suite `TLS_AES_256_GCM_SHA384` only** (AES-256, SHA-384).
    * **Key exchange: `secp384r1mlkem1024` first** (P-384 + ML-KEM-1024 hybrid,
      RFC 10024), **then `secp384r1`**. Weaker curves (X25519, P-256) and
      finite-field groups are not offered.
    * **Signatures: ML-DSA-87 first** (CNSA 2.0, FIPS 204), then ECDSA P-384
      with SHA-384, or RSA-PSS with SHA-384 for RSA-3072 certificates.

  Certificates are ML-DSA-87, or P-384 (or RSA-3072) signed with SHA-384 while
  a PKI can't issue ML-DSA yet. ML-DSA certificates need Erlang/OTP 28.5.0.10
  or later (GHSA-89j7-9chq-5cc9; see `HealProtocol.Runtime`).
  """

  @groups [:secp384r1mlkem1024, :secp384r1]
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
