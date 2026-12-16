defmodule Cluster.Strategy.KubernetesWatchTest do
  @moduledoc false

  use Cluster.HTTPSFixture, async: false

  alias Cluster.ConnectedNodes
  alias Cluster.Strategy.{Kubernetes, State}

  @moduletag capture_log: true

  setup do
    Code.ensure_loaded!(ConnectedNodes)
    %{nodes: start_supervised!({ConnectedNodes, self()})}
  end

  test "lists once, applies chunked watch events, and updates endpoint membership",
       context do
    initial = %{
      "kind" => "EndpointsList",
      "metadata" => %{"resourceVersion" => "100"},
      "items" => [
        endpoint("ep1", "counter-cluster", ["10.0.0.1", "10.0.0.2"]),
        endpoint("ep2", "other", ["10.0.0.4"])
      ]
    }

    modified = %{
      "type" => "MODIFIED",
      "object" => %{
        "metadata" => %{"uid" => "ep1", "resourceVersion" => "101"},
        "subsets" => [
          %{
            "addresses" =>
              Enum.map(["10.0.0.1", "10.0.0.3"], fn ip ->
                %{"ip" => ip, "targetRef" => %{"namespace" => "default"}}
              end)
          }
        ]
      }
    }

    deleted = %{
      "type" => "DELETED",
      "object" => %{"metadata" => %{"uid" => "ep2", "resourceVersion" => "102"}}
    }

    stream = Jason.encode!(modified) <> "\n" <> Jason.encode!(deleted) <> "\n"
    split = div(byte_size(stream), 2)

    chunks = [
      binary_part(stream, 0, split),
      binary_part(stream, split, byte_size(stream) - split)
    ]

    start_watch_strategy(context, [
      {200, Jason.encode!(initial)},
      {:stream, chunks},
      {:stream, []}
    ])

    assert_receive {:fake_k8s_request, list_path}, 5_000

    assert {"/api/v1/namespaces/default/endpoints", list_query} = query(list_path)
    assert list_query["labelSelector"] == "app=test_selector"
    refute Map.has_key?(list_query, "watch")
    refute Map.has_key?(list_query, "resourceVersion")

    assert_receive {:fake_k8s_request, watch_path}, 5_000
    assert {"/api/v1/namespaces/default/endpoints", watch_query} = query(watch_path)
    assert watch_query["watch"] == "true"
    assert watch_query["allowWatchBookmarks"] == "true"
    assert watch_query["labelSelector"] == "app=test_selector"
    assert watch_query["resourceVersion"] == "100"

    assert_received {:connect, :"myapp@10.0.0.1"}
    assert_received {:connect, :"myapp@10.0.0.2"}
    assert_received {:connect, :"myapp@10.0.0.4"}

    assert_receive {:disconnect, :"myapp@10.0.0.2"}, 5_000
    assert_receive {:connect, :"myapp@10.0.0.3"}, 5_000
    assert_receive {:disconnect, :"myapp@10.0.0.4"}, 5_000
    refute_receive {:disconnect, :"myapp@10.0.0.1"}, 100

    assert MapSet.new(ConnectedNodes.list_nodes(context.nodes)) ==
             MapSet.new([:"myapp@10.0.0.1", :"myapp@10.0.0.3"])
  end

  test "BOOKMARK updates the resourceVersion used for reconnecting", context do
    initial = %{
      "kind" => "EndpointsList",
      "metadata" => %{"resourceVersion" => "10"},
      "items" => [endpoint("ep1", "counter-cluster", ["10.0.0.1"])]
    }

    bookmark = %{
      "type" => "BOOKMARK",
      "object" => %{"metadata" => %{"resourceVersion" => "20"}}
    }

    start_watch_strategy(context, [
      {200, Jason.encode!(initial)},
      {:stream, [Jason.encode!(bookmark) <> "\n"]},
      {:stream, []}
    ])

    assert_receive {:fake_k8s_request, list_path}, 5_000
    assert {_, list_query} = query(list_path)
    refute Map.has_key?(list_query, "resourceVersion")

    assert_receive {:fake_k8s_request, watch_path1}, 5_000
    assert {_, %{"watch" => "true", "resourceVersion" => "10"}} = query(watch_path1)

    assert_receive {:fake_k8s_request, watch_path2}, 5_000
    assert {_, %{"watch" => "true", "resourceVersion" => "20"}} = query(watch_path2)
  end

  test "HTTP 410 Gone response triggers a fresh list before watching again", context do
    initial = %{
      "kind" => "EndpointsList",
      "metadata" => %{"resourceVersion" => "1"},
      "items" => [endpoint("ep1", "counter-cluster", ["10.0.0.1"])]
    }

    relisted = %{
      "kind" => "EndpointsList",
      "metadata" => %{"resourceVersion" => "5"},
      "items" => [endpoint("ep1", "counter-cluster", ["10.0.0.2"])]
    }

    gone = Jason.encode!(%{"kind" => "Status", "code" => 410, "message" => "too old"})

    start_watch_strategy(context, [
      {200, Jason.encode!(initial)},
      {:status, 410, gone},
      {200, Jason.encode!(relisted)},
      {:stream, []}
    ])

    assert_receive {:fake_k8s_request, list_path1}, 5_000
    assert {_, %{"labelSelector" => "app=test_selector"}} = query(list_path1)

    assert_receive {:fake_k8s_request, watch_path1}, 5_000
    assert {_, %{"watch" => "true", "resourceVersion" => "1"}} = query(watch_path1)

    assert_receive {:fake_k8s_request, list_path2}, 5_000
    assert {_, %{"labelSelector" => "app=test_selector"}} = query(list_path2)

    assert_receive {:fake_k8s_request, watch_path2}, 5_000
    assert {_, %{"watch" => "true", "resourceVersion" => "5"}} = query(watch_path2)

    assert_receive {:disconnect, :"myapp@10.0.0.1"}, 5_000
    assert_receive {:connect, :"myapp@10.0.0.2"}, 5_000
  end

  test "watch ERROR event 410 triggers relisting", context do
    initial = %{
      "kind" => "EndpointsList",
      "metadata" => %{"resourceVersion" => "1"},
      "items" => [endpoint("ep1", "counter-cluster", ["10.0.0.1"])]
    }

    relisted = %{
      "kind" => "EndpointsList",
      "metadata" => %{"resourceVersion" => "7"},
      "items" => [endpoint("ep1", "counter-cluster", ["10.0.0.1"])]
    }

    error_event = %{
      "type" => "ERROR",
      "object" => %{"kind" => "Status", "code" => 410, "message" => "expired"}
    }

    start_watch_strategy(context, [
      {200, Jason.encode!(initial)},
      {:stream, [Jason.encode!(error_event) <> "\n"]},
      {200, Jason.encode!(relisted)},
      {:stream, []}
    ])

    assert_receive {:fake_k8s_request, _list_path1}, 5_000
    assert_receive {:fake_k8s_request, watch_path1}, 5_000
    assert {_, %{"watch" => "true", "resourceVersion" => "1"}} = query(watch_path1)
    assert_receive {:fake_k8s_request, _list_path2}, 5_000
    assert_receive {:fake_k8s_request, watch_path2}, 5_000
    assert {_, %{"watch" => "true", "resourceVersion" => "7"}} = query(watch_path2)
  end

  test "watch mode works with pods lookup and skips deleting or terminal pods", context do
    initial = %{
      "kind" => "PodList",
      "metadata" => %{"resourceVersion" => "50"},
      "items" => [
        pod("pod-1", "default", "10.0.1.1", "pod-0"),
        put_in(
          pod("pod-deleting", "default", "10.0.1.9", "pod-9"),
          ["metadata", "deletionTimestamp"],
          "2026-01-01T00:00:00Z"
        ),
        put_in(
          pod("pod-succeeded", "default", "10.0.1.8", "pod-8"),
          ["status", "phase"],
          "Succeeded"
        )
      ]
    }

    added = %{
      "type" => "ADDED",
      "object" => pod("pod-2", "default", "10.0.1.2", "pod-1", "51")
    }

    deleted = %{
      "type" => "DELETED",
      "object" => %{
        "metadata" => %{"uid" => "pod-1", "namespace" => "default", "resourceVersion" => "52"}
      }
    }

    stream = Jason.encode!(added) <> "\n" <> Jason.encode!(deleted) <> "\n"

    start_watch_strategy(
      context,
      [
        {200, Jason.encode!(initial)},
        {:stream, [stream]},
        {:stream, []}
      ],
      kubernetes_ip_lookup_mode: :pods
    )

    assert_receive {:fake_k8s_request, list_path}, 5_000

    assert {"/api/v1/namespaces/default/pods", %{"labelSelector" => "app=test_selector"}} =
             query(list_path)

    assert_receive {:connect, :"myapp@10.0.1.1"}, 5_000
    refute_received {:connect, :"myapp@10.0.1.9"}
    refute_received {:connect, :"myapp@10.0.1.8"}

    assert_receive {:connect, :"myapp@10.0.1.2"}, 5_000
    assert_receive {:disconnect, :"myapp@10.0.1.1"}, 5_000

    assert ConnectedNodes.list_nodes(context.nodes) == [:"myapp@10.0.1.2"]
  end

  test "retries a failed node connection locally without another API list request", context do
    initial = %{
      "kind" => "EndpointsList",
      "metadata" => %{"resourceVersion" => "1"},
      "items" => [endpoint("ep1", "counter-cluster", ["10.0.0.1"])]
    }

    ConnectedNodes.set_result(context.nodes, :connect, false)

    start_watch_strategy(context, [
      {200, Jason.encode!(initial)},
      {:stream, []},
      {:stream, []}
    ])

    assert_receive {:fake_k8s_request, list_path}, 5_000
    assert_receive {:fake_k8s_request, _watch_path}, 5_000
    assert_receive {:connect, :"myapp@10.0.0.1"}, 5_000
    assert ConnectedNodes.list_nodes(context.nodes) == []

    ConnectedNodes.set_result(context.nodes, :connect, true)

    assert_receive {:connect, :"myapp@10.0.0.1"}, 2_000
    assert ConnectedNodes.list_nodes(context.nodes) == [:"myapp@10.0.0.1"]
    refute_received {:fake_k8s_request, ^list_path}
  end

  test "EndpointSlice lookup falls back to polling when watch is enabled", context do
    slice = %{
      "metadata" => %{"namespace" => "default", "resourceVersion" => "1"},
      "addressType" => "IPv4",
      "endpoints" => [
        %{"addresses" => ["10.0.0.9"], "conditions" => %{"ready" => true}}
      ]
    }

    start_watch_strategy(
      context,
      [{200, Jason.encode!(%{"items" => [slice]})}],
      kubernetes_ip_lookup_mode: :endpoint_slices
    )

    assert_receive {:fake_k8s_request, path}, 5_000

    assert {"/apis/discovery.k8s.io/v1/namespaces/default/endpointslices", query_params} =
             query(path)

    assert query_params["labelSelector"] == "app=test_selector"
    assert_receive {:connect, :"myapp@10.0.0.9"}, 5_000
  end

  defp start_watch_strategy(context, responses, config \\ []) do
    server = Cluster.FakeKubernetesServer.start(context.valid, responses)
    on_exit(fn -> Cluster.FakeKubernetesServer.stop(server) end)

    state = %State{
      topology: :kubernetes_watch,
      meta: MapSet.new(),
      config:
        Keyword.merge(
          [
            kubernetes_master: "localhost:#{server.port}",
            kubernetes_service_account_path: context.directory,
            kubernetes_namespace: "default",
            kubernetes_node_basename: "myapp",
            kubernetes_selector: "app=test_selector",
            kubernetes_watch: true,
            polling_interval: 60_000
          ],
          config
        ),
      connect: {ConnectedNodes, :connect, [context.nodes]},
      disconnect: {ConnectedNodes, :disconnect, [context.nodes]},
      list_nodes: {ConnectedNodes, :list_nodes, [context.nodes]}
    }

    start_supervised!({Kubernetes, [state]})
  end

  defp endpoint(uid, name, ips) do
    %{
      "metadata" => %{"uid" => uid, "namespace" => "default", "name" => name},
      "subsets" => [
        %{
          "addresses" =>
            Enum.map(ips, fn ip ->
              %{"ip" => ip, "targetRef" => %{"namespace" => "default"}}
            end)
        }
      ]
    }
  end

  defp pod(uid, namespace, ip, hostname, resource_version \\ nil) do
    metadata = %{
      "uid" => uid,
      "namespace" => namespace,
      "name" => hostname
    }

    metadata =
      if resource_version do
        Map.put(metadata, "resourceVersion", resource_version)
      else
        metadata
      end

    %{
      "metadata" => metadata,
      "status" => %{"podIP" => ip, "phase" => "Running"},
      "spec" => %{"hostname" => hostname}
    }
  end

  defp query(path) do
    %URI{path: uri_path, query: query} = URI.parse(path)
    {uri_path, URI.decode_query(query || "")}
  end
end
