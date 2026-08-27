# Aurora clusters are regional: a cluster spans the Availability Zones of one
# region and cannot be stretched across regions. Cross-region read replicas and
# global clusters are separate resources with their own provider aliases, so a
# deployment of this configuration always targets exactly one region.

provider "aws" {
  region = var.aws_region

  default_tags {
    tags = var.default_tags
  }
}
