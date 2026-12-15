#!/bin/bash
# Copyright 2019 Google Inc. All Rights Reserved.
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#      http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

# Publishes a new v6 version of the firebaseui NPM package via OSS Exit Gate.
# v6 publishing is Cloud Build only (see buildtools/publish/cloudbuild.yaml),
# running under the firebaseui-builder@fir-oss.iam.gserviceaccount.com service
# account. The release notes are generated from CHANGELOG.md, and the Twitter
# and hub credentials are decrypted by Cloud Build.
#
# Usage (invoked by buildtools/publish/cloudbuild.yaml):
# $ EXIT_GATE_STAGE_DIR=/workspace/.exit-gate-v6 buildtools/publish.sh stage <major|minor|patch>
# $ EXIT_GATE_STAGE_DIR=/workspace/.exit-gate-v6 buildtools/publish.sh finalize

# CD to the root FirebaseUI directory, which should be the parent directory of
# buildtools/.
set -e

printusage() {
  echo "Usage (Cloud Build only; EXIT_GATE_STAGE_DIR must be set):"
  echo "  buildtools/publish.sh stage <patch|minor|major>"
  echo "  buildtools/publish.sh finalize"
  echo ""
  echo "For 'stage', REPOSITORY_ORG and REPOSITORY_NAME must also be set."
  echo "e.g. REPOSITORY_ORG=firebase, REPOSITORY_NAME=firebaseui-web"
}

if [[ -z "${EXIT_GATE_STAGE_DIR:-}" ]]; then
  echo "ERROR: EXIT_GATE_STAGE_DIR is not set. v6 releases are Cloud Build only; run via buildtools/publish/cloudbuild.yaml." >&2
  printusage >&2
  exit 1
fi

WDIR=$(pwd)
STAGE_DIR="${EXIT_GATE_STAGE_DIR}"
COMMAND=$1

check_cmd() {
  local cmd="$1"
  local label="${2:-$1}"
  if ! command -v "${cmd}" >/dev/null 2>&1; then
    echo "Missing ${label}." >&2
    exit 1
  fi
}

cmd_stage() {
  local version="$1"
  if [[ -z "${version}" ]] || [[ ! ("${version}" == "patch" || \
                                    "${version}" == "minor" || \
                                    "${version}" == "major") ]]; then
    printusage >&2
    exit 1
  fi

  if [[ -z "${REPOSITORY_ORG:-}" ]] || [[ -z "${REPOSITORY_NAME:-}" ]]; then
    printusage >&2
    exit 1
  fi

  echo "Checking for stage commands..."
  check_cmd node
  check_cmd jq
  check_cmd java "JRE"
  check_cmd python "python"
  check_cmd google-chrome "Chrome"
  echo "Chrome version:"
  google-chrome --version
  echo "Checked for stage commands."

  echo "Preparing staging directory ${STAGE_DIR}..."
  rm -rf "${STAGE_DIR}"
  mkdir -p "${STAGE_DIR}"
  local repo_dir="${STAGE_DIR}/repo"

  echo "Cloning v6 branch..."
  git clone --branch v6 "git@github.com:${REPOSITORY_ORG}/${REPOSITORY_NAME}.git" "${repo_dir}"
  cd "${repo_dir}"
  echo "Cloned v6 branch."

  echo "Making sure there is a changelog..."
  if [ ! -s CHANGELOG.md ]; then
    echo "CHANGELOG.md is empty. Aborting."
    exit 1
  fi
  echo "Made sure there is a changelog."

  echo "Running npm ci..."
  npm ci
  echo "Ran npm ci."

  local current_version new_version release_notes_file tarball tar_entries
  current_version=$(jq -r ".version" package.json)
  echo "Making a ${version} version..."
  npm version "${version}"
  new_version=$(jq -r ".version" package.json)
  echo "Made a ${version} version (${current_version} -> ${new_version})."

  echo "Making the release notes..."
  release_notes_file="${STAGE_DIR}/release-notes.txt"
  {
    echo "v${new_version}"
    echo ""
    cat CHANGELOG.md
  } > "${release_notes_file}"
  echo "Made the release notes."

  echo "Building, testing, and packing firebaseui@${new_version} BEFORE GCP auth..."
  npm run prepublish
  npm pack
  tarball="${STAGE_DIR}/firebaseui-${new_version}.tgz"
  mv "firebaseui-${new_version}.tgz" "${tarball}"
  tar_entries="$(tar -tzf "${tarball}")"
  if printf '%s\n' "${tar_entries}" | grep -Eq '(^|/)(gha-creds-[^/]*\.json|\.npmrc|manifest\.json)$'; then
    echo "ERROR: Forbidden credential file detected inside ${tarball}" >&2
    exit 1
  fi

  printf '%s\n' "${current_version}" > "${STAGE_DIR}/current-version.txt"
  printf '%s\n' "${new_version}" > "${STAGE_DIR}/version.txt"
  echo "Staged ${tarball} for Cloud Build OSS Exit Gate publish steps."
}

cmd_finalize() {
  trap 'rm -rf "${STAGE_DIR}"' EXIT

  echo "Checking for finalize commands and credentials..."
  check_cmd hub
  check_cmd node
  if [ ! -f "${WDIR}/buildtools/twitter.json" ]; then
    echo "Missing Twitter credentials." >&2
    exit 1
  fi

  local repo_dir="${STAGE_DIR}/repo"
  local release_notes_file="${STAGE_DIR}/release-notes.txt"
  if [ ! -d "${repo_dir}" ] || [ ! -f "${STAGE_DIR}/current-version.txt" ] || \
     [ ! -f "${STAGE_DIR}/version.txt" ] || [ ! -f "${release_notes_file}" ]; then
    echo "ERROR: Missing staged release state in ${STAGE_DIR}. Run 'stage' first." >&2
    exit 1
  fi

  local current_version new_version
  current_version="$(cat "${STAGE_DIR}/current-version.txt")"
  new_version="$(cat "${STAGE_DIR}/version.txt")"

  cd "${repo_dir}"

  echo "Bumping version numbers in README..."
  sed -i "s/firebasejs\/ui\/${current_version}/firebasejs\/ui\/${new_version}/g" README.md
  git add README.md
  echo "Bumped version numbers in README."

  echo "Cleaning up release notes..."
  rm CHANGELOG.md
  touch CHANGELOG.md
  git add CHANGELOG.md
  git commit -m "[firebase-release] Removed change log and reset repo after ${new_version} release"
  echo "Cleaned up release notes."

  echo "Pushing to GitHub (v6)..."
  git push origin v6 --tags
  echo "Pushed to GitHub (v6)."

  echo "Publishing release notes..."
  hub release create --file "${release_notes_file}" "v${new_version}"
  echo "Published release notes."

  echo "Making the tweet..."
  npm install --no-save twitter@1.7.1
  cp -v "${WDIR}/buildtools/twitter.json" "${repo_dir}/buildtools/"
  node ./buildtools/tweet.js "${new_version}"
  echo "Made the tweet."
}

case "${COMMAND}" in
  stage)
    cmd_stage "${2:-}"
    ;;
  finalize)
    cmd_finalize
    ;;
  *)
    printusage >&2
    exit 1
    ;;
esac
