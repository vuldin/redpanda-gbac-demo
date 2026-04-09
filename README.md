# Redpanda Group Based Access Control (GBAC) Demo

Demonstrates Redpanda's GBAC feature (v26.1+) using Keycloak as the OIDC identity provider. Shows how OIDC group memberships automatically map to Redpanda RBAC roles, controlling which topics users can see and access in Redpanda Console — with no Redpanda configuration changes when group membership changes.

## Architecture

```
┌──────────────┐     OIDC      ┌──────────────┐
│   Keycloak   │◄─────────────►│   Redpanda   │
│  (OIDC IdP)  │               │   Console    │
│              │               │              │
│  Users:      │     OIDC      │  Login via   │
│  - alice     │◄─────────────►│  Keycloak    │
│  - bob       │               └──────┬───────┘
│              │                      │
│  Groups:     │               ┌──────┴───────┐
│  - analytics │               │   Redpanda   │
│  - platform  │               │   Cluster    │
└──────────────┘               │              │
                               │  GBAC:       │
                               │  analytics → read analytics-* topics
                               │  platform  → read/write all topics
                               └──────────────┘
```

## How GBAC Works

1. A user logs into Redpanda Console via Keycloak (OIDC)
2. Keycloak issues a JWT containing a `groups` claim (e.g., `["analytics"]`)
3. Redpanda extracts the group names from the token using `oidc_group_claim_path`
4. The extracted groups are matched against `Group:<name>` principals in RBAC role assignments
5. The role's ACLs determine what the user can access

When group membership changes in Keycloak, the next login automatically reflects the new permissions — no Redpanda configuration changes needed.

## Demo Flow

1. **Log in as alice** (analytics group) → sees only `analytics-events` and `analytics-metrics`
2. **Log in as bob** (platform group) → sees all 4 topics with full access
3. **Add alice to the platform group** in Keycloak → re-login → alice now sees all topics
4. **Remove alice from platform** → re-login → back to analytics-only access

## Prerequisites

