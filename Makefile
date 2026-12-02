.DEFAULT_GOAL := help
SHELL := /bin/bash

### AKS ###
ARM_TEMPLATE_TAG = 1.1.10
RG_TAGS = {"Product" : "Access Your Teaching Qualifications"}
REGION = UK South
SERVICE_NAME = access-your-teaching-qualifications
SERVICE_SHORT = aytq
DOCKER_REPOSITORY = ghcr.io/dfe-digital/access-your-teaching-qualifications
### AKS ###

##############################################################################
# Postgres tools variable definitions
##############################################################################
DEPLOYMENT_NAME=${SERVICE_NAME}-${CONFIG}
DB_TOOLS_POD_NAME=${DEPLOYMENT_NAME}-postgres-db-tools-pod
# Should we look this up from state? Need to account for 1st use if we do that.
BACKUP_STORAGE_ACCOUNT_NAME=${RESOURCE_NAME_PREFIX}${SERVICE_SHORT}dbbkp${CONFIG_SHORT}sa
# We could (and should?) use a release version or tag or commit SHA for the postgres-tools scripts, but for now we will just use master.
POSTGRES_TOOLS_REF ?= master
POSTGRES_TOOLS_REPOSITORY ?= https://github.com/DFE-Digital/github-actions.git
POSTGRES_TOOLS_CACHE_DIR ?= $(CURDIR)/tmp/postgres-tools-$(POSTGRES_TOOLS_REF)
POSTGRES_TOOLS_SCRIPTS_DIR = $(POSTGRES_TOOLS_CACHE_DIR)/postgres-tools/scripts
export POSTGRES_TOOLS_REF POSTGRES_TOOLS_REPOSITORY POSTGRES_TOOLS_CACHE_DIR POSTGRES_TOOLS_SCRIPTS_DIR
##############################################################################

.PHONY: help
help: ## Show this help
	@grep -E '^[a-zA-Z\.\-]+:.*?## .*$$' $(MAKEFILE_LIST) | awk 'BEGIN {FS = ":.*?## "}; {printf "\033[36m%-30s\033[0m %s\n", $$1, $$2}'

ci: ## Run in automation environment
	$(eval DISABLE_PASSCODE=true)
	$(eval AUTO_APPROVE=-auto-approve)
	$(eval SP_AUTH=true)
	$(eval SKIP_AZURE_LOGIN=true)

set-azure-account: ## Set the Azure account based on environment settings
	[ "${SKIP_AZURE_LOGIN}" != "true" ] && az account set -s ${AZURE_SUBSCRIPTION} || true

.PHONY: review
review: test-cluster ## Setup review environment for AKS
	$(if ${PR_NUMBER},,$(error Missing PR_NUMBER))
	$(eval ENVIRONMENT=pr-${PR_NUMBER})
	$(eval include global_config/review.sh)

.PHONY: test
test: test-cluster
	$(eval include global_config/test.sh)

.PHONY: preprod
preprod: test-cluster
	$(eval include global_config/preprod.sh)

.PHONY: production
production: production-cluster
	$(eval include global_config/production.sh)

.PHONY: domains
domains:
	$(eval include global_config/domains.sh)

# make qa railsc
.PHONY: railsc
railsc: get-cluster-credentials
	$(eval CONFIG_FILE=terraform/application/config/$(CONFIG).tfvars.json)
	$(if $(wildcard $(CONFIG_FILE)),,$(error Config file $(CONFIG_FILE) not found))
	$(eval NAMESPACE=$(shell jq -r '.namespace // empty' $(CONFIG_FILE)))
	$(if $(NAMESPACE),,$(error Namespace not found in $(CONFIG_FILE)))
	@echo "Using namespace: $(NAMESPACE)"
	@echo "Environment: $(CONFIG)"
	kubectl -n $(NAMESPACE) exec -ti deployment/access-your-teaching-qualifications-$(ENVIRONMENT) -- rails c

