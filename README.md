# Terraform Multi-Environment AWS Infrastructure

A production-grade, three-tier web application stack deployed across three isolated AWS environments (dev, staging, prod) using reusable Terraform modules. The project demonstrates infrastructure-as-code best practices including modular design, environment isolation, least-privilege networking, supply chain hardening, and keyless CI/CD authentication.

## Architecture

```mermaid
flowchart TB
    Users((Internet<br/>Users))

    subgraph VPC["VPC (one per environment)"]
        direction TB

        subgraph Public["Public Subnets — us-east-1a, us-east-1b"]
            IGW[Internet Gateway]
            ALB[Application Load Balancer<br/>HTTP listener · access logs to S3]
            NAT[NAT Gateway<br/>in first public subnet]
        end

        subgraph Private["Private Subnets — us-east-1a, us-east-1b"]
            ASG[Auto Scaling Group<br/>Amazon Linux 2023 · nginx · IMDSv2]
            RDS[(RDS PostgreSQL 15<br/>gp3 encrypted · SSL enforced)]
        end

        FlowLogs[VPC Flow Logs<br/>REJECT → CloudWatch]
    end

    Users -->|"TCP 80, 443"| IGW
    IGW --> ALB
    ALB -->|"TCP 80<br/>(ALB SG → ASG SG)"| ASG
    ASG -->|"TCP 5432<br/>(ASG SG → RDS SG)"| RDS
    ASG -.->|"outbound via"| NAT
    NAT -.-> IGW
```

**Traffic flow:** An HTTP request hits the Internet Gateway, is received by the ALB in the public subnets, forwarded on port 80 to an EC2 instance in the private subnets, which can then query the PostgreSQL database on port 5432. EC2 instances reach the internet (for package updates) through the NAT Gateway. The database has no internet access.

## Project Structure

```
terraform_project/
├── modules/
│   ├── vpc/                        # Network layer
│   │   ├── main.tf                 #   VPC, IGW, subnets, NAT GW, route tables,
│   │   │                           #   VPC Flow Logs (REJECT → CloudWatch)
│   │   ├── variables.tf            #   vpc_cidr, subnet CIDRs, AZs, flow_log_retention
│   │   └── outputs.tf              #   vpc_id, subnet_ids, gateway IDs, route table IDs
│   │
│   ├── alb/                        # Load balancer layer
│   │   ├── main.tf                 #   SG, ALB (access logs, drop invalid headers),
│   │   │                           #   target group, HTTP listener
│   │   ├── variables.tf            #   vpc_id, subnet_ids, access_logs config
│   │   └── outputs.tf              #   alb_dns_name, target_group_arn, security_group_id
│   │
│   ├── asg/                        # Compute layer
│   │   ├── main.tf                 #   AMI lookup, SG, launch template (IMDSv2),
│   │   │                           #   ASG, CPU scaling policy
│   │   ├── variables.tf            #   instance_type, min/max/desired, cpu_target
│   │   └── outputs.tf              #   asg_name, security_group_id
│   │
│   └── rds/                        # Database layer
│       ├── main.tf                 #   SG, subnet group, RDS instance,
│       │                           #   parameter group (SSL + scram-sha-256)
│       ├── variables.tf            #   instance_class, multi_az, storage, credentials
│       └── outputs.tf              #   db_endpoint, db_name, security_group_id
│
├── environments/
│   ├── dev/                        # Development environment (10.0.0.0/16)
│   ├── staging/                    # Staging environment    (10.1.0.0/16)
│   └── prod/                       # Production environment (10.2.0.0/16)
│       ├── main.tf                 #   Provider config, module calls, cross-module SG rules
│       ├── variables.tf            #   All input variable declarations
│       ├── outputs.tf              #   vpc_id, alb_dns_name, rds_endpoint
│       ├── terraform.tfvars        #   Environment-specific values (gitignored)
│       ├── terraform.tfvars.example#   Template with placeholder values
│       └── backend.tf              #   S3 backend configuration
│
├── .github/
│   ├── workflows/terraform.yml     # CI: fmt, validate, plan (OIDC auth)
│   └── dependabot.yml              # Weekly GitHub Actions version monitoring
├── Makefile                        # Convenience commands per environment
└── README.md
```