- GCP project with GKE API enabled
- [gcloud](https://cloud.google.com/sdk/docs/install) CLI authenticated with `gke-gcloud-auth-plugin`
- [terraform](https://developer.hashicorp.com/terraform/install) v1.0+
- [kubectl](https://kubernetes.io/docs/tasks/tools/)
- [helm](https://helm.sh/docs/intro/install/) v3

## Quick Start

```bash
# 1. Provision GKE + deploy Keycloak + Redpanda
./scripts/setup.sh

# 2. Configure Keycloak realm, users, groups
./scripts/configure-keycloak.sh

# 3. Configure topics, RBAC roles, ACLs, and group assignments
./scripts/configure-gbac.sh

# 4. Get demo URLs and instructions
./scripts/demo.sh

# 5. Tear down
./scripts/teardown.sh
```

## Setup Details

The setup provisions:

- **GKE cluster** with a system node pool (operator, cert-manager, Keycloak) and a dedicated Redpanda node pool (3x `e2-standard-4`)
- **Keycloak** (Bitnami Helm chart) as the OIDC identity provider, exposed via LoadBalancer
- **Redpanda** (3 brokers via operator) with SASL + OIDC authentication
- **Redpanda Console** with OIDC login pointing to Keycloak

### Keycloak Configuration

| Resource | Details |
|---|---|
| Realm | `redpanda` |
| Client (Console) | `redpanda-console` (confidential, secret: `console-secret`) |
| Client (Kafka) | `redpanda` (public) |
| Group mapper | `groups` claim in access tokens (flat, not full path) |
| Audience mapper | Adds `redpanda` to the `aud` claim (required for broker token validation) |
| Users | `alice` (analytics group), `bob` (platform group) |

### GBAC Configuration

| Role | Group | Permissions |
|---|---|---|
| `analytics-reader` | `Group:analytics` | Read + describe on `analytics-*` topics (prefixed) |
| `platform-admin` | `Group:platform` | Full access to all topics |

### Topics

| Topic | Purpose |
|---|---|
| `analytics-events` | Visible to analytics + platform |
| `analytics-metrics` | Visible to analytics + platform |
| `platform-logs` | Visible to platform only |
| `platform-config` | Visible to platform only |

## Key Redpanda Configuration

```bash
# OIDC — use the external Keycloak URL so the issuer in tokens matches the discovery URL.
# If you use the internal K8s DNS, the issuer will mismatch tokens issued via browser flow.
rpk cluster config set oidc_discovery_url "http://<keycloak-external-ip>/realms/redpanda/.well-known/openid-configuration"
rpk cluster config set oidc_token_audience "redpanda"
rpk cluster config set oidc_group_claim_path '$.groups'

# Enable OAUTHBEARER alongside SCRAM (required for OIDC token-based Kafka auth)
rpk cluster config set sasl_mechanisms '["SCRAM","OAUTHBEARER"]'

# Create role and assign ACLs
rpk security role create analytics-reader
rpk security acl create --allow-principal RedpandaRole:analytics-reader \
  --operation read,describe --topic 'analytics-' --resource-pattern-type prefixed

# Assign group to role (requires v2 Admin API — rpk doesn't support Group: principals yet)
curl -u admin:admin-secret \
  -X POST 'http://localhost:9644/redpanda.core.admin.v2.SecurityService/AddRoleMembers' \
  -H 'Content-Type: application/json' \
  -d '{"roleName": "analytics-reader", "members": [{"group": {"name": "analytics"}}]}'
```

### Important configuration notes

- **OAUTHBEARER must be explicitly enabled** — Redpanda only enables SCRAM by default. Without OAUTHBEARER in `sasl_mechanisms`, Console can authenticate via OIDC but fails to connect to the Kafka API.
- **Audience mapper required in Keycloak** — Keycloak tokens default to `aud: "account"`. Redpanda validates `oidc_token_audience`, so an audience mapper must add `"redpanda"` to the `aud` claim.
- **OIDC discovery URL must use the external Keycloak address** — The issuer in browser-issued tokens uses the external URL. If the broker discovers via internal K8s DNS, the issuer won't match and token validation fails.
- **Group role assignment uses the v2 Admin API** — `rpk security role assign` doesn't yet support `Group:` principals. Use the `AddRoleMembers` endpoint directly.

## Versions

| Component | Version |
|---|---|
| Redpanda | v26.1.2 |
| Redpanda Operator | v26.1.2 |
| Keycloak | 26.0 (official `quay.io/keycloak/keycloak`) |
| GKE | default |

## Files

| File | Description |
|---|---|
| `terraform/main.tf` | GKE cluster with system + Redpanda node pools |
| `k8s/operator-values.yaml` | Redpanda operator Helm values |
| `k8s/redpanda-cr.yaml` | Redpanda CR with SASL auth and Console |
| `k8s/keycloak.yaml` | Keycloak deployment manifest (official image) |
| `scripts/setup.sh` | Provision GKE + deploy all components |
| `scripts/configure-keycloak.sh` | Create Keycloak realm, clients, mappers, users, groups |
| `scripts/configure-gbac.sh` | Configure OIDC, OAUTHBEARER, Console, topics, RBAC roles, ACLs |
| `scripts/demo.sh` | Print demo URLs and walkthrough instructions |
| `scripts/teardown.sh` | Destroy GKE cluster |

## Adapting for Other Identity Providers

| Setting | Keycloak (this demo) | Okta | Azure Entra ID |
|---|---|---|---|
| `oidc_discovery_url` | `.../realms/redpanda/.well-known/openid-configuration` | `https://<domain>/oauth2/default/.well-known/openid-configuration` | `https://login.microsoftonline.com/<tenant>/v2.0/.well-known/openid-configuration` |
| `oidc_group_claim_path` | `$.groups` | `$.groups` | `$.groups` (requires app registration config) |
| Console `issuerUrl` | `http://<keycloak>/realms/redpanda` | `https://<domain>/oauth2/default` | `https://login.microsoftonline.com/<tenant>/v2.0` |
| Group format in token | `["analytics", "platform"]` | `["analytics", "platform"]` | Group object IDs (need display name mapping) |
