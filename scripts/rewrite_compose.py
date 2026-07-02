#!/usr/bin/env python3
"""Compose rewrite script (spec section 5). Runs in CI before deploy.

Input:  the repo's docker-compose.yml
Output: 1) a deploy-time copy of the compose file in which
           - every top-level service is renamed <repo_slug>-<service>,
             enforcing the hard Azure Container App naming constraint
             (max 32 chars, lowercase letters/numbers/hyphens, starts with a
             letter, ends alphanumeric, no consecutive hyphens; names that
             would exceed the budget are truncated and hash-suffixed),
           - `build:` blocks are replaced with the pushed ACR image reference,
           - the x-azure-* extension blocks are stripped;
        2) a JSON manifest consumed by later workflow steps: the list of
           apps (with build context, image and expose flag) and the env-var
           overrides derived from the explicit x-azure-service-refs mapping.

Env var values inside the compose file are NOT rewritten: they reference the
plain local service name only as a *default* (`${VAR:-http://backend:8080}`);
the workflow overrides the real value after deploy using the manifest.

No secrets are read or written by this script.
"""

import argparse
import hashlib
import json
import re
import sys

import yaml

MAX_APP_NAME = 32
EXPOSE_LABEL = "x-azure-expose"
SERVICE_REFS_KEY = "x-azure-service-refs"


def fail(msg: str) -> None:
    print(f"rewrite_compose: ERROR: {msg}", file=sys.stderr)
    sys.exit(1)


def sanitize_fragment(name: str) -> str:
    """Lowercase; anything outside [a-z0-9] becomes a hyphen; collapse runs."""
    frag = re.sub(r"[^a-z0-9]+", "-", name.lower()).strip("-")
    return re.sub(r"-{2,}", "-", frag)


def container_app_name(slug: str, service: str) -> str:
    slug = sanitize_fragment(slug)
    if not slug:
        fail("repo slug is empty after sanitisation")
    # Container App names must start with a letter; a SHA-256-derived slug
    # can start with a digit, so pad with a leading 'a' (kept within budget).
    if not slug[0].isalpha():
        slug = ("a" + slug)[:len(slug)]
    svc = sanitize_fragment(service)
    if not svc:
        fail(f"service name {service!r} is empty after sanitisation")

    name = f"{slug}-{svc}"
    if len(name) > MAX_APP_NAME:
        # Truncate the service part and append a short stable hash of the
        # original service name so distinct long names stay distinct.
        digest = hashlib.sha256(service.encode()).hexdigest()[:4]
        budget = MAX_APP_NAME - len(slug) - 1 - 1 - len(digest)  # '-' + '-' + hash
        if budget < 1:
            fail(f"slug {slug!r} leaves no room for service names")
        name = f"{slug}-{svc[:budget].rstrip('-')}-{digest}"

    name = re.sub(r"-{2,}", "-", name).rstrip("-")
    if not re.fullmatch(r"[a-z][a-z0-9]*(-[a-z0-9]+)*", name):
        fail(f"derived app name {name!r} violates naming constraints")
    return name


def labels_as_dict(labels) -> dict:
    if labels is None:
        return {}
    if isinstance(labels, dict):
        return {str(k): str(v) for k, v in labels.items()}
    if isinstance(labels, list):
        out = {}
        for item in labels:
            key, _, value = str(item).partition("=")
            out[key] = value
        return out
    fail(f"unsupported labels format: {labels!r}")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--compose", required=True)
    parser.add_argument("--slug", required=True, help="repo slug from repo variables")
    parser.add_argument("--registry", required=True, help="ACR login server")
    parser.add_argument("--tag", required=True, help="image tag (git sha)")
    parser.add_argument("--out-compose", required=True)
    parser.add_argument("--out-manifest", required=True)
    args = parser.parse_args()

    with open(args.compose, encoding="utf-8") as fh:
        compose = yaml.safe_load(fh)
    if not isinstance(compose, dict) or not isinstance(compose.get("services"), dict):
        fail("compose file has no top-level 'services' mapping")

    service_refs = compose.pop(SERVICE_REFS_KEY, {}) or {}
    # Drop any other extension blocks; `az containerapp compose` is preview
    # and copes best with a plain file.
    for key in [k for k in compose if str(k).startswith("x-")]:
        compose.pop(key)

    name_map = {}   # original service -> container app name
    manifest_services = []
    new_services = {}

    for service, definition in compose["services"].items():
        definition = dict(definition or {})
        app_name = container_app_name(args.slug, service)
        if app_name in name_map.values():
            fail(f"app name collision on {app_name!r}")
        name_map[service] = app_name

        labels = labels_as_dict(definition.get("labels"))
        expose = labels.get(EXPOSE_LABEL, "").lower() == "true"
        definition.pop("labels", None)

        build = definition.pop("build", None)
        context, dockerfile = None, None
        if build is not None:
            if isinstance(build, str):
                context = build
            else:
                context = build.get("context", ".")
                dockerfile = build.get("dockerfile")
        image = f"{args.registry}/{sanitize_fragment(args.slug)}/{sanitize_fragment(service)}:{args.tag}"
        definition["image"] = image

        if "volumes" in definition:
            fail(
                f"service {service!r} declares volumes. Azure Files-backed "
                "compose volumes are not supported by az containerapp compose "
                "(public preview) — remove them (see docs/KNOWN-GAPS.md)."
            )

        new_services[app_name] = definition
        manifest_services.append(
            {
                "service": service,
                "app_name": app_name,
                "image": image,
                "build_context": context,
                "dockerfile": dockerfile,
                "expose": expose,
            }
        )

    exposed = [s for s in manifest_services if s["expose"]]
    if len(exposed) != 1:
        fail(
            f"exactly one service must carry the label {EXPOSE_LABEL}=true "
            f"(found {len(exposed)}: {[s['service'] for s in exposed]})"
        )

    # depends_on references must track the renamed services.
    for definition in new_services.values():
        deps = definition.get("depends_on")
        if isinstance(deps, list):
            definition["depends_on"] = [name_map.get(d, d) for d in deps]
        elif isinstance(deps, dict):
            definition["depends_on"] = {name_map.get(d, d): v for d, v in deps.items()}

    # Env overrides from the explicit x-azure-service-refs mapping only —
    # we deliberately do not infer targets by parsing arbitrary strings.
    env_overrides = []
    for service, refs in service_refs.items():
        if service not in name_map:
            fail(f"{SERVICE_REFS_KEY} references unknown service {service!r}")
        for var, target in (refs or {}).items():
            if target not in name_map:
                fail(f"{SERVICE_REFS_KEY}: {service}.{var} points at unknown service {target!r}")
            env_overrides.append(
                {
                    "app_name": name_map[service],
                    "var": str(var),
                    "value": f"http://{name_map[target]}",
                }
            )

    compose["services"] = new_services
    with open(args.out_compose, "w", encoding="utf-8") as fh:
        yaml.safe_dump(compose, fh, default_flow_style=False, sort_keys=False)

    manifest = {
        "slug": args.slug,
        "registry": args.registry,
        "tag": args.tag,
        "services": manifest_services,
        "env_overrides": env_overrides,
        "exposed_app": exposed[0]["app_name"],
    }
    with open(args.out_manifest, "w", encoding="utf-8") as fh:
        json.dump(manifest, fh, indent=2)

    print(f"rewrote {len(new_services)} service(s):")
    for svc in manifest_services:
        marker = "  [exposed]" if svc["expose"] else ""
        print(f"  {svc['service']} -> {svc['app_name']}{marker}")


if __name__ == "__main__":
    main()
