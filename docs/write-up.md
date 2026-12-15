# gRPC load balancing on Kubernetes

## Task 1: Why gRPC with DNS discovery balances badly

### Summary

Kubernetes Services balance **connections**. gRPC sends many **calls** over one
long-lived connection. The pod is therefore chosen once, when the connection opens, and
every later call goes to that same pod. DNS does not fix this, because the client rarely
looks addresses up again while its connection is healthy.

The fix is to choose a pod for each call. Task 2 compares the ways to do that.

### Background: why use gRPC at all?

gRPC runs on HTTP/2, so the real comparison is with REST and JSON APIs, which often run
over HTTP/1.1. For internal Go services, gRPC offers formal API definitions, automatic
type checking and much cheaper serialization [1]. It also supports streaming.

The costs are limited browser support [2], messages that are harder to read when
debugging, and the load balancing problem described here.

### How the problem happens

1. The client resolves the Service name through DNS.
2. It opens one HTTP/2 connection. HTTP/2 allows many requests to be active on a
   connection at once [3], and says clients should not open more than one connection to
   the same host and port [3]. So the client has no reason to open another.
3. Every call uses that connection until it closes.

What DNS returns depends on the Service type, but the default result is the same:

| Service type | DNS returns | Who picks the pod | Result with gRPC defaults |
|---|---|---|---|
| ClusterIP | One virtual IP | Node networking rules, at random by default with kube-proxy in iptables or nftables mode [4] | One connection, one pod |
| Headless | The pod IPs [5] | The client | gRPC defaults to `pick_first`, which does no load balancing [6], so one pod |

### Issue 1: Uneven load (hot pods)

Each client sends all its traffic to one pod. With few clients, or a few very busy ones,
some pods are overloaded while others are idle.

**Example:** three `payments` pods serve two busy clients. At least one pod receives no
traffic. If both clients land on the same pod, it handles everything. That pod gets slow
and may hit its CPU limit, although the Service as a whole has plenty of capacity.

**Effect on reliability:** the failure of one pod hits every call from the clients
attached to it, instead of a small share of everyone's calls. Those clients then
reconnect and can overload another pod.

### Issue 2: Scaling out does not help

New pods receive traffic only from new connections. Existing clients keep using their
existing connection, so adding pods does not relieve the busy one.

**Example:** one client sends all its calls to one pod, which runs at 100% CPU. We scale
from 3 pods to 10. The new pods are healthy and ready, but the original stays at 100%,
because no new connection was opened and Kubernetes had no new choice to make.

**The autoscaler can make this worse.** The Horizontal Pod Autoscaler uses the average
across pods and calculates `ceil(currentReplicas × current / target)` [7]. With a 70%
CPU target:

| Pods | Actual load | Average | Autoscaler wants |
|---|---|---|---|
| 3 | One at 100%, two idle | about 33% | `ceil(3 × 33 / 70)` = **2** |
| 10 | One at 100%, nine idle | 10% | `ceil(10 × 10 / 70)` = **2** |

In this simplified case, the autoscaler would remove pods while one is overloaded.

### Issue 3: Stale addresses

A headless Service with the `round_robin` policy improves things, because the client
connects to every address it received [6]. But it still does not learn about new pods
in time.

In the grpc-go source, the DNS resolver does not poll after a successful lookup. It waits
until it is asked to resolve again, and allows this at most once every 30 seconds by
default [8]. The connection code asks for this when a connection is lost or a connection
attempt fails [9].

**Example:** a client holds healthy connections to 3 pods. The service scales to 10.
Nothing has failed, so the client does not look again, and 7 pods stay idle. Removing
pods is noticed, because their connections close. Adding pods is not.

**Effect on rollouts:** as old pods stop, their clients reconnect to whichever pods exist
at that moment. Pods that start last can be left with little traffic.

A common mitigation is to set `MaxConnectionAge` on the server. The server then closes
connections after a set time [10], which makes clients resolve DNS again. This limits how
long the list is stale, but it does not give immediate discovery.

### Why HTTP/1.1 mostly avoids this

| | HTTP/1.1 | HTTP/2 with gRPC |
|---|---|---|
| Active requests per connection | One in normal use [1] | Many [3] |
| To send requests in parallel | Open more connections | Reuse the same connection |
| Connection lifetime | Often closed and replaced [1] | Long-lived |
| How often Kubernetes picks a pod | Often | Rarely |

