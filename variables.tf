variable "aws_region" {
  description = "Region the database platform is deployed into."
  type        = string
  default     = "us-east-1"

  validation {
    condition     = can(regex("^[a-z]{2}(-gov)?-[a-z]+-[0-9]$", var.aws_region))
    error_message = "aws_region must be a region code such as us-east-1 or eu-west-2."
  }
}

variable "name_prefix" {
  description = <<-EOT
    Prefix applied to every resource name. Database identifiers are limited to 63
    characters, and this prefix is combined with a cluster name and an instance
    suffix, so it is capped well below that limit.
  EOT
  type        = string
  default     = "data-platform"

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{1,24}[a-z0-9]$", var.name_prefix))
    error_message = "name_prefix must be 3-26 lowercase alphanumeric or hyphen characters, starting with a letter and not ending in a hyphen."
  }
}

variable "default_tags" {
  description = "Tags applied to every resource the provider creates."
  type        = map(string)
  default = {
    ManagedBy = "terraform"
    Component = "database-platform"
  }
}

variable "vpc_id" {
  description = "VPC the cluster is placed in. Aurora is never given a public endpoint by this configuration."
  type        = string

  validation {
    condition     = can(regex("^vpc-[0-9a-f]{8,17}$", var.vpc_id))
    error_message = "vpc_id must be a VPC id such as vpc-0123456789abcdef0."
  }
}

variable "subnet_ids" {
  description = <<-EOT
    Private subnets for the DB subnet group. Aurora requires subnets in at least
    two Availability Zones because a failover has to have somewhere to fail over
    to; a single-subnet group is rejected by the service, so it is rejected here
    with a readable message instead.
  EOT
  type        = list(string)

  validation {
    condition     = length(var.subnet_ids) >= 2
    error_message = "subnet_ids must list at least two subnets, in different Availability Zones."
  }

  validation {
    condition     = alltrue([for s in var.subnet_ids : can(regex("^subnet-[0-9a-f]{8,17}$", s))])
    error_message = "Every entry in subnet_ids must be a subnet id such as subnet-0123456789abcdef0."
  }
}

variable "allowed_security_group_ids" {
  description = <<-EOT
    Security groups permitted to reach the database port. Referencing the client's
    security group rather than its address range is the preferred form: it keeps
    working when the client is replaced or rescheduled onto a different address.
  EOT
  type        = list(string)
  default     = []

  validation {
    condition     = alltrue([for s in var.allowed_security_group_ids : can(regex("^sg-[0-9a-f]{8,17}$", s))])
    error_message = "Every entry in allowed_security_group_ids must be a security group id such as sg-0123456789abcdef0."
  }
}

variable "allowed_cidr_blocks" {
  description = <<-EOT
    Address ranges permitted to reach the database port, for clients that have no
    security group to reference — a peered network or an on-premises range. An
    open range is rejected: a database reachable from anywhere inside the network
    is a finding, and one reachable from 0.0.0.0/0 is an incident.
  EOT
  type        = list(string)
  default     = []

  validation {
    condition     = alltrue([for c in var.allowed_cidr_blocks : can(cidrnetmask(c))])
    error_message = "Every entry in allowed_cidr_blocks must be a valid IPv4 CIDR block."
  }

  validation {
    condition     = !contains(var.allowed_cidr_blocks, "0.0.0.0/0")
    error_message = "allowed_cidr_blocks must not contain 0.0.0.0/0. Reference the client's security group instead, or name the specific range."
  }
}
