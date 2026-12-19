# Copyright 2026 milsiz LLC
# SPDX-License-Identifier: Apache-2.0

defmodule Reporter.ExternalSinksTest do
  use ExUnit.Case, async: true
  alias Reporter.{Record, Sink}

  defp record(attrs \\ %{}) do
    struct(
      %Record{
        kind: :heal,
        at: ~U[2026-12-19 10:00:00Z],
        stack: %{"kubernetes" => "1.37", "heals" => "0.1.6"},
        signal: "crash loop on the service",
        remedy: "rollback_rollout",
        verdict: "verified",
        recipe: "bad-deploy",
        postmortem: "the new revision failed its probe & was rolled back",
        detail: nil
      },
      attrs
    )
  end

  describe "RSS" do
    @tag :tmp_dir
    test "writes a feed with one item per record, escaped", %{tmp_dir: dir} do
      path = Path.join(dir, "feed.xml")
      {:ok, state} = Sink.RSS.init(%{path: path, title: "heals <test>"})
      {:ok, state} = Sink.RSS.write(Reporter.Detail.project(record(), :full), state)

      {:ok, _state} =
        Sink.RSS.write(
          Reporter.Detail.project(record(%{at: ~U[2026-12-19 11:00:00Z]}), :stack),
          state
        )

      feed = File.read!(path)
      assert feed =~ ~s(<rss version="2.0">)
      assert feed =~ "<title>heals &lt;test&gt;</title>"
      assert length(Regex.scan(~r/<item>/, feed)) == 2
      assert feed =~ "failed its probe &amp; was rolled back"
      assert feed =~ ~s(<guid isPermaLink="false">HEALS-)
    end

    @tag :tmp_dir
    test "keeps only the newest items", %{tmp_dir: dir} do
      path = Path.join(dir, "feed.xml")
      {:ok, state} = Sink.RSS.init(%{path: path, max_items: 2})

      state =
        Enum.reduce(1..3, state, fn i, acc ->
          {:ok, acc} = Sink.RSS.write(record(%{signal: "event #{i}"}), acc)
          acc
        end)

      assert length(state.items) == 2
      assert File.read!(path) =~ "event 3"
      refute File.read!(path) =~ "event 1"
    end
  end

  describe "OSV entry files" do
    @tag :tmp_dir
    test "writes one OSV-shaped file per record", %{tmp_dir: dir} do
      {:ok, state} = Sink.OSV.init(%{dir: dir})
      {:ok, _} = Sink.OSV.write(Reporter.Detail.project(record(), :full), state)

      [file] = Path.wildcard(Path.join(dir, "HEALS-*.json"))
      entry = JSON.decode!(File.read!(file))

      assert String.starts_with?(entry["id"], "HEALS-")
      assert entry["summary"] == "heal: crash loop on the service"
      assert entry["published"] == "2026-12-19T10:00:00Z"
      assert Enum.any?(entry["affected"], &(&1["package"]["name"] == "kubernetes"))
      assert entry["database_specific"]["remedy"] == "rollback_rollout"
      assert entry["details"] =~ "failed its probe"
    end

    @tag :tmp_dir
    test "the same record gets the same file name", %{tmp_dir: dir} do
      {:ok, state} = Sink.OSV.init(%{dir: dir})
      {:ok, _} = Sink.OSV.write(record(), state)
      {:ok, _} = Sink.OSV.write(record(), state)
      assert length(Path.wildcard(Path.join(dir, "HEALS-*.json"))) == 1
    end
  end

  describe "metrics" do
    @tag :tmp_dir
    test "counts records by kind in Prometheus text", %{tmp_dir: dir} do
      path = Path.join(dir, "heals_reporter.prom")
      {:ok, state} = Sink.Metrics.init(%{path: path})
      {:ok, state} = Sink.Metrics.write(record(), state)
      {:ok, _} = Sink.Metrics.write(record(%{kind: :approval}), state)

      text = File.read!(path)
      assert text =~ ~s(heals_reporter_records_total{kind="heal"} 1)
      assert text =~ ~s(heals_reporter_records_total{kind="approval"} 1)
      refute text =~ "failed its probe"
    end
  end
end