A busy HTTP/1.1 client opens several connections, and Kubernetes picks a pod for each
one. Connections are also replaced over time, so new pods gradually receive traffic.
Balancing connections is then a reasonable approximation of balancing requests.

**HTTP/1.1 is not immune.** Its connections are also persistent by default [11], so a
client with few, constantly busy connections can stay on the same pods. Go's HTTP client,
for example, keeps up to 2 idle connections per host by default, and its default
transport closes idle ones after 90 seconds [12]. A connection that is never idle that
long is not closed by this timeout. HTTP/1.1 spreads load as a side effect of how it uses
connections, not by design.

### Is this still true in 2026?

Yes. The best-known article on this problem is from 2018 [1], so I checked its main claims
against current sources. The Kubernetes documentation still describes choosing a backend
pod at random when a client connects, including in the newer nftables mode [4]. The
current gRPC documentation still lists `pick_first` as the default [6], and the current
grpc-go source still looks up DNS again only after a connection is lost or fails [8][9].

What has changed is the set of solutions, which Task 2 covers.

### What a solution must do

1. Balance each **call**, not each connection.
2. Learn about added and removed pods quickly, without waiting for a failure.
3. Do this without a client restart.

---

## Task 2: Choosing a solution

### Summary

For Go services that use gRPC on GKE, I recommend **Cloud Service Mesh with proxyless
gRPC**. It balances each call, Google runs the control plane, and there are no proxies to
operate. If load balancing is the only need and there are few services, a client-side
resolver is simpler and I would start there.

### What has changed since 2018

In 2018 the usual answer was to add a sidecar proxy. Today there are more choices:

- **Meshes without sidecars.** Istio's ambient mode became generally available in version
  1.24 [13]. Google now offers ambient networking for GKE [14].
- **gRPC can be a mesh client itself.** The gRPC libraries support xDS, the protocol mesh
  control planes use, including retries, circuit breaking and outlier detection [15].
- **Balancing by real load.** Istio 1.32, released in November 2026, can send fewer
  requests to busier pods using load reports from the pods themselves [16].
- **Linkerd changed how it ships.** Since February 2024 the open source project no longer
  publishes stable releases. Vendors do [17].

### Requirements

From Task 1, a solution must balance each call, learn about new pods quickly, and need no
client restart. The context adds: Go services, gRPC, GCP, and as little as possible to
operate.

### Comparison

| Option | Balances each call | Who runs it | Main strength | Main weakness |
|---|---|---|---|---|
| Go client changes | Yes | Each service team | No mesh needed | No central control |
| Linkerd | Yes | You | Prefers faster pods | Sidecars; stable builds come from vendors |
| Envoy, self-managed | Yes | You | Most features, any language | You build and run the control plane |
| Cloud Service Mesh, Envoy sidecars | Yes | Google (control plane) | Any language | Sidecar cost in every pod |
| **Cloud Service Mesh, proxyless** | **Yes** | **Google (control plane)** | **No proxies** | **gRPC only, fewer features** |
| Istio ambient | With a waypoint proxy | You | No sidecars, stable | You operate Istio |
| Cilium L7 balancing | Yes | You | Part of the network layer | Beta [18] |
| GKE ambient networking | **No** | Google | Managed, includes mTLS | Layer 4 only [14] |

**Go client changes.** A library such as kuberesolver watches Kubernetes for pod addresses
and works with gRPC's `round_robin` policy [19]. This fixes both per-call balancing and
discovery. Every client needs the code and permission to read EndpointSlices [19], and any
later need, such as traffic splitting, must be built separately. A headless Service with
`round_robin` and `MaxConnectionAge` is simpler still, but finds new pods more slowly.

**Linkerd.** It sends requests to the fastest pods using a moving average of latency [20].
In a 2026 benchmark with one slow pod, it had much lower tail latency than Istio and
Cilium [21]. That test was run by Linkerd's vendor, so I treat it as a claim to verify. The
vendor's stable build is free in production for companies with fewer than 50 employees [22].

**Envoy.** Envoy runs as a separate process beside each application, works with any
language, and supports HTTP/2 and gRPC routing and balancing [23]. Alone, it is a building
block: something must configure every instance, which is the job of a mesh.

