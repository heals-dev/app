# ADR-0005: Local-first, provider-pluggable LLMs

- Status: Proposed
- Date: 2026-12-10

## Context

The product must work air-gapped. Earlier drafts defaulted to a cloud LLM.

## Decision

- Agents talk to models only through a provider abstraction (`jido_ai` /
  `req_llm` or our own thin behaviour).
- Local inference (e.g. vLLM, llama.cpp, Ollama, other OpenAI-compatible servers)
  is a first-class, tested target. Cloud providers such as Anthropic Claude
  are optional providers.
- L0–L2 never need an LLM. The product must still be useful with no model at all.
- Evals run against every supported provider/model so customers can see the
  trade-off between accuracy and cost.

## Consequences

- Smaller local models make worse diagnoses. That makes the closed remedy
  catalogue, strong tooling and learned runbooks even more important.
- More test matrix to maintain.
