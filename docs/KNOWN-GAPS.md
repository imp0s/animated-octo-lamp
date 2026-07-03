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
   scope** as the spec worded it — container apps live in per-fork RGs that
   don't exist at bootstrap time. Same effect, wider (correct) coverage.
9. **First deploy may show one failed revision** before recovering:
   `az containerapp compose create` cannot attach the AcrPull managed
   identity in the same operation, so the first pull can fail until the
   workflow attaches the identity and rolls the image seconds later.
10. **Policy aliases for `Microsoft.App` need validation** against the
    current API version — alias coverage for Container Apps has lagged the
    resource provider before. Test that the deny rules actually deny.
11. **80%-of-core-quota alert and the idle-environment alert are manual
    setup steps** (platform/README.md §6) — `az containerapp env
    list-usages` has no native alert integration.
12. **Fork provisioning cannot be fully automated.** GitHub does not allow
    restricting forking to org members on a public repository, so anyone can
    fork this repo into a personal account the platform has no access to.
    There is no token that lets `provision-fork.yml` write configuration
    directly into an arbitrary stranger's repo — the fork owner must run the
    handed-off `gh variable set` commands themselves. This is a platform
    limitation, not an oversight; do not attempt to "fix" it by minting a
    broad cross-repo PAT/GitHub App just to remove the manual step.
13. **`provision-fork.yml`'s trust check is `parent.full_name` only.** It
    confirms the target is *a* fork of this repo, not that the person who
    requested onboarding actually controls it, and it trusts whatever branch
    protection the fork owner has (or hasn't) set on their own `main`. The
    approval gate is the actual control here — admins should look at the
    fork before approving, not rely on the automated check alone.
14. **Repo variables expose tenant/subscription/resource IDs** to anyone
    with read access to a fork. Not credentials, but keep forks
    private/internal where your GitHub plan allows it.
15. **`platform/state/repo-slugs.json` grows unbounded** and is never
    pruned when a fork is deleted or transferred — harmless (it's not
    secret and lookups are O(1) via `jq`), but worth a periodic manual
    weed-out if the platform sees heavy fork churn.
