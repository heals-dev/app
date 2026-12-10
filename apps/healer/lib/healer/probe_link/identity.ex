defmodule Healer.ProbeLink.Identity do
  @moduledoc """
  Who a probe is, from its client certificate (mTLS).

  The certificate carries a SPIFFE-style URI in its subject alternative names:

    * `spiffe://<trust domain>/patient/<name>`: a probe for exactly one patient.
    * `spiffe://<trust domain>/probe/<id>`: a multi-patient probe, such as the
      Kubernetes operator. Which patients it may report for is healer
      configuration (`:multi_patient_probes`), and the default is none.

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

  @type t :: :none | {:patient, String.t()} | {:probe, String.t()} | :unknown

  @doc """
  The identity behind a gRPC stream. `:none` (trust the Hello) only when the
  endpoint runs without TLS; with TLS, a stream without a readable client
  certificate is `:unknown` and may report for no one (fail closed).
  """
  @spec of_stream(term(), boolean()) :: t()
  def of_stream(stream, tls? \\ false)

  def of_stream(%{adapter: adapter, payload: payload}, tls?) do
    case adapter.get_cert(payload) do
      der when is_binary(der) -> from_der(der)
      _ -> no_cert(tls?)
    end
  end

  def of_stream(_, tls?), do: no_cert(tls?)

  defp no_cert(true), do: :unknown
  defp no_cert(false), do: :none

  @doc "The identity in a DER certificate; `:unknown` if it names none."
  @spec from_der(binary(), String.t()) :: t()
  def from_der(der, trust_domain \\ trust_domain()) do
    der
    |> :public_key.pkix_decode_cert(:otp)
    |> uris()
    |> Enum.find_value(:unknown, &parse(&1, trust_domain))
  rescue
    _ -> :unknown
  end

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
