defmodule Healer.Ingest.OTLPMetricsTest do
  @moduledoc "OTLP/HTTP metrics, protobuf and JSON, into vital readings that contracts read."
  use Healer.DataCase, async: false

  import Ecto.Query
  import Plug.Conn
  import Plug.Test

  alias Healer.Healing.{Contracts, Health}
  alias Healer.Incidents.SignalEvent
  alias Healer.Ingest.{Limits, OTLP, OTLPProto, Router}

  alias Opentelemetry.Proto.Collector.Metrics.V1.{
    ExportMetricsServiceRequest,
    ExportMetricsServiceResponse
  }

  alias Opentelemetry.Proto.Common.V1.{AnyValue, KeyValue}

  alias Opentelemetry.Proto.Metrics.V1.{
    ExponentialHistogram,
    ExponentialHistogramDataPoint,
    Gauge,
    Histogram,
    HistogramDataPoint,
    Metric,
    NumberDataPoint,
    ResourceMetrics,
    ScopeMetrics,
    Sum
  }

  alias Opentelemetry.Proto.Resource.V1.Resource

  @moduletag :capture_log
  @at 1_797_000_000_123_456_789

  defp kv(k, v), do: %KeyValue{key: k, value: %AnyValue{value: {:string_value, v}}}

  defp export(p, metrics) do
    %ExportMetricsServiceRequest{
      resource_metrics: [
        %ResourceMetrics{
          resource: %Resource{attributes: [kv("service.name", p)]},
          scope_metrics: [%ScopeMetrics{metrics: metrics}]
        }
      ]
    }
  end

  defp metrics(p, at \\ @at) do
    export(p, [
      %Metric{
        name: "queue_depth",
        unit: "1",
        data:
          {:gauge,
           %Gauge{data_points: [%NumberDataPoint{value: {:as_int, 1200}, time_unix_nano: at}]}}
      },
      %Metric{
        name: "checkout.requests",
        data:
          {:sum,
           %Sum{
             aggregation_temporality: :AGGREGATION_TEMPORALITY_CUMULATIVE,
             is_monotonic: true,
             data_points: [
               %NumberDataPoint{value: {:as_double, 42.5}, attributes: [kv("route", "/pay")]}
             ]
           }}
      },
      %Metric{
        name: "checkout.charge",
        unit: "ms",
        data:
          {:histogram,
           %Histogram{
             aggregation_temporality: :AGGREGATION_TEMPORALITY_DELTA,
             data_points: [
               %HistogramDataPoint{
                 count: 10,
                 sum: 3000.0,
                 explicit_bounds: [100.0, 500.0, 1000.0],
                 bucket_counts: [1, 1, 8, 0]
               }
             ]
           }}
      },
      %Metric{
        name: "exp",
        data:
          {:exponential_histogram,
           %ExponentialHistogram{data_points: [%ExponentialHistogramDataPoint{count: 1}]}}
      }
    ])
  end

  defp post(path, body, type) do
    %{conn(:post, path, body) | host: "localhost"}
    |> put_req_header("content-type", type)
    |> Router.call([])
  end

  test "gauges, sums and histograms become vital readings; others are skipped", %{patient: p} do
    {:ok, json} = OTLPProto.decode(:metrics, ExportMetricsServiceRequest.encode(metrics(p)))
    {signals, 1} = OTLP.metrics(json)
    by = Map.new(signals, &{&1.source, &1})

    assert %{kind: :vital, severity: :info, data: %{"value" => 1200, "unit" => "1"}} =
             by["queue_depth"]

    assert DateTime.to_unix(by["queue_depth"].at, :nanosecond) == div(@at, 1000) * 1000

    assert %{"value" => 42.5, "cumulative" => true, "series" => series} =
             by["checkout.requests"].data

    assert byte_size(series) == 16
    refute Map.has_key?(by["checkout.requests"].data, "route")

    assert %{
             "count" => 10,
             "value" => 300.0,
             "bounds" => [100.0, 500.0, 1000.0],
             "buckets" => [1, 1, 8, 0],
             "unit" => "ms"
           } = by["checkout.charge"].data

    refute Map.has_key?(by["checkout.charge"].data, "cumulative")
  end

  test "protobuf metrics are stored and a contract reads them", %{patient: p} do
    now = System.os_time(:nanosecond)

    conn =
      post(
        "/v1/metrics",
        ExportMetricsServiceRequest.encode(metrics(p, now)),
        "application/x-protobuf"
      )

    assert conn.status == 200

    assert %ExportMetricsServiceResponse{partial_success: nil} =
             ExportMetricsServiceResponse.decode(conn.resp_body)

    senders = Repo.all(from e in SignalEvent, where: e.patient == ^p, select: e.sender)
    assert length(senders) == 3 and Enum.all?(senders, &(&1 == "ingest:loopback"))

    before = Contracts.all()
    on_exit(fn -> Contracts.put(before) end)

    {:ok, cs} =
      Contracts.validate([
        %{
          patient: p,
          rules: [
            %{name: "lat", vital: "checkout.charge", agg: :p95, above: 800},
            %{name: "queue", vital: "queue_depth", above: 1000}
          ]
        }
      ])

    Contracts.put(cs)
    {:ok, _} = Registry.register(Healer.SessionRegistry, p, %{})
    e = Health.evaluate(p)
    by = Map.new(e.rules, &{&1.rule, &1})
    # rank 9.5 of 10, in (500, 1000] with 8 in it, 2 below: 500 + 500 * 7.5 / 8
    assert %{verdict: :degraded, value: 968.75} = by["lat"]
    assert %{verdict: :degraded, value: 1200} = by["queue"]
    assert Health.verdict(p, senders: [:patient]) == :healthy
    assert Health.verdict(p, senders: [:ingest]) == :degraded
  end

  test "OTLP JSON metrics, with numbers as OTLP JSON writes them", %{patient: p} do
    body = %{
      "resourceMetrics" => [
        %{
          "resource" => %{
            "attributes" => [
              %{"key" => "service.name", "value" => %{"stringValue" => "svc"}},
              %{"key" => "heals.patient", "value" => %{"stringValue" => p}}
            ]
          },
          "scopeMetrics" => [
            %{
              "metrics" => [
                %{
                  "name" => "g",
                  "gauge" => %{
                    "dataPoints" => [
                      %{"asInt" => "7", "timeUnixNano" => "1797000000123456789"},
                      %{"asDouble" => "NaN"},
                      %{"asInt" => String.duplicate("9", 21)},
                      %{"asDouble" => 1.0e16},
                      :not_a_point
                    ]
                  }
                },
                %{
                  "name" => "h",
                  "histogram" => %{
                    "aggregationTemporality" => 2,
                    "dataPoints" => [
                      %{
                        "count" => "4",
                        "explicitBounds" => [1, 2],
                        "bucketCounts" => ["1", "1", "2"]
                      },
                      %{"count" => "4", "explicitBounds" => [1, 2], "bucketCounts" => ["1"]},
                      %{"count" => "4", "explicitBounds" => Enum.to_list(1..65)},
                      %{"count" => "x"},
                      %{"count" => "0", "sum" => 0}
                    ]
                  }
                },
                %{"name" => "", "gauge" => %{"dataPoints" => [%{"asInt" => "1"}]}},
                %{"name" => "s", "summary" => %{"dataPoints" => [%{}, %{}]}},
                %{"name" => "nothing"}
              ]
            }
          ]
        },
        %{"resource" => %{}, "scopeMetrics" => [%{"metrics" => [%{"name" => "x"}]}]}
      ]
    }

    {signals, skipped} = OTLP.metrics(body)
    assert [g, h1, h2] = signals
    assert g.patient == p and g.source == "g" and g.data == %{"value" => 7}

    assert %{"count" => 4, "bounds" => [1, 2], "buckets" => [1, 1, 2], "cumulative" => true} =
             h1.data

    refute Map.has_key?(h1.data, "value")
    assert %{"count" => 0} = h2.data
    # 4 bad gauge points, 3 bad histogram points, the unnamed metric, the
    # summary's 2 points, the metric without data, and the resource without
    # a service.
    assert skipped == 12
    assert OTLP.metrics(%{}) == {[], 0}

    conn = post("/v1/metrics", Jason.encode!(body), "application/json")
    assert conn.status == 200
    assert %{"accepted" => 3, "rejected" => 0, "skipped" => 12} = Jason.decode!(conn.resp_body)
  end

  test "limits apply before decoding, and partial success is reported", %{patient: p} do
    many =
      export(p, [
        %Metric{
          name: "g",
          data:
            {:gauge,
             %Gauge{data_points: List.duplicate(%NumberDataPoint{value: {:as_int, 1}}, 10_001)}}
        }
      ])

    # Past the 10,000 items (the resource, scope and metric count too), the
    # last data points are left out and counted, not the whole export.
    conn = post("/v1/metrics", ExportMetricsServiceRequest.encode(many), "application/x-protobuf")
    assert conn.status == 200

    assert %ExportMetricsServiceResponse{partial_success: %{rejected_data_points: rejected}} =
             ExportMetricsServiceResponse.decode(conn.resp_body)

    assert rejected >= 4

    assert {:ok, _, 0} =
             Limits.check_otlp(:metrics, ExportMetricsServiceRequest.encode(metrics(p)))

    assert post("/v1/metrics", <<0xFF, 0xFF>>, "application/x-protobuf").status == 400

    assert %ExportMetricsServiceResponse{partial_success: %{rejected_data_points: 2}} =
             ExportMetricsServiceResponse.decode(OTLPProto.response(:metrics, 2))
  end
end
