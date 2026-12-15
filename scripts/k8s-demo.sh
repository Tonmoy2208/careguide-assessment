#!/usr/bin/env bash
# kind demo: deploy 0.1.0, roll out 0.2.0 under load, then rollout undo.
# output goes to docs/k8s-demo.log. needs docker, kind, kubectl
set -euo pipefail

CLUSTER="${CLUSTER:-devops-task}"
NS=devops-task
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LOG="$ROOT/docs/k8s-demo.log"

for bin in docker kind kubectl; do
  command -v "$bin" >/dev/null || { echo "missing dependency: $bin" >&2; exit 1; }
done

run() { printf '\n$ %s\n' "$*"; "$@"; }

main() {
  if ! grep -qx "$CLUSTER" <<<"$(kind get clusters)"; then
    run kind create cluster --name "$CLUSTER" --config "$ROOT/k8s/kind-config.yaml"
  fi

  echo "== build and load two versions"
  run docker build -q --build-arg VERSION=0.1.0 -t devops-task:0.1.0 "$ROOT"
  run docker build -q --build-arg VERSION=0.2.0 -t devops-task:0.2.0 "$ROOT"
  run kind load docker-image devops-task:0.1.0 devops-task:0.2.0 --name "$CLUSTER"

  echo "== metrics-server (needed by the HPA; kind kubelets use self-signed certs)"
  run kubectl apply -f https://github.com/kubernetes-sigs/metrics-server/releases/latest/download/components.yaml
  run kubectl -n kube-system patch deploy metrics-server --type=json \
    -p '[{"op":"add","path":"/spec/template/spec/containers/0/args/-","value":"--kubelet-insecure-tls"}]'

  echo "== deploy v0.1.0"
  run kubectl apply -k "$ROOT/k8s"
  echo '$ kubectl create secret generic devops-task-secret --from-literal=EXAMPLE_API_KEY=<random>  (value not logged)'
  kubectl -n "$NS" create secret generic devops-task-secret \
    --from-literal=EXAMPLE_API_KEY="$(openssl rand -hex 16)" --dry-run=client -o yaml | kubectl apply -f -
  run kubectl -n "$NS" rollout status deploy/devops-task --timeout=120s
  run kubectl -n "$NS" get deploy,pods,svc,hpa,pdb

  echo "== start load generator (outside the restricted namespace); counts non-200 responses"
  kubectl delete pod loadgen --ignore-not-found --wait=true >/dev/null
  kubectl run loadgen --image=curlimages/curl:8.11.1 --restart=Never --command -- sh -c '
    ok=0; bad=0; i=0
    while [ $i -lt 600 ]; do
      c=$(curl -s -o /dev/null -w "%{http_code}" --max-time 2 http://devops-task.devops-task.svc/ || echo 000)
      if [ "$c" = 200 ]; then ok=$((ok+1)); else bad=$((bad+1)); fi
      i=$((i+1)); sleep 0.1
    done
    echo "RESULT ok=$ok bad=$bad"'
  kubectl wait --for=condition=Ready pod/loadgen --timeout=60s

  echo "== rolling update to v0.2.0 under load"
  run kubectl -n "$NS" set image deploy/devops-task app=devops-task:0.2.0
  run kubectl -n "$NS" rollout status deploy/devops-task --timeout=120s
  run kubectl -n "$NS" rollout history deploy/devops-task

  echo "== rollback"
  run kubectl -n "$NS" rollout undo deploy/devops-task
  run kubectl -n "$NS" rollout status deploy/devops-task --timeout=120s
  run kubectl -n "$NS" get deploy devops-task -o jsonpath='{.spec.template.spec.containers[0].image}{"\n"}'

  echo "== load generator result (bad must be 0 for a zero-downtime rollout)"
  kubectl wait --for=jsonpath='{.status.phase}'=Succeeded pod/loadgen --timeout=120s || true
  run kubectl logs loadgen
  kubectl delete pod loadgen --wait=false >/dev/null
}

mkdir -p "$ROOT/docs"
main 2>&1 | tee "$LOG"
