terraform {
  backend "s3" {
    key     = "oidc/terraform.tfstate"
    region  = "eu-west-2"
    encrypt = true
  }
}

terraform {
  required_version = ">= 1.0.0, < 2.0.0"

  required_providers {
    aws = {
      source = "hashicorp/aws"
      version = "~> 6.0"
    }
  }
}

provider "aws" {
  region = var.region
}


locals {
  contact = "bruno.viola@pm.me"
  project = var.project
  region  = data.aws_region.current.name
  common_tags = {
    Environment = terraform.workspace
    Project     = var.project
    Owner       = var.contact
    ManagedBy   = "Terraform"
  }


}


