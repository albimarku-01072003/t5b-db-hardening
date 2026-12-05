.PHONY: all cluster baseline hardened clean

all: baseline hardened

cluster:
	powershell -ExecutionPolicy Bypass -File ./infra/setup-cluster.ps1

baseline:
	kubectl apply -f manifests/default/
	kubectl -n db-baseline scale deploy postgres mysql --replicas=1
	kubectl -n db-baseline rollout status deployment/postgres --timeout=180s
	kubectl -n db-baseline rollout status deployment/mysql --timeout=180s
	powershell -ExecutionPolicy Bypass -File ./audit/run-cis-audit.ps1 -Namespace db-baseline
	powershell -ExecutionPolicy Bypass -File ./tests/functional/run-functional-tests.ps1 -Namespace db-baseline
	powershell -ExecutionPolicy Bypass -File ./tests/performance/run-benchmarks.ps1 -Namespace db-baseline -Runs 5 -DurationSec 20

hardened:
	powershell -ExecutionPolicy Bypass -File ./run-phase4.ps1

clean:
	kubectl delete namespace db-baseline db-hardened --ignore-not-found
