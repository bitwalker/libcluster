defmodule Cluster.Strategy.Kubernetes do
  @default_polling_interval 5_000
  @default_watch_backoff 500
  @max_watch_backoff 30_000
  @stable_watch_connection 5_000
  @kubernetes_master "kubernetes.default.svc"
  @service_account_path "/var/run/secrets/kubernetes.io/serviceaccount"

  @moduledoc """
  This clustering strategy works by fetching endpoints, pods, or EndpointSlices, filtered by
  given Kubernetes namespace and label.

  > This strategy requires a service account with the ability to list endpoints or pods. If you want
  > to avoid that, you could use one of the DNS-based strategies instead.
  > When `:kubernetes_watch` is enabled, the service account also needs the `watch` verb on
  > endpoints or pods.
  >
  > See `Cluster.Strategy.Kubernetes.DNS` and `Cluster.Strategy.Kubernetes.DNSSRV`.
  > EndpointSlice lookup needs `list` permission for `discovery.k8s.io/endpointslices` instead.

  It assumes that all Erlang nodes are using longnames - `<basename>@<ip_or_domain>`:

  + all nodes are using the same `<basename>`
  + all nodes are using unique `<ip_or_domain>`

  In `<basename>@<ip_or_domain>`:

  + `<basename>` would be the value configured by `:kubernetes_node_basename` option.
  + `<ip_or_domain>` would be the value which is controlled by following options:
     - `:kubernetes_namespace`
     - `:kubernetes_selector`
     - `:kubernetes_service_name`
     - `:kubernetes_ip_lookup_mode`
     - `:kubernetes_use_cached_resources`
     - `:kubernetes_watch`
     - `:mode`

  ## Getting `<basename>`

  As said above, the basename is configured by `:kubernetes_node_basename` option.

  The basename of each peer's running node must match `:kubernetes_node_basename`. The Mix release name is
  only the default basename in the examples below; an explicit `RELEASE_NODE` can override it.
  See [Kubernetes node naming](readme.html#kubernetes-node-naming) for runtime release configuration
  and troubleshooting long names, peer identities and connectivity.

  ## Getting `<ip_or_domain>`

  ### `:kubernetes_namespace` and `:kubernetes_selector` option

  These options select a namespace and a label selector on the resource being queried.
  Labels on Pods or legacy Endpoints are not automatically usable as EndpointSlice selectors.

  ### `:kubernetes_ip_lookup_mode` option

  These option configures where to lookup the required IP.

  Available values:

  + `:endpoints` (default)
  + `:pods`
  + `:endpoint_slices`

  #### :endpoints

  When setting this value, this strategy will lookup IP from endpoints.

  In order for your endpoints to be found they should be returned when you run:

      kubectl get endpoints -l app=myapp

  Then, this strategy will fetch the addresses of all endpoints with that label and attempt to
  connect.

  #### :pods

  When setting this value, this strategy will lookup IP from pods directly.

  In order for your pods to be found they should be returned when you run:

      kubectl get pods -l app=myapp

  This strategy attempts to connect pods with that label and a nonempty pod IP, excluding pods
  with a non-null `metadata.deletionTimestamp` or a terminal phase (`Succeeded` or `Failed`).
  Other pods remain discoverable even when they are not Ready, so applications can make
  readiness depend on cluster formation without blocking discovery.

  #### :endpoint_slices

  This opt-in mode uses `discovery.k8s.io/v1`, available since Kubernetes 1.21. It lists all
  matching EndpointSlices and combines their IPv4 and IPv6 addresses, removing duplicates.
  FQDN address types are not supported. An endpoint is eligible unless `ready` is explicitly
  `false` or `terminating` is explicitly `true`; missing conditions use the API defaults.
  `serving` does not override these rules. Services that publish not-ready addresses can still
  support discovery before application readiness, but terminating endpoints are excluded.

  Select slices explicitly by their labels, typically the Service association:

      kubernetes_ip_lookup_mode: :endpoint_slices,
      kubernetes_namespace: "default",
      kubernetes_selector: "kubernetes.io/service-name=myapp",
      kubernetes_node_basename: "myapp"

  `:kubernetes_service_name` retains its hostname-formatting role; it does not add a discovery
  filter. When migrating, replace an old selector such as `app=myapp` if that label is not
  present on the slices. Verify selection with:

      kubectl get endpointslices -n default -l kubernetes.io/service-name=myapp

  Grant the service account namespace-scoped `list` permission using the
  [example Role](https://github.com/bitwalker/libcluster/blob/main/priv/endpointslice-viewer.yaml)
  and bind it with a RoleBinding. No legacy Endpoints, Pod,
  `get`, or `watch` permission is needed for this mode. The existing lookup modes and default
  remain available; a permission error never triggers a fallback to another resource.

  Lists request pages of up to 500 slices. All pages must succeed before membership changes;
  HTTP errors (including authorization or expired continuation), transport failures and invalid
  responses retain the previous membership until a fresh list on the next poll. A successful
  empty list removes previous members. This mode polls; it does not watch the API.

  ### `kubernetes_use_cached_resources` option

  This option requests `resourceVersion=0`, allowing a cached response that may be stale.
  Kubernetes resource versions are opaque identifiers, not counters. EndpointSlice continuation
  requests omit resourceVersion to follow the server's snapshot token. Older API servers may
  ignore page limits when the initial request uses resourceVersion=0.

  ### `:mode` option

  These option configures how to build the longname.

  Available values:

  + `:ip` (default)
  + `:dns`
  + `:hostname`

  #### :ip

  In this mode, the IP address is used directly. The longname will be something like:

      myapp@<ip>

  Getting this mode to work requires:

  1. exposing pod IP from Kubernetes to the Erlang node.
  2. setting the name of Erlang node according to the exposed information

  First, expose required information from Kubernetes as environment variables of Erlang node:

      # deployment.yaml
      env:
      - name: POD_IP
        valueFrom:
          fieldRef:
            fieldPath: status.podIP

  Then, set the name of Erlang node by using the exposed environment variables. If you use mix releases, you
  can configure the required options in `rel/env.sh.eex`:

      # rel/env.sh.eex
      export RELEASE_DISTRIBUTION=name
      export RELEASE_NODE="<%= @release.name %>@${POD_IP}"

  > `export RELEASE_DISTRIBUTION=name` will append a `-name` option to the `start` command directly
  > and requires no further changes to the `vm.args`.

  #### :hostname

  In this mode, the hostname is used directly. The longname will be something like:

      myapp@<hostname>.<service_name>.<namespace>.svc.<cluster_domain>

  Getting `:hostname` mode to work requires:

  1. deploying pods as a StatefulSet (otherwise, hostname is not set for pods)
  2. setting `:kubernetes_service_name` to the name of the Kubernetes service that is being lookup
  3. setting the name of Erlang node according to hostname of pods

  Then, set the name of Erlang node by using the hostname of pod. If you use mix releases, you can
  configure the required options in `rel/env.sh.eex`:

      # rel/env.sh.eex
      export RELEASE_DISTRIBUTION=name
      export RELEASE_NODE="<%= @release.name %>@$(hostname -f)"

  > `hostname -f` returns the whole FQDN, which is something like:
  > `$(hostname).${SERVICE_NAME}.${NAMESPACE}.svc.${CLUSTER_DOMAIN}"`.

  #### :dns

  In this mode, an IP-based pod A record is used. The longname will be something like:

      myapp@<pod_a_record>.<namespace>.pod.<cluster_domain>

  Getting `:dns` mode to work requires:

  1. exposing pod IP from Kubernetes to the Erlang node
  2. setting the name of Erlang node according to the exposed information

  First, expose required information from Kubernetes as environment variables of Erlang node:

      # deployment.yaml
      env:
      - name: NAMESPACE
        valueFrom:
          fieldRef:
            fieldPath: metadata.namespace
      - name: POD_IP
        valueFrom:
          fieldRef:
            fieldPath: status.podIP

  Then, set the name of Erlang node by using the exposed environment variables. If you use mix
  releases, you can configure the required options in `rel/env.sh.eex`:

      # rel/env.sh.eex
      export POD_A_RECORD=$(echo $POD_IP | sed 's/\./-/g')
      export CLUSTER_DOMAIN=cluster.local  # modify this value according to your actual situation
      export RELEASE_DISTRIBUTION=name
      export RELEASE_NODE="<%= @release.name %>@${POD_A_RECORD}.${NAMESPACE}.pod.${CLUSTER_DOMAIN}"

  IP-derived Pod DNS names require support from your cluster DNS configuration. CoreDNS needs
  `pods insecure` or `pods verified`; Pod records are disabled by default. IPv6 formatting
  replaces colons with hyphens, preserving compression (`2001:db8::1` becomes `2001-db8--1`).
  Older CoreDNS verified implementations recognize only a Pod's primary IP, so secondary
  dual-stack addresses may not resolve. Check your DNS implementation before using this mode.

  ### Which mode is the best one?

  There is no best, only the best for you:

  + If you're not using a StatefulSet, use `:ip` or `:dns`.
  + If you're using a StatefulSet, use `:hostname`.

  And, there is one thing that can be taken into consideration. When using `:ip` or `:dns`, you
  can establish a remote shell (as well as run observer) by using `kubectl port-forward` in combination
  with some entries in `/etc/hosts`.

  ## Polling Interval

  The default interval to sync topologies is `#{@default_polling_interval}`
  (#{div(@default_polling_interval, 1000)} seconds). You can configure it with `:polling_interval` option.

  ## Watch Mode

  By default this strategy polls the Kubernetes API. When `:kubernetes_watch` is set to `true` for
  `:endpoints` or `:pods` lookup, the strategy performs an initial list request and then keeps a
  long-lived Kubernetes `watch` stream open. Membership changes are applied as soon as the API
  server streams the corresponding event instead of on the next poll.

  Watch mode resumes from the last seen `resourceVersion`, requests bookmarks to keep that version
  fresh, and automatically relists if the API server reports that the version has expired (HTTP
  410). Interrupted streams reconnect with exponential backoff, reloading the service-account
  token and TLS trust configuration for each new connection. If a node connection attempt fails,
  watch mode retries it locally from the cached watch state without issuing another API request.

  `:endpoint_slices` discovery currently polls and does not support watch mode; configuring
  `kubernetes_watch: true` with `:endpoint_slices` logs a warning and falls back to polling.

      config :libcluster,
        topologies: [
          erlang_nodes_in_k8s: [
            strategy: #{__MODULE__},
            config: [
              mode: :ip,
              kubernetes_node_basename: "myapp",
              kubernetes_selector: "app=myapp",
              kubernetes_namespace: "my_namespace",
              kubernetes_watch: true
            ]
          ]
        ]

  ## Membership during shutdown

  With polling (the default), changes to discovered membership take effect on the next successful
  poll that observes them. In watch mode, changes are applied when the corresponding watch event
  arrives. API/controller updates and cached responses can add delay in both modes; failed
  disconnections are retried.

  In `:endpoints` mode, discovery uses the API's ready `addresses` and ignores
  `notReadyAddresses`. Removal therefore depends on the controller or operator updating the
  Endpoints resource. In `:pods` mode, a deletion timestamp or terminal phase removes a pod;
  changing readiness alone does not remove it.
  EndpointSlice discovery additionally excludes explicit terminating conditions, even when a
  Service's `publishNotReadyAddresses` setting makes the endpoint appear ready.

  Removing an endpoint does not prevent incoming distribution connections. A departing node
  can reconnect through its own still-running discovery strategies: it may continue to discover
  surviving nodes even after those nodes stop discovering it. After a successful disconnect,
  later polls do not continuously evict a peer that reconnects. This can happen with just
  two nodes, without transitive connections. Topologies may intentionally discover other service
  roles, so absence of the local node from one topology is not a signal to shut it down.

  Coordinate a planned departure in the application:

  1. Stop **all** local discovery strategies through their supervising parent, so they cannot
     reconnect the departing node or restart during draining. With the supervision tree in the
     README, stop the cluster supervisor through its parent:

         :ok = Supervisor.terminate_child(MyApp.Supervisor, Cluster.Supervisor)

     Use your actual parent and child ID, which may differ from the supervisor's registered
     name. Repeat for any other discovery supervisors. Calling `GenServer.stop/1` on a permanent
     strategy worker allows its supervisor to restart it; stopping one topology leaves others
     able to reconnect. Terminating discovery does not itself close existing connections.
  2. Stop accepting new work and withdraw application readiness. Verify that the resource used
     by the surviving nodes no longer advertises the departing peer. Services with
     `publishNotReadyAddresses: true` can continue advertising it despite readiness withdrawal;
     legacy Endpoints has no termination condition to filter. EndpointSlice mode excludes
     endpoints explicitly marked `terminating`, including when their `ready` condition is true.
  3. Allow surviving nodes to observe that change and complete a successful poll and
     disconnection. Check the actual API response and their connected-node state rather than
     assuming a fixed sleep is sufficient. API/controller lag, caching and request failures
     can delay convergence. Drain application work with a deadline before stopping the BEAM;
     cluster membership does not migrate in-flight work or update an application's routing cache.

  Run this coordination while the application can still process it, for example from an
  application-owned shutdown hook. Kubernetes starts endpoint updates concurrently with pod
  shutdown, so a `preStop` hook cannot guarantee it runs before membership withdrawal. Include
  hook execution, observation and work draining in `terminationGracePeriodSeconds`; see the
  [Kubernetes termination flow](https://kubernetes.io/docs/concepts/workloads/pods/pod-lifecycle/#pod-termination-flow).
  This sequence prevents local discovery retries; application-initiated or transitive distribution
  connections can still reconnect a peer. Strict admission control requires a separate policy.

  ## Getting cluster information

  > In general, you don't need to read this, the default values will work.

  This strategy fetchs information of endpoints or pods by accessing the REST API provided by
  Kubernetes.

  The base URL of the REST API has two parts:

      <master_name>.<cluster_domain>

  `<master_name>` is configured by following options:

  + `:kubernetes_master` - the default value is `#{@kubernetes_master}`

  `<cluster_domain>` is configured by following options and environment variables:

  + `:kubernetes_cluster_name` - the default value is `cluster`, and the final cluster domain will be `<cluster_name>.local`
  + `CLUSTER_DOMAIN` - when this environment variable is provided, `:kubernetes_cluster_name` will be ignored

  > `<master_name>` and `<cluster_domain>` also affect each other, checkout the source code for more
  > details.

  Besides the base URL of the REST API, a service account must be provided. The service account is
  configured by following options:

  + `:kubernetes_service_account_path` - the default value is `#{@service_account_path}`

  By default, the service account directory must contain a readable `ca.crt` that trusts the
  Kubernetes API server. TLS peer and hostname verification are always enabled. If the CA file
  is missing or invalid, discovery fails without sending the bearer token, retains the last
  known membership, and retries on the next poll. Restore the mounted CA file to resume discovery.

  ### Explicitly trusted self-signed servers

  For an API server that presents a self-signed server certificate, configure a separate PEM file:

      kubernetes_trusted_peer_cert_file: "/var/run/secrets/kubernetes-api/peers.pem"

  This optional setting selects trust in the complete server certificates listed in that file.
  When set, the service-account `ca.crt` is not used and there is no fallback to CA trust. When
  unset or `nil`, the default CA verification above applies. A self-signed CA that issues a
  separate server certificate belongs in `ca.crt`; it does not need this setting.

  The peer file must contain one or more PEM `CERTIFICATE` entries, with no private keys or
  invalid certificate entries. Only a listed self-signed certificate can authenticate the server;
  another certificate with the same public key is not sufficient. Its signature, validity dates,
  hostname or IP address, and critical extensions are checked. Extended key usage, when present,
  must permit `serverAuth`; key usage, when present, must permit `digitalSignature`. Certificates
  restricted to static RSA key encipherment are not supported in this mode. Configure the API
  hostname/IP that the certificate identifies; the port is not part of that identity.

  Obtain peer certificates through a trusted channel and mount the file read-only. The file is
  reloaded on each poll. For rotation, atomically replace it with a bundle containing both the
  old and new certificates, rotate the server, then remove the old certificate. A listed expired
  certificate does not prevent another listed valid certificate from working. EndpointSlice
  pagination uses the trust bundle loaded at the start of that poll.

  Missing, empty, unreadable or invalid peer files fail discovery before credentials are sent,
  preserve membership, and recover when the file is repaired. Peer mode opens a fresh TLS
  connection for every request and disables session resumption, so later polls cannot reuse
  removed trust. Redirects are not followed in this mode; configure the API's final address.

  ## An example configuration

      config :libcluster,
        topologies: [
          erlang_nodes_in_k8s: [
            strategy: #{__MODULE__},
            config: [
              mode: :ip,
              kubernetes_node_basename: "myapp",
              kubernetes_selector: "app=myapp",
              kubernetes_namespace: "my_namespace",
              polling_interval: 10_000
            ]
          ]
        ]

  """
  use GenServer
  use Cluster.Strategy
  import Cluster.Logger

  alias Cluster.Strategy.State
  alias Cluster.Strategy.Kubernetes.EndpointSlice
  alias Cluster.Strategy.Kubernetes.TLS

  defmodule Watch do
    @moduledoc false

    defstruct settings: nil,
              request_id: nil,
              buffer: "",
              resource_version: nil,
              resources: %{},
              failures: 0,
              started_at: nil,
              retry_token: nil,
              retry_timer: nil,
              retry_action: nil,
              reconcile_token: nil,
              reconcile_timer: nil,
              reconcile_failures: 0
  end

  alias Cluster.Strategy.Kubernetes.Watch

  def start_link(args), do: GenServer.start_link(__MODULE__, args)

  @impl true
  def init([%State{meta: nil} = state]) do
    init([%State{state | :meta => MapSet.new()}])
  end

  def init([%State{} = state]) do
    cond do
      not Keyword.get(state.config, :kubernetes_watch, false) ->
        {:ok, load(state)}

      Keyword.get(state.config, :kubernetes_ip_lookup_mode, :endpoints) == :endpoint_slices ->
        warn(
          state.topology,
          "kubernetes watch is not supported with :kubernetes_ip_lookup_mode :endpoint_slices; falling back to polling"
        )

        {:ok, load(state)}

      true ->
        init_watch(state)
    end
  end

  @impl true
  def handle_info(:timeout, state) do
    handle_info(:load, state)
  end

  def handle_info(:load, %State{} = state) do
    {:noreply, load(state)}
  end

  def handle_info({:watch_retry, token}, %{watch: %{retry_token: token}} = ws) do
    action = ws.watch.retry_action
    watch = %Watch{ws.watch | retry_token: nil, retry_timer: nil, retry_action: nil}
    ws = %{ws | watch: watch}

    ws =
      case action do
        :resync -> resync_watch(ws)
        :reconnect -> start_watch_request(ws)
        _ -> ws
      end

    {:noreply, ws}
  end

  def handle_info({:watch_reconcile, token}, %{watch: %{reconcile_token: token}} = ws) do
    watch = %Watch{ws.watch | reconcile_token: nil, reconcile_timer: nil}
    ws = %{ws | watch: watch}
    state = sync_nodes(ws.state, nodes_from_resources(ws.watch.resources))
    ws = %{ws | state: state}
    {:noreply, maybe_schedule_reconcile(ws)}
  end

  def handle_info(
        {:http, {request_id, :stream_start, _headers}},
        %{watch: %{request_id: current}} = ws
      )
      when request_id == current do
    watch = %Watch{ws.watch | started_at: now_ms()}
    debug(ws.watch.settings.topology, "kubernetes watch stream started")
    {:noreply, %{ws | watch: watch}}
  end

  def handle_info(
        {:http, {request_id, :stream, data}},
        %{watch: %{request_id: current}} = ws
      )
      when request_id == current do
    {:noreply, handle_watch_chunk(to_binary(data), ws)}
  end

  def handle_info(
        {:http, {request_id, :stream_end, _headers}},
        %{watch: %{request_id: current}} = ws
      )
      when request_id == current do
    {:noreply, handle_watch_stream_end(request_id, ws)}
  end

  def handle_info({:http, {request_id, payload}}, %{watch: %{request_id: current}} = ws)
      when request_id == current do
    {:noreply, handle_watch_http_failure(payload, ws)}
  end

  def handle_info({:http, _message}, ws) do
    {:noreply, ws}
  end

  def handle_info(_, state) do
    {:noreply, state}
  end

  @impl true
  def terminate(_reason, %{watch: watch} = ws) do
    stop_watch_request(ws)

    if watch.retry_timer do
      Process.cancel_timer(watch.retry_timer)
    end

    if watch.reconcile_timer do
      Process.cancel_timer(watch.reconcile_timer)
    end

    :ok
  end

  def terminate(_reason, _state), do: :ok

  defp load(%State{} = state) do
    new_state = sync_nodes(state, get_nodes(state))
    Process.send_after(self(), :load, polling_interval(new_state))
    new_state
  end

  defp sync_nodes(%State{topology: topology} = state, nodelist) do
    new_nodelist = MapSet.new(nodelist)
    removed = MapSet.difference(state.meta, new_nodelist)

    new_nodelist =
      case Cluster.Strategy.disconnect_nodes(
             topology,
             state.disconnect,
             state.list_nodes,
             MapSet.to_list(removed)
           ) do
        :ok ->
          new_nodelist

        {:error, bad_nodes} ->
          # Add back the nodes which should have been removed, but which couldn't be for some reason
          Enum.reduce(bad_nodes, new_nodelist, fn {n, _}, acc ->
            MapSet.put(acc, n)
          end)
      end

    new_nodelist =
      case Cluster.Strategy.connect_nodes(
             topology,
             state.connect,
             state.list_nodes,
             MapSet.to_list(new_nodelist)
           ) do
        :ok ->
          new_nodelist

        {:error, bad_nodes} ->
          # Remove the nodes which should have been added, but couldn't be for some reason
          Enum.reduce(bad_nodes, new_nodelist, fn {n, _}, acc ->
            MapSet.delete(acc, n)
          end)
      end

    %State{state | meta: new_nodelist}
  end

  defp polling_interval(%State{config: config}) do
    Keyword.get(config, :polling_interval, @default_polling_interval)
  end

  @spec get_token(String.t()) :: String.t()
  defp get_token(service_account_path) do
    path = Path.join(service_account_path, "token")

    case File.exists?(path) do
      true -> path |> File.read!() |> String.trim()
      false -> ""
    end
  end

  @spec get_namespace(String.t(), String.t()) :: String.t()
  if Mix.env() == :test do
    defp get_namespace(_service_account_path, nil), do: "__libcluster_test"
  else
    defp get_namespace(service_account_path, nil) do
      path = Path.join(service_account_path, "namespace")

      if File.exists?(path) do
        path |> File.read!() |> String.trim()
      else
        ""
      end
    end
  end

  defp get_namespace(_, namespace), do: namespace

  @spec get_nodes(State.t()) :: [atom()]
  defp get_nodes(%State{topology: topology, config: config, meta: meta} = state) do
    service_account_path =
      Keyword.get(config, :kubernetes_service_account_path, @service_account_path)

    master = get_master_url(config)
    url = "https://#{master}"
    peer_file = Keyword.get(config, :kubernetes_trusted_peer_cert_file)

    case TLS.options(service_account_path, peer_file, url) do
      {:ok, http_options, request_options} ->
        get_nodes(state, service_account_path, url, http_options, request_options)

      {:error, reason} ->
        error(topology, "cannot configure kubernetes TLS trust: #{inspect(reason)}")
        meta
    end
  end

  defp get_nodes(
         %State{topology: topology, config: config, meta: meta},
         service_account_path,
         base_url,
         http_options,
         request_options
       ) do
    token = get_token(service_account_path)
    namespace = get_namespace(service_account_path, Keyword.get(config, :kubernetes_namespace))
    app_name = Keyword.fetch!(config, :kubernetes_node_basename)
    selector = Keyword.fetch!(config, :kubernetes_selector)
    ip_lookup_mode = Keyword.get(config, :kubernetes_ip_lookup_mode, :endpoints)
    use_cache = Keyword.get(config, :kubernetes_use_cached_resources, false)
    resource_version = if use_cache, do: 0, else: nil

    cond do
      app_name != nil and selector != nil ->
        query_params =
          []
          |> apply_param(:labelSelector, selector)
          |> apply_param(:resourceVersion, resource_version)

        path =
          case ip_lookup_mode do
            :endpoints ->
              "api/v1/namespaces/#{namespace}/endpoints"

            :pods ->
              "api/v1/namespaces/#{namespace}/pods"

            :endpoint_slices ->
              "apis/discovery.k8s.io/v1/namespaces/#{namespace}/endpointslices"
          end

        headers = [{~c"authorization", ~c"Bearer #{token}"}]
        url = "#{base_url}/#{path}"

        if ip_lookup_mode == :endpoint_slices do
          case EndpointSlice.list(
                 url,
                 headers,
                 http_options,
                 request_options,
                 query_params,
                 namespace
               ) do
            {:ok, nodes} ->
              format_nodes(nodes, config)

            {:error, reason} ->
              error(topology, "cannot list kubernetes EndpointSlices: #{inspect(reason)}")
              meta
          end
        else
          query = URI.encode_query(query_params, :rfc3986)

          case :httpc.request(:get, {~c"#{url}?#{query}", headers}, http_options, request_options) do
            {:ok, {{_version, 200, _status}, _headers, body}} ->
              parse_response(ip_lookup_mode, Jason.decode!(body), namespace)
              |> format_nodes(config)

            {:ok, {{_version, 403, _status}, _headers, body}} ->
              %{"message" => msg} = Jason.decode!(body)
              warn(topology, "cannot query kubernetes (unauthorized): #{msg}")
              []

            {:ok, {{_version, code, status}, _headers, body}} ->
              warn(topology, "cannot query kubernetes (#{code} #{status}): #{inspect(body)}")
              meta

            {:error, reason} ->
              error(topology, "request to kubernetes failed!: #{inspect(reason)}")
              meta
          end
        end

      app_name == nil ->
        warn(
          topology,
          "kubernetes strategy is selected, but :kubernetes_node_basename is not configured!"
        )

        []

      selector == nil ->
        warn(
          topology,
          "kubernetes strategy is selected, but :kubernetes_selector is not configured!"
        )

        []

      :else ->
        warn(topology, "kubernetes strategy is selected, but is not configured!")
        []
    end
  end

  defp apply_param(params, key, value) when value != nil do
    [{key, value} | params]
  end

  defp apply_param(params, _key, _value), do: params

  defp get_master_url(config) do
    cluster_name = Keyword.get(config, :kubernetes_cluster_name, "cluster")
    master_name = Keyword.get(config, :kubernetes_master, @kubernetes_master)
    cluster_domain = System.get_env("CLUSTER_DOMAIN", "#{cluster_name}.local")

    cond do
      String.ends_with?(master_name, cluster_domain) ->
        master_name

      String.ends_with?(master_name, ".") ->
        # The dot at the end is used to determine that the name is "final"
        master_name

      :else ->
        master_name <> "." <> cluster_domain
    end
  end

  defp init_watch(%State{} = state) do
    case build_watch_settings(state) do
      {:ok, settings} ->
        ws = %{state: state, watch: %Watch{settings: settings}}
        ws = resync_watch(ws)
        {:ok, ws}

      {:error, :not_configured} ->
        {:ok, %{state: state, watch: %Watch{}}}
    end
  end

  defp build_watch_settings(%State{topology: topology, config: config}) do
    service_account_path =
      Keyword.get(config, :kubernetes_service_account_path, @service_account_path)

    app_name = Keyword.get(config, :kubernetes_node_basename)
    selector = Keyword.get(config, :kubernetes_selector)

    cond do
      app_name == nil ->
        warn(
          topology,
          "kubernetes strategy is selected, but :kubernetes_node_basename is not configured!"
        )

        {:error, :not_configured}

      selector == nil ->
        warn(
          topology,
          "kubernetes strategy is selected, but :kubernetes_selector is not configured!"
        )

        {:error, :not_configured}

      true ->
        {:ok,
         %{
           topology: topology,
           config: config,
           service_account_path: service_account_path,
           namespace:
             get_namespace(service_account_path, Keyword.get(config, :kubernetes_namespace)),
           selector: selector,
           ip_lookup_mode: Keyword.get(config, :kubernetes_ip_lookup_mode, :endpoints),
           use_cache: Keyword.get(config, :kubernetes_use_cached_resources, false),
           master: get_master_url(config)
         }}
    end
  end

  defp resync_watch(%{state: state, watch: watch} = ws) do
    case list_watch_resources(watch) do
      {:ok, result} ->
        state = sync_nodes(state, result.nodes)

        watch = %Watch{
          watch
          | resource_version: result.resource_version,
            resources: result.resources,
            buffer: "",
            failures: 0,
            started_at: nil
        }

        ws = %{ws | state: state, watch: watch}
        ws = maybe_schedule_reconcile(ws)
        start_watch_request(ws)

      {:error, _reason} ->
        failures = watch.failures + 1
        ws = %{ws | watch: %Watch{watch | failures: failures}}
        schedule_watch_retry(ws, watch_backoff(failures), :resync)
    end
  end

  defp start_watch_request(%{watch: watch} = ws) do
    settings = watch.settings
    token = get_token(settings.service_account_path)

    query_params =
      []
      |> apply_param(:watch, true)
      |> apply_param(:allowWatchBookmarks, true)
      |> apply_param(:labelSelector, settings.selector)
      |> apply_param(:resourceVersion, watch.resource_version)
      |> URI.encode_query(:rfc3986)

    path = resource_path(settings.ip_lookup_mode, settings.namespace)
    url = "https://#{settings.master}/#{path}?#{query_params}"
    headers = [{~c"authorization", ~c"Bearer #{token}"}]

    case watch_tls_options(settings, :infinity) do
      {:ok, http_options, request_options} ->
        request_options = Keyword.merge(request_options, stream: :self, sync: false)

        case :httpc.request(
               :get,
               {String.to_charlist(url), headers},
               http_options,
               request_options
             ) do
          {:ok, request_id} ->
            debug(
              settings.topology,
              "starting kubernetes watch (resourceVersion=#{inspect(watch.resource_version)})"
            )

            watch = %Watch{watch | request_id: request_id, buffer: "", started_at: nil}
            %{ws | watch: watch}

          {:error, reason} ->
            error(settings.topology, "failed to start kubernetes watch: #{inspect(reason)}")
            schedule_watch_reconnect(ws, "failed to start kubernetes watch: #{inspect(reason)}")
        end

      {:error, reason} ->
        error(settings.topology, "cannot configure kubernetes TLS trust: #{inspect(reason)}")
        schedule_watch_reconnect(ws, "cannot configure kubernetes TLS trust: #{inspect(reason)}")
    end
  end

  defp schedule_watch_reconnect(%{watch: watch} = ws, _message) do
    failures = watch.failures + 1
    watch = %Watch{watch | request_id: nil, buffer: "", started_at: nil, failures: failures}
    ws = %{ws | watch: watch}
    schedule_watch_retry(ws, watch_backoff(failures), :reconnect)
  end

  defp watch_tls_options(settings, timeout) do
    peer_file = Keyword.get(settings.config, :kubernetes_trusted_peer_cert_file)
    url = "https://#{settings.master}"

    case TLS.options(settings.service_account_path, peer_file, url) do
      {:ok, http_options, request_options} ->
        http_options =
          if timeout == :infinity do
            http_options
            |> Keyword.put(:timeout, :infinity)
            |> Keyword.put_new(:connect_timeout, 5_000)
          else
            http_options
          end

        {:ok, http_options, request_options}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp maybe_schedule_reconcile(%{state: state, watch: watch} = ws) do
    desired = nodes_from_resources(watch.resources)

    if desired == state.meta do
      if watch.reconcile_timer do
        Process.cancel_timer(watch.reconcile_timer)
      end

      watch = %Watch{
        watch
        | reconcile_token: nil,
          reconcile_timer: nil,
          reconcile_failures: 0
      }

      %{ws | watch: watch}
    else
      failures = min(watch.reconcile_failures + 1, 10)
      delay = watch_backoff(failures)
      token = make_ref()
      timer = Process.send_after(self(), {:watch_reconcile, token}, delay)

      watch = %Watch{
        watch
        | reconcile_token: token,
          reconcile_timer: timer,
          reconcile_failures: failures
      }

      %{ws | watch: watch}
    end
  end

  defp schedule_watch_retry(%{watch: watch} = ws, delay, action) do
    if watch.retry_timer do
      Process.cancel_timer(watch.retry_timer)
    end

    token = make_ref()
    timer = Process.send_after(self(), {:watch_retry, token}, delay)
    watch = %Watch{watch | retry_token: token, retry_timer: timer, retry_action: action}
    %{ws | watch: watch}
  end

  defp stop_watch_request(%{watch: %Watch{request_id: nil} = watch} = ws) do
    %{ws | watch: %Watch{watch | buffer: "", started_at: nil}}
  end

  defp stop_watch_request(%{watch: %Watch{request_id: request_id} = watch} = ws) do
    _ = :httpc.cancel_request(request_id)
    %{ws | watch: %Watch{watch | request_id: nil, buffer: "", started_at: nil}}
  end

  defp handle_watch_chunk(data, ws) do
    buffer = ws.watch.buffer <> data
    ws = %{ws | watch: %Watch{ws.watch | buffer: buffer}}
    process_watch_buffer(ws)
  end

  defp handle_watch_stream_end(request_id, ws) do
    ws = flush_watch_buffer(ws)

    if ws.watch.request_id == request_id do
      watch = ws.watch
      now = now_ms()

      stable =
        is_integer(watch.started_at) and
          now - watch.started_at >= @stable_watch_connection

      failures = if stable, do: 0, else: watch.failures + 1
      watch = %Watch{watch | request_id: nil, buffer: "", started_at: nil, failures: failures}
      ws = %{ws | watch: watch}
      debug(watch.settings.topology, "kubernetes watch stream ended, reconnecting")
      delay = if failures == 0, do: 100, else: watch_backoff(failures)
      schedule_watch_retry(ws, delay, :reconnect)
    else
      ws
    end
  end

  defp handle_watch_http_failure({:error, reason}, ws) do
    settings = ws.watch.settings
    error(settings.topology, "kubernetes watch failed: #{inspect(reason)}")
    schedule_watch_reconnect(ws, "kubernetes watch failed: #{inspect(reason)}")
  end

  defp handle_watch_http_failure({{_version, code, _reason}, _headers, body}, ws) do
    settings = ws.watch.settings
    watch = %Watch{ws.watch | request_id: nil, buffer: "", started_at: nil}
    ws = %{ws | watch: watch}

    if code == 410 do
      warn(settings.topology, "kubernetes watch resourceVersion expired (410), relisting")

      ws = %{ws | watch: %Watch{watch | failures: 0}}
      schedule_watch_retry(ws, 100, :resync)
    else
      warn(
        settings.topology,
        "kubernetes watch request failed (#{code}): #{status_message(body)}"
      )

      failures = watch.failures + 1
      ws = %{ws | watch: %Watch{watch | failures: failures}}
      schedule_watch_retry(ws, watch_backoff(failures), :reconnect)
    end
  end

  defp handle_watch_http_failure(payload, ws) do
    debug(
      ws.watch.settings.topology,
      "ignoring kubernetes watch response: #{inspect(payload)}"
    )

    ws
  end

  defp process_watch_buffer(ws) do
    {lines, rest} = split_watch_lines(ws.watch.buffer)
    ws = %{ws | watch: %Watch{ws.watch | buffer: rest}}

    Enum.reduce_while(lines, ws, fn line, ws ->
      case process_watch_line(line, ws) do
        {:ok, ws} -> {:cont, ws}
        {:error, ws} -> {:halt, %{ws | watch: %Watch{ws.watch | buffer: ""}}}
      end
    end)
  end

  defp split_watch_lines(buffer) do
    parts = String.split(buffer, "\n")

    case List.last(parts) do
      "" -> {Enum.drop(parts, -1), ""}
      last -> {Enum.drop(parts, -1), last}
    end
  end

  defp flush_watch_buffer(ws) do
    line = String.trim(ws.watch.buffer)
    ws = %{ws | watch: %Watch{ws.watch | buffer: ""}}

    case line do
      "" ->
        ws

      line ->
        case process_watch_line(line, ws) do
          {:ok, ws} -> ws
          {:error, ws} -> ws
        end
    end
  end

  defp process_watch_line(line, ws) do
    line = String.trim(line)

    if line == "" do
      {:ok, ws}
    else
      case Jason.decode(line) do
        {:ok, %{"type" => "ERROR", "object" => object}} ->
          handle_watch_error_event(object, ws)

        {:ok, %{"type" => type, "object" => object}} ->
          {:ok, handle_watch_event(type, object, ws)}

        {:ok, other} ->
          debug(
            ws.watch.settings.topology,
            "ignoring malformed kubernetes watch event: #{inspect(other)}"
          )

          {:ok, ws}

        {:error, reason} ->
          warn(
            ws.watch.settings.topology,
            "failed to decode kubernetes watch event: #{inspect(reason)}"
          )

          {:ok, ws}
      end
    end
  end

  defp handle_watch_event(type, object, %{state: state, watch: watch} = ws)
       when type in ["ADDED", "MODIFIED", "DELETED"] do
    settings = watch.settings
    resource_version = event_resource_version(object, watch.resource_version)
    key = resource_key(object)

    resources =
      case type do
        "DELETED" ->
          Map.delete(watch.resources, key)

        _ ->
          Map.put(watch.resources, key, nodes_from_resource(settings, object))
      end

    state = sync_nodes(state, nodes_from_resources(resources))
    watch = %Watch{watch | resources: resources, resource_version: resource_version, failures: 0}
    maybe_schedule_reconcile(%{ws | state: state, watch: watch})
  end

  defp handle_watch_event("BOOKMARK", object, %{watch: watch} = ws) do
    resource_version = event_resource_version(object, watch.resource_version)
    %{ws | watch: %Watch{watch | resource_version: resource_version}}
  end

  defp handle_watch_event(type, _object, %{watch: watch} = ws) do
    debug(watch.settings.topology, "ignoring kubernetes watch event type #{inspect(type)}")
    ws
  end

  defp handle_watch_error_event(object, %{watch: watch} = ws) do
    settings = watch.settings
    code = object["code"]
    message = object["message"] || inspect(object)
    error(settings.topology, "kubernetes watch error (#{inspect(code)}): #{message}")

    ws = stop_watch_request(ws)
    watch = ws.watch

    if code == 410 do
      ws = %{ws | watch: %Watch{watch | failures: 0}}
      ws = schedule_watch_retry(ws, 100, :resync)
      {:error, ws}
    else
      failures = watch.failures + 1
      ws = %{ws | watch: %Watch{watch | failures: failures}}
      ws = schedule_watch_retry(ws, watch_backoff(failures), :reconnect)
      {:error, ws}
    end
  end

  defp event_resource_version(object, fallback) do
    case get_in(object, ["metadata", "resourceVersion"]) do
      rv when is_binary(rv) and rv != "" -> rv
      _ -> fallback
    end
  end

  defp resource_key(object) do
    metadata = object["metadata"] || %{}

    case metadata["uid"] do
      uid when is_binary(uid) and uid != "" -> uid
      _ -> {metadata["namespace"], metadata["name"]}
    end
  end

  defp nodes_from_resource(settings, resource) do
    settings.ip_lookup_mode
    |> parse_resource(resource, settings.namespace)
    |> format_nodes(settings.config)
  end

  defp nodes_from_resources(resources) do
    resources
    |> Map.values()
    |> Enum.flat_map(& &1)
    |> MapSet.new()
  end

  defp list_watch_resources(%Watch{settings: settings}) do
    token = get_token(settings.service_account_path)
    resource_version = if settings.use_cache, do: 0, else: nil

    query_params =
      []
      |> apply_param(:labelSelector, settings.selector)
      |> apply_param(:resourceVersion, resource_version)
      |> URI.encode_query(:rfc3986)

    path = resource_path(settings.ip_lookup_mode, settings.namespace)
    url = "https://#{settings.master}/#{path}?#{query_params}"
    headers = [{~c"authorization", ~c"Bearer #{token}"}]

    case watch_tls_options(settings, 15_000) do
      {:ok, http_options, request_options} ->
        case :httpc.request(
               :get,
               {String.to_charlist(url), headers},
               http_options,
               request_options
             ) do
          {:ok, {{_version, 200, _status}, _headers, body}} ->
            response = Jason.decode!(to_binary(body))
            resource_version = get_in(response, ["metadata", "resourceVersion"])

            items =
              case response do
                %{"items" => items} when is_list(items) -> items
                _ -> []
              end

            resources =
              Enum.reduce(items, %{}, fn item, acc ->
                Map.put(acc, resource_key(item), nodes_from_resource(settings, item))
              end)

            {:ok,
             %{
               resource_version: resource_version,
               resources: resources,
               nodes: nodes_from_resources(resources)
             }}

          {:ok, {{_version, 403, _status}, _headers, body}} ->
            message = status_message(body)
            warn(settings.topology, "cannot query kubernetes (unauthorized): #{message}")
            {:error, {:unauthorized, message}}

          {:ok, {{_version, code, status}, _headers, body}} ->
            warn(
              settings.topology,
              "cannot query kubernetes (#{code} #{status}): #{inspect(body)}"
            )

            {:error, {:http_error, code}}

          {:error, reason} ->
            error(settings.topology, "request to kubernetes failed!: #{inspect(reason)}")
            {:error, {:request_failed, reason}}
        end

      {:error, reason} ->
        error(settings.topology, "cannot configure kubernetes TLS trust: #{inspect(reason)}")
        {:error, {:tls, reason}}
    end
  end

  defp resource_path(:endpoints, namespace), do: "api/v1/namespaces/#{namespace}/endpoints"
  defp resource_path(:pods, namespace), do: "api/v1/namespaces/#{namespace}/pods"

  defp status_message(body) do
    case Jason.decode(to_binary(body)) do
      {:ok, %{"message" => message}} -> message
      {:ok, other} -> inspect(other)
      {:error, _} -> inspect(body)
    end
  end

  defp to_binary(data) when is_binary(data), do: data
  defp to_binary(data), do: IO.iodata_to_binary(data)

  defp watch_backoff(failures) when failures <= 0, do: 0

  defp watch_backoff(failures) do
    exponent = min(failures - 1, 10)
    min(@default_watch_backoff * Integer.pow(2, exponent), @max_watch_backoff)
  end

  defp now_ms, do: System.monotonic_time(:millisecond)

  defp parse_response(mode, resp, namespace) do
    case resp do
      %{"items" => items} when is_list(items) ->
        Enum.flat_map(items, &parse_resource(mode, &1, namespace))

      _ ->
        []
    end
  end

  defp parse_resource(:endpoints, %{"subsets" => subsets} = endpoint, namespace)
       when is_list(subsets) do
    endpoint_namespace = get_in(endpoint, ["metadata", "namespace"]) || namespace

    Enum.flat_map(subsets, fn
      %{"addresses" => addresses} when is_list(addresses) ->
        Enum.map(addresses, fn %{"ip" => ip} = address ->
          namespace = get_in(address, ["targetRef", "namespace"]) || endpoint_namespace
          %{ip: ip, namespace: namespace, hostname: address["hostname"]}
        end)

      _ ->
        []
    end)
  end

  defp parse_resource(:pods, pod, _namespace) do
    case pod do
      %{"metadata" => %{"deletionTimestamp" => timestamp}} when not is_nil(timestamp) ->
        []

      %{"status" => %{"phase" => phase}} when phase in ["Succeeded", "Failed"] ->
        []

      %{
        "status" => %{"podIP" => ip},
        "metadata" => %{"namespace" => ns},
        "spec" => pod_spec
      }
      when is_binary(ip) and ip != "" ->
        [%{ip: ip, namespace: ns, hostname: pod_spec["hostname"]}]

      _ ->
        []
    end
  end

  defp parse_resource(_mode, _resource, _namespace), do: []

  defp format_nodes(nodes, config) do
    mode = Keyword.get(config, :mode, :ip)
    app_name = Keyword.fetch!(config, :kubernetes_node_basename)
    cluster_name = Keyword.get(config, :kubernetes_cluster_name, "cluster")
    service_name = Keyword.get(config, :kubernetes_service_name)

    nodes
    |> Enum.map(&format_node(mode, &1, app_name, cluster_name, service_name))
    |> Enum.reject(&is_nil/1)
  end

  defp format_node(:ip, %{ip: ip}, app_name, _cluster_name, _service_name),
    do: :"#{app_name}@#{ip}"

  defp format_node(
         :hostname,
         %{hostname: hostname, namespace: namespace},
         app_name,
         cluster_name,
         service_name
       )
       when is_binary(hostname) and hostname != "" and is_binary(service_name) and
              service_name != "" do
    :"#{app_name}@#{hostname}.#{service_name}.#{namespace}.svc.#{cluster_name}.local"
  end

  defp format_node(:hostname, _node_info, _app_name, _cluster_name, _service_name), do: nil

  defp format_node(:dns, %{ip: ip, namespace: namespace}, app_name, cluster_name, _service_name) do
    ip = String.replace(ip, [".", ":"], "-")
    :"#{app_name}@#{ip}.#{namespace}.pod.#{cluster_name}.local"
  end
end