# make production railstask TASK=pii:verify
# make production railstask WORKER=1 TASK=pii:re_encrypt
# Quote the task when it takes an argument, or zsh reads the brackets as a glob:
#   make production railstask WORKER=1 TASK='pii:re_encrypt[User,12345]'
# WORKER=1 targets the sidekiq deployment, for when the web one is scaled to zero.
# No -t: this is a batch job, and a TTY mangles output you are teeing to a file.
.PHONY: railstask
railstask: get-cluster-credentials
	$(eval CONFIG_FILE=terraform/application/config/$(CONFIG).tfvars.json)
	$(if $(wildcard $(CONFIG_FILE)),,$(error Config file $(CONFIG_FILE) not found))
	$(eval NAMESPACE=$(shell jq -r '.namespace // empty' $(CONFIG_FILE)))
	$(if $(NAMESPACE),,$(error Namespace not found in $(CONFIG_FILE)))
	$(if $(TASK),,$(error TASK not set. e.g. make production railstask TASK=pii:verify))
	$(eval DEPLOYMENT=access-your-teaching-qualifications-$(ENVIRONMENT)$(if $(WORKER),-worker,))
	@echo "Using namespace: $(NAMESPACE)"
	@echo "Deployment: $(DEPLOYMENT)"
	@echo "Task: $(TASK)"
	kubectl -n $(NAMESPACE) exec -i deployment/$(DEPLOYMENT) -- bundle exec rails $(TASK)

bin/konduit.sh:
	curl -s https://raw.githubusercontent.com/DFE-Digital/teacher-services-cloud/main/scripts/konduit.sh -o bin/konduit.sh \
		&& chmod +x bin/konduit.sh

composed-variables: ## Compose variables needed for deployments
	$(eval RESOURCE_GROUP_NAME=${AZURE_RESOURCE_PREFIX}-${SERVICE_SHORT}-${CONFIG_SHORT}-rg)
	$(eval KEYVAULT_NAMES='("${AZURE_RESOURCE_PREFIX}-${SERVICE_SHORT}-${CONFIG_SHORT}-app-kv", "${AZURE_RESOURCE_PREFIX}-${SERVICE_SHORT}-${CONFIG_SHORT}-inf-kv")')
	$(eval STORAGE_ACCOUNT_NAME=${AZURE_RESOURCE_PREFIX}${SERVICE_SHORT}${CONFIG_SHORT}tfsa)
	$(eval LOG_ANALYTICS_WORKSPACE_NAME=${AZURE_RESOURCE_PREFIX}-${SERVICE_SHORT}-${CONFIG_SHORT}-log)

.PHONY: vendor-modules
vendor-modules:
	rm -rf terraform/application/vendor/modules
	git -c advice.detachedHead=false clone --depth=1 --single-branch --branch ${TERRAFORM_MODULES_TAG} https://github.com/DFE-Digital/terraform-modules.git terraform/application/vendor/modules/aks

terraform-init: composed-variables vendor-modules set-azure-account ## Initialize terraform for AKS
	$(if ${DOCKER_IMAGE_TAG}, , $(eval DOCKER_IMAGE_TAG=main))

	terraform -chdir=terraform/application init -upgrade -reconfigure \
		-backend-config=resource_group_name=${RESOURCE_GROUP_NAME} \
		-backend-config=storage_account_name=${STORAGE_ACCOUNT_NAME} \
		-backend-config=key=${ENVIRONMENT}_kubernetes.tfstate

	$(eval export TF_VAR_environment=${ENVIRONMENT})
	$(eval export TF_VAR_azure_resource_prefix=${AZURE_RESOURCE_PREFIX})
	$(eval export TF_VAR_config=${CONFIG})
	$(eval export TF_VAR_config_short=${CONFIG_SHORT})
	$(eval export TF_VAR_service_name=${SERVICE_NAME})
	$(eval export TF_VAR_service_short=${SERVICE_SHORT})
	$(eval export TF_VAR_docker_image=${DOCKER_REPOSITORY}:${DOCKER_IMAGE_TAG})
	$(eval export TF_VAR_resource_group_name=${RESOURCE_GROUP_NAME})

