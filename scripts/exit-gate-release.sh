#!/usr/bin/env bash
set -euo pipefail

# OSS Exit Gate release helper for firebase/firebaseui-web (Cloud Build).
# Subcommands:
#   pack            Bump versions, pack all @firebase-oss/ui-* tarballs BEFORE auth, scan archives, and write manifest.json.
#   cleanup-ar      Delete only matching existing package versions in OSS Exit Gate Artifact Registry.
#   publish-ar      Obtain keyless Cloud Build SA OAuth token and publish tarballs to Artifact Registry.
#   upload-manifest Upload pre-generated publish_all=false manifest.json to OSS Exit Gate GCS bucket.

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
    local unscoped_name tarball tar_entries encoded_pkg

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
    encoded_pkg="$(node -e 'process.stdout.write(encodeURIComponent(process.argv[1]))' "${pkg_name}")"
    printf '%s\t%s\t%s\t%s\n' "${pkg_name}" "${pkg_ver}" "${tarball}" "${encoded_pkg}" >> "${PACK_DIR}/packages.tsv"
  done

  test -s "${PACK_DIR}/packages.tsv"

  # Generate manifest.json in Node AFTER all tarballs are packed and scanned.
  node -e '
    const fs = require("fs");
    const [tsvPath, tagPath, outPath] = process.argv.slice(1);
    const npmTag = fs.readFileSync(tagPath, "utf8").trim();
    const group1Names = new Set([
      "@firebase-oss/ui-core",
      "@firebase-oss/ui-styles",
      "@firebase-oss/ui-translations",
    ]);
    const g1 = [];
    const g2 = [];
    for (const line of fs.readFileSync(tsvPath, "utf8").trim().split("\n")) {
      if (!line) continue;
      const [pkg, ver] = line.split("\t");
      const unscoped = pkg.includes("/") ? pkg.split("/", 2)[1] : pkg;
      const entry = { name: unscoped, version: ver };
      (group1Names.has(pkg) ? g1 : g2).push(entry);
    }
    const manifest = {
      publish_all: false,
      publishing_groups: [g1, g2]
        .filter((pkgs) => pkgs.length > 0)
        .map((pkgs) => ({ namespace: "@firebase-oss", packages: pkgs })),
      registry_config: {
        npm: {
          tags: [npmTag],
        },
      },
    };
    fs.writeFileSync(outPath, JSON.stringify(manifest, null, 2) + "\n", { mode: 0o600 });
  ' "${PACK_DIR}/packages.tsv" "${PACK_DIR}/npm-tag.txt" "${PACK_DIR}/manifest.json"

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

  while IFS=$'\t' read -r pkg ver _tarball encoded_pkg; do
    local matched_pkg="" line
    while IFS= read -r line; do
      [ -n "${line}" ] || continue
      if [ "${line}" = "${pkg}" ] || [ "${line}" = "${encoded_pkg}" ] \
          || [[ "${line}" == */packages/"${pkg}" ]] \
          || [[ "${line}" == */packages/"${encoded_pkg}" ]]; then
        matched_pkg="${line##*/packages/}"
        break
      fi
    done <<< "${existing_pkgs}"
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
  trap 'rm -f "${npmrc_path:-}"' EXIT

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
  while IFS=$'\t' read -r pkg ver tarball _encoded_pkg; do
    echo "Publishing ${pkg}@${ver} (tag=${npm_tag}) to OSS Exit Gate AR..."
    NPM_CONFIG_USERCONFIG="${npmrc_path}" npm publish "${tarball}" \
      --registry="${REGISTRY}" \
      --tag="${npm_tag}" \
      --access=public
  done < "${PACK_DIR}/packages.tsv"

  rm -f "${npmrc_path}"
  trap - EXIT
}

cmd_upload_manifest() {
  local manifest_path manifest_name
  manifest_path="${PACK_DIR}/manifest.json"
  if [ ! -f "${manifest_path}" ]; then
    echo "ERROR: Expected manifest ${manifest_path} not found. Run 'pack' first." >&2
    exit 1
  fi
  trap 'rm -rf "${PACK_DIR}"' EXIT

  manifest_name="manifest-${BUILD_ID:-manual-$(date -u +%Y%m%dT%H%M%SZ)}-${SHORT_SHA:-unknown}.json"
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
