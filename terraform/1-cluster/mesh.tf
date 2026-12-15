resource "google_gke_hub_feature" "mesh" {
  name       = "servicemesh"
  location   = "global"
  depends_on = [google_project_service.apis]
}

# Switches the mesh to the Gateway API. The Google provider (checked: 8.12) has no
# setting for this, so Terraform runs the command from Google's setup guide.
resource "terraform_data" "mesh_uses_gateway_api" {
  triggers_replace = [google_container_cluster.main.id]

  provisioner "local-exec" {
    command = "gcloud alpha container fleet mesh update --config-api gateway --memberships ${var.name} --project ${var.project_id} --quiet"
  }

  depends_on = [google_gke_hub_feature.mesh, google_container_node_pool.main]
}

data "google_project" "main" {
  project_id = var.project_id
  depends_on = [google_project_service.apis]
}

# Lets the client and server read mesh configuration. Google's guide grants this
# to every workload in the project; here only these two accounts get it.
resource "google_project_iam_member" "mesh_client" {
  for_each = toset(["client", "server"])
  project  = var.project_id
  role     = "roles/trafficdirector.client"
  member   = "principal://iam.googleapis.com/projects/${data.google_project.main.number}/locations/global/workloadIdentityPools/${var.project_id}.svc.id.goog/subject/ns/${var.app_namespace}/sa/${each.value}"

  depends_on = [google_container_cluster.main] # creates the identity pool
}
