defmodule Healer.Healing.Signer do
  @moduledoc """
  Signs treatment steps with the healer's key (ML-DSA-87 by default;
  `HealProtocol.Keys`). The key is read once at startup from
  `config :healer, :signing, key_file: ...` (`HEALS_SIGNING_KEY`). In dev and
  test, `generate_if_missing: true` creates one, with its public half next to
  it for probes to pin.

  Without a key the healer still sees everything, but it can't act: every
  treatment is denied as `no_signing_key`.
  """

  alias HealProtocol.{Envelope, Keys}
  alias Heals.V1.{SignedEnvelope, TreatmentStep}

  @key {__MODULE__, :key}

  @doc "Loads the key named in config. Called by the application at startup."
  @spec load() :: :ok | {:error, term()}
  def load do
    cfg = Application.get_env(:healer, :signing, [])

    case cfg[:key_file] do
      nil ->
        :persistent_term.put(@key, nil)
        :ok

      path ->
        with :ok <- maybe_generate(path, cfg),
             {:ok, key} <- Keys.read_private(path) do
          :persistent_term.put(@key, key)
        end
    end
  end

  @doc "Whether the healer can sign treatments."
  @spec ready?() :: boolean()
  def ready?, do: :persistent_term.get(@key, nil) != nil

  @doc "The raw public half of the step-signing key, or nil without one."
  @spec public() :: binary() | nil
  def public do
    case :persistent_term.get(@key, nil) do
      {_key_id, %{public: pub}} -> pub
      _ -> nil
    end
  end

  @doc "The public key file probes pin, next to the private one."
  @spec public_file(Path.t()) :: Path.t()
  def public_file(private), do: String.replace_suffix(private, ".key.json", "") <> ".pub.json"

  @spec sign(TreatmentStep.t()) :: {:ok, SignedEnvelope.t()} | {:error, :no_signing_key}
  def sign(%TreatmentStep{} = step) do
    case :persistent_term.get(@key, nil) do
      nil -> {:error, :no_signing_key}
      {key_id, pair} -> {:ok, Envelope.sign(step, key_id, pair)}
    end
  end

  defp maybe_generate(path, cfg) do
    if cfg[:generate_if_missing] and not File.exists?(path),
      do: Keys.generate(path, public_file(path), cfg[:key_id] || "healer-dev"),
      else: :ok
  end
end
