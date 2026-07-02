# Known Gaps — Explicit Out-of-Scope Items

These are **deliberate scope decisions, not oversights**. Do not silently
"solve" any of them in this repo — flag proposals back to the platform
stakeholders.

## From the platform spec (base build)

1. **No network-level isolation between repos.** All containers share one
   Container Apps environment and one flat internal DNS namespace; any
   container can resolve and call any other by its internal short name.
   Recorded as an accepted decision (ADR to be filed separately). Isolation
   controls (auth, Dapr policy, etc.) are follow-on work — assume none exist.
2. **No platform-enforced auth between services.** If isolation-by-auth is
   added later it must be a mandatory template component, not optional.
3. **`az containerapp compose` is public preview.** Re-validate before
   production; known issues around variable interpolation and storage
   mounts. **Azure Files-backed compose `volumes:` are not supported** — the
   rewrite script hard-fails on them.
4. **Shared core quota, no per-repo fairness.** The per-app CPU/memory/
   replica policy caps are the only brake; a few misbehaving apps can
   exhaust capacity for everyone. Needs active monitoring, not just alerts.
5. **90-day idle auto-deletion is a whole-environment risk** (zero active
   apps/jobs across the entire shared environment for 90 days). Low
   likelihood with a large user base, but it exists — the bootstrap runbook
   includes a 60-day early-warning alert to set up.
6. **~4 GB default memory ceiling per container** at platform level;
   anything larger is a per-case override request.

## Implementation deviations / additional gaps found during the build

7. **ACR public network access is Enabled in the PoC**, although the spec
   targets Disabled + private endpoint. GitHub-hosted runners cannot push to
   a private-endpoint-only registry. The private endpoint exists (the CAE
   pulls privately); flip public access off once self-hosted runners are in
   place. Same applies to Key Vault access from the cert-binding CI step.
8. **Quota policies are assigned at subscription scope, not platform-RG
   scope** as the spec worded it — container apps live in per-repo RGs that
   don't exist at bootstrap time. Same effect, wider (correct) coverage.
9. **First deploy may show one failed revision** before recovering:
   `az containerapp compose create` cannot attach the AcrPull managed
   identity in the same operation, so the first pull can fail until the
   workflow attaches the identity and rolls the image seconds later.
10. **Policy aliases for `Microsoft.App` need validation** against the
    current API version — alias coverage for Container Apps has lagged the
    resource provider before. Test that the deny rules actually deny.
11. **80%-of-core-quota alert and the idle-environment alert are manual
    setup steps** (runbook section 9) — `az containerapp env list-usages`
    has no native alert integration.
12. **Repo variables expose tenant/subscription/resource IDs** to anyone
    with read access to an app repo. Not credentials, but keep app repos
    org-internal rather than public.
