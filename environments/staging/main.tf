########################################
# Staging Environment - Main Configuration
########################################

terraform {
  required_version = ">= 1.7.0, < 2.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "= 5.100.0"
    }
  }
}

provider "aws" {
  region = var.aws_region

  default_tags {
    tags = {
      Environment = var.environment
      Project     = var.project_name
      ManagedBy   = "terraform"
    }
  }
}

# -----------------------------------------------
# VPC Module
# -----------------------------------------------
module "vpc" {
  source = "../../modules/vpc"

  vpc_cidr                = var.vpc_cidr
  public_subnet_cidrs     = var.public_subnet_cidrs
  private_subnet_cidrs    = var.private_subnet_cidrs
  availability_zones      = var.availability_zones
  flow_log_retention_days = var.flow_log_retention_days
  environment             = var.environment
  project_name            = var.project_name
}

# -----------------------------------------------
# ALB Module
# -----------------------------------------------
module "alb" {
  source = "../../modules/alb"

  vpc_id             = module.vpc.vpc_id
  public_subnet_ids  = module.vpc.public_subnet_ids
  enable_access_logs = var.enable_access_logs
  access_logs_bucket = var.access_logs_bucket
  environment        = var.environment
  project_name       = var.project_name
}

# -----------------------------------------------
# ASG Module
# -----------------------------------------------
module "asg" {
  source = "../../modules/asg"

  vpc_id                = module.vpc.vpc_id
  private_subnet_ids    = module.vpc.private_subnet_ids
  target_group_arn      = module.alb.target_group_arn
  alb_security_group_id = module.alb.security_group_id
  instance_type         = var.instance_type
  min_size              = var.asg_min_size
  max_size              = var.asg_max_size
  desired_capacity      = var.asg_desired_capacity
  environment           = var.environment
  project_name          = var.project_name
}

# -----------------------------------------------
# RDS Module
# -----------------------------------------------
module "rds" {
  source = "../../modules/rds"

  vpc_id                = module.vpc.vpc_id
  private_subnet_ids    = module.vpc.private_subnet_ids
  asg_security_group_id = module.asg.security_group_id
  instance_class        = var.db_instance_class
  multi_az              = var.db_multi_az
  db_name               = var.db_name
  db_username           = var.db_username
  db_password           = var.db_password
  skip_final_snapshot   = true
  deletion_protection   = false
  environment           = var.environment
  project_name          = var.project_name
}

# -----------------------------------------------
# Cross-module security group egress rules
# -----------------------------------------------
resource "aws_security_group_rule" "alb_to_asg" {
  type                     = "egress"
  from_port                = 80
  to_port                  = 80
  protocol                 = "tcp"
  security_group_id        = module.alb.security_group_id
  source_security_group_id = module.asg.security_group_id
  description              = "HTTP to ASG instances"
}

resource "aws_security_group_rule" "asg_to_rds" {
  type                     = "egress"
  from_port                = 5432
  to_port                  = 5432
  protocol                 = "tcp"
  security_group_id        = module.asg.security_group_id
  source_security_group_id = module.rds.security_group_id
  description              = "PostgreSQL to RDS"
}
