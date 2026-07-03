# State

`repo-slugs.json` is the `{ fork_full_name -> slug/resource_group/repo_id }`
mapping, maintained entirely by `provision-fork.yml` committing back to this
repo — there is no separate Azure Table Storage or database. Nothing in it
is secret: fork names are already public (the fork is public), and slugs are
a deterministic hash of a public GitHub repo ID.

Used for idempotent re-provisioning (re-running `provision-fork.yml` for a
fork that's already provisioned reuses its slug) and as the reverse-lookup
during support ("which fork does `a1b2c3d4e5` belong to?").

Do not hand-edit this file — let the workflow own it.
