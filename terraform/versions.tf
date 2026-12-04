terraform {
  required_version = ">= 1.9.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.75"
    }
    random = {
      source  = "hashicorp/random"
      version = "~> 3.9"
    }
  }

  # Partial configuration: values come from backend.hcl (see backend.hcl.example), written from the
  # bootstrap stack's outputs. `terraform init -backend-config=backend.hcl`.
  backend "s3" {}
}