## What Each Module Creates

### VPC Module

| Resource | Description |
|---|---|
| `aws_vpc` | VPC with DNS support and DNS hostnames enabled |
| `aws_internet_gateway` | Attached to the VPC for public internet access |
| `aws_subnet` (public, x2) | One per AZ, `map_public_ip_on_launch = true` |
| `aws_subnet` (private, x2) | One per AZ, no public IPs |
| `aws_eip` | Elastic IP for the NAT Gateway |
| `aws_nat_gateway` | Placed in the first public subnet; allows private subnet outbound traffic |
| `aws_route_table` (public) | Routes `0.0.0.0/0` to the Internet Gateway |
| `aws_route_table` (private) | Routes `0.0.0.0/0` to the NAT Gateway |
| `aws_route_table_association` (x4) | Associates each subnet with its route table |
| `aws_cloudwatch_log_group` | CloudWatch log group for VPC Flow Logs with configurable retention |
| `aws_iam_role` + `aws_iam_role_policy` | IAM role allowing VPC Flow Logs to write to CloudWatch |
| `aws_flow_log` | Captures `REJECT` traffic for security monitoring |

The module enforces a minimum of 2 public subnet CIDRs, 2 private subnet CIDRs, and 2 availability zones via input validation rules.

### ALB Module

| Resource | Description |
|---|---|
| `aws_security_group` | Allows inbound TCP 80 and TCP 443 from `0.0.0.0/0`. Egress to ASG is managed via standalone `aws_security_group_rule` in each environment to avoid circular dependencies |
| `aws_lb` | Internet-facing ALB across public subnets. `drop_invalid_header_fields = true` to prevent HTTP request smuggling. Optional S3 access logging per environment |
| `aws_lb_target_group` | HTTP target group on port 80. Health check: `GET /` every 30s, 5s timeout, 3/3 threshold, expects HTTP 200 |
| `aws_lb_listener` | Listens on port 80 (HTTP), forwards to the target group |

### ASG Module

| Resource | Description |
|---|---|
| `data.aws_ami` | Looks up the latest Amazon Linux 2023 x86_64 HVM AMI at plan time |
| `aws_security_group` | Allows inbound TCP 80 **only from the ALB security group**. Egress limited to HTTPS (443) and DNS (53) for package updates. PostgreSQL egress to RDS is managed via standalone `aws_security_group_rule` in each environment |
| `aws_launch_template` | Configurable instance type with IMDSv2 enforced (`http_tokens = "required"`, hop limit 1). User data installs nginx and writes a custom index page showing the project name, environment, and EC2 instance ID |
| `aws_autoscaling_group` | Deploys into private subnets, registered with the ALB target group, ELB health check with 300s grace period. Uses `create_before_destroy` lifecycle |
| `aws_autoscaling_policy` | Target tracking on `ASGAverageCPUUtilization` at 70% |

### RDS Module

| Resource | Description |
|---|---|
| `aws_security_group` | Allows inbound TCP 5432 **only from the ASG security group**. Egress explicitly denied (empty CIDR list) — the database never initiates outbound connections |
| `aws_db_subnet_group` | Groups the private subnets for RDS placement |
| `aws_db_parameter_group` | PostgreSQL 15 parameter group enforcing `rds.force_ssl = 1`, `password_encryption = scram-sha-256`, `log_connections = 1`, `log_disconnections = 1` |
| `aws_db_instance` | PostgreSQL 15, gp3 encrypted storage (20 GB, autoscales to 100 GB), `publicly_accessible = false`, 7-day backup retention, configurable multi-AZ, auto minor version upgrades enabled |

## Security

### Network Security

**Layered security groups** — Each tier only accepts traffic from the tier directly above it, referenced by security group ID (not CIDR):

```
Internet (0.0.0.0/0)
  │
  ├── TCP 80 ───→  ALB Security Group
  ├── TCP 443 ──→  ALB Security Group
  │
  ALB SG ────────── TCP 80 ──→  ASG Security Group
                                   │
                    ASG SG ──────── TCP 5432 ──→  RDS Security Group
```

