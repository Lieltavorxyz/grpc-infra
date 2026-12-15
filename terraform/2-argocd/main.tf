terraform {
  required_version = ">= 1.9"
  required_providers {
    google = {
      source  = "hashicorp/google"
      version = "8.12.0"
    }
    helm = {
      source  = "hashicorp/helm"
      version = "3.3.0"
    }
  }
}

variable "project_id" {
  description = "Google Cloud project that holds the cluster."
  type        = string
}

variable "zone" {
  description = "Zone of the cluster."
  type        = string
  default     = "us-central1-a"
}

variable "name" {
  description = "Name of the cluster."
  type        = string
  default     = "grpc-mesh"
}

variable "repo_url" {
  description = "Git repository ArgoCD deploys from."
  type        = string
  default     = "https://github.com/Lieltavorxyz/grpc-infra.git"
}

data "google_client_config" "me" {}

data "google_container_cluster" "main" {
  project  = var.project_id
  name     = var.name
  location = var.zone
}

provider "helm" {
  kubernetes = {
    host                   = "https://${data.google_container_cluster.main.endpoint}"
    token                  = data.google_client_config.me.access_token
    cluster_ca_certificate = base64decode(data.google_container_cluster.main.master_auth[0].cluster_ca_certificate)
  }
}

resource "helm_release" "argocd" {
  name             = "argocd"
  namespace        = "argocd"
  create_namespace = true
  repository       = "https://argoproj.github.io/argo-helm"
  chart            = "argo-cd"
  version          = "10.20.12"

  # Not needed for this demo.
  values = [yamlencode({
    dex           = { enabled = false }
    notifications = { enabled = false }
  })]
}

# The only application Terraform creates. It points at argocd/ in the repository,
# and ArgoCD creates everything else from there.
resource "helm_release" "root_app" {
  name       = "root-app"
  namespace  = "argocd"
  repository = "https://argoproj.github.io/argo-helm"
  chart      = "argocd-apps"
  version    = "2.0.10"
  depends_on = [helm_release.argocd]

  values = [yamlencode({
    applications = {
      root = {
        namespace  = "argocd"
        finalizers = ["resources-finalizer.argocd.argoproj.io"]
        project    = "default"
        source = {
          repoURL        = var.repo_url
          targetRevision = "main"
          path           = "argocd"
        }
        destination = {
          server    = "https://kubernetes.default.svc"
          namespace = "argocd"
        }
        syncPolicy = { automated = { prune = true, selfHeal = true } }
      }
    }
  })]
}
