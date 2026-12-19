# Copyright 2026 milsiz LLC
# SPDX-License-Identifier: Apache-2.0

defmodule Reporter.PipelineTest do
  use ExUnit.Case, async: true
  alias Reporter.{Config, Record}

  @tag :tmp_dir
  test "reporting is off unless a sink is enabled", %{tmp_dir: dir} do
    path = Path.join(dir, "off.jsonl")

    assert {:ok, []} =
             Reporter.open([
               %{module: Reporter.Sink.JSONL, enabled: false, detail: :stack, opts: %{path: path}}
             ])

    refute File.exists?(path)
  end

  @tag :tmp_dir
  test "each sink gets its own detail level", %{tmp_dir: dir} do
    stack_path = Path.join(dir, "stack.jsonl")
    full_path = Path.join(dir, "full.jsonl")

    {:ok, sinks} =
      Reporter.open([
        %{module: Reporter.Sink.JSONL, enabled: true, detail: :stack, opts: %{path: stack_path}},
        %{module: Reporter.Sink.JSONL, enabled: true, detail: :full, opts: %{path: full_path}}
      ])

    record = %Record{
      kind: :heal,
      at: ~U[2026-12-19 10:00:00Z],
      stack: %{"kubernetes" => "1.37"},
      signal: "crash loop",
      verdict: "verified",
      recipe: "bad-deploy",
      postmortem: "cause: a probe at 10.42.0.9",
      detail: "namespace governate"
    }

    {_sinks, []} = Reporter.emit(record, sinks)

    [stack_line] = stack_path |> File.read!() |> String.split("\n", trim: true)
    [full_line] = full_path |> File.read!() |> String.split("\n", trim: true)

    assert %{"verdict" => "verified"} = JSON.decode!(stack_line)
    refute Map.has_key?(JSON.decode!(stack_line), "recipe")

    assert %{"recipe" => "bad-deploy", "postmortem" => "cause: a probe at <address>"} =
             JSON.decode!(full_line)
  end

  test "an unknown detail level in the settings is refused" do
    assert {:error, {:unknown_detail, :everything}} =
             Config.enabled([
               %{module: Reporter.Sink.JSONL, enabled: true, detail: :everything, opts: %{}}
             ])
  end
end
