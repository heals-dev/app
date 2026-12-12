defmodule Healer.ProbeLink.Identity do
  @moduledoc """
  Who a probe is, from its client certificate (mTLS).

  The certificate carries a SPIFFE-style URI in its subject alternative names:

    * `spiffe://<trust domain>/patient/<name>`: a probe for exactly one patient.
    * `spiffe://<trust domain>/probe/<id>`: a multi-patient probe, such as the
      Kubernetes operator. Which patients it may report for is healer
      configuration (`:multi_patient_probes`), and the default is none.

  A certificate can be revoked by the healer's own deny list (config
  `:probe_link`, `deny_ids:` SPIFFE URIs and `deny_serials:` certificate
  serial numbers; env `HEALS_DENY_IDS` and `HEALS_DENY_SERIALS`, comma
  separated, serials in hex, read by `deny_ids/1` and `deny_serials/1`). A
  denied certificate is `:denied` and may report for no one, even while it is
  still valid for the CA. An entry that isn't a SPIFFE URI or a hex serial
  stops the healer from starting, so a typo can't quietly revoke nothing;
  so does a SPIFFE URI that names no identity this healer accepts (another
  trust domain, or a path other than `/patient/<name>` or `/probe/<id>`:
  `unmatchable_deny_ids/1`), which no certificate's identity could match.

  A certificate past its notAfter is `:expired` and may report for no one
  either. The TLS handshake checks expiry only when a connection opens, and
  HTTP/2 keeps a connection open for new streams, so each stream checks it
  again (`of_stream/2`), and `Healer.ProbeLink.Server` closes a stream when
  its certificate expires (`not_after/1`) or is denied while it is open.

  The trust domain is `heals.dev` unless configured. Without TLS (local
  development only, bound to loopback) a probe has no identity and the patient
  in its Hello is trusted.
  """

  require Record

  Record.defrecordp(
    :otp_cert,
    :OTPCertificate,
    Record.extract(:OTPCertificate, from_lib: "public_key/include/public_key.hrl")
  )

  Record.defrecordp(
    :otp_tbs,
    :OTPTBSCertificate,
    Record.extract(:OTPTBSCertificate, from_lib: "public_key/include/public_key.hrl")
  )

  Record.defrecordp(
    :extension,
    :Extension,
    Record.extract(:Extension, from_lib: "public_key/include/public_key.hrl")
  )

  @san {2, 5, 29, 17}

  @type t ::
          :none | {:patient, String.t()} | {:probe, String.t()} | :unknown | :denied | :expired

  @doc """
  The identity behind a gRPC stream. `:none` (trust the Hello) only when the
  endpoint runs without TLS; with TLS, a stream without a readable client
  certificate is `:unknown` and may report for no one (fail closed).
  """
  @spec of_stream(term(), boolean()) :: t()
  def of_stream(stream, tls? \\ false)

  def of_stream(stream, tls?), do: of_cert(cert(stream), tls?)

  @doc "The DER client certificate of a gRPC stream, if it has one."
  @spec cert(term()) :: binary() | nil
  def cert(%{adapter: adapter, payload: payload}) do
    case adapter.get_cert(payload) do
      der when is_binary(der) -> der
      _ -> nil
    end
  end

  def cert(_), do: nil

  @doc "`of_stream/2` for the certificate `cert/1` read (nil: none)."
  @spec of_cert(binary() | nil, boolean()) :: t()
  def of_cert(der, _tls?) when is_binary(der), do: from_der(der)
  def of_cert(nil, tls?), do: no_cert(tls?)

  defp no_cert(true), do: :unknown
  defp no_cert(false), do: :none

  @doc """
  The identity in a DER certificate; `:unknown` if it names none, `:denied`
  if it is on the deny list, `:expired` past its notAfter.
  """
  @spec from_der(binary(), String.t()) :: t()
  def from_der(der, trust_domain \\ trust_domain()) do
    cert = :public_key.pkix_decode_cert(der, :otp)
    uris = uris(cert)

    cond do
      denied?(cert, uris) -> :denied
      expired?(cert) -> :expired
      true -> Enum.find_value(uris, :unknown, &parse(&1, trust_domain))
    end
  rescue
    _ -> :unknown
  end

  @doc "When a DER certificate expires (its notAfter); nil if it can't be read."
  @spec not_after(binary()) :: DateTime.t() | nil
  def not_after(der) do
    der |> :public_key.pkix_decode_cert(:otp) |> cert_not_after()
  rescue
    _ -> nil
  end

  defp expired?(cert), do: DateTime.compare(cert_not_after(cert), DateTime.utc_now()) != :gt

  defp cert_not_after(cert) do
    otp_cert(tbsCertificate: otp_tbs(validity: {:Validity, _not_before, not_after})) = cert
    asn1_time(not_after)
  end

  # X.509 times (RFC 5280 4.1.2.5): UTCTime YYMMDDHHMMSSZ, the year 1950-2049,
  # or GeneralizedTime YYYYMMDDHHMMSSZ. Anything else raises (unreadable).
  defp asn1_time({:utcTime, t}) do
    t = to_string(t)
    asn1_time({:generalTime, if(t < "50", do: "20", else: "19") <> t})
  end

  defp asn1_time({:generalTime, t}) do
    <<y::binary-size(4), mo::binary-size(2), d::binary-size(2), h::binary-size(2),
      mi::binary-size(2), s::binary-size(2), "Z">> = to_string(t)

    {:ok, at, 0} = DateTime.from_iso8601("#{y}-#{mo}-#{d}T#{h}:#{mi}:#{s}Z")
    at
  end

  defp denied?(cert, uris) do
    cfg = Application.fetch_env!(:healer, :probe_link)
    otp_cert(tbsCertificate: otp_tbs(serialNumber: serial)) = cert
    Enum.any?(uris, &(&1 in (cfg[:deny_ids] || []))) or serial in (cfg[:deny_serials] || [])
  end

  @doc """
  The SPIFFE URIs in a comma-separated deny list. Spaces around entries and
  empty entries are ignored; raises on an entry that isn't a `spiffe://` URI
  with a trust domain and a path.
  """
  @spec deny_ids(String.t()) :: [String.t()]
  def deny_ids(list) do
    for id <- entries(list) do
      case URI.new(id) do
        {:ok, %URI{scheme: "spiffe", host: host, path: "/" <> path, query: nil, fragment: nil}}
        when host not in [nil, ""] and path != "" ->
          id

        _ ->
          raise ArgumentError, "HEALS_DENY_IDS: #{inspect(id)} is not a spiffe:// URI"
      end
    end
  end

  @doc """
  The certificate serial numbers in a comma-separated deny list, in hex.
  Spaces around entries and empty entries are ignored; raises on an entry
  that isn't hex.
  """
  @spec deny_serials(String.t()) :: [non_neg_integer()]
  def deny_serials(list) do
    for serial <- entries(list) do
      case Integer.parse(serial, 16) do
        {n, ""} when n >= 0 -> n
        _ -> raise ArgumentError, "HEALS_DENY_SERIALS: #{inspect(serial)} is not a hex serial"
      end
    end
  end

  @doc """
  The entries of a deny list (`deny_ids:`) that can't match the identity of
  any certificate this healer accepts: not `spiffe://<trust
  domain>/patient/<name>` or `/probe/<id>`.
  """
  @spec unmatchable_deny_ids([String.t()], String.t()) :: [String.t()]
  def unmatchable_deny_ids(ids, domain \\ trust_domain()),
    do: Enum.reject(ids, &parse(&1, domain))

  defp entries(list),
    do: list |> String.split(",") |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))

  @doc "Whether `identity` may report for `patient`."
  @spec allows?(t(), String.t()) :: boolean()
  def allows?(:none, _patient), do: true
  def allows?({:patient, p}, patient), do: p == patient

  def allows?({:probe, id}, patient) do
    case Map.get(multi_patient_probes(), id) do
      :any -> true
      list when is_list(list) -> patient in list
      _ -> false
    end
  end

  def allows?(:unknown, _patient), do: false
  def allows?(:denied, _patient), do: false
  def allows?(:expired, _patient), do: false

  defp uris(cert) do
    otp_cert(tbsCertificate: tbs) = cert
    otp_tbs(extensions: extensions) = tbs

    for extension(extnID: @san, extnValue: names) <- List.wrap(extensions),
        {:uniformResourceIdentifier, uri} <- names,
        do: to_string(uri)
  end

  defp parse(uri, domain) do
    case String.split(uri, "/") do
      ["spiffe:", "", ^domain, "patient", name] when name != "" -> {:patient, name}
      ["spiffe:", "", ^domain, "probe", id] when id != "" -> {:probe, id}
      _ -> nil
    end
  end

  defp trust_domain,
    do: Application.fetch_env!(:healer, :probe_link)[:trust_domain] || "heals.dev"

  defp multi_patient_probes,
    do: Application.fetch_env!(:healer, :probe_link)[:multi_patient_probes] || %{}
end