Using security group IDs instead of CIDRs means rules stay valid even as ALB IP addresses change across AZs. No resource in the VPC can reach the ASG or RDS except through the defined chain.

**Restricted egress** — Each security group's outbound rules are scoped to the minimum needed. ALB can only reach ASG on port 80. ASG can reach the internet on 443/53 (for package updates) and RDS on 5432. The RDS security group has an explicit empty egress block — the database cannot initiate any outbound connections.

**VPC Flow Logs** — Each VPC captures `REJECT` traffic to a CloudWatch Log Group. This provides visibility into denied connection attempts (port scans, misconfigurations, unauthorized access). Retention is configurable per environment (14 days for dev/staging, 90 days for prod).

### Compute Security

**IMDSv2 enforced** — The launch template sets `http_tokens = "required"` with a hop limit of 1, blocking SSRF-based credential theft via the EC2 metadata service. The user data script uses token-based IMDSv2 requests to fetch instance metadata.

**Private placement** — EC2 instances run in private subnets with no public IP addresses. They reach the internet only through the NAT Gateway for outbound package updates.

### Database Security

**SSL enforcement** — A custom RDS parameter group sets `rds.force_ssl = 1`, rejecting any unencrypted client connections.

**scram-sha-256 passwords** — The parameter group sets `password_encryption = scram-sha-256`, replacing the weaker md5 default. This prevents password hash interception from being useful for authentication replay attacks.

**Connection auditing** — `log_connections` and `log_disconnections` are enabled, providing an audit trail of who connects to the database and when.

**Encrypted storage** — gp3 volumes use AWS-managed encryption at rest. The database is not publicly accessible.

**Credential management** — `db_username` and `db_password` are marked `sensitive = true` and are never stored in `terraform.tfvars`. They are passed at runtime via `TF_VAR_db_username` and `TF_VAR_db_password` environment variables. The password variable enforces a minimum length of 16 characters.

**Prod safeguards** — Production RDS has `deletion_protection = true` and `skip_final_snapshot = false`, ensuring a final snapshot is taken before any destroy and preventing accidental deletion.

### Load Balancer Security

**Invalid header rejection** — `drop_invalid_header_fields = true` on the ALB mitigates HTTP request smuggling attacks by dropping requests with malformed headers.

**Access logging** — ALB access logs are shipped to a dedicated S3 bucket (`myproject-alb-access-logs-<ACCOUNT_ID>`) with SSE-S3 encryption, versioning, all public access blocked, and a 90-day lifecycle expiration policy. Logs are prefixed by environment name for easy filtering.

### CI/CD Security

**OIDC federation** — The GitHub Actions plan job authenticates to AWS using OpenID Connect, eliminating static IAM access keys. GitHub's OIDC provider issues a short-lived token that is exchanged for temporary AWS credentials scoped to a dedicated `github-actions-terraform-plan` IAM role. The trust policy is scoped to a specific repository.

**SHA-pinned actions** — Every GitHub Action (`actions/checkout`, `hashicorp/setup-terraform`, `actions/github-script`, `aws-actions/configure-aws-credentials`) is pinned to a full 40-character commit SHA rather than a mutable version tag. This prevents supply chain attacks where a compromised tag could point to malicious code (ref: CVE-2025-30066).

**No persisted credentials** — All checkout steps set `persist-credentials: false` so the `GITHUB_TOKEN` is not written to the git config on the runner, reducing the blast radius if a subsequent step is compromised.

**Dependabot** — GitHub Dependabot monitors the GitHub Actions ecosystem weekly and opens PRs when pinned action SHAs have newer versions available.

### Supply Chain Security

**Exact provider pinning** — The AWS provider is pinned to `= 5.100.0` (not a range) to ensure all environments use the identical provider binary.

**Provider lock file** — `.terraform.lock.hcl` is committed to version control with checksums for `linux_amd64`, `darwin_amd64`, and `windows_amd64` platforms. Terraform verifies the provider binary against these checksums at init time, detecting any tampering or supply chain substitution.

### Sensitive File Protection

The `.gitignore` blocks `*.tfvars` (which contain environment-specific values including bucket names and instance sizes), `*.tfstate` files, and crash logs. Only `*.tfvars.example` templates are tracked, containing placeholder values for onboarding.

