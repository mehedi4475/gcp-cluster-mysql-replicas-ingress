# ---------- VPC ও Subnet ----------
# custom-mode VPC — GCP নিজে থেকে subnet বানাবে না, আমরা নিয়ন্ত্রণ করব।

resource "google_compute_network" "vpc" {
  name                    = "todo-k8s-vpc"
  auto_create_subnetworks = false # custom mode
}

resource "google_compute_subnetwork" "nodes" {
  name          = "k8s-nodes"
  ip_cidr_range = var.vpc_cidr # 10.10.1.0/24
  region        = var.region
  network       = google_compute_network.vpc.id
}
