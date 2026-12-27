#!/usr/bin/env bash
#
# akuity-migrate.sh — guided, zero-downtime migration from self-hosted Argo CD
# to the Akuity Platform. Scripted version of the `argocd-to-akuity-migration`
# Claude skill: same phases, same guard rails, same ordering.
#
#   preflight   a–g: source cluster, scope, auth, org, instance (+version), mapping
#   scan        dump the in-scope objects and run the readiness scanner
#   tracking    switch the SOURCE argocd-cm to annotation tracking
#   connect     create/connect one Akuity cluster per mapping entry, wait Healthy
#   prepare     write migrated manifests (destinations rewritten) for review
#   migrate-app <name>      apply ONE Application, wait Healthy, non-cascade retire it
#   migrate-appset <name>   apply ONE ApplicationSet on the new instance
#   retire-appset <name>    orphan → strip finalizers → delete on the source
#   status      aggregate health of the target instance and its clusters
#   wizard      run all of the above in order, one app at a time (default)
#
# Design rules carried over from the skill:
#   * every identifier (org, instance, cluster, kube-context) comes from you —
#     nothing is guessed, and --organization-name is passed explicitly everywhere
#   * `akuity argocd apply` is never called with --prune
#   * deletes on the source are always non-cascading, finalizers checked first
#   * one app at a time, one cluster at a time, stop on the first unhealthy app
#   * every polling loop is bounded
#
# Env:
#   MIGRATION_DIR  working/state directory       (default ./akuity-migration)
#   DRY_RUN=1      print mutating commands instead of running them
#   WAIT_ATTEMPTS  polls before giving up        (default 30)
#   WAIT_INTERVAL  seconds between polls         (default 10)
#
# Requires: bash 3.2+, kubectl, akuity, jq, yq (mikefarah v4). argocd is optional
# (needed for per-app sync/health detail on the new instance); git and helm are
# optional (used to render App-of-Apps parents and check where children land).

set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORK="${MIGRATION_DIR:-./akuity-migration}"
STATE="$WORK/state.env"
MAPPING="$WORK/mapping.tsv"      # src_dest <TAB> akuity_cluster <TAB> kube_context
ROLES="$WORK/roles.tsv"          # app_name <TAB> parent|workload
APPLIED="$WORK/applied.log"      # kind/name applied to the new instance
PAUSED="$WORK/paused.tsv"        # source parent <TAB> its original .spec.syncPolicy.automated
MANIFESTS="$WORK/manifests"
SOURCE_DIR="$WORK/source"
WAIT_ATTEMPTS="${WAIT_ATTEMPTS:-30}"
WAIT_INTERVAL="${WAIT_INTERVAL:-10}"
DRY_RUN="${DRY_RUN:-0}"

# ---------------------------------------------------------------- output ----
if [ -t 1 ]; then
  B=$'\033[1m'; R=$'\033[31m'; G=$'\033[32m'; Y=$'\033[33m'; C=$'\033[36m'; N=$'\033[0m'
else
  B=""; R=""; G=""; Y=""; C=""; N=""
fi
say()  { printf '%s\n' "$*" >&2; }
hdr()  { say ""; say "${B}${C}== $* ==${N}"; }
ok()   { say "${G}✔${N} $*"; }
warn() { say "${Y}⚠${N}  $*"; }
err()  { say "${R}✘${N} $*"; }
die()  { err "$*"; exit 1; }

# All prompts read from the terminal so they work inside `while read` loops.
ask() {  # $1 prompt, $2 optional default → answer on stdout
  local a
  if [ -n "${2:-}" ]; then printf '%s [%s]: ' "$1" "$2" >&2; else printf '%s: ' "$1" >&2; fi
  IFS= read -r a </dev/tty || a=""
  printf '%s' "${a:-${2:-}}"
}
ask_required() {
  local a=""
  while [ -z "$a" ]; do a=$(ask "$@"); [ -n "$a" ] || warn "A value is required — nothing is guessed."; done
  printf '%s' "$a"
}
confirm() {  # default NO
  local a
  printf '%s [y/N]: ' "$1" >&2
  IFS= read -r a </dev/tty || a=""
  case "$a" in y|Y|yes|YES) return 0 ;; *) return 1 ;; esac
}
pause() { printf '%s — press Enter to continue ' "${1:-}" >&2; read -r _ </dev/tty || true; }
pick() {  # $1 prompt, rest: options → chosen option on stdout
  local prompt="$1"; shift
  local i=1 o n
  for o in "$@"; do say "  $i) $o"; i=$((i + 1)); done
  while :; do
    n=$(ask "$prompt (1-$#)")
    case "$n" in ''|*[!0-9]*) ;; *) if [ "$n" -ge 1 ] && [ "$n" -le "$#" ]; then eval "printf '%s' \"\${$n}\""; return; fi ;; esac
    warn "Pick a number between 1 and $#."
  done
}

run() {  # mutating command: echo the real, copy-pasteable command, honour DRY_RUN
  local shown real
  case "$1" in
    AK)  real=(akuity "${@:2}" --organization-name "$ORG") ;;
    SRC) real=(kubectl --context "$SRC_CONTEXT" "${@:2}") ;;
    ACD) real=(argocd "${@:2}" --server "$ARGOCD_SERVER" --grpc-web) ;;
    *)   real=("$@") ;;
  esac
  printf -v shown '%q ' "${real[@]}"
  say "${B}\$ ${shown% }${N}"
  if [ "$DRY_RUN" = "1" ]; then say "  (dry-run: skipped)"; return 0; fi
  "$@"
}

need() { command -v "$1" >/dev/null 2>&1 || die "'$1' is required but not on PATH."; }

# ----------------------------------------------------------------- state ----
load_state() {
  mkdir -p "$WORK" "$SOURCE_DIR" "$MANIFESTS"
  touch "$MAPPING" "$ROLES" "$APPLIED" "$PAUSED"
  SRC_CONTEXT=""; SRC_NS="argocd"; SCOPE_KIND="all"; SCOPE_VALUE=""
  ORG=""; INSTANCE=""; ARGOCD_SERVER=""; SRC_VERSION=""
  # shellcheck disable=SC1090
  [ -f "$STATE" ] && . "$STATE"
}
save_state() {
  {
    for v in SRC_CONTEXT SRC_NS SCOPE_KIND SCOPE_VALUE ORG INSTANCE ARGOCD_SERVER SRC_VERSION; do
      printf '%s=%q\n' "$v" "${!v}"
    done
  } > "$STATE"
}
require_preflight() {
  [ -n "$SRC_CONTEXT" ] && [ -n "$ORG" ] && [ -n "$INSTANCE" ] && [ -s "$MAPPING" ] \
    || die "Pre-flight not complete. Run: $0 preflight"
}

# Wrappers that ALWAYS pass the org explicitly (never trust the CLI default).
AK()  { akuity "$@" --organization-name "$ORG"; }
SRC() { kubectl --context "$SRC_CONTEXT" "$@"; }
ACD() { argocd "$@" --server "$ARGOCD_SERVER" --grpc-web; }

map_cluster() { awk -F'\t' -v k="$1" '$1==k {print $2; exit}' "$MAPPING"; }
map_context_for_cluster() { awk -F'\t' -v c="$1" '$2==c {print $3; exit}' "$MAPPING"; }
role_of() { awk -F'\t' -v a="$1" '$1==a {print $2; exit}' "$ROLES"; }
applied() { grep -qxF "$1" "$APPLIED"; }
paused_policy() { awk -F'\t' -v a="$1" '$1==a {print $2; exit}' "$PAUSED"; }

