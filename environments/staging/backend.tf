########################################
# Staging Environment - S3 Backend Configuration
########################################

terraform {
  backend "s3" {
    bucket         = "terraform-multi-env-state-<ACCOUNT_ID>"
    key            = "staging/terraform.tfstate"
    region         = "us-east-1"
    dynamodb_table = "terraform-multi-env-lock"
    encrypt        = true
  }
}
