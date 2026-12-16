defmodule Healer.Application do
  @moduledoc """
  The healer's supervision tree:

      Healer.Supervisor
      ├── Healer.Repo                 incidents and signal events
      ├── Healer.SessionRegistry      connected probes, by patient (duplicate keys: replicas)
      ├── Healer.PendingProbeRegistry probe streams still waiting for their Hello, by peer
      ├── Healer.DecodeRegistry       elements of the messages probe streams are decoding, by peer
      ├── Healer.ConnectionRegistry   open probe link TLS connections, by client certificate
      ├── Healer.HandshakeRegistry    unfinished probe link TLS handshakes, by address, prefix, in all
      ├── Healer.HTTP.ConnectionRegistry  open API and ingest connections, by remote address
      ├── Healer.HTTP.DeadlineRegistry    their request deadlines (Healer.HTTP.Watchdog)
      ├── Healer.HTTP.Watchdog        closes connections whose request is late
      ├── Healer.IncidentRegistry     open incident processes, by {patient, fingerprint}
      ├── Healer.QueryRegistry        callers waiting for a probe to answer a query
      ├── Healer.IncidentSupervisor   one Healer.Incident.Case per open incident
      ├── Healer.Healing.IntentLog    the hash-chained intent log, one writer
      │                               (then policy_loaded: Healer.Healing.PolicyFile)
      ├── Healer.ExecutorSupervisor   one Healer.Healing.Executor per running treatment
      ├── Healer.Learning.Server      reports, runbook candidates, learned runbooks' records
      ├── Healer.Agents.Runner        Phase 3 agents on incidents, when enabled
      ├── Healer.Approvals.TaskSupervisor  webhook delivery attempts
      ├── Healer.Approvals.Webhook.Sender  the bounded webhook delivery queue
      ├── Healer.Approvals.ActiveTokens  ids of the active personal tokens
      ├── Healer.Approvals.OIDC.Keys  OIDC issuers' signing keys, cached
      ├── Healer.Healing.Tasks        considering incidents, outside Healer.Healing
      ├── Healer.Healing              incident -> runbook -> policy gate -> treatment, approvals
      ├── Healer.Healing.Contract.Watch  health contract breaches -> signals (Healer.Healing.Contracts)
      ├── Healer.Retention            prunes stored signals by age and per patient
      ├── Task                        closes incidents that went quiet while the healer was down, resumes the rest
      ├── GRPC.Server.Supervisor      the ProbeLink endpoint (under TLS its Ranch listener
      │                               directly; not started in tests)
      ├── Bandit                      HTTP ingest: Alertmanager, OTLP JSON (not started in tests)
      └── Bandit                      the approvals API (not started in tests)
  """
  use Application

  import Bitwise, only: [<<<: 2]

  alias Healer.Approvals.{OIDC, Webhook}
  alias Healer.Healing.{Contracts, PolicyFile, Runbooks, Security, Signer}
  alias Healer.Ingest.Transport
  alias Healer.ProbeLink.TLS

  @impl true
  def start(_type, _args) do
    :ok = check_otp(HealProtocol.Runtime.check(), System.get_env("HEALS_ALLOW_VULNERABLE_OTP"))
    :ok = Signer.load()
    :ok = check_step_timeout(Application.fetch_env!(:healer, :healing)[:step_timeout_ms])

    :ok =
      check_step_timeout(
        Application.fetch_env!(:healer, :healing)[:containment_step_timeout_ms] || 15_000
      )

    :ok = check(Webhook.load())
    :ok = check(OIDC.check())
    # The policy file (HEALS_POLICY_FILE) first: its runbooks, rules and
    # modes replace the compiled-in ones, and are checked below as they are.
    :ok = PolicyFile.load()
    :ok = check(Runbooks.check())
    :ok = check(Security.check())
    # A bad health contract stops the healer here, with the reason.
    :ok = Contracts.load()

    children =
      [
        Healer.Repo,
        # A stored contract runbook naming a namespace stops the healer, as
        # a config one does (Runbooks.check/1).
        %{
          id: :stored_runbooks,
          start: {Healer.Learning.Candidates, :check_stored, []},
          restart: :temporary
        },
        Healer.Ingest.Throttle,
        {Registry, keys: :duplicate, name: Healer.SessionRegistry},
        {Registry, keys: :duplicate, name: Healer.PendingProbeRegistry},
        {Registry, keys: :duplicate, name: Healer.DecodeRegistry},
        {Registry, keys: :duplicate, name: Healer.ConnectionRegistry},
        {Registry, keys: :duplicate, name: Healer.HandshakeRegistry},
        {Registry, keys: :duplicate, name: Healer.HTTP.ConnectionRegistry},
        {Registry, keys: :unique, name: Healer.HTTP.DeadlineRegistry},
        Healer.HTTP.Watchdog,
        {Registry, keys: :unique, name: Healer.IncidentRegistry},
        {Registry, keys: :unique, name: Healer.QueryRegistry},
        {DynamicSupervisor, name: Healer.IncidentSupervisor, strategy: :one_for_one},
        Healer.Healing.IntentLog,
        # The policy file in force, written to the intent log once a start.
        %{id: :policy_loaded, start: {PolicyFile, :record, []}, restart: :temporary},
        {Registry, keys: :unique, name: Healer.TreatmentRegistry},
        {DynamicSupervisor, name: Healer.ExecutorSupervisor, strategy: :one_for_one},
        Healer.Learning.Server,
        # Phase 3 agents: off unless configured (docs/25-agents.md).
        Healer.Agents.Runner,
        Healer.Healing.Pending,
        {Task.Supervisor, name: Healer.Approvals.TaskSupervisor},
        Healer.Approvals.Webhook.Sender,
        Healer.Approvals.ActiveTokens,
        OIDC.Keys,
        {Task.Supervisor, name: Healer.Healing.Tasks},
        Healer.Healing,
        Healer.Healing.Contract.Watch,
        Healer.Retention,
        # Closes incidents that went quiet while the healer was down and
        # resumes the other open ones (their quiet timers); runs once.
        {Task, &__MODULE__.close_stale_on_start/0}
      ] ++ probe_link() ++ http_ingest() ++ approvals_api()

    Supervisor.start_link(children, strategy: :one_for_one, name: Healer.Supervisor)
  end

  @doc false
  # The healer carries fixes and holds the signing keys: it refuses to run on an
  # OTP that lacks a known security fix, unless an operator overrides it.
  def check_otp(:ok, _override), do: :ok

  def check_otp({:vulnerable, version, floor}, "1") do
    require Logger

    Logger.error(
      "Running on Erlang/OTP #{version}, which lacks security fixes (need #{floor}); allowed by HEALS_ALLOW_VULNERABLE_OTP=1"
    )

    :ok
  end

  def check_otp({:vulnerable, version, floor}, _override) do
    raise "Erlang/OTP #{version} lacks security fixes: upgrade to #{floor} or later " <>
            "(or set HEALS_ALLOW_VULNERABLE_OTP=1 to run anyway)"
  end

  # Probes refuse a step valid for more than 300 s (HealProtocol admission), so
  # a longer step timeout would only produce steps that every probe refuses.
  @max_step_ms 300_000

  @doc false
  def check_step_timeout(ms) when is_integer(ms) and ms > 0 and ms <= @max_step_ms, do: :ok

  def check_step_timeout(ms) do
    raise "healing step_timeout_ms must be 1..#{@max_step_ms} (probes refuse longer steps), got #{inspect(ms)}"
  end

  @doc false
  # Closes the incidents that went quiet while the healer was down, and
  # resumes the rest, which would otherwise have no quiet timer. Returns how
  # many it closed.
  def close_stale_on_start do
    if Application.fetch_env!(:healer, :triage)[:close_stale_on_start] do
      closed = Healer.Incidents.close_stale()
      Healer.Triage.resume_open()
      closed
    else
      0
    end
  end

  defp check(:ok), do: :ok
  defp check({:error, reason}), do: raise(ArgumentError, reason)

  defp approvals_api do
    cfg = Application.fetch_env!(:healer, :approvals_api)

    if cfg[:start] do
      case Healer.Approvals.Transport.bandit_opts(cfg) do
        {:ok, opts} ->
          [
            Supervisor.child_spec({Bandit, opts}, id: :approvals_api),
            # The OIDC issuers' keys, read now rather than by the first sign-in.
            Supervisor.child_spec({Task, &OIDC.warm_keys/0}, id: :oidc_keys_warm)
          ]

        {:error, reason} ->
          raise ArgumentError, reason
      end
    else
      []
    end
  end

  defp http_ingest do
    cfg = Application.fetch_env!(:healer, :http_ingest)

    if cfg[:start] do
      case Transport.bandit_opts(cfg) do
        {:ok, opts} -> [{Bandit, opts}]
        {:error, reason} -> raise ArgumentError, reason
      end
    else
      []
    end
  end

  # grpc_server's max_body_size counts every byte of a stream for its whole
  # life (default 4 MiB), so it would cut a healthy probe link after 4 MiB of
  # traffic. Probe streams live for days: it is made effectively unlimited.
  # One message is bounded by :grpc max_message_length (1.25 MiB, config.exs), and
  # volume by the per-sender message and signal buckets
  # (Healer.ProbeLink.Session).
  @probe_link_body_bytes 1 <<< 62

  @probe_link_acceptors 20

  @doc false
  # The ProbeLink endpoint's child spec (tests start it the same way).
  # Connections: Cowboy's idle_timeout (default here: infinity) closes one
  # that sends nothing, streams or not, and max_connections bounds them all
  # (Healer.ProbeLink.Server). Ranch checks max_connections in each of its
  # connection supervisors, one per acceptor, so the total is divided among
  # them.
  #
  # Replies: a probe that stops reading (its HTTP/2 window closed) would
  # have every reply queued (Cowboy's default buffers: 8 MB a stream, 16 MB
  # a connection) and every send_reply wait for it forever, a treatment step
  # included. The buffers are small, and a send waits at most send_timeout
  # before it raises and the stream ends.
  #
  # Requests: Healer.ProbeLink.Gate runs first and takes every request's
  # stream-open token (past it, the request is refused and its connection
  # closed), so a request the adapter's handler would refuse on its own (and
  # log) is refused there, unlogged. A connection has at most
  # max_streams_per_connection streams at once.
  def probe_link_server(port, adapter_opts) do
    cfg = Application.fetch_env!(:healer, :probe_link)
    total = Keyword.get(cfg, :max_connections, 16_384)
    acceptors = min(@probe_link_acceptors, total)

    connection = [
      idle_timeout: Keyword.get(cfg, :connection_idle_timeout_ms, 120_000),
      num_acceptors: acceptors,
      max_connections: max(div(total, acceptors), 1),
      max_concurrent_streams: Keyword.get(cfg, :max_streams_per_connection, 16),
      send_timeout: Keyword.get(cfg, :send_timeout_ms, 10_000),
      max_stream_buffer_size: Keyword.get(cfg, :max_stream_buffer_bytes, 262_144),
      max_connection_buffer_size: Keyword.get(cfg, :max_connection_buffer_bytes, 1_048_576),
      # Counts a peer's incomplete messages as their bytes arrive.
      stream_handlers: [Healer.ProbeLink.Framing, :grpc_stream_h],
      middlewares: [
        Healer.ProbeLink.Gate,
        GRPC.Server.Adapters.Cowboy.Router,
        :cowboy_handler
      ]
    ]

    opts = [
      servers: [Healer.ProbeLink.Server],
      port: port,
      start_server: true,
      max_body_size: @probe_link_body_bytes,
      exception_log_filter: {Healer.ProbeLink.Server, :log_exception?},
      adapter_opts: Keyword.merge(connection, adapter_opts)
    ]

    if adapter_opts[:cred] do
      [Healer.ProbeLink.Server]
      |> GRPC.Server.Supervisor.child_spec(port, opts)
      |> guard_handshakes(Keyword.get(cfg, :handshake_timeout_ms, 3_000))
    else
      {GRPC.Server.Supervisor, opts}
    end
  end

  # Under TLS a connection holds its slot of max_connections while its
  # handshake runs, before anything proves who it is: Ranch ends a handshake
  # not done in handshake_timeout_ms, and Healer.ProbeLink.Transport (ranch_ssl
  # with bounds on unfinished handshakes: per address, per wider IPv6 prefix,
  # in all) is the transport.
  # GRPC.Server.Supervisor takes neither option, so its listener's child spec
  # is changed here; any other shape stops the healer rather than run
  # without them. Its adapter also asks for NPN (next_protocols_advertised),
  # which TLS 1.3 doesn't have (Ranch drops it with a warning at each start):
  # taken out here, h2 is still offered by ALPN (alpn_preferred_protocols).
  @doc false
  def guard_handshakes(spec, timeout_ms) do
    case spec do
      %{
        start:
          {mod, fun,
           [scheme, endpoint, servers, port, {m, f, [ref, :ranch_ssl, trans, :cowboy_tls, proto]}]}
      } ->
        trans =
          trans
          |> Map.put(:handshake_timeout, timeout_ms)
          |> Map.update!(
            :socket_opts,
            &Enum.reject(&1, fn o -> match?({:next_protocols_advertised, _}, o) end)
          )

        args = [ref, Healer.ProbeLink.Transport, trans, :cowboy_tls, proto]
        %{spec | start: {mod, fun, [scheme, endpoint, servers, port, {m, f, args}]}}

      other ->
        raise ArgumentError, "unexpected probe link listener: #{inspect(other)}"
    end
  end

  defp probe_link do
    cfg = Application.fetch_env!(:healer, :probe_link)

    if cfg[:start] do
      case TLS.adapter_opts(cfg) do
        {:ok, adapter_opts} ->
          [probe_link_server(cfg[:port], adapter_opts)]

        {:error, reason} ->
          raise ArgumentError, reason
      end
    else
      []
    end
  end
end
