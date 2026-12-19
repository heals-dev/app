# Copyright 2026 milsiz LLC
# SPDX-License-Identifier: Apache-2.0

defmodule Reporter.DetailTest do
  use ExUnit.Case, async: true
  alias Reporter.{Detail, Record}

  defp record do
    %Record{
      kind: :heal,
      at: ~U[2026-12-19 10:00:00Z],
      stack: %{"kubernetes" => "1.37", "heals" => "0.1.6"},
      signal: "crash loop on governate.svc",
      remedy: "rollback_rollout",
      verdict: "verified",
      recipe: "bad-deploy",
      postmortem: "the image at 10.42.0.9 failed its probe",
      detail: "namespace governate"
    }
  end

  test "none gives nothing" do
    assert Detail.project(record(), :none) == nil
  end

  test "stack drops the recipe, the post-mortem and the free text" do
    r = Detail.project(record(), :stack)
    assert r.recipe == nil
    assert r.postmortem == nil
    assert r.detail == nil
    assert r.stack == %{"kubernetes" => "1.37", "heals" => "0.1.6"}
    assert r.verdict == "verified"
  end

  test "stack strips the host in the signal" do
    assert Detail.project(record(), :stack).signal == "crash loop on <host>"
  end

  test "full keeps the recipe and the post-mortem, stripped" do
    r = Detail.project(record(), :full)
    assert r.recipe == "bad-deploy"
    assert r.postmortem == "the image at <address> failed its probe"
    assert r.detail == "namespace governate"
  end

  test "an unknown level is refused" do
    assert_raise ArgumentError, fn -> Detail.project(record(), :everything) end
  end
end
