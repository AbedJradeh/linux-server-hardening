# Run from WSL/Linux. HOST comes from the Terraform output after `make up`.
SHELL := /bin/bash
TF    := terraform -chdir=terraform
HOST   = $(shell $(TF) output -raw ipv4_address 2>/dev/null)
SSH_USER ?= deploy
E2E   := docker compose -f tests/backup-e2e/compose.yaml

.PHONY: help deps up deploy verify backup-now restore-check down lint test
help:          ## list targets
	@grep -E '^[a-z-]+:.*##' $(MAKEFILE_LIST) | awk -F':.*## ' '{printf "  %-14s %s\n", $$1, $$2}'
deps:          ## install Ansible collections
	cd ansible && ansible-galaxy collection install -r requirements.yml -p collections
up:            ## provision the VPS (Terraform)
	$(TF) init -input=false && $(TF) apply
deploy: deps   ## harden + deploy stack + backups (Ansible)
	cd ansible && ansible-playbook site.yml --ask-vault-pass
verify:        ## compliance check of the live server
	ssh $(SSH_USER)@$(HOST) 'sudo bash -s' < scripts/verify-hardening.sh
backup-now:    ## run one backup through systemd and show its log
	ssh $(SSH_USER)@$(HOST) 'sudo systemctl start pg-backup.service && sudo journalctl -u pg-backup.service -n 20 --no-pager'
restore-check: ## restore newest backup into a side DB (KEY=path to age private key; streamed, never stored)
	@test -n "$(KEY)" || { echo "usage: make restore-check KEY=backup-key.txt"; exit 2; }
	ssh $(SSH_USER)@$(HOST) "sudo pg-restore.sh --latest --identity /dev/stdin --target-db app_check_$$(date +%s)" < "$(KEY)"
down:          ## destroy the VPS (bucket backups are kept)
	$(TF) destroy
lint:          ## static checks
	terraform fmt -check -recursive terraform
	shellcheck -S warning ansible/roles/backups/files/*.sh scripts/*.sh tests/backup-e2e/run.sh
	python3 tests/check_compose.py
	cd ansible && ansible-lint site.yml
test:          ## backup/restore end-to-end against Postgres + MinIO in Docker
	$(E2E) up --build --abort-on-container-exit --exit-code-from runner; rc=$$?; $(E2E) down -v; exit $$rc
