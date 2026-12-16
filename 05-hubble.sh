#!/usr/bin/env bash
# Enables Hubble (Cilium's flow observability) and shows live verdicts
# for the demo namespace: FORWARDED vs DROPPED (policy denied).
set -euo pipefail
export KUBECONFIG=${KUBECONFIG:-~/.kube/config-kubevirt-lab}
command -v hubble >/dev/null || brew install hubble
cilium hubble enable --ui
cilium status --wait
echo "== streaming demo flows (Ctrl+C to stop). In another tab run: cilium hubble ui"
cilium hubble port-forward >/dev/null 2>&1 &
PF=$!; trap 'kill $PF' EXIT; sleep 3
hubble observe --namespace demo --follow
