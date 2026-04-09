#!/usr/bin/env bash
set -euo pipefail

KEYCLOAK_IP=$(kubectl get svc keycloak -n keycloak -o jsonpath='{.status.loadBalancer.ingress[0].ip}')
CONSOLE_IP=$(kubectl get svc console-lb -n redpanda -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null || echo "pending")

cat <<EOF

╔═══════════════════════════════════════════════════════════╗
║           Redpanda GBAC Demo — Ready to Go                ║
╚═══════════════════════════════════════════════════════════╝

URLS
────
  Keycloak Admin:    http://$KEYCLOAK_IP/admin/master/console/
  Redpanda Console:  http://$CONSOLE_IP  (port 80 → 8080)

KEYCLOAK ADMIN
──────────────
  Username: admin
  Password: admin

DEMO USERS
──────────
  alice / alice  — Group: analytics
                   Can see: analytics-events, analytics-metrics
                   Cannot see: platform-logs, platform-config

  bob / bob      — Group: platform
                   Can see: all topics (full read/write)

DEMO FLOW
─────────
  1. Open Redpanda Console in your browser
  2. Log in as alice (alice / alice)
     → Notice: only analytics-events and analytics-metrics are visible
     → platform-logs and platform-config are not accessible

  3. Log out, log in as bob (bob / bob)
     → Notice: all 4 topics are visible with full access

  4. LIVE CHANGE: Add alice to the platform group
     → Open Keycloak Admin (switch realm to "redpanda" in top-left dropdown)
     → Users → alice → Groups → Join Group → platform
     → Log out of Console, log back in as alice
     → Now alice can see all 4 topics

  5. ROLLBACK: Remove alice from the platform group
     → Keycloak Admin → Users → alice → Groups → Leave "platform"
     → Re-login → alice is back to analytics-only access

HOW IT WORKS
────────────
  Keycloak → OIDC token includes "groups" claim → Redpanda extracts
  Group:analytics and Group:platform from the token → matches against
  RBAC role assignments → ACLs on the role determine topic access.

  No Redpanda configuration changes needed when group membership changes.
  Everything is driven by the identity provider.

EOF
