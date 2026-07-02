"""Per-repo provisioner (spec section 3).

Receives the GitHub org-level `repository` webhook. On `created` events for
repos generated from an approved template, provisions:

  1. slug           = first 10 hex chars of SHA-256(repository.id)
  2. state mapping  { repo_full_name -> slug } in Table Storage
  3. rg-<prefix>-<slug>                      (RG only — no VNet/subnet)
  4. app-<prefix>-<slug> Entra app registration + GitHub OIDC federated
     credential (repo:<org>/<repo>:ref:refs/heads/main) — no client secret
  5. RBAC for the app's service principal, least privilege:
       - Contributor              scoped to the per-repo RG ONLY
       - AcrPush                  on the shared ACR
       - Key Vault Secrets User   on the shared TLS cert secret only
       - Private DNS Zone Contributor on the internal zone
       - custom cert-binder role  on the shared CAE
  6. id-<prefix>-<slug> user-assigned managed identity (AcrPull) that the
     container apps use to pull images
  7. GitHub Actions repo VARIABLES (never secrets) via the GitHub App

Auth model: the function's system-assigned managed identity for ARM and
Microsoft Graph; a GitHub App (private key in Key Vault, surfaced only as an
app-setting Key Vault reference) for the GitHub API. No PATs, no client
secrets, nothing stored in this repo.
"""

import hashlib
import hmac
import json
import logging
import os
import time
import uuid

import azure.functions as func
import jwt  # PyJWT
import requests
from azure.data.tables import TableServiceClient, UpdateMode
from azure.identity import DefaultAzureCredential

app = func.FunctionApp()

ARM = "https://management.azure.com"
GRAPH = "https://graph.microsoft.com/v1.0"
GITHUB_API = "https://api.github.com"

ROLE_IDS = {
    "contributor": "b24988ac-6180-42a0-ab88-20f7382dd24c",
    "acr_push": "8311e382-0749-4cb8-b61a-304f252e45ec",
    "acr_pull": "7f951dda-4ed3-4680-a7ca-43fe172d538d",
    "kv_secrets_user": "4633458b-17de-408a-b874-0445c86b69e6",
    "private_dns_zone_contributor": "b12aa53e-6015-4669-85d0-8515ebb3ae7f",
}

_credential = DefaultAzureCredential()


def _cfg(name: str) -> str:
    value = os.environ.get(name, "")
    if not value:
        raise RuntimeError(f"missing required app setting: {name}")
    return value


def _token(scope: str) -> str:
    return _credential.get_token(scope).token


def _arm(method: str, path: str, api_version: str, body=None, ok=(200, 201, 202)):
    resp = requests.request(
        method,
        f"{ARM}{path}",
        params={"api-version": api_version},
        headers={"Authorization": f"Bearer {_token('https://management.azure.com/.default')}"},
        json=body,
        timeout=60,
    )
    if resp.status_code not in ok:
        raise RuntimeError(f"ARM {method} {path} -> {resp.status_code}: {resp.text[:500]}")
    return resp.json() if resp.text else {}


def _graph(method: str, path: str, body=None, ok=(200, 201, 204)):
    resp = requests.request(
        method,
        f"{GRAPH}{path}",
        headers={"Authorization": f"Bearer {_token('https://graph.microsoft.com/.default')}"},
        json=body,
        timeout=60,
    )
    if resp.status_code not in ok:
        raise RuntimeError(f"Graph {method} {path} -> {resp.status_code}: {resp.text[:500]}")
    return resp.json() if resp.text else {}


# ---------------------------------------------------------------------------
# Webhook entry point
# ---------------------------------------------------------------------------
@app.route(route="github/webhook", methods=["POST"], auth_level=func.AuthLevel.ANONYMOUS)
def github_webhook(req: func.HttpRequest) -> func.HttpResponse:
    body = req.get_body()

    # HMAC signature check — reject anything not signed with the shared
    # webhook secret (held in Key Vault, injected as an app setting).
    signature = req.headers.get("X-Hub-Signature-256", "")
    expected = "sha256=" + hmac.new(
        _cfg("GITHUB_WEBHOOK_SECRET").encode(), body, hashlib.sha256
    ).hexdigest()
    if not hmac.compare_digest(signature, expected):
        logging.warning("webhook rejected: bad signature")
        return func.HttpResponse("invalid signature", status_code=401)

    if req.headers.get("X-GitHub-Event") != "repository":
        return func.HttpResponse("ignored: not a repository event", status_code=200)

    payload = json.loads(body)
    if payload.get("action") != "created":
        return func.HttpResponse("ignored: not a created action", status_code=200)

    repo = payload["repository"]
    template = (repo.get("template_repository") or {}).get("full_name", "")
    allow_list = [t.strip() for t in _cfg("ALLOWED_TEMPLATE_REPOS").split(",") if t.strip()]
    if template not in allow_list:
        logging.info("rejected %s: template %r not in allow-list", repo["full_name"], template)
        return func.HttpResponse("ignored: template not approved", status_code=200)

    try:
        result = provision(repo)
    except Exception:
        logging.exception("provisioning failed for %s", repo["full_name"])
        return func.HttpResponse("provisioning failed", status_code=500)
    return func.HttpResponse(json.dumps(result), status_code=200, mimetype="application/json")


