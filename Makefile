# Entry points for the database platform.
#
# Every validation target uses the same flags as .github/workflows/ci.yml, so a
# green `make ci` here is a green pipeline there. When one changes, change both.

SHELL := /usr/bin/env bash
.SHELLFLAGS := -eu -o pipefail -c
.DEFAULT_GOAL := help

TERRAFORM ?= terraform
TFLINT    ?= tflint
PYTHON    ?= python3
AWS       ?= aws

# The root plus every module, validated in its own right so a fault is reported
# against the module that owns it. Discovered rather than listed, so a new module
# is covered the moment it exists.
MODULE_DIRS := $(sort $(dir $(wildcard modules/*/versions.tf)))
TF_DIRS     := . $(patsubst %/,%,$(MODULE_DIRS))

.PHONY: help init fmt fmt-check validate lint test ci plan deploy \
        failover-test drill-status alarms outputs destroy clean

help: ## Show this help
	@echo "Database platform targets:"
	@grep -hE '^[a-zA-Z_-]+:.*?## .*$$' $(MAKEFILE_LIST) \
	  | awk 'BEGIN {FS = ":.*?## "}; {printf "  \033[36m%-16s\033[0m %s\n", $$1, $$2}'
	@echo ""
	@echo "Variables: TERRAFORM, TFLINT, PYTHON, AWS, EXECUTION"

# ---------------------------------------------------------------------------
# Validation — identical to the pipeline
# ---------------------------------------------------------------------------

init: ## Initialise the root and every module (no backend)
	@for dir in $(TF_DIRS); do \
	  echo "==> init $$dir"; \
	  $(TERRAFORM) -chdir=$$dir init -backend=false -input=false; \
	done

fmt: ## Rewrite every file into canonical form
	$(TERRAFORM) fmt -recursive

fmt-check: ## Fail if anything is not canonically formatted
	$(TERRAFORM) fmt -check -diff -recursive

validate: fmt-check ## Format, initialise and validate every directory
	@for dir in $(TF_DIRS); do \
	  echo "==> validate $$dir"; \
	  $(TERRAFORM) -chdir=$$dir init -backend=false -input=false; \
	  $(TERRAFORM) -chdir=$$dir validate; \
	done

lint: ## Lint the root and every module; warnings do not fail
	$(TFLINT) --recursive --minimum-failure-severity=error

test: ## Lint, byte-compile and run the offline drill suite
	flake8 --select=E9,F63,F7,F82 --show-source .
	git ls-files '*.py' | xargs -r -n1 $(PYTHON) -m py_compile
	pytest tests -q

ci: lint test validate ## Every gate, in pipeline order

# ---------------------------------------------------------------------------
# Deployment
# ---------------------------------------------------------------------------

plan: ## Show what applying would change
	$(TERRAFORM) plan

deploy: ## Apply the configuration
	$(TERRAFORM) apply

outputs: ## Print every output as JSON
	$(TERRAFORM) output -json

# ---------------------------------------------------------------------------
# Operating
# ---------------------------------------------------------------------------

failover-test: ## Start a failover drill now, outside its schedule
	@arn="$$($(TERRAFORM) output -raw failover_drill_state_machine_arn)"; \
	if [ -z "$$arn" ] || [ "$$arn" = "null" ]; then \
	  echo "No drill is deployed. Set enable_failover_drills and apply."; exit 1; \
	fi; \
	armed="$$($(TERRAFORM) output -raw failover_drill_armed)"; \
	echo "Drill armed: $$armed"; \
	if [ "$$armed" != "true" ]; then \
	  echo "Unarmed: every step will run except the promotion."; \
	fi; \
	$(AWS) stepfunctions start-execution \
	  --state-machine-arn "$$arn" \
	  --name "manual-$$(date -u +%Y%m%dT%H%M%SZ)" \
	  --query executionArn --output text

drill-status: ## Status of a drill execution: make drill-status EXECUTION=<arn>
	@if [ -z "$(EXECUTION)" ]; then \
	  echo "Set EXECUTION to the ARN printed by 'make failover-test'."; exit 1; \
	fi
	$(AWS) stepfunctions describe-execution --execution-arn "$(EXECUTION)" \
	  --query '{status:status,started:startDate,stopped:stopDate,output:output}'

alarms: ## Which alarms exist, and which coverage is missing
	@echo "== Alarms not created =="
	@$(TERRAFORM) output -json alarms_not_created
	@echo "== Drill alarms =="
	@$(TERRAFORM) output -json failover_drill_alarm_names

# ---------------------------------------------------------------------------
# Teardown
# ---------------------------------------------------------------------------

destroy: ## Destroy the deployment
	@echo "Deletion protection and a vault holding recovery points will both refuse."
	@echo "Clearing either is a deliberate decision — see docs/ha-runbook.md."
	$(TERRAFORM) destroy

clean: ## Remove local Terraform and Python working files
	find . -type d -name .terraform -prune -exec rm -rf {} +
	find . -type d -name __pycache__ -prune -exec rm -rf {} +
	find . -type d -name .pytest_cache -prune -exec rm -rf {} +
	rm -f .terraform.lock.hcl modules/*/.terraform.lock.hcl
