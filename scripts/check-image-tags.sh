#!/usr/bin/env bash
# check-image-tags.sh — every BeekeepingIT image an environment deploys carries that
# environment's release tag (TiagoJVO/beekeepingit#580, D-27).
#
# It renders the chart at the cluster's pinned tag with the environment's values, so a
# component with no tag here shows up as the chart default, `latest`. All images must
# carry one tag: the chart pin. Only prod may use `v0.0.0`, while it has no release yet
# and its chart pin is still an `-rc`. prod takes no `-rc` image. A cluster that tracks
# main (dev) is skipped.
#
# Authentik is its own release here, so its version must be the one that pin was tested with:
# the `appVersion` of the chart's charts/authentik (beekeepingit#1003). An image tag counts over
# the chart version, which must still be of the same feature line. prod is not compared while it
# has no release yet.
#
# Authentik's database is either the Postgres bundled with its chart (`postgresql.enabled`) or
# the Cluster `authentik-db` that our chart renders (beekeepingit#92): exactly one of the two.
#
# Needs yq v4, helm and git. `--root <dir>` checks another copy of this repo.
# CHART_CACHE_DIR keeps the cloned charts between runs.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
[ "${1:-}" != --root ] || root="$2"

chart_repo=https://github.com/TiagoJVO/beekeepingit
ours=ghcr.io/tiagojvo/beekeepingit/

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
charts="${CHART_CACHE_DIR:-$work/charts}"

failed=0
checked=0
fail() { # <env> <reason> [<HelmRelease>]
  echo "::error file=apps/$1/${3:-beekeepingit}-helmrelease.yaml::$1: $2"
  [ -z "${images:-}" ] || echo "$images"
  failed=1
}

for cluster in "$root"/clusters/*/flux-system.yaml; do
  env="$(basename "$(dirname "$cluster")")"
  images=""
  source_query='select(.kind == "GitRepository" and .metadata.name == "beekeepingit")'
  policy="$(yq "$source_query | .metadata.annotations[\"gitops.beekeepingit/chart-ref-policy\"] // \"\"" "$cluster")"
  [ "$policy" != track-main ] || continue
  checked=$((checked + 1))
  pin="$(yq "$source_query | .spec.ref.tag" "$cluster")"

  [ -d "$charts/$pin" ] ||
    git -c advice.detachedHead=false clone --quiet --depth 1 --branch "$pin" "$chart_repo" "$charts/$pin"
  release="$root/apps/$env/beekeepingit-helmrelease.yaml"
  yq 'select(.kind == "HelmRelease") | .spec.values' "$release" >"$work/values.yaml"
  if ! helm template beekeepingit "$charts/$pin/infra/helm/beekeepingit" \
    --namespace "beekeepingit-$env" --values "$work/values.yaml" >"$work/render.yaml"; then
    fail "$env" "chart $pin does not render with these values"
    continue
  fi

  images="$(yq -N '.. | select(tag == "!!map" and has("image")) | .image' "$work/render.yaml" |
    { grep "^$ours" || true; } | sort -u)"
  if [ -z "$images" ]; then
    fail "$env" "the chart renders no BeekeepingIT image"
    continue
  fi
  tags="$(sed 's/.*://' <<<"$images" | sort -u)"

  if grep -qvE '^v[0-9]+\.[0-9]+\.[0-9]+(-rc[0-9]+)?$' <<<"$tags"; then
    fail "$env" "an image has no release tag"
  elif [ "$(wc -l <<<"$tags")" -ne 1 ]; then
    fail "$env" "the images carry more than one tag"
  elif [ "$tags" = v0.0.0 ] && [ "$env" = prod ] && [[ "$pin" == *-rc* ]]; then
    echo "$env: no release yet, every image is v0.0.0"
    continue
  elif [ "$tags" = v0.0.0 ]; then
    fail "$env" "v0.0.0 is only for prod before its first release"
  elif [ "$env" = prod ] && [[ "$tags" == *-rc* ]]; then
    fail "$env" "prod takes no -rc release, got $tags"
  elif [ "$tags" != "$pin" ]; then
    fail "$env" "the images are $tags but the chart pin is $pin"
  else
    echo "$env: every image is $tags, like the chart pin"
  fi

  images=""
  tested="$(yq '.appVersion' "$charts/$pin/infra/helm/beekeepingit/charts/authentik/Chart.yaml")"
  authentik="$root/apps/$env/authentik-helmrelease.yaml"
  version="$(yq 'select(.kind == "HelmRelease") | .spec.chart.spec.version' "$authentik")"
  image="$(yq 'select(.kind == "HelmRelease") | .spec.values.global.image.tag // ""' "$authentik")"
  if [ "${image:-$version}" != "$tested" ] || [ "${version%.*}" != "${tested%.*}" ]; then
    fail "$env" "authentik is chart $version, image ${image:-$version}, but the release tests authentik $tested" authentik
  else
    echo "$env: authentik is $tested, like the release"
  fi

  own="$(yq -N 'select(.kind == "Cluster" and .metadata.name == "authentik-db") | .metadata.name' \
    "$work/render.yaml")"
  bundled="$(yq 'select(.kind == "HelmRelease") | .spec.values.postgresql.enabled // false' \
    "$root/apps/$env/authentik-helmrelease.yaml")"
  if [ -z "$own" ] && [ "$bundled" != true ]; then
    fail "$env" "authentik has no database: postgresql.enabled is off and chart $pin renders no authentik-db with these values" authentik
  elif [ -n "$own" ] && [ "$bundled" = true ]; then
    fail "$env" "authentik has two databases: turn postgresql.enabled off where chart $pin renders authentik-db" authentik
  elif [ -n "$own" ]; then
    echo "$env: authentik's database is authentik-db"
  else
    echo "$env: authentik's database is the bundled one"
  fi
done

[ "$checked" -gt 0 ] || { echo "::error::no release environment found under $root/clusters"; exit 1; }
exit "$failed"
