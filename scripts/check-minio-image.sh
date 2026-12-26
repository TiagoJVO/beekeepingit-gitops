#!/usr/bin/env bash
# check-minio-image.sh — every environment's MinIO release uses one image, pinned by
# digest, that can be pulled without an account (TiagoJVO/beekeepingit#900).
#
# MinIO's own images stopped being pullable, and nothing noticed until a new staging
# node had no cached copy. .github/workflows/minio-image.yml runs this on every change
# to the MinIO releases and once a week.
#
# Needs yq v4 and docker.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

images=""
for f in apps/*/minio-helmrelease.yaml; do
  for key in image mcImage; do
    ref="$(key="$key" yq -r 'select(.kind == "HelmRelease") | .spec.values[strenv(key)] | (.repository // "") + ":" + (.tag // "")' "$f")"
    if ! [[ "$ref" =~ ^[a-z0-9.-]+/[a-z0-9./_-]+:[A-Za-z0-9._-]+@sha256:[0-9a-f]{64}$ ]]; then
      echo "::error file=$f::$key is '$ref', not <repository>:<tag>@sha256:<digest>"
      exit 1
    fi
    echo "$f $key $ref"
    images+="$ref"$'\n'
  done
done

unique="$(printf '%s' "$images" | sort -u)"
if [ -z "$unique" ] || [ "$(wc -l <<<"$unique")" -ne 1 ]; then
  echo "::error::expected exactly one MinIO image across all environments, found:"
  echo "$unique"
  exit 1
fi

# An empty config directory, so no stored login can hide a registry that needs one.
anonymous="$(mktemp -d)"
if ! docker --config "$anonymous" pull --quiet "${unique}"; then
  echo "::error::$unique cannot be pulled without an account; a new node could not start MinIO"
  exit 1
fi
