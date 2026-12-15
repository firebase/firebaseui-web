#!/usr/bin/env bash
set -euo pipefail

# OSS Exit Gate release helper for firebaseui (v6 branch, Cloud Build only).
# Subcommands (each intended to run in its own Cloud Build step):
#   cleanup-ar      Delete only matching colliding version in firebaseui-web--npm Artifact Registry.
#   publish-ar      Obtain keyless OAuth token, publish staged tarball to Artifact Registry, and write manifest.json.
#   upload-manifest Upload pre-generated publish_all=false manifest.json to OSS Exit Gate GCS bucket.

AR_PROJECT="oss-exit-gate-prod"
AR_LOCATION="us"
AR_REPO="firebaseui-web--npm"
PKG_NAME="firebaseui"
REGISTRY="https://us-npm.pkg.dev/${AR_PROJECT}/${AR_REPO}/"
REGISTRY_HOST="//us-npm.pkg.dev/${AR_PROJECT}/${AR_REPO}/"
MANIFEST_BUCKET="gs://oss-exit-gate-prod-projects-bucket/firebaseui-web/npm/manifests"
STAGE_DIR="${EXIT_GATE_STAGE_DIR:-/workspace/.exit-gate-v6}"

require_staged() {
  if [ ! -f "${STAGE_DIR}/version.txt" ]; then
    echo "ERROR: ${STAGE_DIR}/version.txt not found. Run buildtools/publish.sh stage first." >&2
    exit 1
  fi
  PKG_VER="$(cat "${STAGE_DIR}/version.txt")"
  TARBALL="${STAGE_DIR}/${PKG_NAME}-${PKG_VER}.tgz"
  if [ ! -f "${TARBALL}" ]; then
    echo "ERROR: Expected tarball ${TARBALL} not found." >&2
    exit 1
  fi
}

cmd_cleanup_ar() {
  require_staged
  if gcloud artifacts versions describe "${PKG_VER}" \
      --project="${AR_PROJECT}" \
      --location="${AR_LOCATION}" \
      --repository="${AR_REPO}" \
      --package="${PKG_NAME}" >/dev/null 2>&1; then
    gcloud artifacts versions delete "${PKG_VER}" \
      --project="${AR_PROJECT}" \
      --location="${AR_LOCATION}" \
      --repository="${AR_REPO}" \
      --package="${PKG_NAME}" \
      --delete-tags \
      --quiet
  fi
}

cmd_publish_ar() {
  require_staged
  local npmrc_path access_token
  npmrc_path="$(mktemp /tmp/exit-gate-v6.npmrc.XXXXXX)"
  trap 'rm -f "${npmrc_path}"' EXIT

  if command -v gcloud >/dev/null 2>&1; then
    access_token="$(gcloud auth print-access-token)"
  else
    access_token="$(node -e '
      fetch("http://metadata.google.internal/computeMetadata/v1/instance/service-accounts/default/token", {
        headers: { "Metadata-Flavor": "Google" }
      }).then(r => { if (!r.ok) throw new Error(r.status); return r.json(); })
        .then(d => process.stdout.write(d.access_token));
    ')"
  fi
  test -n "${access_token}"

  (
    umask 077
    cat <<NPMRC > "${npmrc_path}"
registry=${REGISTRY}
${REGISTRY_HOST}:_authToken=${access_token}
${REGISTRY_HOST}:always-auth=true
NPMRC
  )

  echo "Publishing ${PKG_NAME}@${PKG_VER} to OSS Exit Gate AR..."
  NPM_CONFIG_USERCONFIG="${npmrc_path}" npm publish "${TARBALL}" \
    --registry="${REGISTRY}" \
    --tag="latest" \
    --access=public

  node -e '
    const fs = require("fs");
    const [pkg, ver, outPath] = process.argv.slice(1);
    const manifest = {
      publish_all: false,
      publishing_groups: [
        {
          packages: [{ name: pkg, version: ver }],
        },
      ],
      registry_config: {
        npm: {
          tags: ["latest"],
        },
      },
    };
    fs.writeFileSync(outPath, JSON.stringify(manifest, null, 2) + "\n", { mode: 0o600 });
  ' "${PKG_NAME}" "${PKG_VER}" "${STAGE_DIR}/manifest.json"

  rm -f "${npmrc_path}"
  trap - EXIT
}

cmd_upload_manifest() {
  require_staged
  local manifest_path manifest_name
  manifest_path="${STAGE_DIR}/manifest.json"
  if [ ! -f "${manifest_path}" ]; then
    echo "ERROR: Expected manifest ${manifest_path} not found. Run publish-ar first." >&2
    exit 1
  fi
  trap 'rm -f "${manifest_path}" "${TARBALL}"' EXIT

  manifest_name="manifest-v6-${PKG_VER}-${BUILD_ID:-manual-$(date -u +%Y%m%dT%H%M%SZ)}.json"
  gcloud storage cp --if-generation-match=0 "${manifest_path}" "${MANIFEST_BUCKET}/${manifest_name}"
  echo "Uploaded OSS Exit Gate release manifest to ${MANIFEST_BUCKET}/${manifest_name}."

  rm -f "${manifest_path}" "${TARBALL}"
  trap - EXIT
}

case "${1:-}" in
  cleanup-ar) cmd_cleanup_ar ;;
  publish-ar) cmd_publish_ar ;;
  upload-manifest) cmd_upload_manifest ;;
  *)
    echo "Usage: $0 {cleanup-ar|publish-ar|upload-manifest}" >&2
    exit 1
    ;;
esac
