defmodule Healer.Ingest.AlertmanagerSplitTest do
  @moduledoc "Alertmanager.split/2: the notification read alert by alert, as JSON text."
  use ExUnit.Case, async: true

  alias Healer.Ingest.Alertmanager

  defp alert(patient, extra \\ "") do
    ~s({"status": "firing", "labels": {"alertname": "A\\"]}", "heals_patient": "#{patient}"}#{extra},
        "startsAt": "2026-12-10T12:00:00Z", "fingerprint": "f-#{patient}"})
  end

  test "reads only the last alerts array of the top-level object, around any whitespace" do
    body =
      ~s( \t\r\n{ "version" : "4", "alerts": [#{alert("old")}], "groupLabels": {"x": [1, -2.5e3, true, null]},
           "al\\u0065rts" : [ #{alert("a")} , #{alert("b")} ] , "n": 12 } trailing)

    assert {:ok, %{signals: signals, skipped: 0, refused: 0, malformed: 0}} =
             Alertmanager.split(body, :any)

    assert Enum.map(signals, & &1.patient) == ["a", "b"]
  end

  test "no alerts, alerts that aren't an array, and empty ones give nothing" do
    for body <- [
          ~s({}),
          ~s({"alerts": {}}),
          ~s({"alerts": "x"}),
          ~s({"alerts": [ ]}),
          ~s({"a": 1})
        ] do
      assert {:ok, %{signals: []}} = Alertmanager.split(body, :any), body
    end
  end

  test "a body that isn't a JSON object, or whose members or alerts are cut short, is refused" do
    for body <- [
          "",
          "[]",
          ~s({"alerts"),
          ~s({"alerts" 1}),
          ~s({"alerts": [}),
          ~s({"alerts": [{"a": "b}]}),
          ~s({"alerts": [1 2]}),
          ~s({"a": 1 "b": 2}),
          ~s({1: 2}),
          ~s({"a": ,}),
          ~s({"a": "\\)
        ] do
      assert :error = Alertmanager.split(body, :any), inspect(body)
    end
  end

  test "each alert on its own: skipped, refused, malformed" do
    body =
      ~s({"alerts": [#{alert("a")}, {"status": "resolved"}, 7, #{alert("stranger")}, {"x": [}],
          #{alert("a", ~s(, "startsAt": {"no": 1}))}]})

    assert {:ok, %{signals: [_], skipped: 1, refused: 1, malformed: 3}} =
             Alertmanager.split(body, ["a"])
  end

  test "past a thousand names, further names share one part" do
    big = Enum.map_join(1..2_500, ",", &~s("k#{&1}": "v"))

    flood =
      for i <- 1..25,
          do: alert("f", ~s(, "annotations": {#{big}})) |> String.replace("f-f", "f-#{i}")

    names = for i <- 1..1_100, do: alert("n#{i}", ~s(, "annotations": {#{big}}))
    body = ~s({"alerts": [#{Enum.join(flood ++ names, ",")}]})

    assert {:ok, %{left_out: left_out}} = Alertmanager.split(body, :any)
    assert Map.has_key?(left_out, :others)
    assert map_size(left_out) <= 1_001
  end
end
