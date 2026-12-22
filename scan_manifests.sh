#!/usr/bin/env bash
#
# Argo CD -> Akuity Platform migration readiness scanner (bash/awk version).
#
# Walks a directory (a cloned GitOps repo, or a `kubectl get applications,
# applicationsets,appprojects -A -o yaml` dump), splits every YAML file into
# its individual documents, and writes a markdown readiness report flagging
# things that need attention before/while migrating to the Akuity Platform.
#
# This is a heuristics-based grep/awk scanner, not a validator: always have
# a human confirm "possible App-of-Apps parent" guesses and any other
# flagged item before editing manifests.
#
# Usage:
#   ./scan_manifests.sh <path-to-repo-or-dump> [output-report.md]
#
# Env:
#   ARGOCD_VERSION  version of the source Argo CD (e.g. v3.6.0). Only used to tell
#                   what an unset resourceTrackingMethod means: annotation on
#                   v3+, label before.
#
# Requires: bash 3.2+, awk, grep, sed, find (all standard on Linux/macOS).

set -u
# (deliberately no -e/pipefail: grep/awk here routinely "fail" by design
# when a pattern simply isn't present in a given manifest, which is a
# normal, expected outcome for this heuristic scanner, not an error.)

if [ "$#" -lt 1 ]; then
  echo "Usage: $0 <path-to-repo-or-dump> [output-report.md]" >&2
  exit 1
fi

SCAN_PATH="$1"
OUT="${2:-migration-report.md}"

if [ ! -e "$SCAN_PATH" ]; then
  echo "Path not found: $SCAN_PATH" >&2
  exit 1
fi

TMPDIR=$(mktemp -d)
trap 'rm -rf "$TMPDIR"' EXIT

SPLIT_DIR="$TMPDIR/split"
mkdir -p "$SPLIT_DIR"
MAP_FILE="$TMPDIR/map.txt"
: > "$MAP_FILE"
# collects "<destination>|<kind>|<object>" so the report can summarise the
# distinct destinations a migration has to map onto Akuity clusters
DEST_FILE="$TMPDIR/dests.txt"
: > "$DEST_FILE"

# --- collect yaml files ---
# (bash 3.2-compatible: no mapfile, which is bash 4+ only and absent on macOS)
FILES=()
if [ -f "$SCAN_PATH" ]; then
  FILES=("$SCAN_PATH")
else
  while IFS= read -r f; do
    FILES+=("$f")
  done < <(find "$SCAN_PATH" -type f \( -name "*.yaml" -o -name "*.yml" \) | sort)
fi

if [ "${#FILES[@]}" -eq 0 ]; then
  echo "No .yaml/.yml files found under: $SCAN_PATH" >&2
  exit 1
fi

# --- split every file into per-document chunks on lines that are exactly "---" ---
# Done in awk rather than csplit: BSD/macOS csplit has no -z (suppress empty)
# or -b (output format), so the GNU invocation is not portable.
idx=0
for f in "${FILES[@]}"; do
  idx=$((idx + 1))
  prefix="$SPLIT_DIR/doc${idx}_"
  awk -v prefix="$prefix" '
    BEGIN { n = 0; out = sprintf("%s%03d.yaml", prefix, n) }
    /^---[[:space:]]*$/ { n++; out = sprintf("%s%03d.yaml", prefix, n); next }
    { print > out }
  ' "$f"
  for docfile in "${prefix}"*.yaml; do
    [ -s "$docfile" ] || continue
    # skip documents that are only blank lines/comments
    grep -qE '^[[:space:]]*[^[:space:]#]' "$docfile" || continue
    # A `kubectl get ... -o yaml` dump is ONE document of `kind: List` whose
    # objects sit under a top-level `items:`. Unwrap each item into its own
    # document, otherwise the whole list is scanned as a single object and
    # everything after the first item is silently missed.
    if grep -qE '^items:' "$docfile"; then
      awk -v prefix="${docfile%.yaml}_item" '
        /^items:/        { inlist = 1; next }
        !inlist          { next }
        /^- /            { n++; out = sprintf("%s%03d.yaml", prefix, n); print substr($0, 3) > out; next }
        /^  / && n       { print substr($0, 3) > out; next }
        /^[[:space:]]*$/ { if (n) print "" > out; next }
        { inlist = 0 }   # next top-level key (kind: List, metadata:) ends the list
      ' "$docfile"
      for itemfile in "${docfile%.yaml}"_item*.yaml; do
        [ -s "$itemfile" ] && echo "$itemfile|$f" >> "$MAP_FILE"
      done
      continue
    fi
    echo "$docfile|$f" >> "$MAP_FILE"
  done