source_version() {
  SRC -n "$SRC_NS" get deploy argocd-server -o jsonpath='{.spec.template.spec.containers[0].image}' 2>/dev/null | sed -E 's/.*:([^:@]+).*/\1/'
}

# Normalised destination key: name, else in-cluster for the default server URL, else server.
JQ_DKEY='def dkey: if ((.name // "") != "") then .name
                   elif (.server // "") == "https://kubernetes.default.svc" then "in-cluster"
                   else (.server // "") end;'
JQ_CLEAN='def clean: del(.status, .operation,
            .metadata.uid, .metadata.resourceVersion, .metadata.generation,
            .metadata.creationTimestamp, .metadata.managedFields, .metadata.selfLink,
            .metadata.annotations["kubectl.kubernetes.io/last-applied-configuration"])
          | if (.metadata.annotations // {}) == {} then del(.metadata.annotations) else . end;'

mapping_json() {
  awk -F'\t' 'BEGIN{printf "{"} NR>1{printf ","} {gsub(/"/,"\\\"",$1); gsub(/"/,"\\\"",$2); printf "\"%s\":\"%s\"", $1, $2} END{print "}"}' "$MAPPING"
}

# -------------------------------------------------------- source snapshot ----
snapshot_source() {
  SRC get applications -A -o json     > "$SOURCE_DIR/applications.json"    || die "Cannot read Applications from $SRC_CONTEXT"
  SRC get applicationsets -A -o json  > "$SOURCE_DIR/applicationsets.json" 2>/dev/null || echo '{"items":[]}' > "$SOURCE_DIR/applicationsets.json"
  SRC get appprojects -A -o json      > "$SOURCE_DIR/appprojects.json"     2>/dev/null || echo '{"items":[]}' > "$SOURCE_DIR/appprojects.json"
}

# In-scope Applications as JSON array (scope from pre-flight a).
scoped_apps() {
  jq -c --arg k "$SCOPE_KIND" --arg v "$SCOPE_VALUE" "$JQ_DKEY"'
    [.items[] | select(
        ($k == "all") or
        ($k == "project"     and .spec.project == $v) or
        ($k == "destination" and (.spec.destination | dkey) == $v))]' "$SOURCE_DIR/applications.json"
}
scoped_appsets() {
  jq -c --arg k "$SCOPE_KIND" --arg v "$SCOPE_VALUE" "$JQ_DKEY"'
    [.items[] | select(
        ($k == "all") or
        ($k == "project"     and .spec.template.spec.project == $v) or
        ($k == "destination" and (.spec.template.spec.destination | dkey) == $v))]' "$SOURCE_DIR/applicationsets.json"
}

# =============================================================== preflight ==
cmd_preflight() {
  need kubectl; need akuity; need jq; need yq

  if [ -n "$SRC_CONTEXT$ORG$INSTANCE" ]; then
    say "Saved pre-flight in $WORK: context=${SRC_CONTEXT:-?} org=${ORG:-?} instance=${INSTANCE:-?}"
    if ! confirm "Keep these values for THIS migration?"; then
      SRC_CONTEXT=""; ORG=""; INSTANCE=""; ARGOCD_SERVER=""; : > "$MAPPING"
    fi
  fi

  # --- a. which cluster's Argo CD, and what scope --------------------------
  hdr "a. Source Argo CD"
  if [ -z "$SRC_CONTEXT" ]; then
    say "Scanning kube-contexts for Argo CD objects (the current context is not evidence of anything)…"
    local cands=() c n
    while IFS= read -r c; do
      n=$(kubectl --context "$c" --request-timeout=5s get applications,applicationsets -A --no-headers 2>/dev/null | wc -l | tr -d ' ')
      [ "$n" -gt 0 ] && cands+=("$c  ($n Argo CD objects)")
    done < <(kubectl config get-contexts -o name)
    [ "${#cands[@]}" -gt 0 ] || die "No context with Argo CD Applications/ApplicationSets was reachable."
    c=$(pick "Which context is the Argo CD you are migrating FROM" "${cands[@]}")
    SRC_CONTEXT="${c%%  (*}"
  fi
  SRC_NS=$(ask "Namespace Argo CD is installed in" "$SRC_NS")
  ok "Source: $SRC_CONTEXT (ns $SRC_NS)"
  snapshot_source

  say ""
  say "One Argo CD can deploy to many clusters — apps living ON this cluster ≠ apps TARGETING one."
  case "$(pick "Scope of this migration" "Every Application on this instance" "Only one AppProject" "Only apps targeting one destination")" in
    Every*) SCOPE_KIND=all; SCOPE_VALUE="" ;;
    *AppProject)
      SCOPE_KIND=project
      SCOPE_VALUE=$(pick "AppProject" $(jq -r '[.items[].spec.project] | unique | .[]' "$SOURCE_DIR/applications.json")) ;;
    *)
      SCOPE_KIND=destination
      SCOPE_VALUE=$(pick "Destination" $(jq -r "$JQ_DKEY"' [.items[].spec.destination | dkey] | unique | .[]' "$SOURCE_DIR/applications.json")) ;;
  esac
  say ""
  scoped_apps | jq -r "$JQ_DKEY"'.[] | "  \(.metadata.name)\t project=\(.spec.project)\t dest=\(.spec.destination | dkey)"' | column -t -s $'\t' >&2
  ok "$(scoped_apps | jq length) Application(s), $(scoped_appsets | jq length) ApplicationSet(s) in scope"
  save_state

  # --- b. CLI auth ------------------------------------------------------------
  hdr "b. Akuity CLI auth"
  akuity whoami >&2 2>&1 || true
  while ! akuity organization list >/dev/null 2>&1; do
    err "akuity CLI is not authenticated (expired token / invalid audience)."
    say "SSO login is interactive — run it yourself in another terminal (in Claude Code: ${B}! akuity login${N})."
    pause "After logging in"
  done
  ok "akuity CLI authenticated"

  # --- c. organization -------------------------------------------------------
  hdr "c. Organization"
  akuity organization list >&2
  say "(The --organization-id default in --help is only this machine's ~/.config/akuity setting.)"
  ORG=$(ask_required "Organization NAME for this migration" "$ORG")
  save_state

  # --- d/e. instance + version ----------------------------------------------
  hdr "d. Target instance"
  AK argocd instance list >&2 || die "Cannot list instances in org '$ORG'."
  SRC_VERSION=$(source_version)
  say "Source Argo CD version: ${B}${SRC_VERSION:-unknown}${N}"
  INSTANCE=$(ask_required "Instance NAME to migrate onto (existing, or a new name to create)" "$INSTANCE")
  if AK argocd instance get "$INSTANCE" -o json >/dev/null 2>&1; then
    local tv
    tv=$(AK argocd instance get "$INSTANCE" -o json 2>/dev/null | jq -r '[.. | objects | .version? // empty | strings][0] // "unknown"')
    say "Target instance version (as reported): ${B}$tv${N}"
    if [ "$tv" != "$SRC_VERSION" ]; then
      warn "Version skew source=$SRC_VERSION target=$tv — behaviour differences show up as confusing sync diffs."
      confirm "Proceed with this skew?" || die "Stopped at version check."
    fi
  else
    hdr "e. Create instance (matching the source version)"
    AK argocd instance versions >&2 2>&1 || akuity argocd instance versions >&2
    say "--version defaults to 'stable', which is usually NOT the source version. Prefer a pinned version over 'latest'."
    local ver
    ver=$(ask_required "Version to create '$INSTANCE' at (closest to $SRC_VERSION)")
    confirm "Create instance '$INSTANCE' at $ver in org '$ORG'?" || die "Instance not created."
    run AK argocd instance create --version "$ver" "$INSTANCE" || die "instance create failed"
    wait_instance_healthy
  fi
  save_state

  # --- f. destination mapping ----------------------------------------------
  hdr "f. Destination mapping (source destination → Akuity cluster)"
  if [ -s "$MAPPING" ] && confirm "Keep the existing mapping in $MAPPING?"; then :; else
    : > "$MAPPING"
    say "Already connected clusters on '$INSTANCE':"
    AK argocd cluster list --instance-name "$INSTANCE" >&2 2>&1 || true
    say "destination.name must match a cluster name character for character."
    say "Do not derive names from kube-contexts or earlier migrations."
    local dests d cl ctx
    dests=$( { scoped_apps | jq -r "$JQ_DKEY"'.[].spec.destination | dkey';
               scoped_appsets | jq -r "$JQ_DKEY"'.[].spec.template.spec.destination | dkey'; } | sort -u)
    local ctxs=()
    while IFS= read -r c; do ctxs+=("$c"); done < <(kubectl config get-contexts -o name)
    for d in $dests; do
      say ""
      case "$d" in
        *'{{'*) warn "'$d' is templated (ApplicationSet) — map its concrete clusters when prompted for them, or skip."; continue ;;
        in-cluster) say "${B}$d${N}  (on the source this is the cluster Argo CD runs in; on Akuity it is the CONTROL PLANE)" ;;
        *) say "${B}$d${N}" ;;
      esac
      cl=$(ask_required "  Akuity cluster name for '$d'")
      if [ "$d" = "in-cluster" ]; then
        confirm "  Its workloads live on the source cluster itself ($SRC_CONTEXT) — use that context?" \
          && ctx="$SRC_CONTEXT" || ctx=$(pick "  kube-context of cluster '$cl'" "${ctxs[@]}")
      else
        ctx=$(awk -F'\t' -v c="$cl" '$2==c {print $3; exit}' "$MAPPING")
        [ -n "$ctx" ] || ctx=$(pick "  kube-context of cluster '$cl'" "${ctxs[@]}")
      fi
      printf '%s\t%s\t%s\n' "$d" "$cl" "$ctx" >> "$MAPPING"
    done
    say ""
    say "${B}Mapping:${N}"; column -t -s $'\t' "$MAPPING" >&2
    if [ "$(cut -f1 "$MAPPING" | sort -u | wc -l)" -gt "$(cut -f2 "$MAPPING" | sort -u | wc -l)" ]; then
      warn "Several source destinations collapse onto one Akuity cluster. Not recoverable by editing a manifest later."
    fi
    confirm "Is this mapping correct? (every later step reads from it)" || { : > "$MAPPING"; die "Mapping discarded — re-run preflight."; }
  fi

  # --- g. declarative management -------------------------------------------
  hdr "g. Declarative Management"
  say "Needed for anything kept on in-cluster (App-of-Apps parents, ApplicationSet objects)."
  say "Akuity UI: Settings → General → Control Plane Cluster."
  confirm "Is Declarative Management enabled (or nothing will stay on in-cluster)?" || warn "Parents/ApplicationSets cannot be applied until it is."

  # --- argocd CLI (optional) ------------------------------------------------
  hdr "argocd CLI access to the new instance (optional, for per-app sync/health)"
  if command -v argocd >/dev/null 2>&1; then
    ARGOCD_SERVER=$(ask "Instance host (e.g. xxxx.cd.akuity.cloud), blank to skip" "$ARGOCD_SERVER")
    if [ -n "$ARGOCD_SERVER" ]; then check_argocd_access; fi
  fi
  save_state
  ok "Pre-flight complete. State in $WORK"
}

