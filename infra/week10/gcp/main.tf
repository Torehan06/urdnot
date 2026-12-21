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

variable "managed_zone" {
  description = "Name of an existing public Cloud DNS managed zone in this project."
  type        = string
}

variable "operator_ip" {
  description = "Single public IPv4 address, without the /32."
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

data "google_dns_managed_zone" "lab" {
  name = var.managed_zone
}

resource "google_compute_network" "lab" {
  name                    = "urdnot-lab"
  auto_create_subnetworks = false
}

resource "google_compute_subnetwork" "node" {
  name          = "urdnot-lab"
  ip_cidr_range = "10.50.1.0/24"
  network       = google_compute_network.lab.id
}

resource "google_compute_firewall" "ssh" {
  name          = "urdnot-lab-ssh"
  network       = google_compute_network.lab.id
  direction     = "INGRESS"
  source_ranges = ["${var.operator_ip}/32"]
  target_tags   = ["urdnot-lab"]
  allow {
    protocol = "tcp"
    ports    = ["22"]
  }
}

resource "google_compute_address" "node" {
  name = "urdnot-lab"
}

resource "google_compute_instance" "node" {
  name         = "urdnot-lab"
  zone         = "${var.region}-a"
  machine_type = "e2-standard-2"
  tags         = ["urdnot-lab"]
  labels       = { project = "urdnot", environment = "lab" }

  boot_disk {
    initialize_params {
      image = "ubuntu-os-cloud/ubuntu-2404-lts-amd64"
      size  = 32
      type  = "pd-balanced"
    }
  }
  network_interface {
    subnetwork = google_compute_subnetwork.node.id
    access_config {
      nat_ip = google_compute_address.node.address
    }
  }

  metadata = {
    block-project-ssh-keys = "TRUE"
    ssh-keys               = "ubuntu:${var.ssh_public_key}"
  }
  metadata_startup_script = file("${path.module}/../shared/bootstrap.sh")
}

resource "google_dns_record_set" "node" {
  managed_zone = var.managed_zone
  name         = "urdnot-gcp.${data.google_dns_managed_zone.lab.dns_name}"
  type         = "A"
  ttl          = 300
  rrdatas      = [google_compute_address.node.address]
  lifecycle {
    precondition {
      condition     = data.google_dns_managed_zone.lab.visibility == "public"
      error_message = "Select a public managed zone."
    }
  }
}

output "hostname" {
  value = trimsuffix(google_dns_record_set.node.name, ".")
}

output "public_ip" {
  value = google_compute_address.node.address
}