done

# --- helpers -------------------------------------------------------------

# First top-level value for a key (e.g. "kind:", "name:" under metadata).
first_value() {  # $1 = file, $2 = key regex (no colon)
  grep -m1 -E "^[[:space:]]*$2:" "$1" 2>/dev/null \
    | sed -E "s/^[[:space:]]*$2:[[:space:]]*//" \
    | tr -d '"'"'"'' \
    | sed -E 's/[[:space:]]+#.*$//'
}

# name/server of the object's own destination: the LEAST indented "destination:"
# block. Inline helm values may hold other, deeper ones that come first.
dest_field() {  # $1 = file, $2 = "name" or "server"
  awk -v key="$2" '
    /^[[:space:]]*$/ { next }
    { match($0, /^ */); ind = RLENGTH }
    in_block && ind <= base { in_block = 0 }
    in_block && $0 ~ "^ *"key":" { v = $0; sub(/^ */, "", v); val = v }
    /^ *destination:[[:space:]]*(#.*)?$/ && (!seen || ind < base) { seen = 1; in_block = 1; base = ind; val = "" }
    END { if (val != "") print val }
  ' "$1" | sed -E "s/^$2:[[:space:]]*//" | tr -d '"'"'"''
}

is_in_cluster() {  # $1 = dest name, $2 = dest server
  if [ "$1" = "in-cluster" ] || [ "$2" = "https://kubernetes.default.svc" ]; then
    return 0
  fi
  return 1
}

# --- counters --------------------------------------------------------------
n_app=0
n_appset=0
n_appproject=0
n_cm=0

APP_SECTION=""
APPSET_SECTION=""
PROJECT_SECTION=""
CM_SECTION=""

# --- walk every document ---------------------------------------------------
while IFS='|' read -r docfile srcfile; do
  kind=$(first_value "$docfile" "kind")
  [ -n "$kind" ] || continue

  case "$kind" in

    Application)
      n_app=$((n_app + 1))
      name=$(first_value "$docfile" "name")
      dname=$(dest_field "$docfile" "name")
      dserver=$(dest_field "$docfile" "server")
      hint=$(grep -m1 -iE '^[[:space:]]*path:[[:space:]]*.*\b(apps|app-of-apps|bootstrap|root)\b' "$docfile" || true)
      # An App-of-Apps parent often carries the CHILD destination inside an
      # inline helm values / kustomize patch block. The parent's own
      # destination may legitimately stay in-cluster while that nested one
      # must be repointed, so count in-cluster markers beyond the first.
      n_incluster=$(grep -cE 'in-cluster|kubernetes\.default\.svc' "$docfile")
      has_values=$(grep -m1 -E '^[[:space:]]*(values|valuesObject|patches|patchesStrategicMerge):' "$docfile" || true)

      APP_SECTION+="### \`${name:-<unnamed>}\`  (\`$srcfile\`)"$'\n\n'
      echo "${dname:-${dserver:-(unresolved)}}|Application|${name:-<unnamed>}" >> "$DEST_FILE"
      if is_in_cluster "$dname" "$dserver"; then
        if [ -n "$hint" ]; then
          APP_SECTION+="- ⚠️  Targets \`in-cluster\` and looks like a **possible App-of-Apps parent** (source path hints at generating child Applications). Keep \`destination.name: in-cluster\` only if confirmed — requires Declarative Management enabled. Verify manually, this is a heuristic guess."$'\n\n'
        else
          APP_SECTION+="- 🔴 Targets \`in-cluster\` and does not look like an App-of-Apps parent — almost certainly needs \`destination.name\` changed to a real, named, connected cluster before migrating."$'\n\n'
        fi
      else
        APP_SECTION+="- ✅ Already targets a named destination (\`${dname:-$dserver}\`) — no destination change expected."$'\n\n'
      fi
      if [ -n "$has_values" ] && [ "$n_incluster" -gt 1 ]; then
        APP_SECTION+="- 🔴 An inline values/patch block in this Application also references \`in-cluster\`. If this is an App-of-Apps parent, that is the **child** destination and must be repointed to a real cluster — the parent's own destination staying \`in-cluster\` is not enough. Check the child template supports \`destination.name\`; many charts hardcode \`server:\`."$'\n\n'
      fi
      ;;

    ApplicationSet)
      n_appset=$((n_appset + 1))
      name=$(first_value "$docfile" "name")
      dname=$(dest_field "$docfile" "name")
      dserver=$(dest_field "$docfile" "server")
      gens=$(grep -oE '^[[:space:]]*- ?(git|list|clusters|scmProvider|pullRequest|plugin|matrix|merge):' "$docfile" \
             | sed -E 's/^[[:space:]]*-? ?//; s/://' | sort -u | tr '\n' ',' | sed 's/,$//')
      needs_delegate=""
      case "$gens" in *git*|*scmProvider*|*pullRequest*|*plugin*) needs_delegate=1 ;; esac
      has_secret=$(grep -m1 -E 'secretRef|secretName' "$docfile" || true)

      APPSET_SECTION+="### \`${name:-<unnamed>}\`  (\`$srcfile\`)"$'\n\n'
      APPSET_SECTION+="- generators: ${gens:-'(none detected)'}"$'\n\n'
      echo "${dname:-${dserver:-(templated/unresolved)}}|ApplicationSet template|${name:-<unnamed>}" >> "$DEST_FILE"
      if is_in_cluster "$dname" "$dserver"; then
        APPSET_SECTION+="- 🔴 Template destination targets \`in-cluster\` — the *generated* Applications must resolve to a real connected cluster, not the control plane (unless this ApplicationSet itself only generates Application/ApplicationSet/AppProject resources, which is rare)."$'\n\n'
      else
        APPSET_SECTION+="- ✅ Template destination: \`${dname:-${dserver:-'(templated/unresolved)'}}\`"$'\n\n'
      fi
      if [ -n "$needs_delegate" ]; then
        APPSET_SECTION+="- ⚠️  Uses a generator type that commonly needs private repo/registry/webhook access. Confirm whether an ApplicationSet Delegate is needed (Settings → Application Set → Single Managed Cluster)."$'\n\n'
      fi
      if [ -n "$has_secret" ]; then
        APPSET_SECTION+="- ⚠️  References a Secret. Akuity requires ApplicationSet secret references to point at the platform-managed \`application-set-secret\` (or standard repo credentials) — confirm any custom-named secrets are consolidated there."$'\n\n'
      fi
      ;;

    AppProject)
      n_appproject=$((n_appproject + 1))
      name=$(first_value "$docfile" "name")
      # grab the destinations: block until the next top-level (2-space-indented) key
      dest_block=$(awk '
        /^[[:space:]]*destinations:/ { found=1; print; next }
        found && /^[[:space:]]{2}[a-zA-Z]/ { exit }
        found { print }
      ' "$docfile")
      n_entries=$(grep -cE '^\s*-\s' <<<"$dest_block" || true)
      only_in_cluster=1
      if [ "$n_entries" -eq 0 ]; then
        only_in_cluster=0
      else
        while read -r l; do
          case "$l" in
            *"name: in-cluster"*|*"server: https://kubernetes.default.svc"*) ;;
            *) only_in_cluster=0 ;;
          esac
        done < <(grep -E '(name|server):' <<<"$dest_block")
      fi

      PROJECT_SECTION+="### \`${name:-<unnamed>}\`  (\`$srcfile\`)"$'\n\n'
      PROJECT_SECTION+='```'$'\n'"${dest_block:-'(none found)'}"$'\n''```'$'\n\n'
      if [ "$n_entries" -eq 0 ]; then
        PROJECT_SECTION+="- ⚠️  No destinations found/parsed — double check this manually."$'\n\n'
      elif [ "$only_in_cluster" -eq 1 ]; then
        PROJECT_SECTION+="- 🔴 Every destination entry appears to be \`in-cluster\` — will need entries added for each real cluster its member Applications target post-migration (keep \`in-cluster\` only if this project also owns App-of-Apps/ApplicationSet objects)."$'\n\n'
      else
        PROJECT_SECTION+="- ✅ Already references non-in-cluster destination(s)."$'\n\n'
      fi
      ;;

    ConfigMap)
      cm_name=$(first_value "$docfile" "name")
      if [ "$cm_name" = "argocd-cm" ]; then
        n_cm=$((n_cm + 1))
        method=$(first_value "$docfile" "application.resourceTrackingMethod")
        if [ -z "$method" ]; then
          case "${ARGOCD_VERSION:-}" in
            v[12].*)               method="label (default on $ARGOCD_VERSION)" ;;
            v[3-9].*|v[1-9][0-9]*) method="annotation (default on $ARGOCD_VERSION)" ;;
            *)                     method="unset" ;;
          esac
        fi
        flag="✅ OK"
        case "$method" in
          annotation*) ;;
          unset) flag="⚠️  the default is \`annotation\` on Argo CD v3+ (nothing to do) but \`label\` before v3 (set it to \`annotation\`)" ;;
          *) flag="⚠️  needs update to \`annotation\`" ;;
        esac
        CM_SECTION+="- \`$srcfile\`: \`application.resourceTrackingMethod\` = \`$method\` — $flag"$'\n'
      fi
      ;;
  esac