terraform-plan: terraform-init ## Plan terraform changes for AKS
	terraform -chdir=terraform/application plan ${DETAILED_EXITCODE} -var-file "config/${CONFIG}.tfvars.json"

terraform-apply: terraform-init ## Apply terraform changes for AKS
	terraform -chdir=terraform/application apply -var-file "config/${CONFIG}.tfvars.json" ${AUTO_APPROVE}

terraform-destroy: terraform-init ## Destroy terraform resources for AKS
	terraform -chdir=terraform/application destroy -var-file "config/${CONFIG}.tfvars.json" ${AUTO_APPROVE}

test-cluster: ## Set up the test cluster variables for AKS
	$(eval CLUSTER_RESOURCE_GROUP_NAME=s189t01-tsc-ts-rg)
	$(eval CLUSTER_NAME=s189t01-tsc-test-aks)

production-cluster: ## Set up the production cluster variables for AKS
	$(eval CLUSTER_RESOURCE_GROUP_NAME=s189p01-tsc-pd-rg)
	$(eval CLUSTER_NAME=s189p01-tsc-production-aks)

set-what-if: ## Set the 'what-if' option for ARM deployment validation
	$(eval WHAT_IF=--what-if)

arm-deployment: composed-variables set-azure-account ## Deploy ARM resources
	$(if ${DISABLE_KEYVAULTS},, $(eval KV_ARG=keyVaultNames=${KEYVAULT_NAMES}))
	$(if ${ENABLE_KV_DIAGNOSTICS}, $(eval KV_DIAG_ARG=enableDiagnostics=${ENABLE_KV_DIAGNOSTICS} logAnalyticsWorkspaceName=${LOG_ANALYTICS_WORKSPACE_NAME}),)

	az deployment sub create --name "resourcedeploy-tsc-$(shell date +%Y%m%d%H%M%S)" \
		-l "${REGION}" --template-uri "https://raw.githubusercontent.com/DFE-Digital/tra-shared-services/${ARM_TEMPLATE_TAG}/azure/resourcedeploy.json" \
		--parameters "resourceGroupName=${RESOURCE_GROUP_NAME}" 'tags=${RG_TAGS}' \
		"tfStorageAccountName=${STORAGE_ACCOUNT_NAME}" "tfStorageContainerName=terraform-state" \
		${KV_ARG} \
		${KV_DIAG_ARG} \
		"enableKVPurgeProtection=${KV_PURGE_PROTECTION}" \
		${WHAT_IF}

deploy-arm-resources: arm-deployment ## Validate ARM resource deployment. Usage: make domains validate-arm-resources

validate-arm-resources: set-what-if arm-deployment ## Validate ARM resource deployment. Usage: make domains validate-arm-resources

get-cluster-credentials: set-azure-account ## Get AKS cluster credentials
	az aks get-credentials --overwrite-existing -g ${CLUSTER_RESOURCE_GROUP_NAME} -n ${CLUSTER_NAME}
	kubelogin convert-kubeconfig -l $(if ${AAD_LOGIN_METHOD},${AAD_LOGIN_METHOD},azurecli)

.PHONY: vendor-domain-infra-modules
vendor-domain-infra-modules:
	rm -rf terraform/domains/infrastructure/vendor/modules/domains
	$(eval include global_config/domains.sh)
	git -c advice.detachedHead=false clone --depth=1 --single-branch --branch ${TERRAFORM_MODULES_TAG} https://github.com/DFE-Digital/terraform-modules.git terraform/domains/infrastructure/vendor/modules/domains

