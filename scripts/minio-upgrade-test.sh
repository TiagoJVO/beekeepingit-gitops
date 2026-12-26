#!/usr/bin/env bash
# minio-upgrade-test.sh — proves on a throwaway k3d cluster that the MinIO releases in
# apps/*/ start, that they can read data written by the release they replace
# (TiagoJVO/beekeepingit#900), and that they leave no default `console` user
# (TiagoJVO/beekeepingit#920).
#
# For each environment, with that environment's real chart version and values:
#   1. install with the previous images, which creates `console`, and write data. Those
#      images can no longer be pulled, so they are rebuilt from MinIO's own release
#      binaries on GitHub, checked against pinned checksums;
#   2. staging/prod only: drop the cached image, so the pod is stuck in ImagePullBackOff
#      with its volume, as it was on staging. dev upgrades from a running pod;
#   3. `helm upgrade` to the committed values, bucket/user job included;
#   4. check the volume is the same one, everything written in step 1 is intact and
#      `console` is gone;
#   5. write, restart the pod, and check everything again;
#   6. install the committed values from scratch in another namespace, with no `console`.
#
# The upgrade is one-way: MinIO releases from January 2025 on write object metadata
# version 3, which this previous release cannot read ("Unknown xl meta version 3").
#
# Not covered: staging's volume is a cloud block volume, this one is a local directory.
#
# Needs docker, k3d, kubectl, helm and yq v4. Creates and deletes its own cluster and
# uses its own kubeconfig, so it cannot touch another one.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

OLD_MINIO=RELEASE.2024-12-18T13-15-44Z
OLD_MINIO_SHA256=88182336ab5793488f2caad54846056b330f0dcb5c488b60d52434beeebae3ca
OLD_MC=RELEASE.2024-11-21T17-21-54Z
OLD_MC_SHA256=0312010a9d0aa7a52b4dfb14330f289ee4e295def80b3a3f530d4f38c1b71da0
OLD_IMAGES=("quay.io/minio/minio:$OLD_MINIO" "quay.io/minio/mc:$OLD_MC")

cluster=minio-upgrade-test
LAST_STATE='{range .items[*].status.containerStatuses[*]}restartCount={.restartCount} lastState.terminated: reason={.lastState.terminated.reason} exitCode={.lastState.terminated.exitCode}{"\n"}{end}'
work="$(mktemp -d)"
export KUBECONFIG="$work/kubeconfig"
ns=""

finish() {
  status=$?
  if [ "$status" -ne 0 ] && [ -n "$ns" ]; then
    echo "::group::state of $ns at failure"
    kubectl -n "$ns" get all,pvc -o wide || true
    kubectl -n "$ns" get events --sort-by=.lastTimestamp | tail -40 || true
    kubectl -n "$ns" logs -l app=minio --tail=50 || true
    kubectl -n "$ns" logs -l app=minio-job --all-containers --tail=50 || true
    # A killed container can still look Running with 0 restarts for a few seconds (#965).
    sleep 20
    kubectl -n "$ns" get pod -l app=minio -o jsonpath="$LAST_STATE" || true
    echo "::endgroup::"
  fi
  k3d cluster delete "$cluster" >/dev/null 2>&1 || true
  rm -rf "$work"
  exit "$status"
}
trap finish EXIT

fail() {
  echo "::error::$*"
  exit 1
}

release() { # <env> <yq path below the HelmRelease>
  yq "select(.kind == \"HelmRelease\") | $2" "apps/$1/minio-helmrelease.yaml"
}

helm_apply() { # <env> <values file>
  local version
  version="$(release "$1" .spec.chart.spec.version)"
  [ -n "$version" ] || fail "$1: no chart version"
  helm upgrade --install minio minio --repo https://charts.min.io/ --version "$version" \
    --namespace "$ns" --values "$2" --wait --timeout 5m >/dev/null
}

create_namespace() { # <name>
  ns="$1"
  kubectl create namespace "$ns"
  # Stands in for the Secret the umbrella chart generates.
  kubectl -n "$ns" create secret generic root-credentials \
    --from-literal=rootUser=root --from-literal=rootPassword="$(openssl rand -hex 20)"
}

