# ---------- Compute Engine VMs ----------
# 1 master + 3 workers (design অনুযায়ী)। startup script সবগুলোতে চলবে।

# Master node — control plane এখানে বসবে
resource "google_compute_instance" "master" {
  name         = "k8s-master"
  machine_type = var.machine_type
  zone         = var.zone
  tags         = ["k8s-node", "k8s-master"]

  boot_disk {
    initialize_params {
      image = "ubuntu-os-cloud/ubuntu-2404-lts-amd64"
      size  = 30
      type  = "pd-ssd"
    }
  }

  network_interface {
    subnetwork = google_compute_subnetwork.nodes.id
    access_config {} # ephemeral public IP (SSH ও kubectl এর জন্য)
  }

  metadata_startup_script = file("${path.module}/startup.sh")
}

# Worker nodes — count দিয়ে ৩টি
resource "google_compute_instance" "worker" {
  count        = var.worker_count
  name         = "k8s-worker-${count.index + 1}"
  machine_type = var.machine_type
  zone         = var.zone
  tags         = ["k8s-node", "k8s-worker"]

  boot_disk {
    initialize_params {
      image = "ubuntu-os-cloud/ubuntu-2404-lts-amd64"
      size  = 30
      type  = "pd-ssd"
    }
  }

  network_interface {
    subnetwork = google_compute_subnetwork.nodes.id
    access_config {}
  }

  metadata_startup_script = file("${path.module}/startup.sh")
}
