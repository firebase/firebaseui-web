#!/usr/bin/env bash
set -euo pipefail

# OSS Exit Gate release helper for firebase/firebaseui-web (Cloud Build).
# Subcommands:
#   pack            Bump versions, pack all @firebase-oss/ui-* tarballs BEFORE auth, and inspect archives.
#   cleanup-ar      Delete only matching existing package versions in OSS Exit Gate Artifact Registry.
#   publish-ar      Obtain keyless Cloud Build SA OAuth token and publish tarballs to Artifact Registry.
#   upload-manifest Build explicit publish_all=false manifest.json and upload to OSS Exit Gate GCS bucket.

AR_PROJECT="oss-exit-gate-prod"
AR_LOCATION="us"
AR_REPO="firebaseui-web--npm"
REGISTRY="https://us-npm.pkg.dev/${AR_PROJECT}/${AR_REPO}/"
REGISTRY_HOST="//us-npm.pkg.dev/${AR_PROJECT}/${AR_REPO}/"
MANIFEST_BUCKET="gs://oss-exit-gate-prod-projects-bucket/firebaseui-web/npm/manifests"
PACK_DIR="/workspace/.exit-gate-pack"

cmd_pack() {
  rm -rf "${PACK_DIR}"
  mkdir -p "${PACK_DIR}"

  if [ -n "${TAG_NAME:-}" ]; then
    echo "Git Tag detected: ${TAG_NAME}"
    NPM_TAG="latest"
    OVERRIDE_VERSION="${TAG_NAME#v}"
  else
    echo "No Git Tag detected (Commit trigger)"
    NPM_TAG="exp"
    OVERRIDE_VERSION=""
  fi
  printf '%s\n' "${NPM_TAG}" > "${PACK_DIR}/npm-tag.txt"
  : > "${PACK_DIR}/packages.tsv"

  local pkg_dirs=()
  local pkg_names=()
  local pkg_vers=()

  # Pass 1: discover publishable @firebase-oss/ui-* packages, verify no Wombat registry remains,
  # and bump all versions BEFORE packing so pnpm resolves workspace:* refs consistently.
  for pkg_json in packages/*/package.json; do
    [ -f "${pkg_json}" ] || continue
    local pkg_dir is_private pkg_name pub_registry base_ver pkg_ver
    pkg_dir="$(dirname "${pkg_json}")"
    is_private="$(node -e 'console.log(Boolean(require("./" + process.argv[1]).private))' "${pkg_json}")"
    if [ "${is_private}" = "true" ]; then
      continue
    fi
    pkg_name="$(node -e 'console.log(require("./" + process.argv[1]).name)' "${pkg_json}")"
    case "${pkg_name}" in
      @firebase-oss/ui-*) ;;
      *) continue ;;
    esac

    pub_registry="$(node -e 'console.log((require("./" + process.argv[1]).publishConfig || {}).registry || "")' "${pkg_json}")"
    if [[ "${pub_registry}" == *"wombat-dressing-room"* ]]; then
      echo "ERROR: ${pkg_json} still points publishConfig.registry to Wombat (${pub_registry})" >&2
      exit 1
    fi

    if [ -n "${OVERRIDE_VERSION}" ]; then
      pkg_ver="${OVERRIDE_VERSION}"
    else
      base_ver="$(node -e 'console.log(require("./" + process.argv[1]).version)' "${pkg_json}")"
      pkg_ver="${base_ver}-exp.${SHORT_SHA}"
    fi

    (
      cd "${pkg_dir}"
      npm --no-git-tag-version --allow-same-version version "${pkg_ver}"
    )

    pkg_dirs+=("${pkg_dir}")
    pkg_names+=("${pkg_name}")
    pkg_vers+=("${pkg_ver}")
  done

  # Pass 2: pack tarballs into staging directory and scan entries for credential leaks.
  local idx
  for idx in "${!pkg_dirs[@]}"; do
    local pkg_dir="${pkg_dirs[${idx}]}"
    local pkg_name="${pkg_names[${idx}]}"
    local pkg_ver="${pkg_vers[${idx}]}"
    local unscoped_name tarball tar_entries

    echo "Packing ${pkg_name}@${pkg_ver} (tag=${NPM_TAG})..."
    (
      cd "${pkg_dir}"
      pnpm pack --pack-destination "${PACK_DIR}"
    )

    unscoped_name="${pkg_name#@}"
    tarball="${PACK_DIR}/${unscoped_name/\//-}-${pkg_ver}.tgz"
    if [ ! -f "${tarball}" ]; then
      echo "ERROR: Expected tarball ${tarball} not found" >&2
      exit 1
    fi

    tar_entries="$(tar -tzf "${tarball}")"
    if printf '%s\n' "${tar_entries}" | grep -Eq '(^|/)(gha-creds-[^/]*\.json|\.npmrc|manifest\.json)$'; then
      echo "ERROR: Forbidden file detected in tarball ${tarball}" >&2
      exit 1
    fi
    printf '%s\t%s\t%s\n' "${pkg_name}" "${pkg_ver}" "${tarball}" >> "${PACK_DIR}/packages.tsv"
  done

  test -s "${PACK_DIR}/packages.tsv"
  echo "Packed packages:"
  cat "${PACK_DIR}/packages.tsv"
}

cmd_cleanup_ar() {
  local existing_pkgs
  existing_pkgs="$(gcloud artifacts packages list \
    --project="${AR_PROJECT}" \
    --location="${AR_LOCATION}" \
    --repository="${AR_REPO}" \
    --format='value(name)')"

  while IFS=$'\t' read -r pkg ver _tarball; do
    local matched_pkg
    matched_pkg="$(python3 - "${pkg}" "${existing_pkgs}" <<'PY'
import sys, urllib.parse
pkg = sys.argv[1]
encoded = urllib.parse.quote(pkg, safe="")
for line in sys.argv[2].splitlines():
    name = line.strip()
    if name.endswith("/packages/" + pkg) or name.endswith("/packages/" + encoded) or name in (pkg, encoded):
        print(name.rsplit("/packages/", 1)[-1])
        break
PY
)"
    if [ -n "${matched_pkg}" ] && gcloud artifacts versions describe "${ver}" \
        --project="${AR_PROJECT}" \
        --location="${AR_LOCATION}" \
        --repository="${AR_REPO}" \
        --package="${matched_pkg}" >/dev/null 2>&1; then
      gcloud artifacts versions delete "${ver}" \
        --project="${AR_PROJECT}" \
        --location="${AR_LOCATION}" \
        --repository="${AR_REPO}" \
        --package="${matched_pkg}" \
        --delete-tags \
        --quiet
    fi
  done < "${PACK_DIR}/packages.tsv"
}

cmd_publish_ar() {
  local npmrc_path access_token npm_tag
  npmrc_path="$(mktemp /tmp/exit-gate.npmrc.XXXXXX)"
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
@firebase-oss:registry=${REGISTRY}
${REGISTRY_HOST}:_authToken=${access_token}
${REGISTRY_HOST}:always-auth=true
NPMRC
  )

  npm_tag="$(cat "${PACK_DIR}/npm-tag.txt")"
  while IFS=$'\t' read -r pkg ver tarball; do
    echo "Publishing ${pkg}@${ver} (tag=${npm_tag}) to OSS Exit Gate AR..."
    NPM_CONFIG_USERCONFIG="${npmrc_path}" npm publish "${tarball}" \
      --registry="${REGISTRY}" \
      --tag="${npm_tag}" \
      --access=public
  done < "${PACK_DIR}/packages.tsv"
}

cmd_upload_manifest() {
  local manifest_path manifest_name
  manifest_path="$(mktemp /tmp/exit-gate-manifest.XXXXXX.json)"
  trap 'rm -f "${manifest_path}"; rm -rf "${PACK_DIR}"' EXIT

  python3 - "${PACK_DIR}/packages.tsv" "${PACK_DIR}/npm-tag.txt" "${manifest_path}" <<'PY'
import json, sys

tsv_path, tag_path, out_path = sys.argv[1:4]
npm_tag = open(tag_path).read().strip()
group1_names = {
    "@firebase-oss/ui-core",
    "@firebase-oss/ui-styles",
    "@firebase-oss/ui-translations",
}
g1, g2 = [], []
for line in open(tsv_path):
    pkg, ver, _ = line.rstrip("\n").split("\t")
    unscoped = pkg.split("/", 1)[1] if "/" in pkg else pkg
    entry = {"name": unscoped, "version": ver}
    (g1 if pkg in group1_names else g2).append(entry)

manifest = {
    "publish_all": False,
    "publishing_groups": [
        {"namespace": "@firebase-oss", "packages": pkgs}
        for pkgs in (g1, g2)
        if pkgs
    ],
    "registry_config": {
        "npm": {
            "tags": [npm_tag],
        }
    },
}
with open(out_path, "w") as f:
    json.dump(manifest, f, indent=2)
    f.write("\n")
PY

  manifest_name="manifest-${BUILD_ID:-manual}-${SHORT_SHA:-unknown}.json"
  gcloud storage cp --if-generation-match=0 "${manifest_path}" "${MANIFEST_BUCKET}/${manifest_name}"
  echo "Uploaded OSS Exit Gate release manifest to ${MANIFEST_BUCKET}/${manifest_name}."
}

case "${1:-}" in
  pack) cmd_pack ;;
  cleanup-ar|publish-ar|upload-manifest)
    if [ ! -f "${PACK_DIR}/packages.tsv" ]; then
      echo "ERROR: ${PACK_DIR}/packages.tsv not found. Run 'pack' first." >&2
      exit 1
    fi
    case "${1}" in
      cleanup-ar) cmd_cleanup_ar ;;
      publish-ar) cmd_publish_ar ;;
      upload-manifest) cmd_upload_manifest ;;
    esac
    ;;
  *)
    echo "Usage: $0 {pack|cleanup-ar|publish-ar|upload-manifest}" >&2
    exit 1
    ;;
esac
