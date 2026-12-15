output "image_registry" {
  description = "Where to push the client and server images."
  value       = "${var.region}-docker.pkg.dev/${var.project_id}/${google_artifact_registry_repository.images.repository_id}"
}

output "get_credentials" {
  description = "Command that connects kubectl to the cluster."
  value       = "gcloud container clusters get-credentials ${var.name} --location ${var.zone} --project ${var.project_id}"
}
