terraform {
  required_version = ">= 1.6"

  required_providers {
    aws = {
      source = "hashicorp/aws"
      # Upper bound is deliberate. The 6.x major changes RDS resource defaults and
      # argument availability, and this configuration has not been validated against
      # it. Raise the ceiling in a reviewed change rather than in passing.
      version = ">= 5.0.0, < 6.0.0"
    }
  }
}