## Environment Configuration

All three environments use identical module code. They differ only through their `terraform.tfvars` values:

| Property | Dev | Staging | Prod |
|---|---|---|---|
| **VPC CIDR** | `10.0.0.0/16` | `10.1.0.0/16` | `10.2.0.0/16` |
| **Public subnets** | `10.0.1.0/24`, `10.0.2.0/24` | `10.1.1.0/24`, `10.1.2.0/24` | `10.2.1.0/24`, `10.2.2.0/24` |
| **Private subnets** | `10.0.10.0/24`, `10.0.11.0/24` | `10.1.10.0/24`, `10.1.11.0/24` | `10.2.10.0/24`, `10.2.11.0/24` |
| **Availability Zones** | `us-east-1a`, `us-east-1b` | `us-east-1a`, `us-east-1b` | `us-east-1a`, `us-east-1b` |
| **EC2 instance type** | `t3.micro` | `t3.small` | `t3.medium` |
| **ASG min / max / desired** | 1 / 3 / 2 | 1 / 3 / 2 | 2 / 5 / 3 |
| **RDS instance class** | `db.t3.micro` | `db.t3.micro` | `db.t3.small` |
| **RDS Multi-AZ** | `false` | `false` | `true` |
| **Flow Log retention** | 14 days | 14 days | 90 days |
| **Deletion protection** | `false` | `false` | `true` |
| **Skip final snapshot** | `true` | `true` | `false` |

Non-overlapping CIDR ranges (`10.0.x`, `10.1.x`, `10.2.x`) allow these VPCs to be peered in the future without address conflicts.

## Remote State Configuration

State is stored in S3 with DynamoDB locking. Each environment writes to a separate state key so they are fully isolated from each other.

| Setting | Value |
|---|---|
| **S3 bucket** | `terraform-multi-env-state-<ACCOUNT_ID>` |
| **DynamoDB lock table** | `terraform-multi-env-lock` |
| **Region** | `us-east-1` |
| **Encryption** | Enabled |
| **Dev state key** | `dev/terraform.tfstate` |
| **Staging state key** | `staging/terraform.tfstate` |
| **Prod state key** | `prod/terraform.tfstate` |

Backend configuration lives in each environment's `backend.tf`, separate from `main.tf`. The `backend` block cannot use variables or locals, so isolating it keeps `main.tf` focused on infrastructure logic.

## Terraform and Provider Versions

Defined in each environment's `main.tf`:

```hcl
terraform {
  required_version = ">= 1.7.0, < 2.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "= 5.100.0"
    }
  }
}
```

## Prerequisites

1. **AWS CLI** installed and configured (`aws configure`) with credentials that have permissions for VPC, EC2, ELB, RDS, S3, DynamoDB, IAM, and CloudWatch Logs
2. **Terraform** >= 1.7.0, < 2.0
3. **S3 bucket** `terraform-multi-env-state-<ACCOUNT_ID>` in `us-east-1` for remote state
4. **DynamoDB table** `terraform-multi-env-lock` in `us-east-1` with partition key `LockID` (String)
5. **S3 bucket** `myproject-alb-access-logs-<ACCOUNT_ID>` in `us-east-1` with an ELB service principal bucket policy, SSE-S3 encryption, public access blocked, and versioning enabled
6. **GitHub OIDC** identity provider in IAM and `github-actions-terraform-plan` role (for CI/CD)
7. **GNU Make** (optional, for Makefile commands)

## How to Deploy

### Using the Makefile

```bash
# Deploy dev
make init-dev
make plan-dev
make apply-dev

# Deploy staging
make init-staging
make plan-staging
make apply-staging

# Deploy prod
make init-prod
make plan-prod
make apply-prod

# Tear down (prod has an extra safety confirmation prompt)
make destroy-dev
make destroy-staging
make destroy-prod
```

### Manual deployment

```bash
cd environments/dev
terraform init
terraform plan
terraform apply

# When done
terraform destroy
```

### All Makefile Targets

