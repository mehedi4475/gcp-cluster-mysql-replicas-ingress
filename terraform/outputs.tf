# ---------- Outputs ----------
# apply শেষে যে তথ্যগুলো দরকার হবে (kubeadm init/join এর জন্য)।

output "master_public_ip" {
  description = "Master এর public IP — SSH ও kubectl এর জন্য"
  value       = google_compute_instance.master.network_interface[0].access_config[0].nat_ip
}

output "master_private_ip" {
  description = "Master এর private IP — kubeadm init --apiserver-advertise-address এ লাগবে"
  value       = google_compute_instance.master.network_interface[0].network_ip
}

output "worker_public_ips" {
  description = "Worker গুলোর public IP — SSH করে kubeadm join চালাতে"
  value       = google_compute_instance.worker[*].network_interface[0].access_config[0].nat_ip
}

output "ssh_master" {
  description = "Master এ SSH করার কমান্ড (তোমার username বসাও)"
  value       = "gcloud compute ssh k8s-master --zone=${var.zone}"
}