# `argocd account get-user-info` exits 0 even when the session has expired, so
# the exit code proves nothing: look for the "Logged In: true" line.
acd_logged_in() { ACD account get-user-info 2>/dev/null | grep -q '^Logged In: *true'; }

check_argocd_access() {
  local info groups
  if ! acd_logged_in; then
    warn "argocd CLI is not logged in to $ARGOCD_SERVER (no session, or it expired)."
    say "The username/password form needs an Akuity System Account (Settings → System Accounts) WITH a role."
    say "Run yourself:  ${B}argocd login $ARGOCD_SERVER --grpc-web${N}   (or --sso --grpc-web)"
    pause "After logging in"
    acd_logged_in || { warn "Still no argocd access — falling back to aggregate counts."; ARGOCD_SERVER=""; return; }
  fi
  info=$(ACD account get-user-info 2>&1)
  groups=$(printf '%s\n' "$info" | awk -F: '/^Groups/ {gsub(/[ \t]/,"",$2); print $2}')
  if [ -z "$groups" ]; then
    warn "Logged in but 'Groups' is empty: the account has no role, so 'app list' will be EMPTY (not an error)."
    say "Fix: assign a role in Settings → System Accounts, use SSO as a user with a role, or (your call, reversible)"
    say "     add 'policy.csv: g, <account>, role:admin' to argocd-rbac-cm via akuity argocd apply."
  else
    ok "argocd CLI access OK (groups: $groups)"
  fi
}

wait_instance_healthy() {
  local i
  for i in $(seq 1 "$WAIT_ATTEMPTS"); do
    if AK argocd instance list 2>/dev/null | row_for "$INSTANCE" | grep -q Healthy; then ok "Instance '$INSTANCE' Healthy"; return 0; fi
    say "  instance Progressing… ($i/$WAIT_ATTEMPTS)"; sleep "$WAIT_INTERVAL"
  done
  die "Instance '$INSTANCE' not Healthy after $WAIT_ATTEMPTS polls."
}

# ==================================================================== scan ==
cmd_scan() {
  require_preflight
  hdr "Readiness scan"
  local dump="$SOURCE_DIR/dump.yaml"
  {
    # runtime fields are dropped: .status repeats the destination and skews the scan
    scoped_apps    | jq "$JQ_CLEAN"'{apiVersion:"v1",kind:"List",items:map(clean)}' | yq -p json -o yaml '.items[] | split_doc'
    echo "---"
    scoped_appsets | jq "$JQ_CLEAN"'{apiVersion:"v1",kind:"List",items:map(clean)}' | yq -p json -o yaml '.items[] | split_doc'
    echo "---"
    yq -p json -o yaml '.items[] | split_doc' "$SOURCE_DIR/appprojects.json"
    echo "---"
    SRC -n "$SRC_NS" get cm argocd-cm -o yaml 2>/dev/null
  } > "$dump"
  ARGOCD_VERSION="${SRC_VERSION:-$(source_version)}" "$SCRIPT_DIR/scan_manifests.sh" "$dump" "$WORK/migration-report.md" >&2
  ok "Report: $WORK/migration-report.md"
}

