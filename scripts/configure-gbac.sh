#!/usr/bin/env bash
set -euo pipefail

NAMESPACE="redpanda"
KEYCLOAK_IP=$(kubectl get svc keycloak -n keycloak -o jsonpath='{.status.loadBalancer.ingress[0].ip}')
KEYCLOAK_URL="http://$KEYCLOAK_IP"
REALM="redpanda"

rpk_exec() {
  kubectl exec redpanda-0 -n "$NAMESPACE" -c redpanda -- rpk "$@" \
    -X user=admin -X pass=admin-secret -X sasl.mechanism=SCRAM-SHA-256
}

echo "=== Step 1: Configure OIDC on Redpanda ==="

# Use external Keycloak IP so the issuer in tokens matches the discovery URL.
# If the broker discovers via internal DNS, the issuer will be the internal hostname,
# but tokens issued via the browser flow use the external IP as issuer — causing a mismatch.
rpk_exec cluster config set oidc_discovery_url "${KEYCLOAK_URL}/realms/${REALM}/.well-known/openid-configuration"
rpk_exec cluster config set oidc_token_audience "redpanda"
rpk_exec cluster config set oidc_group_claim_path '$.groups'

echo "Enabling OAUTHBEARER SASL mechanism..."
rpk_exec cluster config set sasl_mechanisms '["SCRAM","OAUTHBEARER"]'

echo "OIDC configured."

echo ""
echo "=== Step 2: Configure Console OIDC ==="

JWT_KEY=$(python3 -c "import secrets; print(secrets.token_hex(32))")

kubectl patch redpanda redpanda -n "$NAMESPACE" --type merge -p '
{
  "spec": {
    "clusterSpec": {
      "console": {
        "enabled": true,
        "console": {
          "authentication": {
            "jwtSigningKey": "'"$JWT_KEY"'",
            "oidc": {
              "enabled": true,
              "issuerUrl": "'"$KEYCLOAK_URL"'/realms/'"$REALM"'",
              "clientId": "redpanda-console",
              "clientSecret": "console-secret"
            }
          }
        }
      }
    }
  }
}'

echo "Waiting for Console to restart with OIDC..."
sleep 15

echo ""
echo "=== Step 3: Expose Console via LoadBalancer ==="
kubectl apply -f - <<'EOF'
apiVersion: v1
kind: Service
metadata:
  name: console-lb
  namespace: redpanda
spec:
  type: LoadBalancer
  selector:
    app.kubernetes.io/instance: redpanda
    app.kubernetes.io/name: console
  ports:
    - port: 80
      targetPort: 8080
EOF

echo "Waiting for Console LoadBalancer IP..."
until kubectl get svc console-lb -n "$NAMESPACE" -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null | grep -q .; do
  sleep 5
done
CONSOLE_IP=$(kubectl get svc console-lb -n "$NAMESPACE" -o jsonpath='{.status.loadBalancer.ingress[0].ip}')
echo "Console available at: http://$CONSOLE_IP"

echo ""
echo "=== Step 4: Create topics ==="
rpk_exec topic create analytics-events -p 3 -r 3
rpk_exec topic create analytics-metrics -p 3 -r 3
rpk_exec topic create platform-logs -p 3 -r 3
rpk_exec topic create platform-config -p 3 -r 3

echo "Producing sample data..."
for topic in analytics-events analytics-metrics platform-logs platform-config; do
  for i in $(seq 1 10); do
    echo "{\"source\":\"$topic\",\"id\":$i}"
  done | kubectl exec -i redpanda-0 -n "$NAMESPACE" -c redpanda -- rpk topic produce "$topic" \
    -X user=admin -X pass=admin-secret -X sasl.mechanism=SCRAM-SHA-256
  echo "  $topic: 10 messages"
done

echo ""
echo "=== Step 5: Create RBAC roles ==="
rpk_exec security role create analytics-reader
rpk_exec security role create platform-admin

echo ""
echo "=== Step 6: Assign ACLs to roles ==="

# analytics-reader: read + describe on analytics-* topics
rpk_exec security acl create --allow-principal RedpandaRole:analytics-reader \
  --operation read,describe --topic 'analytics-' --resource-pattern-type prefixed

# analytics-reader: describe cluster (needed for Console to function)
rpk_exec security acl create --allow-principal RedpandaRole:analytics-reader \
  --operation describe --cluster

# analytics-reader: read consumer groups (for Console)
rpk_exec security acl create --allow-principal RedpandaRole:analytics-reader \
  --operation read,describe --group '*' --resource-pattern-type literal

# platform-admin: full access to all topics
rpk_exec security acl create --allow-principal RedpandaRole:platform-admin \
  --operation all --topic '*' --resource-pattern-type literal

# platform-admin: full cluster access
rpk_exec security acl create --allow-principal RedpandaRole:platform-admin \
  --operation all --cluster

# platform-admin: full consumer group access
rpk_exec security acl create --allow-principal RedpandaRole:platform-admin \
  --operation all --group '*' --resource-pattern-type literal

echo ""
echo "=== Step 7: Assign groups to roles ==="
# Group assignment requires the v2 Admin API (rpk doesn't support Group: principals yet)
kubectl exec redpanda-0 -n "$NAMESPACE" -c redpanda -- curl -s \
  -u admin:admin-secret \
  -X POST 'http://localhost:9644/redpanda.core.admin.v2.SecurityService/AddRoleMembers' \
  -H 'Content-Type: application/json' \
  -d '{"roleName": "analytics-reader", "members": [{"group": {"name": "analytics"}}]}'
echo "  Group:analytics → analytics-reader"

kubectl exec redpanda-0 -n "$NAMESPACE" -c redpanda -- curl -s \
  -u admin:admin-secret \
  -X POST 'http://localhost:9644/redpanda.core.admin.v2.SecurityService/AddRoleMembers' \
  -H 'Content-Type: application/json' \
  -d '{"roleName": "platform-admin", "members": [{"group": {"name": "platform"}}]}'
echo "  Group:platform → platform-admin"

echo ""
echo "=== Step 8: Verify configuration ==="
echo ""
echo "Roles:"
rpk_exec security role list
echo ""
echo "ACLs:"
rpk_exec security acl list
echo ""
echo "Topics:"
rpk_exec topic list

echo ""
echo "=== GBAC configuration complete ==="
echo ""
echo "Run scripts/demo.sh for demo instructions."
