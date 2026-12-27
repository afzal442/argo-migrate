# argo-migrate

`akuity-migrate.sh` is an interactive bash script that migrates Applications, App-of-Apps
and ApplicationSets from self-hosted Argo CD to the
[Akuity Platform](https://docs.akuity.io/tutorials/migrating-from-argocd/) with zero
downtime. It is a scripted version of the `argocd-to-akuity-migration` Claude Code skill:
the same phases, in the same order, with the same guard rails.

The migration is **active-active**: each app is recreated on Akuity, confirmed
`Synced`/`Healthy` there, and only then removed from the old Argo CD without deleting its
live resources. One app at a time, one cluster at a time.

## Files

| File | Purpose |
|---|---|
| `akuity-migrate.sh` | the migration script |
| `scan_manifests.sh` | readiness scanner, called by the `scan` step; also usable on its own |

Keep both in the same directory.

## Prerequisites

| Tool | Needed for |
|---|---|
| `bash` 3.2+ | works with the macOS system bash |
| `kubectl` | reading the source Argo CD and installing the Akuity agent |
| `akuity` CLI | everything on the Akuity side |
| `jq`, `yq` ([mikefarah](https://github.com/mikefarah/yq) v4) | rewriting manifests |
| `argocd` CLI | *optional*: per-app sync/health detail on the new instance |
| `git`, `helm` | *optional*: rendering App-of-Apps parents to check where their children land |

You also need:

- **An interactive terminal.** Every step asks before acting, so the script refuses to run
  without one (CI, or Claude Code's `!` prefix, will not work).
- **A logged-in `akuity` CLI.** Run `akuity login` first; SSO is interactive, so the script
  never does it for you. `akuity whoami` can show an expired token as "Authenticated", so
  the script checks with a real API call.
- **A kube-context for the source cluster**, and one for every destination cluster you will
  connect to Akuity.
- For the optional `argocd` CLI: a System Account on the Akuity instance (Settings → System
  Accounts) **with a role**. An account with no role logs in fine but sees an empty app list.

## Quick start

```bash
akuity login
./akuity-migrate.sh --help
DRY_RUN=1 ./akuity-migrate.sh      # rehearse: prints every mutating command, runs none
./akuity-migrate.sh                # the real, guided run
```

With no arguments the script runs the whole migration as a wizard. Each phase can also be
run on its own, and progress is saved, so you can stop and resume.

## Phases

```bash
./akuity-migrate.sh preflight
./akuity-migrate.sh scan
./akuity-migrate.sh tracking
./akuity-migrate.sh connect
./akuity-migrate.sh prepare
./akuity-migrate.sh migrate-app <name>
./akuity-migrate.sh migrate-appset <name>
./akuity-migrate.sh retire-appset <name>
./akuity-migrate.sh status
```

### 1. `preflight`

Collects every identifier the migration needs. **Nothing is guessed**: org, instance,
cluster names and kube-contexts all come from you.

| Step | What happens |
|---|---|
| a. Source | lists kube-contexts that actually hold Argo CD objects, with counts, and asks which one; then asks the scope (every Application, one AppProject, or one destination) |
| b. Auth | checks the `akuity` CLI and waits while you run `akuity login` if needed |
| c. Organization | asks for the org by name and passes `--organization-name` on every command. The CLI's built-in default org is only this machine's local setting |
| d. Instance | asks which instance to migrate onto and warns about version skew with the source |
| e. Create | if the instance does not exist, creates it at a version you pick to match the source (the CLI default, `stable`, usually does not match) |
| f. Mapping | for each distinct source destination, asks which Akuity cluster it becomes and that cluster's kube-context, then asks you to confirm the whole mapping |
| g. Declarative Management | reminds you to enable it (Settings → General → Control Plane Cluster) if anything stays on `in-cluster` |

It optionally checks that the `argocd` CLI is logged in to the new instance and that your
account has a role. Without a login the script falls back to asking you to confirm each app
in the UI.

### 2. `scan`

Dumps the in-scope objects from the source and writes `migration-report.md`. The report
flags Applications on `in-cluster`, the resource tracking method, ApplicationSets that
likely need a delegate or secret consolidation, `in-cluster`-only AppProjects, and a
destination mapping worksheet.

### 3. `tracking`

Reads `application.resourceTrackingMethod` from the **source** `argocd-cm`. When it is unset,
the default depends on the source version: `annotation` on Argo CD v3+, `label` before. If the
source tracks by label, it offers to patch it and restart the server and application controller. Label tracking causes false OutOfSync diffs once Akuity's copy of an
app takes over.

### 4. `connect`

For each Akuity cluster in the mapping that is not registered yet, it runs
`akuity argocd cluster create` and installs the agent into **that cluster's own
kube-context**, never the current one. Applying the manifests to the wrong context
registers the wrong cluster under the right name. It then waits for each cluster to report
`Healthy`. You can add labels for `clusters`-generator selectors.

### 5. `prepare`

Writes the migrated manifests to `akuity-migration/manifests/` **for you to review** before
anything is applied, plus `prepare-notes.md` listing what needs a human.

| Object | Change |
|---|---|
| Application deploying workloads | `in-cluster` → the mapped Akuity cluster (`destination.name`) |
| App-of-Apps parent | stays on `in-cluster`, namespace `argocd`; `CreateNamespace=true` removed (the control plane cannot create namespaces). Flags inline values that still point **children** at `in-cluster`, then renders the parent from Git and flags every child that would land on the control plane |
| ApplicationSet | template destination remapped; flags templated destinations, `clusters` generators with no selector, generators that may need a delegate, and secret references |
| ApplicationSet-generated app | skipped, since it moves with its ApplicationSet |
| AppProject | destinations remapped; keeps `in-cluster`/`argocd` only if the project owns parents or ApplicationSets |

Runtime fields (`status`, `uid`, `resourceVersion`, `managedFields`, last-applied) are stripped.
For each `in-cluster` Application you are asked whether it deploys real workloads or is an
App-of-Apps parent. The answer is saved in `roles.tsv`.

**App-of-Apps children.** A chart often hardcodes `https://kubernetes.default.svc` as the
default child destination. On Akuity that is the control plane, and a self-healing parent
rewrites its children within seconds of being applied, undoing their migration. Fix each
flagged parent in `manifests/Application/<parent>.yaml`, usually by overriding the
destination in its Helm values. For example, for `argocd-example-apps/apps`:

```yaml
spec:
  source:
    helm:
      valuesObject:
        config:
          spec:
            destination:
              server: http://cluster-<akuity-cluster>:8001
```

Re-running `prepare` overwrites manual edits.

### 6. `migrate-app <name>`

Moves **one** Application:

1. For an App-of-Apps parent, renders it and **refuses to continue** if any child would land
   on the control plane. If it cannot be rendered here (private repo, multiple sources,
   plugin…), asks you to confirm you have checked.
2. Applies its AppProject first, if that has not been applied yet.
3. Applies the app with `akuity argocd apply`, **never with `--prune`**.
4. Waits for `Synced`/`Healthy` (bounded) and **stops** if it does not get there. The
   source copy is untouched at that point.
5. Records the app's live resources.
6. If a source App-of-Apps parent auto-syncs, offers to pause it, because it would re-create
   the app after the delete. If you decline, the app is left on the source. The original
   policy is saved in `paused.tsv` and kept in the manifest applied to Akuity.
7. Removes `resources-finalizer.argocd.argoproj.io` if present, then deletes the app from the
   source. With the finalizer gone, the delete cannot cascade to live resources.
8. Checks that every recorded resource still exists on the cluster.

It refuses ApplicationSet-owned apps.

### 7. `migrate-appset <name>` and `retire-appset <name>`

`migrate-appset` applies one ApplicationSet to the new instance and waits for its generated
apps. `retire-appset` then pauses an auto-syncing source parent, as above, and removes the
ApplicationSet from the source in the only safe order:

1. Delete the ApplicationSet with `--cascade=orphan`, so its Applications survive.
2. Remove the finalizer from each generated Application.
3. Delete each generated Application.

Workloads are verified after every step.

### `status`

Shows the target instance's aggregate app counts and its clusters. `applicationCount`
**excludes** App-of-Apps parents, which are counted in `appOfAppCount`; the script shows the
sum.

## The guided run

`./akuity-migrate.sh` runs preflight → scan → tracking → connect → prepare, pauses for you to
review the manifests, then migrates in this order:

1. **One cluster at a time.** You pick the lowest-impact cluster first.
2. Within a cluster, plain Applications **one at a time**. You pick each next app.
3. Then App-of-Apps parents, once their children are already on the new side.
4. Then ApplicationSets, each migrated and then retired.

Decommission the old Argo CD last, and remove any temporary `role:admin` you granted for
the migration.

## State and output

Everything is kept in `./akuity-migration/` (override with `MIGRATION_DIR`):

| Path | Contents |
|---|---|
| `state.env` | source context, scope, org, instance, `argocd` server |
| `mapping.tsv` | `source-destination <TAB> akuity-cluster <TAB> kube-context` |
| `roles.tsv` | `app <TAB> parent\|workload` |
| `applied.log` | objects already applied to the new instance |
| `paused.tsv` | source parents paused by the script, with their original auto-sync policy |
| `source/` | JSON snapshot of the source objects |
| `manifests/` | the migrated manifests to review and apply |
| `prepare-notes.md` | items needing manual attention |
| `migration-report.md` | scanner output |
| `resources-<app>.txt` | live resources recorded before each source delete |

Re-running a phase reuses this state. Delete the directory to start a fresh migration.

## Environment variables

| Variable | Default | Meaning |
|---|---|---|
| `MIGRATION_DIR` | `./akuity-migration` | state and output directory |
| `DRY_RUN` | `0` | `1` prints mutating commands instead of running them |
| `WAIT_ATTEMPTS` | `30` | polls before a wait gives up |
| `WAIT_INTERVAL` | `10` | seconds between polls |

## Using the scanner on its own

```bash
./scan_manifests.sh <repo-dir-or-file> [migration-report.md]

# against a live cluster
kubectl get applications,applicationsets,appprojects -A -o yaml > dump.yaml
kubectl get cm argocd-cm -n argocd -o yaml >> dump.yaml
ARGOCD_VERSION=v3.6.0 ./scan_manifests.sh dump.yaml   # version is optional, see below
```

`ARGOCD_VERSION` tells the scanner what an unset tracking method means (`annotation` on v3+,
`label` before). Pure bash/awk, no other dependencies. It handles both multi-document YAML files and
`kubectl` `kind: List` dumps. Its App-of-Apps guesses are heuristics, so confirm them
before editing anything.

## Troubleshooting

| Symptom | Cause / fix |
|---|---|
| `invalid audience claim (aud)` / `token is expired` | `akuity` session expired: run `akuity login` |
| `This script is interactive and needs a terminal` | run it from a real terminal, not CI or a non-interactive shell |
| `argocd app list` is empty but apps exist | the System Account has no role (`argocd account get-user-info` shows empty `Groups`) |
| app stuck in `ComparisonError`, unknown cluster | `destination.name` does not exactly match a name in `akuity argocd cluster list` |
| `application destination ... is not permitted in project` | the AppProject is missing that cluster: re-run `prepare` and apply the project |
| parent fails: `namespace auto creation failed ... cannot get resource "namespaces"` | `CreateNamespace=true` on an `in-cluster` app. `prepare` strips it; the stale error clears after one manual `argocd app sync <parent>` |
| `argocd CLI is not logged in` | run `argocd login <host> --sso --grpc-web`. Note that `argocd account get-user-info` exits 0 even when logged out |
| `Not applying '<parent>': fix the child destinations` | see *App-of-Apps children* under `prepare` |
| children of a parent still land on `in-cluster` | the parent's chart hardcodes `server:`. Fork it to emit `destination.name`, or use the cluster URL `http://cluster-<name>:8001` and verify it |

## Status

Exercised end to end on 2026-12-22, phase by phase, moving five Applications (one
App-of-Apps parent, two children, two generated by an ApplicationSet) from Argo CD v3.6.0 to
an existing Akuity instance on v3.6.1. No workload was recreated or restarted.

Added after that run, and tested only against its saved source snapshot and with stubs: the
App-of-Apps child check, pausing source parents, the `argocd` login check and the
version-aware tracking default.

Not yet exercised live: the one-shot wizard, creating a new instance, custom AppProjects, and
automatic health polling through the `argocd` CLI. Rehearse with `DRY_RUN=1` first.