domains-infra-init: domains composed-variables vendor-domain-infra-modules set-azure-account
	terraform -chdir=terraform/domains/infrastructure init -reconfigure -upgrade \
		-backend-config=resource_group_name=${RESOURCE_GROUP_NAME} \
		-backend-config=storage_account_name=${STORAGE_ACCOUNT_NAME} \
		-backend-config=key=domains_infrastructure.tfstate

domains-infra-plan: domains domains-infra-init  ## Terraform plan for DNS infrastructure (DNS zone and front door). Usage: make domains-infra-plan
	terraform -chdir=terraform/domains/infrastructure plan ${DETAILED_EXITCODE} -var-file config/zones.tfvars.json

domains-infra-apply: domains domains-infra-init  ## Terraform apply for DNS infrastructure (DNS zone and front door). Usage: make domains-infra-apply
	terraform -chdir=terraform/domains/infrastructure apply -var-file config/zones.tfvars.json ${AUTO_APPROVE}

.PHONY: vendor-domain-modules
vendor-domain-modules:
	rm -rf terraform/domains/environment_domains/vendor/modules/domains
	git -c advice.detachedHead=false clone --depth=1 --single-branch --branch ${TERRAFORM_MODULES_TAG} https://github.com/DFE-Digital/terraform-modules.git terraform/domains/environment_domains/vendor/modules/domains

domains-init: domains composed-variables vendor-domain-modules set-azure-account
	terraform -chdir=terraform/domains/environment_domains init -upgrade -reconfigure \
		-backend-config=resource_group_name=${RESOURCE_GROUP_NAME} \
		-backend-config=storage_account_name=${STORAGE_ACCOUNT_NAME} \
		-backend-config=key=${ENVIRONMENT}.tfstate

domains-plan: domains-init  ## Terraform plan for DNS environment domains. Usage: make development domains-plan
	terraform -chdir=terraform/domains/environment_domains plan ${DETAILED_EXITCODE} -var-file config/${CONFIG}.tfvars.json

domains-apply: domains-init ## Terraform apply for DNS environment domains. Usage: make development domains-apply
	terraform -chdir=terraform/domains/environment_domains apply -var-file config/${CONFIG}.tfvars.json ${AUTO_APPROVE}

maintenance-image-push:
	$(if ${GITHUB_TOKEN},, $(error Provide a valid Github token with write:packages permissions as GITHUB_TOKEN variable))
	$(if ${MAINTENANCE_IMAGE_TAG},, $(eval export MAINTENANCE_IMAGE_TAG=$(shell date +%s)))
	docker build --platform linux/amd64 -t ghcr.io/dfe-digital/access-your-teaching-qualifications-maintenance:${MAINTENANCE_IMAGE_TAG} maintenance_page
	echo ${GITHUB_TOKEN} | docker login ghcr.io -u USERNAME --password-stdin
	docker push ghcr.io/dfe-digital/access-your-teaching-qualifications-maintenance:${MAINTENANCE_IMAGE_TAG}

maintenance-fail-over: get-cluster-credentials
	$(eval export CONFIG)
	./maintenance_page/scripts/failover.sh

enable-maintenance: maintenance-image-push maintenance-fail-over

disable-maintenance: get-cluster-credentials
	$(eval export CONFIG)
	./maintenance_page/scripts/failback.sh

##############################################################################
# DB pod related tasks for backup and restore
##############################################################################

DB_TOOLS_POD_NAME=apply-$(CONFIG)-postgres-db-tools-pod
RESTORE_SAS_PERMISSIONS=r
INTERACTIVE_SAS_PERMISSIONS=rl
BACKUP_SAS_PERMISSIONS=cw

