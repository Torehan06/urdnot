mock_provider "google" {
  mock_data "google_dns_managed_zone" {
    defaults = { dns_name = "example.org.", visibility = "public" }
  }
  mock_resource "google_compute_address" {
    defaults = { address = "203.0.113.2" }
  }
}

variables {
  project        = "example-project"
  managed_zone   = "example-zone"
  operator_ip    = "192.0.2.9"
  ssh_public_key = "ssh-ed25519 AAAA"
}

run "lab" {
  assert {
    condition = google_compute_firewall.ssh.direction == "INGRESS" && one(google_compute_firewall.ssh.source_ranges) == "192.0.2.9/32" && alltrue([
      for rule in google_compute_firewall.ssh.allow :
      rule.protocol == "tcp" && one(rule.ports) == "22"
    ]) && length(google_compute_firewall.ssh.allow) == 1
    error_message = "Only the operator should reach SSH."
  }
  assert {
    condition     = output.hostname == "urdnot-gcp.example.org" && one(google_dns_record_set.node.rrdatas) == output.public_ip && google_compute_instance.node.network_interface[0].access_config[0].nat_ip == output.public_ip
    error_message = "The lab name must resolve to the node's static IP."
  }
  assert {
    condition     = google_compute_instance.node.metadata["block-project-ssh-keys"] == "TRUE" && google_compute_instance.node.metadata_startup_script == file("${path.module}/../shared/bootstrap.sh")
    error_message = "Check instance SSH access and bootstrap."
  }
}

run "reject_network" {
  command = plan
  variables {
    operator_ip = "0.0.0.0/0"
  }
  expect_failures = [var.operator_ip]
}

run "reject_private_zone" {
  command = plan
  override_data {
    target = data.google_dns_managed_zone.lab
    values = { visibility = "private" }
  }
  expect_failures = [google_dns_record_set.node]
}