# ---------------------------------------------------------------------------
# Provisioning steps
# ---------------------------------------------------------------------------
def provision(repo: dict) -> dict:
    sub = _cfg("AZURE_SUBSCRIPTION_ID")
    prefix = _cfg("APP_PREFIX")
    location = _cfg("LOCATION")
    full_name = repo["full_name"]

    slug = compute_slug(repo["id"])
    rg_name = f"rg-{prefix}-{slug}"
    rg_id = f"/subscriptions/{sub}/resourceGroups/{rg_name}"

    store_slug_mapping(full_name, repo["id"], slug, rg_name)
    logging.info("provisioning %s -> slug %s", full_name, slug)

    # 4. Resource group only — per-repo apps get no VNet/subnet of their own.
    _arm("PUT", rg_id, "2024-03-01", {
        "location": location,
        "tags": {"github-repo": full_name, "repo-slug": slug, "managed-by": "citizen-dev-provisioner"},
    })

    # 5. App registration + OIDC federated credential (main branch only).
    app_object = ensure_app_registration(f"app-{prefix}-{slug}", full_name)
    sp_object_id = ensure_service_principal(app_object["appId"])

    # 6 + 7 + cert-binding roles. Everything least-privilege and idempotent.
    acr_id = _cfg("ACR_ID")
    cae_id = _cfg("ACA_ENVIRONMENT_ID")
    platform_rg = acr_id.split("/resourceGroups/")[1].split("/")[0]
    kv_id = (f"/subscriptions/{sub}/resourceGroups/{platform_rg}"
             f"/providers/Microsoft.KeyVault/vaults/{_cfg('PLATFORM_KEY_VAULT_NAME')}")
    dns_zone_id = (f"/subscriptions/{sub}/resourceGroups/{_cfg('DNS_ZONE_RESOURCE_GROUP')}"
                   f"/providers/Microsoft.Network/privateDnsZones/{_cfg('INTERNAL_DNS_ZONE')}")

    assign_role(rg_id, sp_object_id, builtin_role(sub, ROLE_IDS["contributor"]))
    assign_role(acr_id, sp_object_id, builtin_role(sub, ROLE_IDS["acr_push"]))
    # Cert secret only — not the whole vault.
    assign_role(f"{kv_id}/secrets/{_cfg('TLS_CERT_NAME')}", sp_object_id,
                builtin_role(sub, ROLE_IDS["kv_secrets_user"]))
    assign_role(dns_zone_id, sp_object_id, builtin_role(sub, ROLE_IDS["private_dns_zone_contributor"]))
    assign_role(cae_id, sp_object_id, _cfg("CERT_BINDER_ROLE_DEFINITION_ID"))

    # Pull identity for the container apps themselves (CI attaches it).
    identity = ensure_pull_identity(rg_id, f"id-{prefix}-{slug}", location)
    assign_role(acr_id, identity["principalId"], builtin_role(sub, ROLE_IDS["acr_pull"]))

    # 8. Repo VARIABLES via the GitHub API — no secrets are written anywhere;
    #    OIDC federation only (spec 3.2 step 9).
    variables = {
        "AZURE_CLIENT_ID": app_object["appId"],
        "AZURE_TENANT_ID": _cfg("AZURE_TENANT_ID"),
        "AZURE_SUBSCRIPTION_ID": sub,
        "AZURE_RESOURCE_GROUP": rg_name,
        "ACR_LOGIN_SERVER": _cfg("ACR_LOGIN_SERVER"),
        "ACA_ENVIRONMENT_ID": cae_id,
        "REPO_SLUG": slug,
        # Additions beyond spec 3.2 needed by the deploy workflow:
        "ACR_PULL_IDENTITY_ID": identity["id"],
        "PLATFORM_KEY_VAULT_NAME": _cfg("PLATFORM_KEY_VAULT_NAME"),
        "TLS_CERT_NAME": _cfg("TLS_CERT_NAME"),
        "INTERNAL_DNS_ZONE": _cfg("INTERNAL_DNS_ZONE"),
        "DNS_ZONE_RESOURCE_GROUP": _cfg("DNS_ZONE_RESOURCE_GROUP"),
    }
    write_repo_variables(full_name, variables)

    logging.info("provisioned %s (%s)", full_name, slug)
    return {"repo": full_name, "slug": slug, "resource_group": rg_name}


def compute_slug(repo_id) -> str:
    slug = hashlib.sha256(str(repo_id).encode()).hexdigest()[:10]
    # Container App names must start with a letter; keep length at 10.
    return slug if slug[0].isalpha() else "a" + slug[:9]