.PHONY: postgres-tools-fetch
postgres-tools-fetch:
	@set -eu; \
	if [ -e "$$POSTGRES_TOOLS_CACHE_DIR" ] && [ ! -d "$$POSTGRES_TOOLS_CACHE_DIR/.git" ]; then \
		echo "PostgreSQL tools cache exists but is not a git checkout: $$POSTGRES_TOOLS_CACHE_DIR" >&2; exit 1; \
	fi; \
	if [ ! -d "$$POSTGRES_TOOLS_CACHE_DIR/.git" ]; then \
		git clone --no-checkout --filter=blob:none --depth=1 "$$POSTGRES_TOOLS_REPOSITORY" "$$POSTGRES_TOOLS_CACHE_DIR"; \
	fi; \
	current_ref=$$(git -C "$$POSTGRES_TOOLS_CACHE_DIR" rev-parse HEAD 2>/dev/null || true); \
	if [ "$$current_ref" != "$$POSTGRES_TOOLS_REF" ]; then \
		git -C "$$POSTGRES_TOOLS_CACHE_DIR" fetch --depth=1 origin "$$POSTGRES_TOOLS_REF"; \
	fi; \
	if [ "$$current_ref" != "$$POSTGRES_TOOLS_REF" ] || [ ! -f "$$POSTGRES_TOOLS_SCRIPTS_DIR/db-backup.sh" ]; then \
		git -C "$$POSTGRES_TOOLS_CACHE_DIR" checkout --detach "$$POSTGRES_TOOLS_REF"; \
	fi; \
	for script in common.sh cleanup-db-tools-pod.sh create-backup-secret.sh create-db-tools-pod.sh db-backup.sh db-list-backups.sh db-restore.sh db-restore-custom-target.sh; do \
		test -f "$$POSTGRES_TOOLS_SCRIPTS_DIR/$$script" || { echo "Missing PostgreSQL tools script in the pinned revision: $$script" >&2; exit 1; }; \
	done; \
	test -f "$$POSTGRES_TOOLS_CACHE_DIR/postgres-tools/templates/db-pod.yaml.tpl" || { echo "PostgreSQL tools pod template is missing from the pinned revision" >&2; exit 1; }

.PHONY: \
	aks_db_job_backup \
	aks_db_job_list_backups \
	aks_db_job_restore \
	aks_db_job_restore_custom \
	aks_db_job_interactive_new \
	aks_db_job_interactive_join \
	aks_db_job_cleanup

.NOTPARALLEL: aks_db_job_backup aks_db_job_list_backups aks_db_job_restore aks_db_job_restore_custom aks_db_job_interactive_new

aks_db_job_backup: aks_db_job_check_single_pod aks_db_job_prepare_backup aks_db_job_create_pod ## Back up the configured PostgreSQL database
	@NAMESPACE="$(NAMESPACE)" \
	DB_TOOLS_POD_NAME="$(DB_TOOLS_POD_NAME)" \
	CLEANUP_DB_TOOLS_POD=true \
	bash "$(POSTGRES_TOOLS_SCRIPTS_DIR)/db-backup.sh"

aks_db_job_list_backups: aks_db_job_check_single_pod aks_db_job_prepare_interactive aks_db_job_create_pod ## List available PostgreSQL backups
	@NAMESPACE="$(NAMESPACE)" \
	DB_TOOLS_POD_NAME="$(DB_TOOLS_POD_NAME)" \
	CLEANUP_DB_TOOLS_POD=true \
	bash "$(POSTGRES_TOOLS_SCRIPTS_DIR)/db-list-backups.sh"

aks_db_job_restore: aks_db_job_check_single_pod aks_db_job_prepare_restore aks_db_job_create_pod ## Restore a backup to the configured PostgreSQL database
	@NAMESPACE="$(NAMESPACE)" \
	DB_TOOLS_POD_NAME="$(DB_TOOLS_POD_NAME)" \
	CLEANUP_DB_TOOLS_POD=true \
	bash "$(POSTGRES_TOOLS_SCRIPTS_DIR)/db-restore.sh"

