#!/usr/bin/env bash
# Proves that check-image-tags.sh passes on the committed files and fails on each mistake
# it exists to catch, using throwaway copies of clusters/ and apps/.
set -euo pipefail

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
export CHART_CACHE_DIR="$work/charts"
failures=0

# [RELEASE=authentik] run_case <label> <exit> <expected output> [<env> <command that edits its
# HelmRelease>...]
run_case() {
  local label="$1" want="$2" reason="$3" out got=0
  shift 3
  rm -rf "$work/tree"
  mkdir "$work/tree"
  cp -r "$repo/clusters" "$repo/apps" "$work/tree/"
  if [ "$#" -gt 0 ]; then
    local env="$1"
    shift
    "$@" "$work/tree/apps/$env/${RELEASE:-beekeepingit}-helmrelease.yaml"
  fi
  out="$(bash "$repo/scripts/check-image-tags.sh" --root "$work/tree" 2>&1)" || got=$?
  # Do not let the expected failures become annotations on the pull request.
  out="${out//::error/error}"
  if [ "$got" -eq "$want" ] && [[ "$out" == *"$reason"* ]]; then
    echo "ok: $label"
  else
    echo "FAIL: $label (exit $got, wanted $want and \"$reason\")"
    sed 's/^/    /' <<<"$out"
    failures=$((failures + 1))
  fi
}

all_tags() { sed -i -E "s|^([[:space:]]*tag:).*|\1 $1|" "$2"; }

run_case "the committed files" 0 "staging: authentik is"
run_case "admin tag removed" 1 "an image has no release tag" staging \
  yq -i 'del(.spec.values.admin)'
run_case "latest" 1 "an image has no release tag" staging \
  yq -i '.spec.values.pwa.image.tag = "latest"'
run_case "mixed tags" 1 "more than one tag" staging \
  yq -i '.spec.values.services.services.sync.tag = "v9.9.9"'
run_case "tags that differ from the chart pin" 1 "but the chart pin is" staging \
  all_tags v9.9.9
run_case "v0.0.0 on staging" 1 "v0.0.0 is only for prod" staging \
  all_tags v0.0.0
run_case "an -rc release on prod" 1 "prod takes no -rc" prod all_tags v9.9.9-rc1
release='select(.kind == "HelmRelease")'
RELEASE=authentik run_case "another Authentik chart version" 1 "but the release tests authentik" staging \
  yq -i "($release | .spec.chart.spec.version) = \"2000.1.1\""
RELEASE=authentik run_case "another Authentik image tag" 1 "but the release tests authentik" staging \
  yq -i "($release | .spec.values.global.image.tag) = \"2000.1.1\""


# Authentik's database is the bundled Postgres or the chart's Cluster authentik-db, never neither
# and never both (beekeepingit#92).
database() { # <global.authentikCnpgCluster> <postgresql.enabled> <beekeepingit HelmRelease>
  yq -i "($release | .spec.values.global.authentikCnpgCluster) = $1" "$3"
  yq -i "($release | .spec.values.postgresql.enabled) = $2" "$(dirname "$3")/authentik-helmrelease.yaml"
}
run_case "no Authentik database" 1 "authentik has no database" staging database false false
# The pinned release may be older than the chart's Cluster: a stand-in renders it on the value.
cp -r "$CHART_CACHE_DIR" "$work/charts-with-db"
for chart in "$work"/charts-with-db/*/infra/helm/beekeepingit; do
  cat >"$chart/templates/zz-authentik-db-stand-in.yaml" <<'YAML'
{{- if .Values.global.authentikCnpgCluster }}
apiVersion: postgresql.cnpg.io/v1
kind: Cluster
metadata:
  name: authentik-db
{{- end }}
YAML
done
CHART_CACHE_DIR="$work/charts-with-db" run_case "two Authentik databases" 1 \
  "authentik has two databases" staging database true true
CHART_CACHE_DIR="$work/charts-with-db" run_case "Authentik on authentik-db" 0 \
  "staging: authentik's database is authentik-db" staging database true false

[ "$failures" -eq 0 ] || exit 1
