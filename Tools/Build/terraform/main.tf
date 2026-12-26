# Everything in Google Cloud that outlives a build: network, access rules and the workflow's
# identity. Build VMs are not here; gcp/fleet.sh creates and deletes them.
# Standing cost is close to zero. The VM images, made by images/bake.sh, are the main monthly cost.

terraform {
  required_version = ">= 1.9"
  required_providers {
    google = {
      source  = "hashicorp/google"
      version = "~> 6.0"
    }
  }
  backend "gcs" {
    # bootstrap.sh supplies the state bucket for this project.
    prefix = "release-fleet"
  }
}

variable "project" {
  type = string
}
variable "project_number" {
  type = string
}
variable "region" {
  type = string
}
variable "repository" {
  type = string
}
variable "repository_id" {
  type = string
}
variable "repository_owner_id" {
  type = string
}

provider "google" {
  project = var.project
  region  = var.region
}

resource "google_project_service" "api" {
  for_each = toset([
    "cloudquotas.googleapis.com",
    "compute.googleapis.com",
    "iam.googleapis.com",
    "iamcredentials.googleapis.com",
    "secretmanager.googleapis.com",
    "sts.googleapis.com",
  ])
  service            = each.key
  disable_on_destroy = false
}

# --- Network: build VMs can call out over HTTPS, and nothing can call in -----

resource "google_compute_network" "build" {
  name                    = "release-build"
  auto_create_subnetworks = false
  depends_on              = [google_project_service.api]
}

resource "google_compute_subnetwork" "build" {
  name                     = "release-build"
  network                  = google_compute_network.build.id
  region                   = var.region
  ip_cidr_range            = "10.10.0.0/28"
  private_ip_google_access = true
}

# VMs have a temporary public address because it costs less than an always-on NAT gateway.
# This rule is what keeps them unreachable.
resource "google_compute_firewall" "no_ingress" {
  name      = "release-build-no-ingress"
  network   = google_compute_network.build.id
  direction = "INGRESS"
  priority  = 0
  deny {
    protocol = "all"
  }
  source_ranges = ["0.0.0.0/0"]
}

resource "google_compute_firewall" "https_out" {
  name      = "release-build-https-out"
  network   = google_compute_network.build.id
  direction = "EGRESS"
  priority  = 1000
  allow {
    protocol = "tcp"
    ports    = ["443"]
  }
  destination_ranges = ["0.0.0.0/0"]
}

# Ubuntu's package mirrors use plain HTTP, with signed packages.
resource "google_compute_firewall" "bake_http_out" {
  name      = "release-build-bake-http-out"
  network   = google_compute_network.build.id
  direction = "EGRESS"
  priority  = 1000
  allow {
    protocol = "tcp"
    ports    = ["80"]
  }
  destination_ranges = ["0.0.0.0/0"]
  target_tags        = ["image-bake"]
}

# kms.windows.googlecloud.com, which activates Windows
resource "google_compute_firewall" "windows_activation" {
  name      = "release-build-windows-activation"
  network   = google_compute_network.build.id
  direction = "EGRESS"
  priority  = 1000
  allow {
    protocol = "tcp"
    ports    = ["1688"]
  }
  destination_ranges = ["35.190.247.13/32"]
}

resource "google_compute_firewall" "no_other_egress" {
  name      = "release-build-no-other-egress"
  network   = google_compute_network.build.id
  direction = "EGRESS"
  priority  = 65000
  deny {
    protocol = "all"
  }
  destination_ranges = ["0.0.0.0/0"]
}

# --- The release workflow's identity: no keys, and no other workflow or branch

resource "google_iam_workload_identity_pool" "github" {
  workload_identity_pool_id = "github"
  depends_on                = [google_project_service.api]
}

resource "google_iam_workload_identity_pool_provider" "release" {
  workload_identity_pool_id          = google_iam_workload_identity_pool.github.workload_identity_pool_id
  workload_identity_pool_provider_id = "release-workflow"
  attribute_mapping = {
    "google.subject"          = "assertion.sub"
    "attribute.repository_id" = "assertion.repository_id"
  }
  attribute_condition = join(" && ", [
    "assertion.repository_id == '${var.repository_id}'",
    "assertion.repository_owner_id == '${var.repository_owner_id}'",
    "assertion.event_name == 'push'",
    "assertion.job_workflow_ref.startsWith('jefri/unreal-jiffies/.github/workflows/release.yml@')",
    "assertion.ref.startsWith('refs/tags/release/')",
    "assertion.workflow_ref.startsWith('${var.repository}/.github/workflows/release.yml@refs/tags/release/')",
  ])
  oidc {
    issuer_uri = "https://token.actions.githubusercontent.com"
  }
}

locals {
  release_workflow = join("", [
    "principalSet://iam.googleapis.com/projects/${var.project_number}/locations/global/workloadIdentityPools/",
    google_iam_workload_identity_pool.github.workload_identity_pool_id,
    "/attribute.repository_id/${var.repository_id}",
  ])
}

resource "google_project_iam_custom_role" "fleet" {
  role_id     = "releaseFleet"
  title       = "Release build fleet"
  description = "Create, watch and delete build VMs from existing images"
  permissions = [
    "compute.disks.create",
    "compute.disks.delete",
    "compute.disks.setLabels",
    "compute.images.get",
    "compute.images.useReadOnly",
    "compute.instances.create",
    "compute.instances.delete",
    "compute.instances.get",
    "compute.instances.getSerialPortOutput",
    "compute.instances.list",
    "compute.instances.setLabels",
    "compute.instances.setMetadata",
    "compute.instances.setTags",
    "compute.machineTypes.get",
    "compute.projects.get",
    "compute.subnetworks.get",
    "compute.subnetworks.use",
    "compute.subnetworks.useExternalIp",
    "compute.zoneOperations.get",
    "compute.zones.get",
    "compute.zones.list",
  ]
}

resource "google_project_iam_member" "fleet" {
  project = var.project
  role    = google_project_iam_custom_role.fleet.id
  member  = local.release_workflow
}

# --- The GitHub App key that registers single-job runners --------------------
# Terraform makes only the container. setup_github_app.py adds the key, so it is never in the state.

resource "google_secret_manager_secret" "github_app" {
  secret_id = "github-app"
  replication {
    auto {}
  }
  depends_on = [google_project_service.api]
}

resource "google_secret_manager_secret_iam_member" "github_app" {
  secret_id = google_secret_manager_secret.github_app.id
  role      = "roles/secretmanager.secretAccessor"
  member    = local.release_workflow
}
