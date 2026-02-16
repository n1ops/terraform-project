.PHONY: help \
	init-dev plan-dev apply-dev destroy-dev \
	init-staging plan-staging apply-staging destroy-staging \
	init-prod plan-prod apply-prod destroy-prod \
	fmt validate fmt-check

SHELL := /bin/bash

# -----------------------------------------------
# Help
# -----------------------------------------------
help: ## Show this help
	@grep -E '^[a-zA-Z_-]+:.*?## .*$$' $(MAKEFILE_LIST) | sort | \
		awk 'BEGIN {FS = ":.*?## "}; {printf "\033[36m%-20s\033[0m %s\n", $$1, $$2}'

# -----------------------------------------------
# Global targets
# -----------------------------------------------
fmt: ## Format all Terraform files
	terraform fmt -recursive

fmt-check: ## Check formatting without making changes
	terraform fmt -check -recursive

validate: ## Validate all environment configurations
	@for env in dev staging prod; do \
		echo "==> Validating $$env..."; \
		cd environments/$$env && terraform init -backend=false > /dev/null 2>&1 && terraform validate && cd ../..; \
	done

# -----------------------------------------------
# Dev Environment
# -----------------------------------------------
init-dev: ## Initialize dev environment
	cd environments/dev && terraform init

plan-dev: ## Plan dev environment
	cd environments/dev && terraform plan

apply-dev: ## Apply dev environment
	cd environments/dev && terraform apply

destroy-dev: ## Destroy dev environment
	cd environments/dev && terraform destroy

# -----------------------------------------------
# Staging Environment
# -----------------------------------------------
init-staging: ## Initialize staging environment
	cd environments/staging && terraform init

plan-staging: ## Plan staging environment
	cd environments/staging && terraform plan

apply-staging: ## Apply staging environment
	cd environments/staging && terraform apply

destroy-staging: ## Destroy staging environment
	cd environments/staging && terraform destroy

# -----------------------------------------------
# Prod Environment
# -----------------------------------------------
init-prod: ## Initialize prod environment
	cd environments/prod && terraform init

plan-prod: ## Plan prod environment
	cd environments/prod && terraform plan

apply-prod: ## Apply prod environment (requires confirmation)
	cd environments/prod && terraform apply

destroy-prod: ## Destroy prod environment (requires confirmation)
	@echo "WARNING: You are about to destroy PRODUCTION infrastructure."
	@read -p "Type 'yes' to continue: " confirm && [ "$$confirm" = "yes" ] || exit 1
	cd environments/prod && terraform destroy