def store_slug_mapping(full_name: str, repo_id, slug: str, rg_name: str) -> None:
    service = TableServiceClient(
        endpoint=f"https://{_cfg('STATE_TABLE_ACCOUNT')}.table.core.windows.net",
        credential=_credential,
    )
    table = service.get_table_client(_cfg("STATE_TABLE_NAME"))
    table.upsert_entity(
        {
            "PartitionKey": "repo",
            "RowKey": full_name.replace("/", "__"),
            "RepoFullName": full_name,
            "RepoId": str(repo_id),
            "Slug": slug,
            "ResourceGroup": rg_name,
        },
        mode=UpdateMode.MERGE,
    )


def ensure_app_registration(display_name: str, repo_full_name: str) -> dict:
    existing = _graph(
        "GET", f"/applications?$filter=displayName eq '{display_name}'"
    ).get("value", [])
    if existing:
        app_object = existing[0]
    else:
        app_object = _graph("POST", "/applications", {
            "displayName": display_name,
            "signInAudience": "AzureADMyOrg",
        })

    fics = _graph(
        "GET", f"/applications/{app_object['id']}/federatedIdentityCredentials"
    ).get("value", [])
    if not any(f["name"] == "github-main" for f in fics):
        _graph("POST", f"/applications/{app_object['id']}/federatedIdentityCredentials", {
            "name": "github-main",
            "issuer": "https://token.actions.githubusercontent.com",
            "subject": f"repo:{repo_full_name}:ref:refs/heads/main",
            "audiences": ["api://AzureADTokenExchange"],
        })
    return app_object


def ensure_service_principal(app_id: str) -> str:
    existing = _graph(
        "GET", f"/servicePrincipals?$filter=appId eq '{app_id}'"
    ).get("value", [])
    if existing:
        return existing[0]["id"]
    return _graph("POST", "/servicePrincipals", {"appId": app_id})["id"]


def builtin_role(sub: str, role_guid: str) -> str:
    return f"/subscriptions/{sub}/providers/Microsoft.Authorization/roleDefinitions/{role_guid}"


def assign_role(scope: str, principal_id: str, role_definition_id: str) -> None:
    # Deterministic name -> idempotent PUT; 409 means it already exists.
    name = str(uuid.uuid5(uuid.NAMESPACE_URL, f"{scope}|{principal_id}|{role_definition_id}"))
    path = f"{scope}/providers/Microsoft.Authorization/roleAssignments/{name}"
    for attempt in range(6):
        resp = requests.put(
            f"{ARM}{path}",
            params={"api-version": "2022-04-01"},
            headers={"Authorization": f"Bearer {_token('https://management.azure.com/.default')}"},
            json={
                "properties": {
                    "principalId": principal_id,
                    "roleDefinitionId": role_definition_id,
                    "principalType": "ServicePrincipal",
                }
            },
            timeout=60,
        )
        if resp.status_code in (200, 201, 409):
            return
        # Newly created principals take a moment to replicate.
        if resp.status_code == 400 and "PrincipalNotFound" in resp.text:
            time.sleep(2 ** attempt)
            continue
        raise RuntimeError(f"role assignment on {scope} -> {resp.status_code}: {resp.text[:500]}")
    raise RuntimeError(f"role assignment on {scope}: principal never became visible")


def ensure_pull_identity(rg_id: str, name: str, location: str) -> dict:
    result = _arm(
        "PUT",
        f"{rg_id}/providers/Microsoft.ManagedIdentity/userAssignedIdentities/{name}",
        "2023-01-31",
        {"location": location},
    )
    return {"id": result["id"], "principalId": result["properties"]["principalId"]}


# ---------------------------------------------------------------------------
# GitHub App auth + repo variables
# ---------------------------------------------------------------------------
def github_installation_token() -> str:
    now = int(time.time())
    app_jwt = jwt.encode(
        {"iat": now - 60, "exp": now + 540, "iss": _cfg("GITHUB_APP_ID")},
        _cfg("GITHUB_APP_PRIVATE_KEY"),
        algorithm="RS256",
    )
    resp = requests.post(
        f"{GITHUB_API}/app/installations/{_cfg('GITHUB_INSTALLATION_ID')}/access_tokens",
        headers={"Authorization": f"Bearer {app_jwt}",
                 "Accept": "application/vnd.github+json"},
        timeout=30,
    )
    resp.raise_for_status()
    return resp.json()["token"]


def write_repo_variables(repo_full_name: str, variables: dict) -> None:
    headers = {
        "Authorization": f"Bearer {github_installation_token()}",
        "Accept": "application/vnd.github+json",
    }
    base = f"{GITHUB_API}/repos/{repo_full_name}/actions/variables"
    for name, value in variables.items():
        body = {"name": name, "value": str(value)}
        resp = requests.post(base, headers=headers, json=body, timeout=30)
        if resp.status_code == 409:  # already exists -> update
            resp = requests.patch(f"{base}/{name}", headers=headers, json=body, timeout=30)
        if resp.status_code not in (201, 204):
            raise RuntimeError(
                f"setting variable {name} on {repo_full_name} -> "
                f"{resp.status_code}: {resp.text[:300]}"
            )
