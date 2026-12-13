terraform {
  required_version = ">= 1.5.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
    archive = {
      source  = "hashicorp/archive"
      version = "~> 2.4"
    }
  }

  # Update this backend block to match your environment
  backend "s3" {
    bucket         = "your-terraform-state-bucket"
    key            = "ai-rca-agent/terraform.tfstate"
    region         = "ap-south-1"
    encrypt        = true
    dynamodb_table = "terraform-state-lock"
  }
}

provider "aws" {
  region = var.aws_region

  default_tags {
    tags = {
      Project     = "ecommerce-platform"
      Component   = "ai-rca-agent"
      ManagedBy   = "terraform"
      Environment = var.environment
    }
  }
}