# ================================================================ tracking ==
cmd_tracking() {
  require_preflight
  hdr "3. Resource tracking on the ORIGINAL instance"
  local m
  [ -n "$SRC_VERSION" ] || SRC_VERSION=$(source_version)
  m=$(SRC -n "$SRC_NS" get cm argocd-cm -o jsonpath='{.data.application\.resourceTrackingMethod}' 2>/dev/null)
  if [ -z "$m" ]; then  # the default changed from label to annotation in Argo CD v3.0
    case "$SRC_VERSION" in
      v[12].*)              m="label"; say "application.resourceTrackingMethod is unset; the default on $SRC_VERSION is ${B}label${N}" ;;
      v[3-9].*|v[1-9][0-9]*) m="annotation"; say "application.resourceTrackingMethod is unset; the default on $SRC_VERSION is ${B}annotation${N}" ;;
      *)                    warn "application.resourceTrackingMethod is unset and the source version is unknown (default: annotation on v3+, label before)." ;;
    esac
  else
    say "Current application.resourceTrackingMethod: ${B}$m${N}"
  fi
  case "$m" in annotation|annotation+label) ok "Already tracking by annotation — nothing to do."; return 0 ;; esac
  warn "Label tracking causes false OutOfSync diffs once Akuity's annotation-tracked copy takes over."
  confirm "Patch argocd-cm on $SRC_CONTEXT to annotation and restart argocd-server + application-controller?" || { warn "Skipped. Do this before cutover."; return 0; }
  run SRC -n "$SRC_NS" patch cm argocd-cm --type merge -p '{"data":{"application.resourceTrackingMethod":"annotation"}}'
  run SRC -n "$SRC_NS" rollout restart deploy/argocd-server
  if SRC -n "$SRC_NS" get sts argocd-application-controller >/dev/null 2>&1; then
    run SRC -n "$SRC_NS" rollout restart sts/argocd-application-controller
  else
    run SRC -n "$SRC_NS" rollout restart deploy/argocd-application-controller
  fi
  ok "Tracking set to annotation."
}

# ================================================================= connect ==
# match a table row whose column equals the name exactly (no substring hits)
row_for() { awk -v n="$1" '{for (i = 1; i <= NF; i++) if ($i == n) {print; exit}}'; }
cluster_exists()  { [ -n "$(AK argocd cluster list --instance-name "$INSTANCE" 2>/dev/null | row_for "$1")" ]; }
cluster_healthy() { AK argocd cluster list --instance-name "$INSTANCE" 2>/dev/null | row_for "$1" | grep -q Healthy; }

cmd_connect() {
  require_preflight
  hdr "2. Connect one Akuity cluster per mapping entry"
  local cl ctx labels i
  for cl in $(cut -f2 "$MAPPING" | sort -u); do
    ctx=$(map_context_for_cluster "$cl")
    say ""; say "${B}$cl${N}  ← kube-context ${B}$ctx${N}"
    if cluster_exists "$cl"; then
      ok "already registered on '$INSTANCE'"
    else
      say "API server of that context: $(kubectl --context "$ctx" config view --minify -o jsonpath='{.clusters[0].cluster.server}' 2>/dev/null)"
      confirm "Register '$cl' and install the agent into THAT context?" || { warn "Skipped $cl"; continue; }
      labels=$(ask "  Optional labels (k=v,k2=v2) for clusters-generator selectors" "")
      local largs=() l
      if [ -n "$labels" ]; then IFS=',' read -r -a _ls <<<"$labels"; for l in "${_ls[@]}"; do largs+=(--label "$l"); done; fi
      run AK argocd cluster create --instance-name "$INSTANCE" ${largs[@]+"${largs[@]}"} "$cl" || { err "cluster create failed"; continue; }
      if [ "$DRY_RUN" = "1" ]; then
        say "\$ akuity argocd cluster get-agent-manifests … $cl | kubectl --context $ctx apply -f -  (dry-run: skipped)"
        continue   # nothing was registered, so there is no health to wait for
      else
        AK argocd cluster get-agent-manifests --instance-name "$INSTANCE" "$cl" | kubectl --context "$ctx" apply -f - >&2 \
          || { err "agent install failed on $ctx"; continue; }
      fi
    fi
    for i in $(seq 1 "$WAIT_ATTEMPTS"); do
      cluster_healthy "$cl" && break
      say "  $cl Progressing… ($i/$WAIT_ATTEMPTS)"; sleep "$WAIT_INTERVAL"
    done
    kubectl --context "$ctx" get pods -n akuity >&2 2>&1 || true
    if cluster_healthy "$cl"; then ok "$cl Healthy"; else err "$cl not Healthy — fix before migrating anything onto it."; fi
  done
  AK argocd cluster list --instance-name "$INSTANCE" >&2
}

