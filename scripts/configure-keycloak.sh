#!/usr/bin/env bash
set -euo pipefail

KEYCLOAK_IP=$(kubectl get svc keycloak -n keycloak -o jsonpath='{.status.loadBalancer.ingress[0].ip}')
KEYCLOAK_URL="http://$KEYCLOAK_IP"
ADMIN_USER="admin"
ADMIN_PASS="admin"
REALM="redpanda"

echo "=== Configuring Keycloak at $KEYCLOAK_URL ==="

# Get admin token
echo "Getting admin token..."
ADMIN_TOKEN=$(curl -s -X POST "$KEYCLOAK_URL/realms/master/protocol/openid-connect/token" \
  -H "Content-Type: application/x-www-form-urlencoded" \
  -d "username=$ADMIN_USER" \
  -d "password=$ADMIN_PASS" \
  -d "grant_type=password" \
  -d "client_id=admin-cli" | python3 -c "import json,sys; print(json.load(sys.stdin)['access_token'])")

KC="curl -s -H 'Authorization: Bearer $ADMIN_TOKEN' -H 'Content-Type: application/json'"

echo ""
echo "=== Creating realm: $REALM ==="
curl -s -o /dev/null -w "%{http_code}" -X POST "$KEYCLOAK_URL/admin/realms" \
  -H "Authorization: Bearer $ADMIN_TOKEN" \
  -H "Content-Type: application/json" \
  -d '{
    "realm": "'"$REALM"'",
    "enabled": true,
    "accessTokenLifespan": 3600
  }'
echo " (realm created)"

echo ""
echo "=== Creating client: redpanda-console ==="
# Use wildcard redirect URI initially — updated by configure-gbac.sh once Console LB IP is known
curl -s -o /dev/null -X POST "$KEYCLOAK_URL/admin/realms/$REALM/clients" \
  -H "Authorization: Bearer $ADMIN_TOKEN" \
  -H "Content-Type: application/json" \
  -d '{
    "clientId": "redpanda-console",
    "enabled": true,
    "protocol": "openid-connect",
    "publicClient": false,
    "secret": "console-secret",
    "redirectUris": ["*"],
    "webOrigins": ["*"],
    "directAccessGrantsEnabled": true,
    "standardFlowEnabled": true
  }'
echo "  Created (secret: console-secret)"

echo ""
echo "=== Creating client: redpanda (for Kafka OIDC) ==="
curl -s -o /dev/null -X POST "$KEYCLOAK_URL/admin/realms/$REALM/clients" \
  -H "Authorization: Bearer $ADMIN_TOKEN" \
  -H "Content-Type: application/json" \
  -d '{
    "clientId": "redpanda",
    "enabled": true,
    "protocol": "openid-connect",
    "publicClient": true,
    "directAccessGrantsEnabled": true,
    "standardFlowEnabled": false
  }'
echo "  Created (public client)"

echo ""
echo "=== Adding group membership mapper to redpanda-console client ==="
# Get client internal ID
CONSOLE_CLIENT_ID=$(curl -s "$KEYCLOAK_URL/admin/realms/$REALM/clients?clientId=redpanda-console" \
  -H "Authorization: Bearer $ADMIN_TOKEN" | python3 -c "import json,sys; print(json.load(sys.stdin)[0]['id'])")

curl -s -o /dev/null -X POST "$KEYCLOAK_URL/admin/realms/$REALM/clients/$CONSOLE_CLIENT_ID/protocol-mappers/models" \
  -H "Authorization: Bearer $ADMIN_TOKEN" \
  -H "Content-Type: application/json" \
  -d '{
    "name": "group-membership",
    "protocol": "openid-connect",
    "protocolMapper": "oidc-group-membership-mapper",
    "config": {
      "full.path": "false",
      "id.token.claim": "true",
      "access.token.claim": "true",
      "claim.name": "groups",
      "userinfo.token.claim": "true"
    }
  }'
echo "  Group membership mapper added (claim: groups)"

echo "  Adding audience mapper (includes 'redpanda' in aud claim)..."
curl -s -o /dev/null -X POST "$KEYCLOAK_URL/admin/realms/$REALM/clients/$CONSOLE_CLIENT_ID/protocol-mappers/models" \
  -H "Authorization: Bearer $ADMIN_TOKEN" \
  -H "Content-Type: application/json" \
  -d '{
    "name": "redpanda-audience",
    "protocol": "openid-connect",
    "protocolMapper": "oidc-audience-mapper",
    "config": {
      "included.custom.audience": "redpanda",
      "id.token.claim": "false",
      "access.token.claim": "true",
      "lightweight.claim": "false",
      "introspection.token.claim": "true"
    }
  }'
echo "  Audience mapper added"

