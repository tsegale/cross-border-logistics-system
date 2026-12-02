terraform {
  required_version = "~> 1.13"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.74"
    }
    random = {
      source  = "hashicorp/random"
      version = "~> 3.9"
    }
  }

  # State in the bootstrap bucket, locked by a lock file beside it (ADR 0050). The bucket's name contains the account
  # id, so it is given at init: tofu init -backend-config=backend.hcl (docs/deployment.md).
  backend "s3" {
    key          = "staging/terraform.tfstate"
    region       = "eu-central-1"
    encrypt      = true
    use_lockfile = true
  }

  # The state and plans are encrypted by OpenTofu itself, with a data key wrapped by the state's KMS key, on top of
  # the bucket's own encryption (ADR 0050).
  encryption {
    key_provider "aws_kms" "state" {
      kms_key_id = "alias/freightflow-tfstate"
      region     = "eu-central-1"
      key_spec   = "AES_256"
    }
    method "aes_gcm" "state" {
      keys = key_provider.aws_kms.state
    }
    state {
      method   = method.aes_gcm.state
      enforced = true
    }
    plan {
      method   = method.aes_gcm.state
      enforced = true
    }
  }
}

provider "aws" {
  region = var.region
  default_tags {
    tags = local.tags
  }
}

# The second region: replicated RDS backups, AWS Backup's copies (ADR on backups).
provider "aws" {
  alias  = "backup_region"
  region = var.backup_region
  default_tags {
    tags = local.tags
  }
}
