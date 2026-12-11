defmodule Healer.TestRemedies do
  @moduledoc false
  # Remedies for healing tests, registered in a real HealProbe. A shared
  # Agent (Healer.TestRemedies.State) records what ran.

  def start,
    do:
      Agent.start_link(fn -> %{count: 0, undo_fails: false, on_bump: nil} end,
        name: __MODULE__.State
      )

  def count, do: Agent.get(__MODULE__.State, & &1.count)
  def fail_undo, do: Agent.update(__MODULE__.State, &%{&1 | undo_fails: true})

  # A function Bump runs (once) after it applies, in the probe.
  def on_bump(fun), do: Agent.update(__MODULE__.State, &%{&1 | on_bump: fun})

  defmodule Bump do
    @moduledoc false
    @behaviour HealCore.Remedy
    def describe,
      do: %{
        name: :bump,
        domain: :app,
        level: 2,
        reversibility: :reversible,
        blast_radius: :process,
        description: "Adds one."
      }

    def validate(%{"by" => by}) when is_number(by), do: {:ok, %{by: round(by)}}
    def validate(%{}), do: {:ok, %{by: 1}}

    def apply(%{by: by}) do
      {by, hook} =
        Agent.get_and_update(
          Healer.TestRemedies.State,
          &{{by, &1.on_bump}, %{&1 | count: &1.count + by, on_bump: nil}}
        )

      if hook, do: hook.()
      {:ok, by}
    end

    def rollback(by) do
      Agent.get_and_update(Healer.TestRemedies.State, fn st ->
        if st.undo_fails, do: {{:error, :stuck}, st}, else: {:ok, %{st | count: st.count - by}}
      end)
    end
  end

  # Same name as Bump, but level 4 and forward-only: what another probe of the
  # same patient might claim.
  defmodule BumpHigh do
    @moduledoc false
    @behaviour HealCore.Remedy
    def describe,
      do: %{
        name: :bump,
        domain: :app,
        level: 4,
        reversibility: :forward_only,
        blast_radius: :process,
        description: "Adds one, for good."
      }

    def validate(_), do: {:ok, %{}}
    def apply(_), do: {:ok, nil}
    def rollback(_), do: {:error, :forward_only}
  end

  defmodule Picky do
    @moduledoc false
    @behaviour HealCore.Remedy
    def describe,
      do: %{
        name: :picky,
        domain: :app,
        level: 2,
        reversibility: :reversible,
        blast_radius: :process,
        description: "Refuses its params."
      }

    def validate(_), do: {:error, :never}
    def apply(_), do: {:ok, nil}
    def rollback(_), do: :ok
  end

  defmodule Risky do
    @moduledoc false
    @behaviour HealCore.Remedy
    def describe,
      do: %{
        name: :risky,
        domain: :infra,
        level: 3,
        reversibility: :reversible,
        blast_radius: :node,
        description: "Level 3."
      }

    def validate(_), do: {:ok, %{}}

    def apply(_),
      do:
        {:ok, Agent.get_and_update(Healer.TestRemedies.State, &{1, %{&1 | count: &1.count + 1}})}

    def rollback(_), do: :ok
  end

  defmodule Purge do
    @moduledoc false
    @behaviour HealCore.Remedy
    def describe,
      do: %{
        name: :purge,
        domain: :app,
        level: 3,
        reversibility: :forward_only,
        blast_radius: :application,
        description: "Level 3, can't be undone."
      }

    def validate(_), do: {:ok, %{}}
    def apply(_), do: {:ok, nil}
    def rollback(_), do: {:error, :forward_only}
  end
end