| Command | What it does |
|---|---|
| `make help` | Lists all available targets with descriptions |
| `make fmt` | Runs `terraform fmt -recursive` across the entire project |
| `make fmt-check` | Checks formatting without modifying files |
| `make validate` | Runs `terraform init -backend=false` then `terraform validate` for dev, staging, and prod |
| `make init-{env}` | `terraform init` for the specified environment |
| `make plan-{env}` | `terraform plan` for the specified environment |
| `make apply-{env}` | `terraform apply` for the specified environment |
| `make destroy-{env}` | `terraform destroy` for the specified environment |

`make destroy-prod` prints a warning and requires typing `yes` before proceeding.

## Outputs

After `terraform apply`, these values are printed:

| Output | Description |
|---|---|
| `vpc_id` | The ID of the VPC created for this environment |
| `public_subnet_ids` | List of public subnet IDs |
| `private_subnet_ids` | List of private subnet IDs |
| `nat_gateway_id` | ID of the NAT Gateway used by private subnets for outbound traffic |
| `alb_dns_name` | DNS name of the ALB — open in a browser to see the nginx page showing the project name, environment, and instance ID |
| `rds_endpoint` | PostgreSQL connection endpoint in `host:port` format |

## CI/CD Pipeline

The GitHub Actions workflow at `.github/workflows/terraform.yml` triggers on:
- **Pull requests** to `main` (when files in `modules/`, `environments/`, or `*.tf` change)
- **Pushes** to `main` (same path filters)

### Jobs

| Job | When it runs | What it does |
|---|---|---|
| **Terraform Format Check** | Every trigger | Runs `terraform fmt -check -recursive` |
| **Terraform Validate** | Every trigger | Runs `terraform init -backend=false` then `terraform validate` for each environment (dev, staging, prod) via a matrix strategy |
| **Terraform Plan** | Pull requests only | Runs after fmt and validate pass. Authenticates via OIDC, runs `terraform plan` for each environment, and posts the plan output as a PR comment |

### AWS Authentication (OIDC)

The plan job authenticates to AWS using **OpenID Connect (OIDC) federation** — no static IAM keys are stored in GitHub. GitHub's OIDC provider issues a short-lived token that is exchanged for temporary AWS credentials scoped to the `github-actions-terraform-plan` IAM role.

| Setting | Value |
|---|---|
| **IAM Role** | `github-actions-terraform-plan` |
| **Trust policy** | Scoped to `repo:<GITHUB_ORG>/<REPO_NAME>:*` |
| **Permissions** | Read-only for VPC, EC2, ELB, ASG, RDS, IAM, CloudWatch Logs; read/write for the S3 state bucket and DynamoDB lock table |

**Required GitHub repository variable:** Set `AWS_ACCOUNT_ID` in your repository's Settings > Secrets and variables > Actions > Variables tab. This is used to construct the IAM role ARN at runtime so the account ID is not hardcoded in the workflow file.

## Estimated Monthly Costs (us-east-1, on-demand pricing)

| Resource | Dev | Staging | Prod |
|---|---|---|---|
| NAT Gateway | ~$32 | ~$32 | ~$32 |
| ALB | ~$16 | ~$16 | ~$16 |
| EC2 (ASG instances) | ~$15 (2x t3.micro) | ~$30 (2x t3.small) | ~$94 (3x t3.medium) |
| RDS PostgreSQL | ~$13 (db.t3.micro, single-AZ) | ~$13 (db.t3.micro, single-AZ) | ~$50 (db.t3.small, multi-AZ) |
| Elastic IP | ~$4 | ~$4 | ~$4 |
| **Estimated total** | **~$80/mo** | **~$95/mo** | **~$196/mo** |

Destroy dev and staging when not in use (`make destroy-dev`) to avoid charges. For sustained prod workloads, Reserved Instances for EC2 and RDS can reduce costs 30-40%.

## Tagging Strategy

Every resource is tagged using a `common_tags` local in each module:

| Tag | Value | Source |
|---|---|---|
| `Environment` | `dev`, `staging`, or `prod` | `var.environment` |
| `Project` | `myproject` | `var.project_name` |
| `ManagedBy` | `terraform` | Hardcoded in each module |
| `Name` | `{project_name}-{environment}-{resource}` | Per resource (e.g. `myproject-dev-alb`) |

