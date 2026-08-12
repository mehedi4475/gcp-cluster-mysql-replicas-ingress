# ---------- Firewall Rules ----------
# Design doc সেকশন ৩ অনুযায়ী। Principle: শুধু যা দরকার তা খোলা, বাকি deny.
# GCP-তে default একটা implied deny-all থাকে, তাই আলাদা deny rule লাগে না।

# ১) ক্লাস্টারের ভেতরের সব node একে অন্যের সাথে অবাধে কথা বলবে
resource "google_compute_firewall" "allow_internal" {
  name    = "allow-internal"
  network = google_compute_network.vpc.name

  allow {
    protocol = "tcp"
    ports    = ["0-65535"]
  }
  allow {
    protocol = "udp"
    ports    = ["0-65535"]
  }
  allow { protocol = "icmp" }

  source_ranges = [var.vpc_cidr] # শুধু নিজেদের subnet থেকে
}

# ২) SSH — শুধু admin IP থেকে
resource "google_compute_firewall" "allow_ssh" {
  name    = "allow-ssh"
  network = google_compute_network.vpc.name

  allow {
    protocol = "tcp"
    ports    = ["22"]
  }
  source_ranges = [var.admin_ip]
  target_tags   = ["k8s-node"]
}

# ৩) Kubernetes API server (:6443) — admin থেকে kubectl চালানোর জন্য
resource "google_compute_firewall" "allow_api" {
  name    = "allow-k8s-api"
  network = google_compute_network.vpc.name

  allow {
    protocol = "tcp"
    ports    = ["6443"]
  }
  source_ranges = [var.admin_ip]
  target_tags   = ["k8s-master"]
}

# ৪) NodePort range — ingress LB থেকে traffic ঢোকার জন্য
resource "google_compute_firewall" "allow_nodeport" {
  name    = "allow-nodeport"
  network = google_compute_network.vpc.name

  allow {
    protocol = "tcp"
    ports    = ["30000-32767"]
  }
  # GCP load balancer health-check ও proxy ranges
  source_ranges = ["35.191.0.0/16", "130.211.0.0/22", "0.0.0.0/0"]
  target_tags   = ["k8s-node"]
}

# =====================================================================
# নিচের দুটি rule Phase 3.5 এ hands-on debugging করে আবিষ্কার করা হয়েছে।
# GCP + kubeadm + Calico (IP-in-IP mode) এ cross-node pod networking এর
# জন্য এই দুটো অপরিহার্য। GKE তে এগুলো auto-handled, self-managed এ নয়।
# =====================================================================

# ৫) Pod CIDR (Calico pod network) থেকে সব traffic allow
# কেন: pod দের IP (10.244.0.0/16) node subnet এর বাইরে; এই rule ছাড়া
# এক node এর pod আরেক node এর pod এ পৌঁছাতে পারে না (DNS, replication সব fail)।
resource "google_compute_firewall" "allow_pod_cidr" {
  name    = "allow-pod-cidr"
  network = google_compute_network.vpc.name

  allow {
    protocol = "all"
  }
  source_ranges = [var.pod_cidr] # 10.244.0.0/16
}

# ৬) IP-in-IP (protocol 4) — node subnet থেকে
# কেন: Calico IP-in-IP mode এ pod packet কে node IP দিয়ে মুড়ে (encapsulate)
# পাঠায়। সেই বাইরের খাম (outer packet) node subnet (10.10.1.0/24) থেকে আসে,
# আর protocol হয় IP-in-IP (protocol number 4) — tcp/udp নয়। এই rule ছাড়া
# GCP encapsulated packet drop করে দেয়, ফলে cross-node ping পর্যন্ত fail করে।
resource "google_compute_firewall" "allow_ipip" {
  name    = "allow-ipip"
  network = google_compute_network.vpc.name

  allow {
    protocol = "4" # IP-in-IP encapsulation (gcloud এ "ipip")
  }
  source_ranges = [var.vpc_cidr] # 10.10.1.0/24 — outer packet node IP থেকে আসে
}
