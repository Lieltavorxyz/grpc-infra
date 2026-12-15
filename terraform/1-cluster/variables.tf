variable "project_id" {
  description = "Google Cloud project to deploy into."
  type        = string
}

variable "region" {
  description = "Region for the network and image registry."
  type        = string
  default     = "us-central1"
}

variable "zone" {
  description = "Zone for the cluster. One zone keeps the demo cheap."
  type        = string
  default     = "us-central1-a"
}

variable "name" {
  description = "Name used for the cluster and network."
  type        = string
  default     = "grpc-mesh"
}

variable "app_namespace" {
  description = "Kubernetes namespace of the client and server."
  type        = string
  default     = "helloworld"
}
