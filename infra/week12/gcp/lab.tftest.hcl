mock_provider "google" {
  mock_resource "google_service_account" {
    defaults = { email = "node@example-project.iam.gserviceaccount.com" }
  }
  mock_resource "google_compute_address" {
    defaults = { address = "203.0.113.9" }
  }
}

variables {
  project        = "example-project"
  operator_ip    = "192.0.2.9"
  ssh_public_key = "ssh-ed25519 AAAA"
}

run "three_failure_domains" {
  assert {
    condition     = length(google_compute_instance.node) == 3 && length(distinct([for n in google_compute_instance.node : n.zone])) == 3
    error_message = "etcd needs three servers, each in its own zone."
  }
  assert {
    condition     = length(google_compute_region_backend_service.web.backend) == 3 && google_compute_forwarding_rule.web.ip_address == output.web_ip
    error_message = "All three servers must sit behind the one public address."
  }
}

run "exposure" {
  assert {
    condition     = one(google_compute_firewall.ssh.source_ranges) == "192.0.2.9/32" && !contains(google_compute_firewall.web.source_ranges, "0.0.0.0/0") && contains(google_compute_firewall.web.source_ranges, "192.0.2.9/32")
    error_message = "Only the operator reaches SSH; only the operator and Google's health checkers reach the website."
  }
  assert {
    condition     = google_compute_firewall.cluster.source_ranges == null && one(google_compute_firewall.cluster.source_tags) == "urdnot-ha"
    error_message = "Cluster ports must accept only the cluster's own servers."
  }
  assert {
    condition     = alltrue([for n in google_compute_instance.node : !strcontains(lower(jsonencode(n.metadata)), "token")]) && !strcontains(google_compute_instance.node["a"].metadata_startup_script, "K3S_TOKEN")
    error_message = "The join token must not be readable from instance metadata."
  }
}

run "backups_outside_the_cluster" {
  assert {
    condition     = google_storage_bucket.backup.public_access_prevention == "enforced" && google_storage_bucket_iam_member.backup.bucket == google_storage_bucket.backup.name && google_storage_bucket_iam_member.backup.role == "roles/storage.objectAdmin"
    error_message = "Servers need access to a private backup bucket, and to that bucket only."
  }
}

run "reject_network" {
  command = plan
  variables {
    operator_ip = "0.0.0.0/0"
  }
  expect_failures = [var.operator_ip]
}