# Also add mapper to the redpanda client
REDPANDA_CLIENT_ID=$(curl -s "$KEYCLOAK_URL/admin/realms/$REALM/clients?clientId=redpanda" \
  -H "Authorization: Bearer $ADMIN_TOKEN" | python3 -c "import json,sys; print(json.load(sys.stdin)[0]['id'])")

curl -s -o /dev/null -X POST "$KEYCLOAK_URL/admin/realms/$REALM/clients/$REDPANDA_CLIENT_ID/protocol-mappers/models" \
  -H "Authorization: Bearer $ADMIN_TOKEN" \
  -H "Content-Type: application/json" \
  -d '{
    "name": "group-membership",
    "protocol": "openid-connect",
    "protocolMapper": "oidc-group-membership-mapper",
    "config": {
      "full.path": "false",
      "id.token.claim": "true",
      "access.token.claim": "true",
      "claim.name": "groups",
      "userinfo.token.claim": "true"
    }
  }'
echo "  Group membership mapper added to redpanda client"

echo ""
echo "=== Creating groups ==="
curl -s -o /dev/null -X POST "$KEYCLOAK_URL/admin/realms/$REALM/groups" \
  -H "Authorization: Bearer $ADMIN_TOKEN" \
  -H "Content-Type: application/json" \
  -d '{"name": "analytics"}'
echo "  Created: analytics"

curl -s -o /dev/null -X POST "$KEYCLOAK_URL/admin/realms/$REALM/groups" \
  -H "Authorization: Bearer $ADMIN_TOKEN" \
  -H "Content-Type: application/json" \
  -d '{"name": "platform"}'
echo "  Created: platform"

# Get group IDs
ANALYTICS_GROUP_ID=$(curl -s "$KEYCLOAK_URL/admin/realms/$REALM/groups?search=analytics" \
  -H "Authorization: Bearer $ADMIN_TOKEN" | python3 -c "import json,sys; print(json.load(sys.stdin)[0]['id'])")
PLATFORM_GROUP_ID=$(curl -s "$KEYCLOAK_URL/admin/realms/$REALM/groups?search=platform" \
  -H "Authorization: Bearer $ADMIN_TOKEN" | python3 -c "import json,sys; print(json.load(sys.stdin)[0]['id'])")

echo ""
echo "=== Creating users ==="

# Create alice (analytics group)
curl -s -o /dev/null -X POST "$KEYCLOAK_URL/admin/realms/$REALM/users" \
  -H "Authorization: Bearer $ADMIN_TOKEN" \
  -H "Content-Type: application/json" \
  -d '{
    "username": "alice",
    "email": "alice@example.com",
    "enabled": true,
    "emailVerified": true,
    "credentials": [{"type": "password", "value": "alice", "temporary": false}]
  }'
ALICE_ID=$(curl -s "$KEYCLOAK_URL/admin/realms/$REALM/users?username=alice" \
  -H "Authorization: Bearer $ADMIN_TOKEN" | python3 -c "import json,sys; print(json.load(sys.stdin)[0]['id'])")
curl -s -o /dev/null -X PUT "$KEYCLOAK_URL/admin/realms/$REALM/users/$ALICE_ID/groups/$ANALYTICS_GROUP_ID" \
  -H "Authorization: Bearer $ADMIN_TOKEN"
echo "  Created: alice (password: alice, group: analytics)"

# Create bob (platform group)
curl -s -o /dev/null -X POST "$KEYCLOAK_URL/admin/realms/$REALM/users" \
  -H "Authorization: Bearer $ADMIN_TOKEN" \
  -H "Content-Type: application/json" \
  -d '{
    "username": "bob",
    "email": "bob@example.com",
    "enabled": true,
    "emailVerified": true,
    "credentials": [{"type": "password", "value": "bob", "temporary": false}]
  }'
BOB_ID=$(curl -s "$KEYCLOAK_URL/admin/realms/$REALM/users?username=bob" \
  -H "Authorization: Bearer $ADMIN_TOKEN" | python3 -c "import json,sys; print(json.load(sys.stdin)[0]['id'])")
curl -s -o /dev/null -X PUT "$KEYCLOAK_URL/admin/realms/$REALM/users/$BOB_ID/groups/$PLATFORM_GROUP_ID" \
  -H "Authorization: Bearer $ADMIN_TOKEN"
echo "  Created: bob (password: bob, group: platform)"

echo ""
echo "=== Keycloak configuration complete ==="
echo ""
echo "Realm:    $REALM"
echo "Issuer:   $KEYCLOAK_URL/realms/$REALM"
echo "Users:    alice (analytics), bob (platform)"
echo ""
echo "Next: Run scripts/configure-gbac.sh"