**Cloud Service Mesh.** Google runs the control plane, and the same Gateway API routes can
configure Envoy sidecars or proxyless gRPC [24]. It costs about $0.50 per client per
month [25], where each pod in the mesh is a client, so 100 pods cost about $50.

**Istio ambient.** A shared proxy on each node handles Layer 4, and an optional waypoint
proxy handles Layer 7 [26]. Balancing each gRPC call needs the waypoint.

### The option that looks right but is not

GKE ambient networking is managed, has no sidecars and provides mTLS. However, Google
describes it as a mesh "with Layer 4 capabilities" that "load balances and routes TCP
traffic" [14]. It works on connections, so it does not solve this problem. It also cannot
interoperate with proxyless gRPC workloads [14], so the two should not be mixed.

### Why proxyless Cloud Service Mesh fits best

1. **It fixes the cause.** The client picks a pod for each call, and the control plane
   sends it the current list of pods.
2. **There is little to run.** There are no proxies, and Google operates the control plane.
3. **It is cheaper at runtime.** In Istio's 2021 test with mTLS, an Envoy sidecar on the
   client used about 341 millicores of CPU, and the proxyless agent used less than 1 [27].
   That excludes extra work inside the application, and Google's setup differs, so this
   shows direction and is not a forecast.
4. **The context suits it.** Its main limit is that it supports only gRPC, and these
   services already use Go and gRPC.

**When I would choose something else**

| Situation | Choice |
|---|---|
| Few services, and only load balancing is needed | Go client changes |
| Several languages, plain HTTP traffic, or Envoy-only features | Cloud Service Mesh with Envoy |
| Must run on several clouds | Istio ambient or Linkerd |

### Risks of this choice

- **Support status is unclear.** Google announced proxyless gRPC with the Gateway API as a
  Preview in August 2024 [28]. The current setup pages carry no Preview label [24][29], but
  I found no announcement of general availability. I would confirm this with Google before
  production use.
- **Simpler balancing.** With Google Cloud APIs, Google documents only round-robin and ring
  hash for proxyless gRPC [30]. Round-robin does not avoid a slow pod, unlike Linkerd.
- **Updates need a rebuild.** Mesh logic lives in the gRPC library. In 2026, grpc-go fixed
  bugs in its xDS access rules that could let denied requests through [31]. With sidecars you
  update the proxy. With proxyless you rebuild and redeploy every service.
- **Lock-in.** The control plane is Google's. xDS and the Gateway API are open standards,
  which limits how much application code would change.

### Avoiding sidecars in Go

There are three ways to have a mesh without a proxy in every pod:

1. **Proxyless gRPC:** the gRPC library does the work inside the application.
2. **Shared proxies:** Istio ambient and Cilium move the proxy out of the pod.
3. **No mesh:** a client-side resolver, if load balancing is all you need.

For Go, proxyless takes three changes. The client imports the xDS package and uses an
`xds:///` address:

```go
import (
	"google.golang.org/grpc"
	"google.golang.org/grpc/credentials/insecure"
	_ "google.golang.org/grpc/xds" // adds support for xds:/// addresses
)

conn, err := grpc.NewClient(
	"xds:///helloworld.demo.svc.cluster.local:50051",
	grpc.WithTransportCredentials(insecure.NewCredentials()),
)
```

The server uses `xds.NewGRPCServer` in place of `grpc.NewServer` [32]. Finally, each pod needs
a small bootstrap file with the control plane's address, which Google can inject
automatically through a namespace label [29].

The example does not encrypt traffic. Google documents mTLS for proxyless gRPC using its
Google Cloud APIs [33]. I have not confirmed that it works with the Gateway API setup used
here, so it needs testing before production.

**What you give up:** proxyless gRPC does not support every Envoy feature [34], covers only
gRPC traffic, and ties mesh updates to application releases.

### How I would roll it out

1. Measure calls per pod today, to have a baseline.
2. Move one low-risk client and server, and compare.
3. Test adding pods, removing pods and losing the control plane.
4. Move other services one at a time. Going back means changing the client's address from
   `xds:///` to `dns:///`.

---

## References

