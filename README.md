# grpc-infra

Infrastructure and Kubernetes manifests for a proxyless gRPC service mesh on GKE.
The analysis and design choices are in [docs/write-up.md](docs/write-up.md).

| Folder | Contents | Applied by |
|---|---|---|
| `terraform/1-cluster` | Network, GKE cluster, mesh, permissions, image registry | Terraform |
| `terraform/2-argocd` | ArgoCD and its root application | Terraform |
| `argocd` | The applications ArgoCD manages | ArgoCD |
| `manifests/helloworld` | Client, server, Service and mesh route | ArgoCD |

Terraform runs in two steps because ArgoCD can only be installed once the cluster exists.

## Deploy

You need Terraform, `gcloud` with its `alpha` and `gke-gcloud-auth-plugin` components,
`kubectl`, Docker, and a Google Cloud project with billing enabled.

```sh
gcloud auth login
gcloud auth application-default login
export TF_VAR_project_id=<project>

# 1. Cluster and mesh
terraform -chdir=terraform/1-cluster init
terraform -chdir=terraform/1-cluster apply
eval "$(terraform -chdir=terraform/1-cluster output -raw get_credentials)"
kubectl get crd httproutes.gateway.networking.k8s.io   # must exist before step 3

# 2. Images, from the grpc-mesh-app repository
gcloud auth configure-docker us-central1-docker.pkg.dev
make images REGISTRY=<image_registry output> TAG=v1.0.0
# Set the project (and tag, if changed) in manifests/helloworld/kustomization.yaml, commit and push.

# 3. ArgoCD, which then deploys everything in argocd/
terraform -chdir=terraform/2-argocd init
terraform -chdir=terraform/2-argocd apply
```

## Verify

```sh
kubectl get applications -n argocd            # Synced and Healthy
kubectl get pods -n helloworld                # no sidecar containers
kubectl logs -n helloworld deploy/client      # replies from every server pod
kubectl port-forward -n argocd svc/argocd-server 8080:443
```

To scale, change `replicas` in `manifests/helloworld/server.yaml`, commit and push.

## Tear down

Delete the root application first. Kubernetes creates network endpoint groups that Terraform
does not know about, and they can block deletion of the network.

```sh
kubectl delete application root -n argocd     # waits until the app is removed
terraform -chdir=terraform/2-argocd destroy
terraform -chdir=terraform/1-cluster destroy
gcloud compute network-endpoint-groups list   # should be empty
```

## Versions

Everything is pinned: Terraform providers (with lock files), Helm charts, and image tags.
Base images in the application repository are also pinned by digest. Nothing uses `latest`.
The exceptions are managed by Google: the GKE version, which follows the regular release
channel, and the small image that the mesh injects into each pod at startup.

## Known limits

- The first deployment in a new project can take a while to start. Until Google publishes the
  mesh configuration, the servers stay not ready and log `configuration was not found for mesh`.
  In our run it took about 9 minutes after Google created the route.
- The route is an `HTTPRoute`, as in Google's setup guide. A `GRPCRoute` did not work within
  15 minutes in our run. We did not find out if the route type or the startup delay was the cause.
- The Google Terraform provider has no setting for the mesh's Gateway API mode, so Terraform
  runs one `gcloud` command for it. See `terraform/1-cluster/mesh.tf`.
- Terraform state is local. A team would keep it in a Cloud Storage bucket.
- One zone and no TLS between the client and server, to keep the demo small.