in_pod() { # <shell script>, stdin is passed on
  kubectl -n "$ns" exec -i deploy/minio -- sh -ec "$1"
}

# Retries, because the chart has no readiness probe: "ready" only means "started".
login() {
  for _ in $(seq 30); do
    # shellcheck disable=SC2016 # expanded inside the pod
    if in_pod 'mc --config-dir /tmp/mc alias set m http://127.0.0.1:9000 "$MINIO_ROOT_USER" "$MINIO_ROOT_PASSWORD" >/dev/null 2>&1'; then
      return
    fi
    sleep 2
  done
  fail "$ns: MinIO did not answer"
}

mc() {
  in_pod "mc --config-dir /tmp/mc $*"
}

# Uploads stdin from a file, not with `mc pipe`: for an unknown size that takes a 528 MiB
# buffer, and Go sometimes writes zeros to all of it, over the pod's 256Mi limit (#965).
put() { # <target>
  in_pod "cat > /tmp/upload && mc --config-dir /tmp/mc cp /tmp/upload $1"
}

sum() { sha256sum | cut -d' ' -f1; }

pvc_uid() { kubectl -n "$ns" get pvc minio -o jsonpath='{.metadata.uid}/{.spec.volumeName}'; }

running_image() {
  kubectl -n "$ns" get pod -l app=minio -o jsonpath='{.items[*].spec.containers[0].image}'
}

write_data() {
  login
  mc mb m/data
  mc version enable m/data
  in_pod 'cat > /tmp/upload' <"$work/small" && mc cp --tags env=old /tmp/upload m/data/small
  in_pod 'cat > /tmp/upload' <"$work/large" && mc cp /tmp/upload m/data/dir/large
  echo first | put m/data/versioned
  echo second | put m/data/versioned
  mc anonymous set download m/data
  in_pod 'rm /tmp/upload'
}

check_data() {
  login
  [ "$(mc cat m/data/small | sum)" = "$(sum <"$work/small")" ] || fail "$ns: small object changed"
  [ "$(mc cat m/data/dir/large | sum)" = "$(sum <"$work/large")" ] || fail "$ns: large object changed"
  [ "$(mc cat m/data/versioned)" = second ] || fail "$ns: latest version changed"
  [ "$(mc ls --versions m/data/versioned | wc -l)" -eq 2 ] || fail "$ns: a version was lost"
  mc tag list m/data/small | grep old >/dev/null || fail "$ns: tags were lost"
  mc anonymous get m/data | grep download >/dev/null || fail "$ns: bucket policy was lost"
}

has_console_user() { mc admin user info m console >/dev/null 2>&1; }

# What the chart's job leaves behind: no default user, and the release's buckets.
check_job() { # <env>
  login
  local users
  users="$(mc admin user ls m)"
  ! grep -w console <<<"$users" || fail "$ns: the chart's default user exists"
  local buckets
  buckets="$(release "$1" '.spec.values.buckets[].name')"
  for bucket in $buckets; do
    mc stat "m/$bucket" >/dev/null || fail "$ns: bucket $bucket is missing"
  done
}

lose_cached_image() {
  local node="k3d-$cluster-server-0" reason=""
  kubectl cordon "$node" >/dev/null
  kubectl -n "$ns" delete pod -l app=minio --wait
  # Both old tags are one image, so this removes both.
  docker exec "$node" crictl rmi "${OLD_IMAGES[0]}" >/dev/null
  kubectl uncordon "$node" >/dev/null
  for _ in $(seq 60); do
    reason="$(kubectl -n "$ns" get pod -l app=minio -o jsonpath='{.items[*].status.containerStatuses[0].state.waiting.reason}')"
    [ "$reason" != ImagePullBackOff ] || break
    sleep 2
  done
  [ "$reason" = ImagePullBackOff ] || fail "$ns: expected ImagePullBackOff, got '$reason'"
  echo "$ns: stuck in ImagePullBackOff, like staging"
}

