#!/usr/bin/env bash
# Argo Rollouts on top of the Istio lab: a good release promotes, a bad one aborts back to 100/0.
set -euo pipefail
cd "$(dirname "$0")/.."
ISTIO=1.24.2; ARGO=v1.10.2
case "$(uname -s)-$(uname -m)" in
  Darwin-arm64) PLATFORM=osx-arm64 ;; Darwin-x86_64) PLATFORM=osx-amd64 ;; Linux-x86_64) PLATFORM=linux-amd64 ;; Linux-aarch64) PLATFORM=linux-arm64 ;;
  *) echo "unsupported platform"; exit 1 ;;
esac
mkdir -p .cache
if [ ! -x ".cache/istio-$ISTIO/bin/istioctl" ]; then
  f="istioctl-$ISTIO-$PLATFORM.tar.gz"
  curl -fsSL -o ".cache/$f" "https://github.com/istio/istio/releases/download/$ISTIO/$f"
  curl -fsSL -o ".cache/$f.sha256" "https://github.com/istio/istio/releases/download/$ISTIO/$f.sha256"
  (cd .cache && echo "$(cut -d' ' -f1 "$f.sha256")  $f" | shasum -a 256 -c -)
  mkdir -p ".cache/istio-$ISTIO/bin" && tar -xzf ".cache/$f" -C ".cache/istio-$ISTIO/bin"
fi
export PATH="$PWD/.cache/istio-$ISTIO/bin:$PATH"
NS=shop-rollout
weights() { kubectl -n $NS get vs web-r -o jsonpath='{.spec.http[0].route[*].weight}'; }
phase() { kubectl -n $NS get rollout web-r -o jsonpath='{.status.phase}'; }
wait_phase() { for _ in $(seq 1 90); do [ "$(phase)" = "$1" ] && return 0; sleep 4; done; echo "timeout waiting for $1, got $(phase)"; return 1; }

kind delete cluster --name rollout-lab >/dev/null 2>&1 || true
kind create cluster --name rollout-lab --config mesh/kind.yaml --wait 120s >/dev/null
istioctl install --set profile=minimal -y >/dev/null
kubectl apply -f "https://raw.githubusercontent.com/istio/istio/$ISTIO/samples/addons/prometheus.yaml" >/dev/null
kubectl create ns argo-rollouts >/dev/null
kubectl apply --server-side -n argo-rollouts -f "https://github.com/argoproj/argo-rollouts/releases/download/$ARGO/install.yaml" >/dev/null
kubectl -n argo-rollouts rollout status deploy/argo-rollouts --timeout=180s >/dev/null
kubectl -n istio-system rollout status deploy/prometheus --timeout=180s >/dev/null
kubectl apply -f mesh/rollout/app.yaml >/dev/null
kubectl apply -f mesh/rollout/rollout.yaml >/dev/null
kubectl -n $NS rollout status deploy/client --timeout=240s >/dev/null
wait_phase Healthy
echo "baseline weights (stable canary): $(weights)"

# steady traffic so Prometheus has samples for the analysis
kubectl -n $NS exec deploy/client -c curl -- sh -c 'while true; do curl -s -o /dev/null http://web-r:5678/; sleep 0.2; done' >/dev/null 2>&1 &
LOAD=$!; trap 'kill $LOAD 2>/dev/null || true' EXIT

echo "--- good release: v2"
kubectl -n $NS patch rollout web-r --type json -p '[{"op":"replace","path":"/spec/template/spec/containers/0/args/0","value":"-text=v2"}]' >/dev/null
sleep 25; echo "mid-rollout weights: $(weights)"
wait_phase Healthy
echo "after v2 weights: $(weights)"
[ "$(weights)" = "100 0" ]

echo "--- bad release: always returns 500"
kubectl -n $NS patch rollout web-r --type json -p '[{"op":"replace","path":"/spec/template/spec/containers/0","value":{"name":"echo","image":"python:3.12-alpine","command":["python","-c"],"args":["import http.server as h\nclass H(h.BaseHTTPRequestHandler):\n    def do_GET(self):\n        self.send_response(500); self.end_headers()\n    def log_message(self,*a): pass\nh.HTTPServer((\"\",5678),H).serve_forever()"],"ports":[{"containerPort":5678}]}}]' >/dev/null
wait_phase Degraded
echo "after abort weights: $(weights)"
[ "$(weights)" = "100 0" ]
kubectl -n $NS get analysisrun --no-headers
echo "ROLLOUT PASS"
