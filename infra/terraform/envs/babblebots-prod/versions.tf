# Babblebots production: Euron on one EC2 machine behind an Application Load
# Balancer, with its data in RDS. Redis stays a container on the machine (the
# judge's internal Docker network reaches it; ElastiCache would break that
# isolation). See babblebots-monolith
# docs/integrations/Euron_code_judge/euron_production_runbook.md.
terraform {
  required_version = ">= 1.11" # use_lockfile (S3-native state locking)
  required_providers {
    aws    = { source = "hashicorp/aws", version = "~> 6.0" }
    random = { source = "hashicorp/random", version = "~> 3.6" }
  }
  backend "s3" {
    bucket       = "babblebots-euron-tfstate-427057633857"
    key          = "prod/terraform.tfstate"
    region       = "ap-south-1"
    profile      = "default" # the production account
    encrypt      = true
    use_lockfile = true
  }
}

provider "aws" {
  region              = "ap-south-1"
  profile             = "default"
  allowed_account_ids = ["427057633857"] # refuses to run against any other account
  default_tags {
    tags = { project = "euron", env = "prod", managed_by = "terraform" }
  }
}