1. Kubernetes blog, [gRPC Load Balancing on Kubernetes without Tears](https://kubernetes.io/blog/2018/11/07/grpc-load-balancing-on-kubernetes-without-tears/) (2018; checked against the current sources below)
2. Microsoft, [Compare gRPC services with HTTP APIs](https://learn.microsoft.com/en-us/aspnet/core/grpc/comparison)
3. IETF, [RFC 9113: HTTP/2](https://www.rfc-editor.org/rfc/rfc9113.html), sections 5 and 9.1
4. Kubernetes, [Virtual IPs and Service Proxies](https://kubernetes.io/docs/reference/networking/virtual-ips/)
5. Kubernetes, [Service: headless Services](https://kubernetes.io/docs/concepts/services-networking/service/#headless-services)
6. gRPC, [Custom Load Balancing Policies](https://grpc.io/docs/guides/custom-load-balancing/)
7. Kubernetes, [Horizontal Pod Autoscaling](https://kubernetes.io/docs/tasks/run-application/horizontal-pod-autoscale/)
8. grpc-go source, [dns_resolver.go](https://github.com/grpc/grpc-go/blob/master/internal/resolver/dns/dns_resolver.go)
9. grpc-go source, [clientconn.go](https://github.com/grpc/grpc-go/blob/master/clientconn.go)
10. grpc-go, [keepalive.ServerParameters](https://pkg.go.dev/google.golang.org/grpc/keepalive#ServerParameters)
11. IETF, [RFC 9112: HTTP/1.1](https://www.rfc-editor.org/rfc/rfc9112.html), section 9.3
12. Go source, [net/http/transport.go](https://github.com/golang/go/blob/master/src/net/http/transport.go)
13. Istio, [Ambient mode reaches General Availability in v1.24](https://istio.io/latest/blog/2024/ambient-reaches-ga/)
14. Google Cloud, [GKE ambient networking overview](https://docs.cloud.google.com/kubernetes-engine/docs/concepts/ambient-overview)
15. gRPC, [xDS features by language and version](https://github.com/grpc/grpc/blob/master/doc/grpc_xds_features.md)
16. Istio, [Announcing Istio 1.32](https://istio.io/latest/news/releases/1.32.x/announcing-1.32/) (November 2026)
17. Linkerd, [Releases and versions](https://linkerd.io/releases/)
18. Cilium, [Proxy Load Balancing for Kubernetes Services (beta)](https://docs.cilium.io/en/stable/network/servicemesh/envoy-load-balancing/)
19. [kuberesolver](https://github.com/sercand/kuberesolver)
20. Linkerd, [Load balancing](https://linkerd.io/2/features/load-balancing/)
21. Buoyant, [Benchmarking gRPC Load Balancing on Kubernetes](https://buoyant.io/blog/benchmarking-grpc-load-balancing-on-kubernetes-linkerd-vs-istio-vs-cilium) (July 2026, vendor benchmark)
22. Buoyant, [Pricing](https://www.buoyant.io/pricing)
23. Envoy, [What is Envoy](https://www.envoyproxy.io/docs/envoy/latest/intro/what_is_envoy)
24. Google Cloud, [Cloud Service Mesh with the Gateway API](https://docs.cloud.google.com/service-mesh/docs/gateway/overview)
25. Google Cloud, [Cloud Service Mesh pricing](https://cloud.google.com/service-mesh/pricing)
26. Istio, [Ambient mode overview](https://istio.io/latest/docs/ambient/overview/)
27. Istio, [gRPC Proxyless Service Mesh](https://istio.io/latest/blog/2021/proxyless-grpc/) (2021)
28. Google Cloud, [Cloud Service Mesh release notes](https://docs.cloud.google.com/service-mesh/docs/release-notes), entry for August 7, 2024
29. Google Cloud, [Set up a proxyless gRPC service mesh on GKE](https://docs.cloud.google.com/service-mesh/docs/gateway/proxyless-grpc-mesh)
30. Google Cloud, [Proxyless gRPC limitations](https://docs.cloud.google.com/service-mesh/docs/service-routing/limitations-proxyless)
31. grpc-go, [Releases](https://github.com/grpc/grpc-go/releases), v1.83.1 and v1.84.0
32. grpc-go, [xDS server example](https://github.com/grpc/grpc-go/blob/master/examples/features/xds/server/main.go)
33. Google Cloud, [Service security with proxyless gRPC](https://docs.cloud.google.com/service-mesh/docs/service-routing/security-proxyless-setup)
34. Google Cloud, [Proxyless gRPC services overview](https://docs.cloud.google.com/service-mesh/docs/service-routing/proxyless-overview)
