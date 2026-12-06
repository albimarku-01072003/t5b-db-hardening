SHELL := /bin/sh
PWSH := $(shell command -v pwsh 2>/dev/null || echo powershell)

.PHONY: all cluster baseline hardened ablation summary demo-sync test clean

all: baseline hardened summary

cluster:
	$(PWSH) -NoProfile -ExecutionPolicy Bypass -File ./infra/setup-cluster.ps1

baseline:
	$(PWSH) -NoProfile -ExecutionPolicy Bypass -File ./run-all.ps1 -Phase BaselineOnly

hardened:
	$(PWSH) -NoProfile -ExecutionPolicy Bypass -File ./run-phase4.ps1

ablation:
	$(PWSH) -NoProfile -ExecutionPolicy Bypass -File ./tests/performance/run-ablation.ps1

summary:
	$(PWSH) -NoProfile -ExecutionPolicy Bypass -File ./audit/analyze-results.ps1

test:
	$(PWSH) -NoProfile -ExecutionPolicy Bypass -Command "Invoke-Pester -Path ./audit/run-cis-audit.tests.ps1 -Output Detailed"

demo-sync:
	$(PWSH) -NoProfile -ExecutionPolicy Bypass -File ./infra/sync-network-for-demo.ps1

clean:
	kubectl delete namespace db-baseline db-hardened --ignore-not-found
