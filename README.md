# Production-Grade Todo App on Kubernetes (GCP) — Full Tutorial

> A complete, step-by-step guide to deploying a Todo application on a **self-managed Kubernetes cluster** on Google Cloud, with **MySQL read/write splitting** (1 primary + 2 read replicas via ProxySQL), **horizontal autoscaling**, **NGINX Ingress**, and **Prometheus + Grafana monitoring** — all provisioned with **Terraform** and built by following the **SDLC** (Requirements → Design → Implementation).

This is not a "copy-paste and it works" tutorial. Every real bug I hit is documented with its **root cause and fix**, because debugging a self-managed cluster on GCP is where the real learning happens.

**Repo:** `gcp-cluster-mysql-replicas-ingress`

---

## 📋 Table of Contents

1. [What we are building](#1-what-we-are-building)
2. [Architecture](#2-architecture)
3. [Prerequisites](#3-prerequisites)
4. [Phase 1 — Provision infrastructure with Terraform](#4-phase-1--provision-infrastructure-with-terraform)
5. [Phase 2 — Bootstrap the Kubernetes cluster (kubeadm)](#5-phase-2--bootstrap-the-kubernetes-cluster-kubeadm)
6. [Phase 3 — Namespaces & storage](#6-phase-3--namespaces--storage)
7. [Phase 4 — MySQL: 1 primary + 2 read replicas](#7-phase-4--mysql-1-primary--2-read-replicas)
8. [Phase 5 — ProxySQL read/write split](#8-phase-5--proxysql-readwrite-split)
9. [Phase 6 — The application + HPA autoscaling](#9-phase-6--the-application--hpa-autoscaling)
10. [Phase 7 — Ingress & external access](#10-phase-7--ingress--external-access)
11. [Phase 8 — Monitoring (Prometheus + Grafana)](#11-phase-8--monitoring-prometheus--grafana)
12. [Phase 9 — Tear down (cost control)](#12-phase-9--tear-down-cost-control)
13. [Key Learnings — every bug & fix](#13-key-learnings--every-bug--fix)
14. [Design trade-offs](#14-design-trade-offs)

---

## 1. What we are building

A Todo REST API (`Flask + MySQL`) running on a 4-node Kubernetes cluster:

- **Reads** (`SELECT`) are served by 2 read replicas.
- **Writes** (`INSERT/UPDATE/DELETE`) go only to the primary.
- A **ProxySQL** router sits between the app and the databases and decides where each query goes — the app only knows one database endpoint.
- The app **auto-scales** under CPU load (HPA).
- Traffic enters through **3 NGINX Ingress pods**.
- Everything is observable in **Grafana**.

**Stack:** GCP · Terraform · kubeadm · Kubernetes 1.31 · Calico CNI · MySQL 8 · ProxySQL · NGINX Ingress · Prometheus · Grafana

---

## 2. Architecture

![Architecture](screenshots/01-architecture-diagram.png)

Request lifecycle, end to end:

```
User → DNS → GCP VM public IP (NodePort)
  → NGINX Ingress Controller (3 pods, spread across 3 nodes)
  → todo-app Service (ClusterIP)
  → todo-app pods (3, autoscaled 3→10 by HPA)
  → ProxySQL (reads/writes split router)
      ├── WRITE → mysql-0  (PRIMARY)
      └── READ  → mysql-1, mysql-2 (REPLICAS, round-robin)
  → PersistentVolume (each DB pod has its own disk)
```

**Cluster topology**

| Node | Role | Runs |
|------|------|------|
| `k8s-master` | control-plane | apiserver, etcd, scheduler, controller-manager |
| `k8s-worker-1/2/3` | worker | app, db, ingress, monitoring workloads |

**Namespaces:** `app` · `db` · `monitoring` · `ingress-nginx`

**Network plan**

| Item | Value |
|------|-------|
| VPC / node subnet | `10.10.1.0/24` |
| Pod CIDR (Calico) | `10.244.0.0/16` |
| Service CIDR | `10.96.0.0/12` |

---

## 3. Prerequisites

- A GCP project with billing enabled and the Compute Engine API on.
- `gcloud` CLI authenticated (locally or via **Cloud Shell**).
- `terraform` and `kubectl` installed locally.
- Basic comfort with the Linux terminal.

> 💡 **Two terminals.** Throughout this guide, `gcloud`/`terraform` commands run on **your machine / Cloud Shell**, while `kubectl`/`mysql` commands run **inside the master node over SSH**. I'll note which is which.

---

## 4. Phase 1 — Provision infrastructure with Terraform

We create a custom VPC, firewall rules, and 4 VMs (1 master + 3 workers). Each VM runs a startup script that installs the kubeadm prerequisites (containerd, kubelet, kubeadm, kubectl v1.31, swap off).

The Terraform files live in [`terraform/`](terraform/): `versions.tf`, `variables.tf`, `network.tf`, `firewall.tf`, `compute.tf`, `outputs.tf`, `startup.sh`.

![Terraform files](screenshots/03-terraform-files.png)

Run it:

```bash
cd terraform
terraform init
terraform plan      # review what will be created
terraform apply     # type "yes"
```

![terraform plan](screenshots/02-terraform-plan.png)

After a couple of minutes:

![apply complete](screenshots/04-terraform-apply-complete.png)

Verify the 4 VMs — in the GCP console and via CLI:

![GCP console 4 VMs](screenshots/05-gcp-console-4-vms.png)

```bash
gcloud compute instances list
```

![gcloud instances list](screenshots/06-gcloud-instances-list.png)

All four should be `RUNNING`.

> ⚠️ **Cost control:** these VMs cost money while running. We tear everything down at the end (Phase 9).

---

## 5. Phase 2 — Bootstrap the Kubernetes cluster (kubeadm)

SSH into the master:

```bash
gcloud compute ssh k8s-master --zone=us-central1-a
cat /tmp/k8s-ready       # confirms the startup script finished
```

### 5.1 Initialize the control plane

> ⚠️ **Do not hardcode the IP.** GCP VM internal IPs are **dynamic DHCP leases**, and the IP inside the VM can differ from what `gcloud` shows. Let the script read the *actual* current IP. (See [Key Learning #1](#1-etcd-bind-cannot-assign-requested-address).)

```bash
NODE_IP=$(ip -4 -o addr show ens4 | awk '{print $4}' | cut -d/ -f1)
echo "Using IP: $NODE_IP"

sudo kubeadm init \
  --apiserver-advertise-address=$NODE_IP \
  --pod-network-cidr=10.244.0.0/16
```

![kubeadm init](screenshots/07-kubeadm-init-master.png)

On success you'll see the control-plane confirmation, the `kubectl` setup lines, and a `kubeadm join …` command — **save the join command**.

![kubeadm init success](screenshots/08-kubeadm-init-success.png)

### 5.2 Configure kubectl (on master)

```bash
mkdir -p $HOME/.kube
sudo cp -i /etc/kubernetes/admin.conf $HOME/.kube/config
sudo chown $(id -u):$(id -g) $HOME/.kube/config
```

### 5.3 Install the Calico CNI

The node stays `NotReady` until a network plugin is installed.

```bash
kubectl apply -f https://raw.githubusercontent.com/projectcalico/calico/v3.28.0/manifests/calico.yaml
```

![Calico applied](screenshots/09-calico-cni-applied.png)

After a minute the master becomes `Ready`:

![master ready](screenshots/10-master-node-ready.png)

### 5.4 Join the workers

Regenerate the join command on the master if needed:

```bash
kubeadm token create --print-join-command
```

Then SSH into each worker and run it with `sudo`:

```bash
gcloud compute ssh k8s-worker-1 --zone=us-central1-a
sudo kubeadm join 10.10.1.x:6443 --token ... --discovery-token-ca-cert-hash sha256:...
```

![join worker 1](screenshots/11-kubeadm-join-worker1.png)
![join worker 2](screenshots/12-kubeadm-join-worker2.png)
![join worker 3](screenshots/13-kubeadm-join-worker3.png)

Back on the master, all four nodes should be `Ready`:

```bash
kubectl get nodes -o wide
```

![4 nodes ready](screenshots/14-all-4-nodes-ready.png)

> 🐛 If cross-node pods can't reach each other later, it's a firewall/CNI issue — fixed in [Key Learning #2](#2-cross-node-pod-networking-broken-calico--gcp). On GCP you must allow the **Pod CIDR** and the **IP-in-IP protocol**.

---

## 6. Phase 3 — Namespaces & storage

### 6.1 Namespaces

```bash
cat > 00-namespaces.yaml <<'EOF'
apiVersion: v1
kind: Namespace
metadata: { name: app }
---
apiVersion: v1
kind: Namespace
metadata: { name: db }
---
apiVersion: v1
kind: Namespace
metadata: { name: monitoring }
EOF
kubectl apply -f 00-namespaces.yaml
```

### 6.2 StorageClass

> Self-managed kubeadm clusters don't get GCP's dynamic disk provisioning (that's a GKE feature). We use `local-path-provisioner`. (See [Key Learning #4](#4-storageclass--no-dynamic-provisioning).)

```bash
kubectl apply -f https://raw.githubusercontent.com/rancher/local-path-provisioner/v0.0.30/deploy/local-path-storage.yaml
kubectl patch storageclass local-path -p '{"metadata":{"annotations":{"storageclass.kubernetes.io/is-default-class":"true"}}}'
kubectl get storageclass
```

---

## 7. Phase 4 — MySQL: 1 primary + 2 read replicas

This is the heart of the project. We use a **StatefulSet** (not a Deployment) because each database pod needs a stable identity and its own persistent volume.

### 7.1 Secret + config

Store passwords in a Secret (never in code):

```bash
kubectl create secret generic mysql-secret -n db \
  --from-literal=mysql-root-password='RootPass123' \
  --from-literal=mysql-repl-password='ReplPass123'
```

A ConfigMap gives the primary binary logging and the replicas read-only mode:

```bash
cat > mysql-config.yaml <<'EOF'
apiVersion: v1
kind: ConfigMap
metadata: { name: mysql-config, namespace: db }
data:
  primary.cnf: |
    [mysqld]
    log-bin=mysql-bin
    binlog_format=ROW
  replica.cnf: |
    [mysqld]
    relay-log=relay-bin
    read_only=ON
EOF
kubectl apply -f mysql-config.yaml
```

### 7.2 The StatefulSet

The key trick: an **init container** reads the pod's ordinal from its hostname (`mysql-0` → `0`) to give each pod a unique `server-id`, and applies the primary config to pod-0 and the replica config to the rest. Full manifest in [`k8s/db/mysql-statefulset.yaml`](k8s/db/). Apply and watch:

```bash
kubectl apply -f mysql-statefulset.yaml
kubectl get pods -n db -o wide -w
```

![mysql statefulset 3 pods](screenshots/15-mysql-statefulset-3-pods.png)

Thanks to `podAntiAffinity`, the three pods land on three different nodes:

![mysql pods on 3 nodes](screenshots/16-mysql-pods-on-3-nodes.png)

### 7.3 Set up replication (manual, binlog position-based)

**On the primary (`mysql-0`)** — create the replication user and note the binlog position:

```sql
CREATE USER 'repl'@'%' IDENTIFIED WITH mysql_native_password BY 'ReplPass123';
GRANT REPLICATION SLAVE ON *.* TO 'repl'@'%';
FLUSH PRIVILEGES;
SHOW MASTER STATUS;   -- note File and Position
```

![primary repl user + master status](screenshots/17-primary-repluser-master-status.png)

**On each replica (`mysql-1`, `mysql-2`)** — point it at the primary from that exact position:

```sql
CHANGE REPLICATION SOURCE TO
  SOURCE_HOST='mysql-0.mysql.db.svc.cluster.local',
  SOURCE_USER='repl',
  SOURCE_PASSWORD='ReplPass123',
  SOURCE_LOG_FILE='mysql-bin.000003',   -- from SHOW MASTER STATUS
  SOURCE_LOG_POS=827;
START REPLICA;
SHOW REPLICA STATUS\G
```

![replica change source](screenshots/18-replica1-change-source.png)

> 🐛 At this point mine got stuck at `Replica_IO_Running: Connecting`. That turned out to be a **cross-node networking** problem, not a MySQL one — see [Key Learning #2](#2-cross-node-pod-networking-broken-calico--gcp) and #3. Once the firewall rules were right, it connected.

![replica connecting (debug)](screenshots/19-replica-status-connecting-debug.png)

After the fix, both threads report `Yes`:

![replica IO running yes](screenshots/20-replica-io-running-yes.png)

### 7.4 Prove replication works

Write to the **primary** only:

```sql
USE tododb;
CREATE TABLE todos (id INT AUTO_INCREMENT PRIMARY KEY, task VARCHAR(200), done BOOLEAN DEFAULT 0);
INSERT INTO todos (task) VALUES
  ('Learn Kubernetes'), ('Setup MySQL replication'),
  ('Deploy todo application'), ('Configure load balancer');
```

![primary insert](screenshots/21-primary-insert-english-data.png)

Read from the **replicas** (we never wrote to them) — the data is there:

![replica 1 synced](screenshots/22-replica1-data-synced.png)
![replica 2 synced](screenshots/23-replica2-data-synced.png)
![replication proof all three](screenshots/24-replication-proof-all-three.png)

All three nodes show identical rows — replication confirmed:

![all pods synced clean](screenshots/25-all-pods-synced-clean.png)

---

## 8. Phase 5 — ProxySQL read/write split

ProxySQL gives the app a single endpoint and routes queries by type: `SELECT` → read replicas, everything else → primary.

### 8.1 Backend users (on the primary)

```sql
CREATE USER 'monitor'@'%' IDENTIFIED WITH mysql_native_password BY 'MonitorPass123';
GRANT USAGE, REPLICATION CLIENT ON *.* TO 'monitor'@'%';
CREATE USER 'app_user'@'%' IDENTIFIED WITH mysql_native_password BY 'AppPass123';
GRANT SELECT, INSERT, UPDATE, DELETE ON tododb.* TO 'app_user'@'%';
FLUSH PRIVILEGES;
```

### 8.2 Deploy ProxySQL

Config highlights (full manifests in [`k8s/db/`](k8s/db/)):

- **hostgroup 10 = writer** (`mysql-0`), **hostgroup 20 = reader** (`mysql-1`, `mysql-2`)
- Query rule: `^SELECT` → hostgroup 20; default → hostgroup 10

```bash
kubectl apply -f proxysql-config.yaml
kubectl apply -f proxysql.yaml
kubectl get pods -n db
```

![mysql + proxysql pods](screenshots/26-mysql-proxysql-pods-running.png)

### 8.3 Prove the split

Run some reads and a write through ProxySQL (port 6033):

![proxysql read/write queries](screenshots/27-proxysql-read-write-queries.png)

Then check ProxySQL's own stats (admin port 6032):

```sql
SELECT hostgroup, srv_host, Queries FROM stats_mysql_connection_pool ORDER BY hostgroup;
```

![proxysql hostgroup split stats](screenshots/28-proxysql-hostgroup-split-stats.png)
![proxysql admin stats](screenshots/29-proxysql-admin-stats.png)

You can see writes landed on hostgroup 10 (primary) and reads were spread across hostgroup 20 (both replicas) — **read/write split + read load balancing, proven**.

---

## 9. Phase 6 — The application + HPA autoscaling

The Todo API connects to `proxysql.db.svc.cluster.local:6033` — so it automatically gets read/write splitting without knowing anything about the database topology.

Deploy the app (Deployment + Service + HPA), full manifests in [`k8s/app/`](k8s/app/):

```bash
kubectl create secret generic todo-db-secret --from-literal=db-password='AppPass123' -n app
kubectl apply -f todo-app.yaml
kubectl get pods -n app -o wide
```

![todo-app deploy](screenshots/30-todo-app-deploy.png)

The HPA initially shows `cpu: <unknown>` — because `metrics-server` isn't installed yet:

![hpa unknown](screenshots/31-hpa-unknown-before-metrics.png)

Install metrics-server (with the kubeadm TLS fix — [Key Learning #6](#6-metrics-server--hpa-shows-cpu-unknown)):

```bash
kubectl apply -f https://github.com/kubernetes-sigs/metrics-server/releases/latest/download/components.yaml
kubectl patch deployment metrics-server -n kube-system --type=json \
  -p='[{"op":"add","path":"/spec/template/spec/containers/0/args/-","value":"--kubelet-insecure-tls"}]'
```

Now node/pod metrics work:

![metrics-server top nodes](screenshots/32-metrics-server-top-nodes.png)

And the HPA reads real CPU:

![hpa working](screenshots/33-hpa-working-with-metrics.png)

---

## 10. Phase 7 — Ingress & external access

Install the NGINX Ingress Controller and scale it to 3 replicas (one per worker):

```bash
kubectl apply -f https://raw.githubusercontent.com/kubernetes/ingress-nginx/controller-v1.11.3/deploy/static/provider/cloud/deploy.yaml
kubectl scale deployment ingress-nginx-controller -n ingress-nginx --replicas=3
kubectl get pods -n ingress-nginx -o wide
```

![ingress nginx 3 pods](screenshots/34-ingress-nginx-3-pods.png)

> 🐛 The `LoadBalancer` service stays `<pending>` on a self-managed cluster — there's no cloud-controller-manager to provision a GCP LB. We reach the app via **NodePort** on any worker's public IP instead. (See [Key Learning #5](#5-loadbalancer-service-stuck-pending).)

Create the Ingress rule (in [`k8s/ingress/`](k8s/ingress/)), then open the app from outside the cluster using a worker's public IP and the HTTP NodePort:

```bash
curl http://<WORKER_EXTERNAL_IP>:<NODEPORT>/todos
```

The app is live on the public internet — here it is in a browser:

![app live via NodePort](screenshots/35-app-live-nodeport-json.png)

---

## 11. Phase 8 — Monitoring (Prometheus + Grafana)

Install the whole stack with Helm:

```bash
helm repo add prometheus-community https://prometheus-community.github.io/helm-charts
helm repo update
helm install monitoring prometheus-community/kube-prometheus-stack \
  --namespace monitoring \
  --set grafana.service.type=NodePort \
  --set grafana.service.nodePort=30300
```

![helm install](screenshots/36-helm-install.png)
![prometheus stack install](screenshots/37-prometheus-stack-install.png)

Get the Grafana admin password:

```bash
kubectl get secret monitoring-grafana -n monitoring -o jsonpath="{.data.admin-password}" | base64 -d ; echo
```

![grafana admin password](screenshots/38-grafana-admin-password.png)

All monitoring pods running:

![monitoring pods running](screenshots/39-monitoring-pods-running.png)

Open Grafana at `http://<WORKER_EXTERNAL_IP>:30300` (login `admin` / the password above). The built-in dashboards show live pod CPU/memory:

![grafana dashboard](screenshots/40-grafana-dashboard-cpu.png)

---

## 12. Phase 9 — Tear down (cost control)

Always destroy the cluster when you're done:

```bash
cd terraform
terraform destroy
```

![terraform destroy](screenshots/41-terraform-destroy-cleanup.png)

> 🐛 If you created any firewall rules by hand (`gcloud`) they aren't in Terraform's state, so `destroy` can't remove them — and they block the VPC deletion. Remove them and re-run:
> ```bash
> gcloud compute firewall-rules delete allow-pod-cidr allow-ipip
> gcloud compute networks delete todo-k8s-vpc   # if it lingers
> ```

Verify everything is gone (zero cost):

```bash
gcloud compute instances list      # Listed 0 items
gcloud compute networks list       # only "default"
```

---

## 13. Key Learnings — every bug & fix

This section is the real value of the project. Each problem was diagnosed by **reading logs to find the root cause**, not by guessing.

### 1. etcd: `bind: cannot assign requested address`
I passed a hardcoded IP to `--apiserver-advertise-address`, but GCP VM internal IPs are **dynamic DHCP leases** and the IP inside the VM differed. etcd couldn't bind to an IP that wasn't on the interface, so it crash-looped and `kubeadm init` hung at `api-check`.
**Fix:** don't hardcode — derive the real IP with `ip -o addr show ens4`.

### 2. Cross-node pod networking broken (Calico + GCP)
Pods on different nodes couldn't reach each other (100% packet loss); same-node worked. This broke DNS *and* MySQL replication.
**Root cause:** GCP's VPC does not route raw pod IPs (`10.244.x.x`) — it only knows node IPs.
**Fix (two firewall rules):**
```bash
# allow the pod network
gcloud compute firewall-rules create allow-pod-cidr --network=todo-k8s-vpc \
  --direction=INGRESS --action=ALLOW --rules=all --source-ranges=10.244.0.0/16
# allow IP-in-IP (protocol 4) — the real missing piece
gcloud compute firewall-rules create allow-ipip --network=todo-k8s-vpc \
  --direction=INGRESS --action=ALLOW --rules=ipip --source-ranges=10.10.1.0/24
```
Calico's IP-in-IP mode wraps pod packets inside node-IP packets, so the outer packet uses **protocol 4** and the node subnet as source — both must be allowed. (These rules are now in [`terraform/firewall.tf`](terraform/firewall.tf) so they're recreated automatically.)

### 3. DNS resolution failing
Replicas couldn't resolve the primary's DNS name. CoreDNS ran on the master while DB pods ran on workers, so DNS itself needed cross-node traffic — blocked by the same issue as #2. Fixing #2 fixed DNS.

### 4. StorageClass — no dynamic provisioning
GCP Persistent Disks don't auto-provision on a kubeadm cluster (that's a GKE feature).
**Fix:** install `local-path-provisioner` and mark it default.

### 5. `LoadBalancer` service stuck `<pending>`
A `type: LoadBalancer` service never got an external IP.
**Root cause:** self-managed clusters have no cloud-controller-manager to talk to GCP.
**Fix:** expose via **NodePort** on worker public IPs (or install MetalLB).

### 6. metrics-server — HPA shows `cpu: <unknown>`
HPA had no metrics source; after installing metrics-server it failed on the kubelet's self-signed TLS cert.
**Fix:** add `--kubelet-insecure-tls` to the metrics-server args.

### 7. Terraform can't destroy resources created by hand
Firewall rules I created with `gcloud` weren't in Terraform state, so `terraform destroy` couldn't delete them — and they blocked the VPC deletion.
**Lesson:** manage everything through Terraform. Delete orphans by hand, then destroy.

---

## 14. Design trade-offs

Conscious shortcuts taken for a learning/portfolio project, and what production would do instead:

| Decision | Why (here) | Production |
|----------|-----------|------------|
| 1 master | learning / cost | 3 masters (HA control plane) |
| Manual replication | learn the internals (CKA) | MySQL Operator / InnoDB Cluster |
| NodePort access | no cloud-controller | GKE LB or MetalLB |
| local-path storage | no dynamic PD | GCP PD CSI driver |
| async replication | simple | semi-sync to reduce RPO |
| `pip install` at pod start | no registry needed | pre-built Docker image |

---

## Repo structure

```
gcp-cluster-mysql-replicas-ingress/
├── README.md
├── docs/
│   ├── 01-requirements.md
│   ├── 02-design.md
│   └── diagrams/
├── screenshots/          # 41 annotated steps
├── terraform/            # VPC, firewall (6 rules), 4 VMs, startup script
└── k8s/
    ├── namespaces/
    ├── db/               # statefulset, proxysql, secret, configmaps
    ├── app/              # deployment, service, hpa, app code configmap
    ├── ingress/
    └── monitoring/
```

---

*Built by following the SDLC: Requirements → Design (with ADRs) → Implementation → verified end-to-end. If this helped you, a ⭐ on the repo is appreciated.*
