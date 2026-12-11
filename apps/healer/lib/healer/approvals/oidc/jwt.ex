defmodule Healer.Approvals.OIDC.JWT do
  @moduledoc """
  Just enough JOSE for OIDC sign-in, on OTP's `:public_key` and `:crypto`
  alone: a compact JWS (RFC 7515) signed with an asymmetric key, checked
  against a public JWK (RFC 7517) from the issuer's JWKS.

  Algorithms (RFC 7518, RFC 8037): `RS256`, `RS384`, `RS512`, `PS256`,
  `PS384`, `PS512` (RSA keys of 2048 to 16384 bits), `ES256` (P-256),
  `ES384` (P-384), `ES512` (P-521), `EdDSA` (Ed25519, Ed448).

  Refused, whatever a provider is configured with:

    * `none`, and every `HS*`: an HMAC "verified" with a public key would
      let anyone who has the key (everyone) sign;
    * a header with `crit`, `jku`, `jwk`, `x5u` or `x5c`: keys come only
      from the issuer's JWKS, never from the token itself;
    * a key whose `kty`, `crv`, `alg`, `use` or `key_ops` doesn't fit the
      token's `alg`;
    * anything that isn't exactly three base64url segments without padding,
      or is over #{16_384} bytes.

  Signature checks are constant time in OTP; a malformed signature or key is
  a failed check, never a crash.
  """

  @max_bytes 16_384

  @algs %{
    "RS256" => {:rsa, :sha256},
    "RS384" => {:rsa, :sha384},
    "RS512" => {:rsa, :sha512},
    "PS256" => {:pss, :sha256},
    "PS384" => {:pss, :sha384},
    "PS512" => {:pss, :sha512},
    "ES256" => {:ec, :sha256, "P-256"},
    "ES384" => {:ec, :sha384, "P-384"},
    "ES512" => {:ec, :sha512, "P-521"},
    "EdDSA" => {:eddsa, :none}
  }

  # Curve name, OTP name, coordinate bytes.
  @curves %{
    "P-256" => {:secp256r1, 32},
    "P-384" => {:secp384r1, 48},
    "P-521" => {:secp521r1, 66}
  }

  @okp %{"Ed25519" => {:ed25519, 32}, "Ed448" => {:ed448, 57}}

  @forbidden_headers ~w(crit jku jwk x5u x5c)

  @typedoc "A token split and decoded, not yet verified."
  @type decoded :: %{
          header: map(),
          claims: map(),
          input: binary(),
          signature: binary()
        }

  @doc "The algorithms this module can verify."
  @spec algorithms() :: [String.t()]
  def algorithms, do: Map.keys(@algs) |> Enum.sort()

  @doc """
  Splits and decodes a compact JWS, without verifying it: `{:ok, decoded}`
  or `{:error, :malformed | :forbidden_header | :unsupported_alg}`.
  """
  @spec decode(term()) :: {:ok, decoded()} | {:error, atom()}
  def decode(token) when is_binary(token) and byte_size(token) <= @max_bytes do
    with [h, p, s] <- :binary.split(token, ".", [:global]),
         {:ok, header} <- json_segment(h),
         {:ok, claims} <- json_segment(p),
         {:ok, signature} <- b64(s),
         :ok <- header_ok(header) do
      {:ok, %{header: header, claims: claims, input: h <> "." <> p, signature: signature}}
    else
      {:error, why} when why in [:forbidden_header, :unsupported_alg] -> {:error, why}
      _ -> {:error, :malformed}
    end
  end

  def decode(_token), do: {:error, :malformed}

  defp json_segment(segment) do
    with {:ok, raw} <- b64(segment),
         {:ok, %{} = map} <- Jason.decode(raw) do
      {:ok, map}
    else
      _ -> :error
    end
  end

  # base64url without padding, nothing else.
  defp b64(segment) do
    if segment != "" and Regex.match?(~r/\A[A-Za-z0-9_-]+\z/, segment),
      do: Base.url_decode64(segment, padding: false),
      else: :error
  end

  defp header_ok(header) do
    cond do
      Enum.any?(@forbidden_headers, &Map.has_key?(header, &1)) -> {:error, :forbidden_header}
      not Map.has_key?(@algs, header["alg"]) -> {:error, :unsupported_alg}
      true -> :ok
    end
  end

  @doc """
  Whether `jwk` (a public JWK as a map) may verify tokens signed with `alg`:
  the right key type and curve, `use` absent or `sig`, `key_ops` absent or
  holding `verify`, `alg` absent or the same.
  """
  @spec fits?(map(), String.t()) :: boolean()
  def fits?(jwk, alg) when is_map(jwk) do
    Map.has_key?(@algs, alg) and jwk["alg"] in [nil, alg] and jwk["use"] in [nil, "sig"] and
      key_ops_ok?(jwk["key_ops"]) and match?({:ok, _}, key(jwk, alg))
  end

  def fits?(_jwk, _alg), do: false

  defp key_ops_ok?(nil), do: true
  defp key_ops_ok?(ops) when is_list(ops), do: "verify" in ops
  defp key_ops_ok?(_ops), do: false

  @doc "Whether the decoded token's signature holds under `jwk`."
  @spec verify(decoded(), map()) :: boolean()
  def verify(%{header: %{"alg" => alg}, input: input, signature: sig}, jwk) do
    with true <- fits?(jwk, alg),
         {:ok, key} <- key(jwk, alg) do
      check(@algs[alg], input, sig, key)
    else
      _ -> false
    end
  end

  def verify(_decoded, _jwk), do: false

  # --- Keys -----------------------------------------------------------------

  defp key(%{"kty" => "RSA", "n" => n, "e" => e}, alg)
       when binary_part(alg, 0, 1) in ["R", "P"] do
    with {:ok, nb} <- b64(n),
         {:ok, eb} <- b64(e),
         n = :binary.decode_unsigned(nb),
         e = :binary.decode_unsigned(eb),
         bits = bit_size(:binary.encode_unsigned(n)),
         true <- bits >= 2048 and bits <= 16_384 and e >= 3 and rem(e, 2) == 1 do
      {:ok, {:RSAPublicKey, n, e}}
    else
      _ -> :error
    end
  end

  defp key(%{"kty" => "EC", "crv" => crv, "x" => x, "y" => y}, alg) do
    with {:ec, _hash, ^crv} <- @algs[alg],
         {curve, size} <- @curves[crv],
         {:ok, xb} <- b64(x),
         {:ok, yb} <- b64(y),
         true <- byte_size(xb) == size and byte_size(yb) == size do
      {:ok, {:ec, <<4, xb::binary, yb::binary>>, curve, size}}
    else
      _ -> :error
    end
  end

  defp key(%{"kty" => "OKP", "crv" => crv, "x" => x}, "EdDSA") do
    with {curve, size} <- @okp[crv],
         {:ok, xb} <- b64(x),
         true <- byte_size(xb) == size do
      {:ok, {:okp, xb, curve}}
    else
      _ -> :error
    end
  end

  defp key(_jwk, _alg), do: :error

  # --- Signatures -----------------------------------------------------------

  defp check({:rsa, hash}, input, sig, {:RSAPublicKey, n, _e} = key) do
    byte_size(sig) == byte_size(:binary.encode_unsigned(n)) and
      safely(fn -> :public_key.verify(input, hash, sig, key) end)
  end

  defp check({:pss, hash}, input, sig, {:RSAPublicKey, n, _e} = key) do
    opts = [
      rsa_padding: :rsa_pkcs1_pss_padding,
      rsa_pss_saltlen: byte_size(:crypto.hash(hash, "")),
      rsa_mgf1_md: hash
    ]

    byte_size(sig) == byte_size(:binary.encode_unsigned(n)) and
      safely(fn -> :public_key.verify(input, hash, sig, key, opts) end)
  end

  # JWS carries R || S, each the curve's size; OTP wants DER.
  defp check({:ec, hash, _crv}, input, sig, {:ec, point, curve, size}) do
    case sig do
      <<r::binary-size(^size), s::binary-size(^size)>> ->
        r = :binary.decode_unsigned(r)
        s = :binary.decode_unsigned(s)

        r > 0 and s > 0 and
          safely(fn ->
            der = :public_key.der_encode(:"ECDSA-Sig-Value", {:"ECDSA-Sig-Value", r, s})
            :crypto.verify(:ecdsa, hash, input, der, [point, curve])
          end)

      _ ->
        false
    end
  end

  defp check({:eddsa, :none}, input, sig, {:okp, x, curve}),
    do: safely(fn -> :crypto.verify(:eddsa, :none, input, sig, [x, curve]) end)

  defp safely(fun) do
    fun.() == true
  rescue
    _ -> false
  catch
    _, _ -> false
  end
end