import_old_images() { k3d image import --cluster "$cluster" "${OLD_IMAGES[@]}" >/dev/null; }

echo "--- rebuilding the previous images from MinIO's release binaries"
mkdir "$work/image"
curl -fsSL --retry 3 -o "$work/image/minio" \
  "https://github.com/minio/minio/releases/download/$OLD_MINIO/minio.linux-amd64.$OLD_MINIO"
curl -fsSL --retry 3 -o "$work/image/mc" \
  "https://github.com/minio/mc/releases/download/$OLD_MC/mc.linux-amd64.$OLD_MC"
sha256sum --check --strict <<<"$OLD_MINIO_SHA256  $work/image/minio
$OLD_MC_SHA256  $work/image/mc"
chmod 755 "$work/image/minio" "$work/image/mc"
# The current image only lends its shell and entrypoint; both binaries are replaced.
new_image="$(release staging '.spec.values.image | .repository + ":" + .tag')"
printf 'FROM %s\nCOPY minio mc /usr/bin/\n' "$new_image" >"$work/image/Dockerfile"
docker build --quiet -t "${OLD_IMAGES[0]}" -t "${OLD_IMAGES[1]}" "$work/image"
docker run --rm --entrypoint /usr/bin/minio "${OLD_IMAGES[0]}" --version | grep "$OLD_MINIO"

head -c 1000 /dev/urandom >"$work/small"               # stored inside the metadata file
head -c $((40 * 1024 * 1024)) /dev/urandom >"$work/large" # uploaded in several parts

k3d cluster create "$cluster" --no-lb --k3s-arg '--disable=traefik@server:0' \
  --kubeconfig-update-default=false --wait --timeout 180s
k3d kubeconfig get "$cluster" >"$KUBECONFIG"

for file in apps/*/minio-helmrelease.yaml; do
  env="$(basename "$(dirname "$file")")"
  release "$env" .spec.values >"$work/$env-new.yaml"
  # Without `users` the chart creates its default user, as the previous releases did.
  yq 'del(.image, .mcImage, .users, .customCommands)' "$work/$env-new.yaml" >"$work/$env-old.yaml"

  echo "--- $env: previous release"
  create_namespace "upgrade-$env"
  import_old_images
  helm_apply "$env" "$work/$env-old.yaml"
  [ "$(running_image)" = "${OLD_IMAGES[0]}" ] || fail "$ns: not running the previous image"
  write_data
  check_data
  has_console_user || fail "$ns: the previous release did not create the default user"
  volume="$(pvc_uid)"
  [ "$env" = dev ] || lose_cached_image

  echo "--- $env: upgrade to the committed values"
  helm_apply "$env" "$work/$env-new.yaml"
  kubectl -n "$ns" wait --for=delete pod -l "app=minio,pod-template-hash!=$(kubectl -n "$ns" get rs -l app=minio --sort-by=.metadata.creationTimestamp -o jsonpath='{.items[-1:].metadata.labels.pod-template-hash}')" --timeout=120s
  [ "$(running_image)" = "$new_image" ] || fail "$ns: not running the committed image"
  [ "$(pvc_uid)" = "$volume" ] || fail "$ns: the volume was replaced"
  check_data
  check_job "$env"
  echo written-after-upgrade | put m/data/after
  [ "$(in_pod 'id -u')" = 1000 ] || fail "$ns: not running as the volume's owner"

  echo "--- $env: everything is still there after a restart"
  kubectl -n "$ns" delete pod -l app=minio --wait
  kubectl -n "$ns" rollout status deploy/minio --timeout=120s
  check_data
  [ "$(mc cat m/data/after)" = written-after-upgrade ] || fail "$ns: new object unreadable"
  helm uninstall minio --namespace "$ns" --wait >/dev/null

  echo "--- $env: fresh install"
  create_namespace "fresh-$env"
  helm_apply "$env" "$work/$env-new.yaml"
  check_job "$env"
  helm uninstall minio --namespace "$ns" --wait >/dev/null
  echo "$env: ok"
done
ns=""
