# ---------- Input variables ----------
# Design doc (02-design.md) এর মান এখানে default হিসেবে বসানো।

variable "project_id" {
  description = "GCP project ID"
  type        = string
  default     = "zinc-iterator-505008-q8"
}

variable "region" {
  type    = string
  default = "us-central1"
}

variable "zone" {
  type    = string
  default = "us-central1-a"
}

# VPC ও subnet CIDR — design doc অনুযায়ী
variable "vpc_cidr" {
  type    = string
  default = "10.10.1.0/24" # node subnet (VPC custom-mode, এই subnet-এ node বসবে)
}

# Pod network CIDR — kubeadm init এর --pod-network-cidr এর সাথে মিলতে হবে
# firewall এর allow-pod-cidr rule এ ব্যবহৃত হয়।
variable "pod_cidr" {
  type    = string
  default = "10.244.0.0/16"
}

variable "worker_count" {
  description = "worker node সংখ্যা"
  type        = number
  default     = 3
}

variable "machine_type" {
  description = "প্রতিটি VM এর size (cost-conscious)"
  type        = string
  default     = "e2-medium" # 2 vCPU, 4GB — kubeadm এর সর্বনিম্ন চাহিদা মেটায়
}

variable "admin_ip" {
  description = "SSH allow করার জন্য তোমার public IP (CIDR আকারে, যেমন 1.2.3.4/32)"
  type        = string
  default     = "0.0.0.0/0" # ⚠ শেখার জন্য open; production-এ নিজের IP/32 দাও
}

variable "k8s_version" {
  type    = string
  default = "1.31" # তোমার আগের setup অনুযায়ী
}
