# Remote state in S3 with native state locking (use_lockfile, Terraform 1.10+).
# The bucket and key are NOT hardcoded here: pass them with
#   terraform init -backend-config=envs/<environment>.backend.hcl
terraform {
  backend "s3" {}
}