aks_db_job_restore_custom: aks_db_job_check_single_pod aks_db_job_prepare_restore aks_db_job_create_pod ## Restore a backup to a custom PostgreSQL database
	@NAMESPACE="$(NAMESPACE)" \
	DB_TOOLS_POD_NAME="$(DB_TOOLS_POD_NAME)" \
	DESTINATION_SERVER="$(DESTINATION_SERVER)" \
	DESTINATION_DATABASE="$(DESTINATION_DATABASE)" \
	CLEANUP_DB_TOOLS_POD=true \
	bash "$(POSTGRES_TOOLS_SCRIPTS_DIR)/db-restore-custom-target.sh"

aks_db_job_interactive_new: \
	aks_db_job_check_single_pod \
	aks_db_job_prepare_interactive \
	aks_db_job_create_pod \
	aks_db_job_interactive_join

aks_db_job_interactive_join:
	kubectl exec -it \
		-n $(NAMESPACE) \
		$(DB_TOOLS_POD_NAME) \
		-- /bin/bash

aks_db_job_cleanup: postgres-tools-fetch
	@NAMESPACE="$(NAMESPACE)" \
	DB_TOOLS_POD_NAME="$(DB_TOOLS_POD_NAME)" \
	bash "$(POSTGRES_TOOLS_SCRIPTS_DIR)/cleanup-db-tools-pod.sh"

##############################################################################
# Common configuration
# Notes
# date function differs mac to linux, so using python3 to get UTC time in ISO format
##############################################################################

aks_db_job_set_common_vars: get-cluster-credentials postgres-tools-fetch
	$(eval DSUFFIX=$(if $(PR_NUMBER),-pr-$(PR_NUMBER),-$(CONFIG)))
	$(eval DEPLOYMENT_NAME=${SERVICE_NAME}${DSUFFIX})
	$(eval STORAGE_ACCOUNT_NAME=${RESOURCE_NAME_PREFIX}${SERVICE_SHORT}dbbkp${CONFIG_SHORT}sa)
	$(eval CONTAINER_NAME=database-backup)
	$(eval SAS_VALID_HOURS=2)
	$(eval TODAY=$(shell date +"%F_%H%M%S"))
	$(eval EXPIRY=$(shell python3 -c 'from datetime import datetime,timedelta,timezone; print((datetime.now(timezone.utc)+timedelta(hours=$(SAS_VALID_HOURS))).strftime("%Y-%m-%dT%H:%MZ"))'))

	$(call debug,Namespace: $(NAMESPACE))
	$(call debug,Deployment: $(DEPLOYMENT_NAME))
	$(call debug,Storage Account: $(STORAGE_ACCOUNT_NAME))
	$(call debug,Container: $(CONTAINER_NAME))

##############################################################################
# Backup
##############################################################################

