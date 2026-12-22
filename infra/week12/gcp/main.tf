# Week 12: three k3s servers in three zones behind one load balancer address.
# Losing any one VM must leave a working control plane, database and website.
provider "google" {
  project = var.project
  region  = var.region
}

variable "project" {
  type = string
}

variable "region" {
  type    = string
  default = "europe-west3"
}

variable "machine_type" {
  description = "4 CPUs: each server runs a control plane too, and a starved one looks like a failed one."
  type        = string
  default     = "e2-standard-4"
}

variable "operator_ip" {
  description = "Single public IPv4 address, without the /32. Only it reaches SSH and the website."
  type        = string
  validation {
    condition     = can(cidrnetmask("${var.operator_ip}/32"))
    error_message = "Provide one IPv4 address without a prefix."
  }
}

variable "ssh_public_key" {
  type = string
  validation {
    condition     = can(regex("^ssh-(ed25519|rsa) [A-Za-z0-9+/=]+( [^\\r\\n]*)?$", var.ssh_public_key))
    error_message = "Supply a single OpenSSH public key."
  }
}

locals {
  # etcd needs a majority: 2 of 3 members. One zone each, so a zone outage is one vote.
  nodes  = { for zone in ["a", "b", "c"] : zone => "${var.region}-${zone}" }
  labels = { project = "urdnot", environment = "ha-lab" }
  # Google's health checkers for external passthrough load balancers.
  health_checkers = ["35.191.0.0/16", "209.85.152.0/22", "209.85.204.0/22"]
}

resource "google_compute_network" "ha" {
  name                    = "urdnot-ha"
  auto_create_subnetworks = false
}

resource "google_compute_subnetwork" "ha" {
  name          = "urdnot-ha"
  ip_cidr_range = "10.60.1.0/24"
  network       = google_compute_network.ha.id
}

resource "google_compute_firewall" "ssh" {
  name          = "urdnot-ha-ssh"
  network       = google_compute_network.ha.id
  direction     = "INGRESS"
  source_ranges = ["${var.operator_ip}/32"]
  target_tags   = ["urdnot-ha"]
  allow {
    protocol = "tcp"
    ports    = ["22"]
  }
}

# The load balancer keeps the client's address, so this rule sees the real caller.
resource "google_compute_firewall" "web" {
  name          = "urdnot-ha-web"
  network       = google_compute_network.ha.id
  direction     = "INGRESS"
  source_ranges = concat(["${var.operator_ip}/32"], local.health_checkers)
  target_tags   = ["urdnot-ha"]
  allow {
    protocol = "tcp"
    ports    = ["80"]
  }
}

# etcd, the Kubernetes API, kubelet and Pod traffic between the three servers.
resource "google_compute_firewall" "cluster" {
  name        = "urdnot-ha-cluster"
  network     = google_compute_network.ha.id
  direction   = "INGRESS"
  source_tags = ["urdnot-ha"]
  target_tags = ["urdnot-ha"]
  allow {
    protocol = "tcp"
    ports    = ["2379-2380", "6443", "10250"]
  }
  allow {
    protocol = "udp"
    ports    = ["8472"]
  }
}

# Backups live outside the cluster. This identity can use one bucket and nothing else.
resource "google_service_account" "node" {
  account_id   = "urdnot-ha-node"
  display_name = "urdnot HA lab nodes"
}

resource "google_storage_bucket" "backup" {
  name                        = "${var.project}-urdnot-ha-backup"
  location                    = var.region
  uniform_bucket_level_access = true
  public_access_prevention    = "enforced"
  force_destroy               = true # a lab: teardown removes the backups too
  labels                      = local.labels
  lifecycle_rule {
    condition {
      age = 7
    }
    action {
      type = "Delete"
    }
  }
}

resource "google_storage_bucket_iam_member" "backup" {
  bucket = google_storage_bucket.backup.name
  role   = "roles/storage.objectAdmin"
  member = "serviceAccount:${google_service_account.node.email}"
}

resource "google_compute_instance" "node" {
  for_each     = local.nodes
  name         = "urdnot-ha-${each.key}"
  zone         = each.value
  machine_type = var.machine_type
  tags         = ["urdnot-ha"]
  labels       = local.labels

  boot_disk {
    initialize_params {
      image = "ubuntu-os-cloud/ubuntu-2404-lts-amd64"
      size  = 32
      type  = "pd-balanced"
    }
  }
  network_interface {
    subnetwork = google_compute_subnetwork.ha.id
    access_config {} # ephemeral address, for SSH and image pulls
  }
  service_account {
    email  = google_service_account.node.email
    scopes = ["https://www.googleapis.com/auth/devstorage.read_write"]
  }
  metadata = {
    block-project-ssh-keys = "TRUE"
    ssh-keys               = "ubuntu:${var.ssh_public_key}"
  }
  # Installs k3s but does not start it. The join token would otherwise sit in instance
  # metadata, which any Pod can read. scripts/ha-cluster.sh starts it over SSH.
  metadata_startup_script = file("${path.module}/../shared/install-k3s.sh")

  lifecycle {
    ignore_changes = [boot_disk[0].initialize_params[0].image]
  }
}

resource "google_compute_instance_group" "node" {
  for_each  = local.nodes
  name      = "urdnot-ha-${each.key}"
  zone      = each.value
  instances = [google_compute_instance.node[each.key].self_link]
}

# Checks Traefik on each server directly. A dead server leaves rotation in about 6 seconds.
resource "google_compute_region_health_check" "web" {
  name                = "urdnot-ha-web"
  region              = var.region
  check_interval_sec  = 2
  timeout_sec         = 2
  healthy_threshold   = 2
  unhealthy_threshold = 2
  tcp_health_check {
    port = 80
  }
}

resource "google_compute_region_backend_service" "web" {
  name                  = "urdnot-ha-web"
  region                = var.region
  protocol              = "TCP"
  load_balancing_scheme = "EXTERNAL"
  health_checks         = [google_compute_region_health_check.web.id]
  dynamic "backend" {
    for_each = google_compute_instance_group.node
    content {
      group          = backend.value.self_link
      balancing_mode = "CONNECTION"
    }
  }
}

resource "google_compute_address" "web" {
  name = "urdnot-ha-web"
}

resource "google_compute_forwarding_rule" "web" {
  name                  = "urdnot-ha-web"
  region                = var.region
  load_balancing_scheme = "EXTERNAL"
  ip_protocol           = "TCP"
  ports                 = ["80"]
  ip_address            = google_compute_address.web.address
  backend_service       = google_compute_region_backend_service.web.id
}

output "web_ip" {
  value = google_compute_address.web.address
}

output "nodes" {
  description = "Per server: public address for SSH, private address for joining the cluster."
  value = { for key, node in google_compute_instance.node : node.name => {
    public  = node.network_interface[0].access_config[0].nat_ip
    private = node.network_interface[0].network_ip
  } }
}

output "backup_bucket" {
  value = google_storage_bucket.backup.name
}