The AWS provider block also applies `Environment`, `Project`, and `ManagedBy` as default tags to every resource.

## Design Decisions

**Modular architecture** — Each infrastructure layer (VPC, ALB, ASG, RDS) is an independent module in `modules/`. Environments consume the same module source and differ only through `terraform.tfvars`. This prevents configuration drift and makes it trivial to add a fourth environment.

**Cross-module security group rules** — The ALB needs to know the ASG's security group ID for egress, and the ASG needs the ALB's security group ID for ingress. Rather than creating a circular dependency between modules, egress rules that cross module boundaries are defined as standalone `aws_security_group_rule` resources in each environment's `main.tf`. This keeps modules self-contained while allowing the security chain to be fully locked down.

**Separate state per environment** — Each environment writes to a different S3 key within the same bucket. A `terraform destroy` in dev cannot affect staging or prod. DynamoDB locking prevents concurrent modifications to the same environment.

**Backend in its own file** — The `backend` block cannot use variables or locals, so isolating it in `backend.tf` keeps `main.tf` focused on infrastructure logic.

**Single NAT Gateway** — One NAT Gateway in the first public subnet serves both private subnets, saving ~$32/mo per additional gateway. For production HA, a second NAT Gateway in the second AZ could be added.

**Multi-AZ RDS only in prod** — Multi-AZ roughly doubles the RDS cost. Dev and staging set `multi_az = false` because downtime there is acceptable. Prod sets `multi_az = true` for automatic failover.

**`create_before_destroy` on compute resources** — The launch template and ASG use this lifecycle so that new instances launch before old ones terminate during updates, preventing downtime.

**AMI lookup via data source** — Instead of hardcoding an AMI ID (which is region-specific and becomes outdated), the ASG module uses `data.aws_ami` to find the latest Amazon Linux 2023 AMI at plan time.

**Credentials via environment variables** — Database credentials are never stored in version control. Pass them at plan/apply time via `TF_VAR_db_username` and `TF_VAR_db_password`, or integrate with AWS Secrets Manager. Both variables are marked `sensitive = true` so their values are redacted from plan and apply output.

## Lessons Learned

**Security groups are more powerful than NACLs for this use case.** Referencing security group IDs instead of CIDR blocks for inter-tier rules means the rules are always correct regardless of IP changes. This is especially important for ALBs, which distribute traffic across multiple AZs and don't have stable IP addresses.

**OIDC federation eliminates an entire class of CI/CD risk.** Static IAM keys stored in GitHub Secrets are long-lived, shared across all workflows, and difficult to rotate. OIDC tokens are scoped to a single workflow run, expire automatically, and can be restricted to specific repositories and branches via the trust policy. The setup is more complex initially, but the ongoing security posture is significantly better.

**Pin GitHub Actions by SHA, not tag.** Mutable tags like `v4` can be force-pushed to point at arbitrary commits. The tj-actions/changed-files supply chain attack (CVE-2025-30066) demonstrated this risk — a compromised tag injected credential-harvesting code into thousands of repositories. Pinning to a full commit SHA makes the reference immutable.

**IMDSv2 should be the default on every EC2 instance.** The original instance metadata service (IMDSv1) is vulnerable to SSRF attacks — if an application has any server-side request forgery bug, an attacker can reach `169.254.169.254` and steal the instance's IAM role credentials. IMDSv2 requires a PUT request with a TTL-limited token before any metadata can be retrieved, which SSRF exploits cannot perform. Setting `http_tokens = "required"` with a hop limit of 1 blocks this attack vector entirely.

**Terraform module circular dependencies require architectural decisions.** When module A needs an output from module B and module B needs an output from module A, you can't just wire them together. The solution is to separate the cross-cutting concerns (security group egress rules) into standalone resources at the environment level, keeping each module self-contained.

**Provider supply chain matters.** Pinning the AWS provider to an exact version (`= 5.100.0`) combined with committing `.terraform.lock.hcl` with multi-platform checksums ensures that every developer and CI runner uses the identical provider binary. A range constraint like `~> 5.0` could silently pull a newer version that introduces breaking changes or, in a worst case, a compromised release.