aks_db_job_prepare_backup: aks_db_job_set_common_vars
	$(eval JOB_NAME=postgres-backup-$(TODAY))
	$(eval BLOB_URL=https://$(STORAGE_ACCOUNT_NAME).blob.core.windows.net/$(CONTAINER_NAME)/$(JOB_NAME).sql)

	@STORAGE_ACCOUNT_NAME="$(STORAGE_ACCOUNT_NAME)" \
	CONTAINER_NAME="$(CONTAINER_NAME)" \
	NAMESPACE="$(NAMESPACE)" \
	EXPIRY="$(EXPIRY)" \
	BLOB_URL="$(BLOB_URL)" \
	SAS_PERMISSIONS="$(BACKUP_SAS_PERMISSIONS)" \
	bash "$(POSTGRES_TOOLS_SCRIPTS_DIR)/create-backup-secret.sh"

##############################################################################
# Restore
##############################################################################

aks_db_job_prepare_restore: aks_db_job_set_common_vars

	$(if $(RESTORE_FILE),,$(error Missing RESTORE_FILE))

	$(eval BLOB_URL=https://$(STORAGE_ACCOUNT_NAME).blob.core.windows.net/$(CONTAINER_NAME)/$(RESTORE_FILE))

	@STORAGE_ACCOUNT_NAME="$(STORAGE_ACCOUNT_NAME)" \
	CONTAINER_NAME="$(CONTAINER_NAME)" \
	NAMESPACE="$(NAMESPACE)" \
	EXPIRY="$(EXPIRY)" \
	BLOB_URL="$(BLOB_URL)" \
	SAS_PERMISSIONS="$(RESTORE_SAS_PERMISSIONS)" \
	bash "$(POSTGRES_TOOLS_SCRIPTS_DIR)/create-backup-secret.sh"

##############################################################################
# Interactive
##############################################################################

aks_db_job_prepare_interactive: aks_db_job_set_common_vars
	$(eval BLOB_URL=https://$(STORAGE_ACCOUNT_NAME).blob.core.windows.net/$(CONTAINER_NAME))

	@STORAGE_ACCOUNT_NAME="$(STORAGE_ACCOUNT_NAME)" \
	CONTAINER_NAME="$(CONTAINER_NAME)" \
	NAMESPACE="$(NAMESPACE)" \
	EXPIRY="$(EXPIRY)" \
	BLOB_URL="$(BLOB_URL)" \
	SAS_PERMISSIONS="$(INTERACTIVE_SAS_PERMISSIONS)" \
	bash "$(POSTGRES_TOOLS_SCRIPTS_DIR)/create-backup-secret.sh"

##############################################################################
# Pod creation
##############################################################################

aks_db_job_create_pod: postgres-tools-fetch

	$(if $(DB_TOOLS_POD_NAME),,$(error Missing DB_TOOLS_POD_NAME))

	@set -euo pipefail; \
	secret_ref_name=$$(kubectl get deployment "$(DEPLOYMENT_NAME)" -n "$(NAMESPACE)" -o json | jq -er '.spec.template.spec.containers[].envFrom[]?.secretRef?.name // empty' | head -1); \
	if [ -z "$$secret_ref_name" ]; then echo "Unable to determine SECRET_REF_NAME for $(DEPLOYMENT_NAME)" >&2; exit 1; fi; \
	SECRET_REF_NAME="$$secret_ref_name" \
	NAMESPACE="$(NAMESPACE)" \
	DB_TOOLS_POD_NAME="$(DB_TOOLS_POD_NAME)" \
	TEMPLATE_FILE="$(CURDIR)/db-pod/db-pod.yaml.tpl" \
	bash "$(POSTGRES_TOOLS_SCRIPTS_DIR)/create-db-tools-pod.sh"

##############################################################################
# Safety checks
##############################################################################

aks_db_job_check_single_pod:
	@if kubectl get pod $(DB_TOOLS_POD_NAME) -n $(NAMESPACE) >/dev/null 2>&1; then \
		echo "DB tools pod already exists."; \
		echo "Either:"; \
		echo "  make aks_db_job_interactive_join"; \
		echo "or"; \
		echo "  make aks_db_job_cleanup"; \
		exit 1; \
	fi

##############################################################################
# Export parameters to be used by Postgres tools actions
##############################################################################

.PHONY: postgres-tools-action-inputs
postgres-tools-action-inputs: ## Print resource names for the PostgreSQL tools action
	@set -eu; \
	printf 'cluster_name=%s\n' "${CLUSTER_NAME}"; \
	printf 'cluster_rg=%s\n' "${CLUSTER_RESOURCE_GROUP_NAME}"; \
	printf 'namespace=%s\n' "${NAMESPACE}"; \
	printf 'storage_account_name=%s\n' "${BACKUP_STORAGE_ACCOUNT_NAME}"; \
	printf 'deployment_name=%s\n' "${DEPLOYMENT_NAME}"; \
	printf 'db_tools_pod_name=%s\n' "${DB_TOOLS_POD_NAME}"; \
	printf 'container_name=database-backup\n'
