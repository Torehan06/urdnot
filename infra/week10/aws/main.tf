provider "aws" {
  region = var.region
  default_tags {
    tags = { Project = "urdnot", Environment = "lab" }
  }
}

variable "region" {
  type    = string
  default = "eu-central-1"
}

variable "zone_name" {
  description = "Existing public Route 53 hosted zone name. Leave null to run without a domain."
  type        = string
  default     = null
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

data "aws_route53_zone" "lab" {
  count        = var.zone_name == null ? 0 : 1
  name         = var.zone_name
  private_zone = false
}

# Canonical's public SSM parameter. Select on creation and keep the VM across image releases.
data "aws_ssm_parameter" "ubuntu" {
  name = "/aws/service/canonical/ubuntu/server/24.04/stable/current/amd64/hvm/ebs-gp3/ami-id"
}

resource "aws_vpc" "lab" {
  cidr_block           = "10.40.0.0/16"
  enable_dns_hostnames = true
}

resource "aws_subnet" "node" {
  vpc_id     = aws_vpc.lab.id
  cidr_block = "10.40.1.0/24"
}

resource "aws_internet_gateway" "lab" {
  vpc_id = aws_vpc.lab.id
}

resource "aws_route_table" "public" {
  vpc_id = aws_vpc.lab.id
  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.lab.id
  }
}

resource "aws_route_table_association" "node" {
  subnet_id      = aws_subnet.node.id
  route_table_id = aws_route_table.public.id
}

resource "aws_security_group" "node" {
  name   = "urdnot-lab"
  vpc_id = aws_vpc.lab.id
  ingress {
    protocol    = "tcp"
    from_port   = 22
    to_port     = 22
    cidr_blocks = ["${var.operator_ip}/32"]
  }
  egress {
    protocol    = "-1"
    from_port   = 0
    to_port     = 0
    cidr_blocks = ["0.0.0.0/0"]
  }
}

resource "aws_key_pair" "operator" {
  key_name   = "urdnot-lab"
  public_key = var.ssh_public_key
}

resource "aws_instance" "node" {
  ami                         = data.aws_ssm_parameter.ubuntu.value
  instance_type               = "m7i-flex.large" # 2 vCPU, 8 GiB, allowed on the AWS free plan
  subnet_id                   = aws_subnet.node.id
  vpc_security_group_ids      = [aws_security_group.node.id]
  key_name                    = aws_key_pair.operator.key_name
  user_data                   = file("${path.module}/../shared/bootstrap.sh")
  user_data_replace_on_change = true
  depends_on                  = [aws_route_table_association.node]
  tags                        = { Name = "urdnot-lab" }

  metadata_options {
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
  }
  root_block_device {
    volume_size = 32
    volume_type = "gp3"
    encrypted   = true
  }
  lifecycle {
    ignore_changes = [ami]
  }
}

resource "aws_eip" "node" {
  domain   = "vpc"
  instance = aws_instance.node.id
}

resource "aws_route53_record" "node" {
  count   = var.zone_name == null ? 0 : 1
  zone_id = data.aws_route53_zone.lab[0].zone_id
  name    = "urdnot-aws.${trimsuffix(data.aws_route53_zone.lab[0].name, ".")}"
  type    = "A"
  ttl     = 300
  records = [aws_eip.node.public_ip]
}

# The Ingress matches this Host header. Without a zone the name has no DNS record,
# so connect to public_ip and send the name as a header through the tunnel.
output "hostname" {
  value = var.zone_name == null ? "urdnot-aws.internal" : aws_route53_record.node[0].name
}

output "public_ip" {
  value = aws_eip.node.public_ip
}