# ==================================================== App-of-Apps rendering ==
# Render the parent in manifest $1 from Git → YAML on stdout. Non-zero when it
# cannot be rendered faithfully here (private/multi-source/plugin/jsonnet/…).
render_parent() {
  local f="$1" dir repo rev path src rc=1
  command -v git >/dev/null 2>&1 || return 1
  src=$(yq -o json -I0 '.spec.source // {}' "$f") || return 1
  # features not reproduced below → let a human check instead of guessing
  jq -e '(.repoURL // "") != "" and (.chart // "") == "" and .plugin == null and .kustomize == null
         and .directory.jsonnet == null and .directory.include == null and .directory.exclude == null
         and .helm.fileParameters == null
         and ([.helm.valueFiles[]? | select(startswith("$") or test("^[a-z]+://"))] | length == 0)' <<<"$src" >/dev/null || return 1
  repo=$(jq -r .repoURL <<<"$src"); rev=$(jq -r '.targetRevision // "HEAD"' <<<"$src"); path=$(jq -r '.path // "."' <<<"$src")
  case "$rev" in -*) return 1 ;; esac
  dir=$(mktemp -d) || return 1
  (
    export GIT_TERMINAL_PROMPT=0 GIT_SSH_COMMAND="ssh -oBatchMode=yes"
    if [ "$rev" = "HEAD" ]; then git clone -q --depth 1 -- "$repo" "$dir/repo"
    else git clone -q --depth 1 --branch "$rev" -- "$repo" "$dir/repo" \
      || { rm -rf "$dir/repo"; git clone -q -- "$repo" "$dir/repo" && git -C "$dir/repo" checkout -q "$rev"; }; fi
    cd "$dir/repo/$path" || exit 1
    if [ -f Chart.yaml ]; then
      command -v helm >/dev/null 2>&1 || exit 1
      args=()
      while IFS= read -r v; do
        case "$v" in /*) v="$dir/repo$v" ;; esac
        args+=(-f "$v")
      done < <(jq -r '.helm.valueFiles[]?' <<<"$src")
      jq -r '.helm.values // empty' <<<"$src" > "$dir/values.yaml";          args+=(-f "$dir/values.yaml")
      jq '.helm.valuesObject // {}' <<<"$src" > "$dir/values-object.json";    args+=(-f "$dir/values-object.json")
      while IFS= read -r v; do args+=(--set "$v"); done        < <(jq -r '.helm.parameters[]? | select(.forceString != true) | "\(.name)=\(.value)"' <<<"$src")
      while IFS= read -r v; do args+=(--set-string "$v"); done < <(jq -r '.helm.parameters[]? | select(.forceString == true) | "\(.name)=\(.value)"' <<<"$src")
      helm template "$(jq -r --arg n "$(yq .metadata.name "$f")" '.helm.releaseName // $n' <<<"$src")" . \
        --namespace "$(yq '.spec.destination.namespace // "argocd"' "$f")" "${args[@]}"
    elif [ -f kustomization.yaml ] || [ -f kustomization.yml ] || [ -f Kustomization ]; then
      kubectl kustomize .
    else
      depth=(-maxdepth 1); [ "$(jq -r '.directory.recurse // false' <<<"$src")" = "true" ] && depth=()
      [ -z "$(find . ${depth[@]+"${depth[@]}"} -name '*.jsonnet' -print -quit)" ] || exit 1
      find . ${depth[@]+"${depth[@]}"} -type f \( -name '*.yaml' -o -name '*.yml' -o -name '*.json' \) -exec sh -c 'for x; do echo "---"; cat "$x"; echo; done' sh {} +
    fi
  ) 2>/dev/null > "$dir/out.yaml" && cat "$dir/out.yaml" && rc=0
  rm -rf "$dir"
  return "$rc"
}

# Children of parent manifest $1 that would land on the control plane or on a
# destination that only exists on the source: "name <TAB> destination" lines.
# Returns 2 when the parent could not be rendered.
misdirected_children() {
  local out rows n d
  out=$(render_parent "$1") || return 2
  rows=$(yq -o json -I0 '.' <<<"$out" 2>/dev/null) || return 2
  rows=$(jq -r --argjson map "$(mapping_json)" "$JQ_DKEY"'
    select(type == "object") | if .kind == "List" then .items[] else . end
    | select(.kind == "Application" or .kind == "ApplicationSet")
    | (if .kind == "ApplicationSet" then .spec.template.spec.destination else .spec.destination end // {} | dkey) as $k
    | select($k == "in-cluster" or ($map[$k] != null and $map[$k] != $k))
    | "\(.metadata.name)\t\($k)"' <<<"$rows") || return 2
  while IFS=$'\t' read -r n d; do
    [ -n "$n" ] || continue
    [ "$(role_of "$n")" = "parent" ] && continue   # a nested parent belongs on in-cluster
    printf '%s\t%s\n' "$n" "$d"
  done <<<"$rows"
}

child_fix_hint() {  # $1 source destination key
  local c; c=$(map_cluster "$1")
  printf 'make the parent emit `name: %s` or `server: http://cluster-%s:8001`' "${c:-<cluster>}" "${c:-<cluster>}"
}

# ================================================================= prepare ==
# Writes manifests/<Kind>/<name>.yaml with destinations rewritten + $WORK/prepare-notes.md
cmd_prepare() {
  require_preflight; need yq
  snapshot_source
  hdr "Preparing migrated manifests"
  mkdir -p "$MANIFESTS/Application" "$MANIFESTS/ApplicationSet" "$MANIFESTS/AppProject"
  local notes="$WORK/prepare-notes.md" map name dk role hint paused bad rc n d
  map=$(mapping_json)
  printf '# Prepare notes\n\n' > "$notes"

  # ---- Applications -------------------------------------------------------
  while IFS= read -r app; do
    name=$(jq -r .metadata.name <<<"$app")
    if jq -e '.metadata.ownerReferences[]? | select(.kind=="ApplicationSet")' <<<"$app" >/dev/null; then
      printf -- '- `%s` is generated by ApplicationSet `%s` — migrates with its ApplicationSet, skipped.\n' \
        "$name" "$(jq -r '.metadata.ownerReferences[] | select(.kind=="ApplicationSet") | .name' <<<"$app")" >> "$notes"
      continue
    fi
    dk=$(jq -r "$JQ_DKEY"' .spec.destination | dkey' <<<"$app")
    role=$(role_of "$name")
    if [ -z "$role" ]; then
      role=workload
      if [ "$dk" = "in-cluster" ]; then
        hint=""
        jq -e '[.spec.source.path?, (.spec.sources[]?.path)] | map(select(. != null)) | any(test("(^|/)(apps|app-of-apps|bootstrap|root)(/|$)"))' <<<"$app" >/dev/null && hint=" (path hints App-of-Apps parent)"
        say ""
        say "${B}$name${N} targets in-cluster$hint — source: $(jq -r '.spec.source.repoURL // .spec.sources[0].repoURL' <<<"$app") $(jq -r '.spec.source.path // .spec.sources[0].path // ""' <<<"$app")"
        [ "$(pick "  What does '$name' deploy" "Real workloads (repoint to mapped cluster)" "Only Applications/ApplicationSets/AppProjects (App-of-Apps parent, stays on in-cluster)")" = "Real workloads (repoint to mapped cluster)" ] || role=parent
      fi
      printf '%s\t%s\n' "$name" "$role" >> "$ROLES"
    fi

    # a parent this script paused on the source keeps its auto-sync on Akuity
    paused=$(paused_policy "$name")
    jq --argjson map "$map" --arg role "$role" --argjson paused "${paused:-null}" "$JQ_DKEY $JQ_CLEAN"'
      clean
      | del(.metadata.ownerReferences)
      | if $paused then .spec.syncPolicy.automated = $paused else . end
      | (.spec.destination | dkey) as $k
      | if $role == "parent" then
          .spec.destination = {name: "in-cluster", namespace: "argocd"}
          | if .spec.syncPolicy.syncOptions then
              .spec.syncPolicy.syncOptions |= map(select(. != "CreateNamespace=true")) else . end
        elif $map[$k] then
          .spec.destination = ({name: $map[$k]} + (if .spec.destination.namespace then {namespace: .spec.destination.namespace} else {} end))
        else . end' <<<"$app" | yq -p json -o yaml > "$MANIFESTS/Application/$name.yaml"

    if [ "$role" = "parent" ]; then
      printf -- '- `%s`: App-of-Apps parent, kept on `in-cluster`/`argocd`, `CreateNamespace=true` stripped. **Children it renders must target a real cluster** — fix at the Helm/Kustomize layer; check the chart supports `destination.name` (many hardcode `server:`; Akuity URL is `http://cluster-<name>:8001`, verify it).\n' "$name" >> "$notes"
      jq -e 'tostring | test("in-cluster|kubernetes\\.default\\.svc")' <<<"$(jq '.spec.source.helm // .spec.source.kustomize // {}' <<<"$app")" >/dev/null \
        && printf -- '  - 🔴 its inline values/patches still reference `in-cluster` — that is the CHILD destination.\n' >> "$notes"
      say "Rendering '$name' to check where its children land…"
      bad=$(misdirected_children "$MANIFESTS/Application/$name.yaml"); rc=$?
      if [ "$rc" -eq 2 ]; then
        printf -- '  - ⚠️ could not be rendered here — check by hand where its children land.\n' >> "$notes"
      elif [ -n "$bad" ]; then
        while IFS=$'\t' read -r n d; do
          printf -- '  - 🔴 child `%s` would be sent to `%s` — %s in `%s`.\n' "$n" "$d" "$(child_fix_hint "$d")" "$MANIFESTS/Application/$name.yaml" >> "$notes"
        done <<<"$bad"
        printf -- '  - `migrate-app %s` refuses to run until this is fixed. Re-running `prepare` overwrites manual edits.\n' "$name" >> "$notes"
      else
        printf -- '  - ✅ rendered: no child targets the control plane or an unmapped source destination.\n' >> "$notes"
      fi
    elif [ -z "$(map_cluster "$dk")" ]; then
      printf -- '- 🔴 `%s`: destination `%s` is not in the mapping — left unchanged.\n' "$name" "$dk" >> "$notes"
    fi
    [ "$(jq -r '.metadata.namespace' <<<"$app")" != "argocd" ] && printf -- '- ⚠️ `%s` lives in namespace `%s` (apps-in-any-namespace) — confirm Akuity supports it for this instance.\n' "$name" "$(jq -r .metadata.namespace <<<"$app")" >> "$notes"
  done < <(scoped_apps | jq -c '.[]')

  # ---- ApplicationSets ----------------------------------------------------
  while IFS= read -r as; do
    name=$(jq -r .metadata.name <<<"$as")
    dk=$(jq -r "$JQ_DKEY"' .spec.template.spec.destination | dkey' <<<"$as")
    jq --argjson map "$map" "$JQ_DKEY $JQ_CLEAN"'
      clean
      | (.spec.template.spec.destination | dkey) as $k
      | if (($k | test("\\{\\{")) | not) and ($map[$k] != null) then
          .spec.template.spec.destination = ({name: $map[$k]} + (if .spec.template.spec.destination.namespace then {namespace: .spec.template.spec.destination.namespace} else {} end))
        else . end' <<<"$as" | yq -p json -o yaml > "$MANIFESTS/ApplicationSet/$name.yaml"
    case "$dk" in *'{{'*) printf -- '- ⚠️ ApplicationSet `%s`: templated destination `%s` — check every generator value resolves to a mapped Akuity cluster.\n' "$name" "$dk" >> "$notes" ;; esac
    jq -e 'tostring | test("in-cluster|kubernetes\\.default\\.svc")' <<<"$(jq .spec.generators <<<"$as")" >/dev/null \
      && printf -- '- 🔴 ApplicationSet `%s`: generators reference `in-cluster`/default server — edit by hand.\n' "$name" >> "$notes"
    jq -e '[.. | objects | .clusters? | select(. != null) | select((.selector // {}) == {})] | length > 0' <<<"$as" >/dev/null \
      && printf -- '- 🔴 ApplicationSet `%s`: `clusters` generator without a selector matches EVERY cluster on the instance, incl. the control plane. Add a selector.\n' "$name" >> "$notes"
    jq -e '[.spec.generators | .. | objects | keys[]] | any(. == "git" or . == "scmProvider" or . == "pullRequest" or . == "plugin")' <<<"$as" >/dev/null \
      && printf -- '- ⚠️ ApplicationSet `%s`: generator may need an ApplicationSet Delegate (Settings → Application Set) for private repo/webhook access.\n' "$name" >> "$notes"
    jq -e 'tostring | test("secretRef|secretName")' <<<"$as" >/dev/null \
      && printf -- '- ⚠️ ApplicationSet `%s`: secret references must point at the platform-managed `application-set-secret`.\n' "$name" >> "$notes"
  done < <(scoped_appsets | jq -c '.[]')

  # ---- AppProjects referenced by in-scope objects ------------------------
  local projs p keep
  projs=$( { scoped_apps | jq -r '.[].spec.project'; scoped_appsets | jq -r '.[].spec.template.spec.project // empty'; } | sort -u)
  for p in $projs; do
    case "$p" in *'{{'*) continue ;; esac
    if [ "$p" = "default" ]; then
      printf -- '- `default` AppProject not exported — Akuity has its own; applying it would overwrite that.\n' >> "$notes"; continue
    fi
    keep=false
    for name in $(scoped_apps | jq -r --arg p "$p" '.[] | select(.spec.project == $p) | .metadata.name'); do
      [ "$(role_of "$name")" = "parent" ] && keep=true
    done
    [ "$(scoped_appsets | jq --arg p "$p" '[.[] | select(.spec.template.spec.project == $p)] | length')" -gt 0 ] && keep=true
    jq --argjson map "$map" --argjson keep "$keep" --arg p "$p" "$JQ_DKEY $JQ_CLEAN"'
      .items[] | select(.metadata.name == $p) | clean
      | .spec.destinations = (
          [ (.spec.destinations // [])[] | (dkey) as $k
            | if $map[$k] then ({name: $map[$k]} + (if .namespace then {namespace: .namespace} else {} end))
              elif $k == "in-cluster" then empty
              else . end ]
          + (if $keep then [{name: "in-cluster", namespace: "argocd"}] else [] end)
          | unique)' "$SOURCE_DIR/appprojects.json" | yq -p json -o yaml > "$MANIFESTS/AppProject/$p.yaml"
    [ -s "$MANIFESTS/AppProject/$p.yaml" ] || { rm -f "$MANIFESTS/AppProject/$p.yaml"; printf -- '- 🔴 AppProject `%s` not found on the source.\n' "$p" >> "$notes"; }
  done

  ok "Manifests in $MANIFESTS — REVIEW THEM before migrating."
  say ""; cat "$notes" >&2
}

# ============================================================= migrate-app ==
app_status_new() {  # → "Sync Health" or empty
  [ -n "$ARGOCD_SERVER" ] || return 1
  ACD app get "$1" -o json 2>/dev/null | jq -r '"\(.status.sync.status // "?") \(.status.health.status // "?")"'
}

apply_to_instance() {  # $1 file, $2 key for applied.log
  run AK argocd apply --name "$INSTANCE" -f "$1" || return 1   # never --prune
  [ "$DRY_RUN" = "1" ] || echo "$2" >> "$APPLIED"
}

ensure_project() {  # apply the app's AppProject first if we prepared one
  local p="$1" f="$MANIFESTS/AppProject/$1.yaml"
  [ -f "$f" ] || return 0
  applied "AppProject/$p" && return 0
  say "AppProject '$p' has not been applied to '$INSTANCE' yet:"; cat "$f" >&2
  confirm "Apply AppProject '$p' first?" && apply_to_instance "$f" "AppProject/$p"
}

wait_app_healthy() {  # $1 app, $2 role
  local i s
  if [ "$DRY_RUN" = "1" ]; then say "  (dry-run: '$1' was not applied, skipping the health check)"; return 0; fi
  if [ -n "$ARGOCD_SERVER" ] && ! acd_logged_in; then
    warn "The argocd session for $ARGOCD_SERVER has expired — not polling."
    ARGOCD_SERVER=""
  fi
  if [ -z "$ARGOCD_SERVER" ]; then
    warn "No argocd CLI access — only aggregate counts are available (a stuck app shows as a count, never a reason)."
    cmd_status
    confirm "Is '$1' Synced + Healthy on the new instance (check the UI)?"; return
  fi
  for i in $(seq 1 "$WAIT_ATTEMPTS"); do
    s=$(app_status_new "$1")
    say "  $1: ${s:-not visible yet} ($i/$WAIT_ATTEMPTS)"
    [ "$s" = "Synced Healthy" ] && { ok "$1 Synced/Healthy on the new instance"; return 0; }
    if [ "$2" = "parent" ] && ACD app get "$1" -o json 2>/dev/null | jq -e 'tostring | test("namespace auto creation failed")' >/dev/null; then
      warn "Stale 'namespace auto creation failed' SyncError — CreateNamespace was stripped; kicking one manual sync."
      run ACD app sync "$1" >/dev/null || true
    fi
    sleep "$WAIT_INTERVAL"
  done
  err "$1 did not become Synced/Healthy. Conditions:"
  ACD app get "$1" -o json 2>/dev/null | jq -r '.status.conditions[]? | "  \(.type): \(.message)"' >&2
  [ -n "$(app_status_new "$1")" ] || warn "Empty result can mean the argocd account has no role (Groups empty), not that the app is missing."
  return 1
}

record_live_resources() {  # $1 app → kind|group|ns|name lines
  SRC get application "$1" -n "$SRC_NS" -o json | jq -r '.status.resources[]? | "\(.kind)|\(.group // "")|\(.namespace // "")|\(.name)"'
}

verify_live_resources() {  # $1 resources file, $2 kube-context
  local kind group ns name res missing=0
  while IFS='|' read -r kind group ns name; do
    res="$kind"; [ -n "$group" ] && res="$kind.$group"
    if [ -n "$ns" ]; then
      kubectl --context "$2" get "$res" "$name" -n "$ns" >/dev/null 2>&1 || { err "  MISSING: $res $ns/$name"; missing=$((missing + 1)); }
    else
      kubectl --context "$2" get "$res" "$name" >/dev/null 2>&1 || { err "  MISSING: $res $name"; missing=$((missing + 1)); }
    fi
  done < "$1"
  [ "$missing" -eq 0 ] && ok "All $(wc -l < "$1" | tr -d ' ') live resources still present on $2"
  return "$missing"
}

# Applying a parent whose children point at the control plane undoes their
# migration within seconds (self-heal), so this is a hard stop.
check_parent_children() {  # $1 name, $2 manifest
  local bad rc n d
  say "Rendering '$1' to check where its children land…"
  bad=$(misdirected_children "$2"); rc=$?
  if [ "$rc" -eq 2 ]; then
    warn "Could not render '$1' here. On the source its children target:"
    jq -r --arg p "$1" "$JQ_DKEY"'
      ([.items[] | select(.metadata.name == $p) | .status.resources[]? | select(.kind == "Application") | .name]) as $kids
      | .items[] | select(.metadata.name as $n | $kids | index($n)) | "    \(.metadata.name) → \(.spec.destination | dkey)"' "$SOURCE_DIR/applications.json" >&2
    confirm "Have you verified that $2 sends every child to a real Akuity cluster, not in-cluster?"
    return
  fi
  [ -n "$bad" ] || { ok "No child targets the control plane or an unmapped source destination"; return 0; }
  while IFS=$'\t' read -r n d; do err "  child '$n' would be sent to '$d' — $(child_fix_hint "$d")"; done <<<"$bad"
  return 1
}

source_parent_of() {  # $1 kind, $2 name → name of the source Application tracking it
  SRC get "$1" "$2" -n "$SRC_NS" -o json 2>/dev/null | jq -r '
    ((.metadata.annotations["argocd.argoproj.io/tracking-id"] // "") | split(":")[0] // "") as $a
    | if $a != "" then $a else (.metadata.labels["app.kubernetes.io/instance"] // "") end'
}

# An auto-syncing source parent recreates whatever we delete from under it.
# Pauses it (and any auto-syncing ancestors first, or they would revert that).
pause_source_parent() {  # $1 kind, $2 name, $3 recursion depth
  local p j auto depth="${3:-0}"
  p=$(source_parent_of "$1" "$2")
  [ -n "$p" ] && [ "$p" != "$2" ] && [ "$depth" -lt 5 ] || return 0
  j=$(SRC get application "$p" -n "$SRC_NS" -o json 2>/dev/null) || return 0   # already retired, or not an Application
  auto=$(jq -c '.spec.syncPolicy.automated // empty | select(.enabled != false)' <<<"$j")
  [ -n "$auto" ] || return 0
  warn "Source parent '$p' auto-syncs and would recreate '$2' after it is deleted."
  if jq -e '.metadata.ownerReferences[]? | select(.kind=="ApplicationSet")' <<<"$j" >/dev/null; then
    warn "'$p' is generated by an ApplicationSet, which would revert a pause. Pause auto-sync in that ApplicationSet yourself."
    confirm "Is auto-sync of '$p' already dealt with?"; return
  fi
  confirm "Pause auto-sync on source parent '$p'? (it is restored in the manifest applied to Akuity)" || return 1
  pause_source_parent application "$p" "$((depth + 1))" || return 1
  if [ "$DRY_RUN" != "1" ] && [ -z "$(paused_policy "$p")" ]; then printf '%s\t%s\n' "$p" "$auto" >> "$PAUSED"; fi
  run SRC -n "$SRC_NS" patch application "$p" --type merge -p '{"spec":{"syncPolicy":{"automated":null}}}' || die "could not pause '$p'"
}

cmd_migrate_app() {
  require_preflight
  local name="${1:-}" f role cl ctx proj res
  [ -n "$name" ] || die "Usage: $0 migrate-app <application-name>"
  f="$MANIFESTS/Application/$name.yaml"
  [ -f "$f" ] || die "$f not found — run '$0 prepare' first."
  role=$(role_of "$name"); role="${role:-workload}"
  hdr "Migrating Application '$name' ($role)"

  SRC get application "$name" -n "$SRC_NS" -o json 2>/dev/null \
    | jq -e '.metadata.ownerReferences[]? | select(.kind=="ApplicationSet")' >/dev/null \
    && die "'$name' is owned by an ApplicationSet — use migrate-appset / retire-appset."

  cl=$(yq '.spec.destination.name // ""' "$f")
  if [ "$role" != "parent" ]; then
    [ "$cl" != "in-cluster" ] && [ -n "$cl" ] || die "'$name' still targets '${cl:-server URL}' — fix the mapping or manifest first."
    cluster_healthy "$cl" || { err "Target cluster '$cl' is not Healthy."; confirm "Continue anyway?" || return 1; }
  fi

  cat "$f" >&2
  if [ "$role" = "parent" ]; then
    check_parent_children "$name" "$f" || die "Not applying '$name': fix the child destinations in $f, then re-run."
  fi
  proj=$(yq '.spec.project' "$f")
  [ "$proj" != "default" ] && ensure_project "$proj"
  confirm "Apply '$name' to instance '$INSTANCE' (no --prune)? Both instances will watch the same resources." || return 1
  apply_to_instance "$f" "Application/$name" || die "apply failed"

  wait_app_healthy "$name" "$role" || die "STOP: fix '$name' before touching anything else. The source copy is untouched."

  # ---- retire on the source, non-cascading --------------------------------
  hdr "Retiring '$name' on the source (non-cascading)"
  res="$WORK/resources-$name.txt"
  # a parent's own resources are child Applications, already migrated one by one
  if [ "$role" = "parent" ]; then
    record_live_resources "$name" | grep -v '^Application|argoproj.io|' > "$res"
  else
    record_live_resources "$name" > "$res"
  fi
  say "$(wc -l < "$res" | tr -d ' ') live resources recorded in $res"
  confirm "Delete Application '$name' from $SRC_CONTEXT WITHOUT deleting its resources?" || { warn "Left on source; both sides active."; return 0; }
  pause_source_parent application "$name" || { warn "Left on source (its parent would recreate it); both sides active."; return 0; }
  if SRC get application "$name" -n "$SRC_NS" -o jsonpath='{.metadata.finalizers}' | grep -q 'resources-finalizer'; then
    warn "Carries resources-finalizer.argocd.argoproj.io — a plain delete would CASCADE. Stripping it."
    run SRC -n "$SRC_NS" patch application "$name" --type merge -p '{"metadata":{"finalizers":null}}' || die "could not strip finalizer"
  fi
  run SRC -n "$SRC_NS" delete application "$name" --wait=true || die "delete failed"
  [ "$DRY_RUN" = "1" ] && return 0
  sleep 5
  ctx=$( [ "$role" = "parent" ] && echo "$SRC_CONTEXT" || map_context_for_cluster "$cl")
  verify_live_resources "$res" "$ctx" || die "Workloads missing after delete — investigate NOW."
  ok "'$name' migrated. Next: the next lowest-impact app on this cluster."
}

# ========================================================= ApplicationSets ==
cmd_migrate_appset() {
  require_preflight
  local name="${1:-}" f
  [ -n "$name" ] || die "Usage: $0 migrate-appset <applicationset-name>"
  f="$MANIFESTS/ApplicationSet/$name.yaml"
  [ -f "$f" ] || die "$f not found — run '$0 prepare' first."
  hdr "Migrating ApplicationSet '$name'"
  grep -F "ApplicationSet \`$name\`" "$WORK/prepare-notes.md" >&2 2>/dev/null || true
  say "Needs: Declarative Management on, a Delegate if generators need private access, secrets in application-set-secret."
  if yq -e '.. | select(tag == "!!map" and has("clusters")) | .clusters | select((.selector // {}) == {})' "$f" >/dev/null 2>&1; then
    err "clusters generator without a selector → targets EVERY cluster on '$INSTANCE'."
    AK argocd cluster list --instance-name "$INSTANCE" >&2
    confirm "Apply anyway?" || return 1
  fi
  cat "$f" >&2
  local p; p=$(yq '.spec.template.spec.project // "default"' "$f")
  [ "$p" != "default" ] && ensure_project "$p"
  confirm "Apply ApplicationSet '$name' to '$INSTANCE' (no --prune)?" || return 1
  apply_to_instance "$f" "ApplicationSet/$name" || die "apply failed"
  local kids k
  kids=$(jq -r --arg n "$name" '.items[] | select(any(.metadata.ownerReferences[]?; .kind=="ApplicationSet" and .name==$n)) | .metadata.name' "$SOURCE_DIR/applications.json")
  for k in $kids; do wait_app_healthy "$k" workload || die "STOP: generated app '$k' unhealthy."; done
  ok "ApplicationSet '$name' live on the new instance. Retire the source with: $0 retire-appset $name"
}

cmd_retire_appset() {
  require_preflight
  local name="${1:-}" kids k res
  [ -n "$name" ] || die "Usage: $0 retire-appset <applicationset-name>"
  hdr "Retiring ApplicationSet '$name' on the source (orphan → strip → delete)"
  applied "ApplicationSet/$name" || { warn "'$name' was not applied to '$INSTANCE' by this script."; confirm "Retire anyway?" || return 1; }
  kids=$(SRC get applications -n "$SRC_NS" -o json | jq -r --arg n "$name" '.items[] | select(any(.metadata.ownerReferences[]?; .kind=="ApplicationSet" and .name==$n)) | .metadata.name')
  for k in $kids; do record_live_resources "$k"; done > "$WORK/resources-appset-$name.txt"
  local ctx; ctx=$(map_context_for_cluster "$(yq '.spec.template.spec.destination.name // ""' "$MANIFESTS/ApplicationSet/$name.yaml" 2>/dev/null)")
  [ -n "$ctx" ] || ctx=$(ask_required "kube-context where its workloads run")
  say "Generated Applications: $(echo $kids)"
  confirm "Proceed?" || return 1
  pause_source_parent applicationset "$name" || { warn "Left on source (its parent would recreate it); both sides active."; return 1; }

  run SRC -n "$SRC_NS" delete applicationset "$name" --cascade=orphan || die "orphan delete failed"
  [ "$DRY_RUN" = "1" ] || { sleep 3; verify_live_resources "$WORK/resources-appset-$name.txt" "$ctx" || die "Workloads missing after orphaning."; }
  for k in $kids; do
    run SRC -n "$SRC_NS" patch application "$k" --type merge -p '{"metadata":{"finalizers":null}}'
    run SRC -n "$SRC_NS" delete application "$k"
    [ "$DRY_RUN" = "1" ] || { sleep 2; verify_live_resources "$WORK/resources-appset-$name.txt" "$ctx" || die "Workloads missing after deleting '$k'."; }
  done
  ok "ApplicationSet '$name' retired on the source; workloads intact."
}

# ================================================================== status ==
cmd_status() {
  require_preflight
  hdr "Instance '$INSTANCE'"
  AK argocd instance get "$INSTANCE" -o json 2>/dev/null \
    | jq '[.. | objects | select(has("applicationsStatus")) | .applicationsStatus][0]
          | if . then . + {"_total (applicationCount + appOfAppCount)": ((.applicationCount // 0) + (.appOfAppCount // 0))} else "applicationsStatus not found" end' >&2
  say "(applicationCount EXCLUDES App-of-Apps parents — they are in appOfAppCount.)"
  AK argocd cluster list --instance-name "$INSTANCE" >&2 || true
}

# ================================================================== wizard ==
cmd_wizard() {
  cmd_preflight
  confirm "Run the readiness scan?"                   && cmd_scan
  confirm "Check/fix resource tracking on the source?" && cmd_tracking
  confirm "Connect the mapped clusters?"               && cmd_connect
  cmd_prepare
  pause "Review $MANIFESTS and $WORK/prepare-notes.md"

  hdr "Migration plan — one cluster at a time, lowest impact first"
  local clusters=() c next rehearsed="|"   # rehearsed: apps done in this dry run
  while IFS= read -r c; do clusters+=("$c"); done < <(cut -f2 "$MAPPING" | sort -u)
  while [ "${#clusters[@]}" -gt 0 ]; do
    c=$(pick "Next cluster (lowest-impact first)" "${clusters[@]}" "stop here")
    [ "$c" = "stop here" ] && break
    # plain workload Applications first …
    while :; do
      local todo=()
      for f in "$MANIFESTS"/Application/*.yaml; do
        [ -f "$f" ] || continue
        next=$(basename "$f" .yaml)
        applied "Application/$next" && continue
        case "$rehearsed" in *"|$next|"*) continue ;; esac
        [ "$(role_of "$next")" = "parent" ] && continue
        [ "$(yq '.spec.destination.name' "$f")" = "$c" ] && todo+=("$next")
      done
      [ "${#todo[@]}" -gt 0 ] || { ok "All workload Applications on '$c' migrated."; break; }
      next=$(pick "Next app on '$c' (ONE at a time, lowest impact first)" "${todo[@]}" "done with this cluster")
      [ "$next" = "done with this cluster" ] && break
      ( cmd_migrate_app "$next" ) || { err "Stopped on '$next'. Fix it, then re-run: $0 wizard (state is kept)."; exit 1; }
      [ "$DRY_RUN" = "1" ] && rehearsed="$rehearsed$next|"
    done
    local rest=() x
    for x in "${clusters[@]}"; do [ "$x" = "$c" ] || rest+=("$x"); done
    clusters=(${rest[@]+"${rest[@]}"})
  done

  # … then App-of-Apps parents …
  for f in "$MANIFESTS"/Application/*.yaml; do
    [ -f "$f" ] || continue; next=$(basename "$f" .yaml)
    [ "$(role_of "$next")" = "parent" ] && ! applied "Application/$next" || continue
    confirm "Migrate App-of-Apps parent '$next' now (its children should already be on the new side)?" \
      && { ( cmd_migrate_app "$next" ) || exit 1; }
  done
  # … then ApplicationSets.
  for f in "$MANIFESTS"/ApplicationSet/*.yaml; do
    [ -f "$f" ] || continue; next=$(basename "$f" .yaml)
    applied "ApplicationSet/$next" && continue
    confirm "Migrate ApplicationSet '$next' now?" || continue
    ( cmd_migrate_appset "$next" ) || exit 1
    confirm "Retire '$next' on the source now?" && { ( cmd_retire_appset "$next" ) || exit 1; }
  done
  cmd_status
  ok "Done. Decommission the original Argo CD last, once everything above is Healthy."
  say "If you granted the argocd account role:admin for the migration, remove it now."
}

usage() { sed -n '3,34p' "$0" | sed 's/^# \{0,1\}//'; }

# ==================================================================== main ==
main() {
  local cmd="${1:-wizard}"; [ "$#" -gt 0 ] && shift
  case "$cmd" in -h|--help|help) usage; exit 0 ;; esac
  need jq; need kubectl; need akuity
  [ "$cmd" = "status" ] || ( : </dev/tty ) 2>/dev/null || die "This script is interactive and needs a terminal."
  load_state
  case "$cmd" in
    preflight)       cmd_preflight ;;
    scan)            cmd_scan ;;
    tracking)        cmd_tracking ;;
    connect)         cmd_connect ;;
    prepare)         cmd_prepare ;;
    migrate-app)     cmd_migrate_app "$@" ;;
    migrate-appset)  cmd_migrate_appset "$@" ;;
    retire-appset)   cmd_retire_appset "$@" ;;
    status)          cmd_status ;;
    wizard)          cmd_wizard ;;
    *) usage; exit 1 ;;
  esac
}
main "$@"
