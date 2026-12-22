mock_provider "aws" {
  mock_data "aws_route53_zone" {
    defaults = { zone_id = "ZEXAMPLE" }
  }
  mock_data "aws_ssm_parameter" {
    defaults = { value = "ami-0123456789abcdef0" }
  }
  mock_resource "aws_eip" {
    defaults = { public_ip = "203.0.113.1" }
  }
}

variables {
  zone_name      = "example.org."
  operator_ip    = "192.0.2.9"
  ssh_public_key = "ssh-ed25519 AAAA"
}

run "lab" {
  assert {
    condition = length(aws_security_group.node.ingress) == 1 && alltrue([
      for rule in aws_security_group.node.ingress :
      rule.protocol == "tcp" && rule.from_port == 22 && rule.to_port == 22 &&
      rule.cidr_blocks == tolist(["192.0.2.9/32"])
    ])
    error_message = "Only the operator should reach SSH."
  }
  assert {
    condition     = data.aws_route53_zone.lab[0].private_zone == false && output.hostname == "urdnot-aws.example.org" && one(aws_route53_record.node[0].records) == output.public_ip && aws_eip.node.instance == aws_instance.node.id
    error_message = "The lab name must resolve to the node's static IP."
  }
  assert {
    condition     = aws_instance.node.metadata_options[0].http_tokens == "required" && aws_instance.node.root_block_device[0].encrypted && aws_instance.node.user_data == file("${path.module}/../shared/bootstrap.sh")
    error_message = "Check instance metadata, disk and bootstrap."
  }
}

run "without_domain" {
  variables {
    zone_name = null
  }
  assert {
    condition     = length(data.aws_route53_zone.lab) == 0 && length(aws_route53_record.node) == 0
    error_message = "No Route 53 lookup or record should exist without a zone."
  }
  assert {
    condition     = output.hostname == "urdnot-aws.internal" && output.public_ip == "203.0.113.1"
    error_message = "The lab still needs an Ingress name and a public address."
  }
}

run "reject_network" {
  command = plan
  variables {
    operator_ip = "0.0.0.0/0"
  }
  expect_failures = [var.operator_ip]
}

run "reject_private_key" {
  command = plan
  variables {
    ssh_public_key = "-----BEGIN OPENSSH PRIVATE KEY-----"
  }
  expect_failures = [var.ssh_public_key]
}
