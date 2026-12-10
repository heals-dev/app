# 03 — Agent frameworks

The two Elixir options considered, plus "roll our own on OTP".

> Versions and APIs move fast in both projects. Check hex.pm for the current
> release before building on any specific API.

## Jido — the "mature one with J"

- Repo: https://github.com/agentjido/jido — docs: https://jido.hexdocs.pm
- Autonomous agent framework for Elixir, aimed at workflows and multi-agent
  systems, running under supervision with fault tolerance built in.
- Agents are **immutable data structures** with one command function (`cmd/2`)
  that returns an updated agent plus **directives** (side effects described as data).
- Split into packages:
  - `jido` — core agents, directives, runtime
  - `jido_action` — validated, composable **actions**
  - `jido_signal` — CloudEvents-style messaging
  - `jido_ai` — LLM integration, reasoning strategies, conversations
- Needs Elixir 1.17+ / OTP 26+. 2.x is the current line.

**Fit for self-heal: very good.**

- *Actions* ≈ our remedies and agent tools: schema-validated, composable, testable
  without an LLM.
- *Signals* (CloudEvents) ≈ our symptoms and incident events. A standard format
  helps later when non-BEAM patients send symptoms.
- *Directives as data* ≈ "the LLM never holds the scalpel". The agent returns
  what it wants done; our Policy gate inspects it before anything runs.
- Pure, immutable agent state makes incidents **replayable** — great for evals.

## Legion (Software Mansion)

- Hex: https://hex.pm/packages/legion — forum: https://elixirforum.com/t/legion-elixir-runtime-for-ai-agents/76550
- Instead of one tool call per LLM turn, the agent **writes code** (Lua by
  default, or Elixir via `Legion.Sandbox.Elixir`) that fetches, filters and
  decides in one step, run inside a sandbox.
- Long-lived agents feel like GenServers (`start_link/2`, `call/2`, `cast/2`);
  `AgentTool` lets agents delegate to other agents.
- Young (0.x), README warns of breaking changes.

**Fit for self-heal: interesting for one job — diagnosis.**

Investigating a sick BEAM is exactly the "fetch, filter, decide" loop Legion is
built for: "list the top 20 processes by mailbox size, group by initial call,
fetch state of the worst one" is one small script instead of five tool round trips.
It is also exactly the kind of power we must constrain: code an agent writes
against a production node needs a very tight sandbox and read-only bindings.

## Plain OTP (no framework)

`gen_statem` per incident + a hand-written tool-calling loop against an LLM API.
Fully under our control, nothing to learn, but we would rebuild actions,
validation, signal routing and LLM plumbing that Jido already gives us.

## Recommendation

1. **Jido as the backbone**: incidents, agents, actions/remedies, signals.
2. **Hide the agent runtime behind our own behaviour** (`Healer.Agent`) so
   individual agents can be implemented with Jido, Legion or plain code.
3. **Spike Legion for the Diagnostician** once the read-only introspection API
   exists. Compare it against a Jido tool-calling Diagnostician on the
   playground scenarios: accuracy, tokens, wall time.
4. **Remedies stay plain Elixir behaviours in `heal_probe`** with no dependency
   on Jido, so the probe stays tiny. The healer wraps them as Jido actions.

Recorded as [ADR-0002](adr/0002-agent-framework.md).

## LLM provider

Local-first and pluggable (see [ADR-0005](adr/0005-local-first-llm.md)): go
through `jido_ai` (or `req_llm` underneath) so the provider can be swapped.
Local OpenAI-compatible servers are first-class for air-gapped installs. Cloud
models (e.g. Claude) are optional. Use a cheap/fast model for triage and
summaries and the strongest available model for diagnosis and patches. Track
tokens and cost per incident from day one.
