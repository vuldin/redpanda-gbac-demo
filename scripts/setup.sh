#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"

echo "=== Step 1: Provision GKE cluster ==="
cd "$PROJECT_DIR/terraform"
terraform init -input=false
terraform apply -auto-approve
eval "$(terraform output -raw get_credentials_command)"
cd "$PROJECT_DIR"

echo ""
echo "=== Step 2: Verify nodes ==="
kubectl get nodes -o wide

echo ""
echo "=== Step 3: Install cert-manager ==="
kubectl apply -f https://github.com/cert-manager/cert-manager/releases/latest/download/cert-manager.yaml
echo "Waiting for cert-manager..."
kubectl wait --for=condition=Available deployment/cert-manager -n cert-manager --timeout=300s
kubectl wait --for=condition=Available deployment/cert-manager-webhook -n cert-manager --timeout=300s
kubectl wait --for=condition=Available deployment/cert-manager-cainjector -n cert-manager --timeout=300s

echo ""
echo "=== Step 4: Install Keycloak ==="
kubectl create namespace keycloak --dry-run=client -o yaml | kubectl apply -f -
kubectl apply -f "$PROJECT_DIR/k8s/keycloak.yaml"

echo "Waiting for Keycloak to be ready..."
kubectl wait --for=condition=Available deployment/keycloak -n keycloak --timeout=300s

echo "Waiting for Keycloak LoadBalancer IP..."
until kubectl get svc keycloak -n keycloak -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null | grep -q .; do
  sleep 5
done
KEYCLOAK_IP=$(kubectl get svc keycloak -n keycloak -o jsonpath='{.status.loadBalancer.ingress[0].ip}')
echo "Keycloak available at: http://$KEYCLOAK_IP"

echo ""
echo "=== Step 5: Install Redpanda operator ==="
helm repo add redpanda https://charts.redpanda.com 2>/dev/null || true
helm repo update redpanda
kubectl create namespace redpanda --dry-run=client -o yaml | kubectl apply -f -
helm install redpanda-operator redpanda/operator \
  --version 26.1.2 \
  --namespace redpanda \
  --values "$PROJECT_DIR/k8s/operator-values.yaml" \
  --wait --timeout 5m

echo ""
echo "=== Step 6: Deploy Redpanda ==="
kubectl apply -f "$PROJECT_DIR/k8s/redpanda-cr.yaml"

echo "Waiting for pods to be created..."
until kubectl get pod redpanda-0 -n redpanda &>/dev/null; do
  sleep 5
  echo "  Waiting for operator to create pods..."
done

echo "Waiting for pods to be ready..."
kubectl wait --for=condition=Ready pod/redpanda-0 -n redpanda --timeout=600s
kubectl wait --for=condition=Ready pod/redpanda-1 -n redpanda --timeout=600s
kubectl wait --for=condition=Ready pod/redpanda-2 -n redpanda --timeout=600s

echo "Waiting for cluster to be healthy..."
until kubectl exec redpanda-0 -n redpanda -c redpanda -- rpk cluster health 2>/dev/null | grep -q "Healthy:.*true"; do
  sleep 5
done

echo ""
echo "=== Setup complete ==="
echo ""
echo "Keycloak: http://$KEYCLOAK_IP (admin / admin)"
echo ""
echo "Next steps:"
echo "  1. Run scripts/configure-keycloak.sh to create realm, users, and groups"
echo "  2. Run scripts/configure-gbac.sh to create topics and configure GBAC"
echo "  3. Run scripts/demo.sh for demo instructions"