done < "$MAP_FILE"

# --- write the report --------------------------------------------------------
{
  echo "# Akuity Migration Readiness Report"
  echo
  echo "Scanned: \`$SCAN_PATH\`"
  echo
  echo "Found $n_app Application(s), $n_appset ApplicationSet(s), $n_appproject AppProject(s), $n_cm argocd-cm ConfigMap(s)."
  echo

  echo "## Resource tracking method"
  echo
  if [ "$n_cm" -eq 0 ]; then
    echo "- No \`argocd-cm\` ConfigMap found in scanned files. If it exists only in the live cluster (not in Git), check it directly: \`kubectl get cm argocd-cm -n argocd -o jsonpath='{.data.application\\.resourceTrackingMethod}'\`. If unset, the default is \`annotation\` on Argo CD v3+ and \`label\` before v3. \`label\` must be changed to \`annotation\` on the *original* instance before cutover to avoid false OutOfSync diffs."
    echo
  else
    printf '%s\n' "$CM_SECTION"
  fi

  echo "## Destination mapping worksheet"
  echo
  if [ ! -s "$DEST_FILE" ]; then
    echo "- No destinations parsed."
    echo
  else
    echo "Each distinct source destination below needs an Akuity cluster. Confirm the"
    echo "mapping with the user before editing manifests — several destinations may map to"
    echo "several clusters, or be consolidated onto one."
    echo
    cut -d'|' -f1 "$DEST_FILE" | sort -u | while read -r d; do
      [ -n "$d" ] || continue
      n=$(awk -F'|' -v d="$d" '$1==d' "$DEST_FILE" | wc -l | tr -d ' ')
      case "$d" in
        in-cluster|https://kubernetes.default.svc)
          echo "- \`$d\` ($n object(s)) → **Akuity cluster: ________**  ⚠️ on Akuity this name means the *control plane*, so workloads must move to a real cluster; keep it only for App-of-Apps/ApplicationSet/AppProject objects" ;;
        *)
          echo "- \`$d\` ($n object(s)) → **Akuity cluster: ________**" ;;
      esac
      awk -F'|' -v d="$d" '$1==d {printf "    - %s `%s`\n", $2, $3}' "$DEST_FILE"
    done
    echo
  fi

  echo "## Applications"
  echo
  if [ "$n_app" -eq 0 ]; then echo "- None found."; echo; else printf '%s' "$APP_SECTION"; fi

  echo "## ApplicationSets"
  echo
  if [ "$n_appset" -eq 0 ]; then echo "- None found."; echo; else printf '%s' "$APPSET_SECTION"; fi

  echo "## AppProjects"
  echo
  if [ "$n_appproject" -eq 0 ]; then echo "- None found."; echo; else printf '%s' "$PROJECT_SECTION"; fi

  echo "---"
  echo "*Generated by the argocd-to-akuity-migration skill's \`scan_manifests.sh\`. Heuristic flags (App-of-Apps guesses, generator/secret detection) need human confirmation before editing manifests.*"
} > "$OUT"

echo "Wrote report to $OUT ($n_app Applications, $n_appset ApplicationSets, $n_appproject AppProjects, $n_cm argocd-cm found)"
