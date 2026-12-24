#!/usr/bin/env bash
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "${SCRIPT_DIR}/../.." && pwd)"
readonly SCRIPT_DIR REPO_DIR

readonly SOURCE_REPOSITORY="backviet/iOSSupport"
readonly BUILD_WORKFLOW_PATH=".github/workflows/build-release.yml"
readonly RELEASE_BRANCH="main"
readonly REMOTE_BRANCH_REF="refs/remotes/origin/${RELEASE_BRANCH}"
readonly MANIFEST_NAME="release-manifest.txt"
readonly CHECKSUMS_NAME="SHA256SUMS"
readonly PODSPEC_NAME="ZGSecCore.podspec"
readonly SECCORE_ZIP_NAME="ZGSecCore.xcframework.zip"
readonly SECCORE_METADATA_NAME="ZGSecCore.json"
readonly VERSION_REGEX='(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)'
readonly MAX_LISTED_CHANGES=200
readonly MAIN_PUSH_ATTEMPTS=3
readonly TAG_LOOKUP_ATTEMPTS=5
readonly TAG_LOOKUP_DELAY_SECONDS=2

readonly EXIT_FAILURE=1
readonly EXIT_USAGE=2
readonly EXIT_PREREQUISITE=3
readonly EXIT_INVALID_BUNDLE=4
readonly EXIT_RELEASE_CONFLICT=5

readonly SECCORE_METADATA_PROGRAM='
import json
import re
import sys

metadata_path, *expected_pairs = sys.argv[1:]
expected_texts = dict(pair.split("=", 1) for pair in expected_pairs)
try:
    with open(metadata_path, encoding="utf-8") as metadata_file:
        metadata = json.load(metadata_file)
except ValueError as error:
    sys.exit("ERROR: không phải JSON hợp lệ: %s" % error)
expected_keys = {"schema", "core_id", *expected_texts}
if not isinstance(metadata, dict) or set(metadata) != expected_keys:
    sys.exit("ERROR: phải có đúng các khoá: %s" % ", ".join(sorted(expected_keys)))
if type(metadata["schema"]) is not int or metadata["schema"] != 1:
    sys.exit("ERROR: schema phải là 1")
if not isinstance(metadata["core_id"], str) or not re.fullmatch("[0-9a-f]{64}", metadata["core_id"]):
    sys.exit("ERROR: core_id phải là SHA-256 dạng hex thường")
for key, expected_text in expected_texts.items():
    if metadata[key] != expected_text:
        sys.exit("ERROR: %s là %r, mong đợi %r" % (key, metadata[key], expected_text))
'

export GIT_TERMINAL_PROMPT=0
export GIT_AUTHOR_NAME="github-actions[bot]"
export GIT_AUTHOR_EMAIL="41898282+github-actions[bot]@users.noreply.github.com"
export GIT_COMMITTER_NAME="${GIT_AUTHOR_NAME}"
export GIT_COMMITTER_EMAIL="${GIT_AUTHOR_EMAIL}"

WORK_DIR=""
CONTENT_DIR=""
CONTENT_TREE=""
CHECKSUMS_DIGEST=""
PUBLISHED_RELEASE_ID=""
RELEASE_COMMIT=""

product=""
version=""
run_id=""
source_commit=""
bundle_dir=""
expected_checksums_digest=""

print_usage() {
  cat >&2 <<'USAGE'
Cách dùng:
  publish-release.sh source-run --product <iossupport|zgseccore> --version <X.Y.Z> --run-id <id>
      Kiểm run build ở repo code. In artifact=<tên> và source_commit=<sha> ra stdout.
      Cần SOURCE_ACTIONS_READ_TOKEN.
  publish-release.sh check --product <p> --version <v> --run-id <id> --source-commit <sha> --bundle <thư mục>
      Chỉ kiểm, không ghi gì lên GitHub. In checksums_digest=<sha256 của SHA256SUMS> ra stdout.
  publish-release.sh publish <như check> --checksums-digest <sha256>
      Kiểm lại rồi đăng release. Chạy lại được sau lỗi ở bất kỳ chặng nào.
  check và publish cần GH_TOKEN và GITHUB_REPOSITORY.

Mã thoát:
  0 xong | 1 lỗi git hoặc GitHub | 2 tham số hoặc biến môi trường sai | 3 thiếu công cụ
  4 run nguồn hoặc gói không hợp lệ | 5 version, tag hoặc release đã có xung đột với gói
USAGE
}

log_step()  { printf '==> %s\n' "$*" >&2; }
log_info()  { printf '    %s\n' "$*" >&2; }
log_error() { printf 'ERROR: %s\n' "$*" >&2; }

fail() {
  local code="$1"
  shift
  log_error "$*"
  exit "${code}"
}

fail_usage() {
  log_error "$1"
  print_usage
  exit "${EXIT_USAGE}"
}

cleanup_publish() {
  if [ -n "${WORK_DIR}" ] && [ -d "${WORK_DIR}" ]; then
    rm -rf "${WORK_DIR}" || log_error "không xoá được thư mục tạm ${WORK_DIR}"
  fi
}

report_line() {
  log_info "$1"
  if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
    printf '%s\n' "$1" >>"${GITHUB_STEP_SUMMARY}"
  fi
}

report_block() {
  local title="$1" content="$2"
  printf '%s\n%s\n' "${title}" "${content}" >&2
  if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
    printf '\n%s\n\n```text\n%s\n```\n\n' "${title}" "${content}" >>"${GITHUB_STEP_SUMMARY}"
  fi
}

require_tools() {
  local tool
  for tool in "$@"; do
    command -v "${tool}" >/dev/null || fail "${EXIT_PREREQUISITE}" "thiếu ${tool}"
  done
}

sha256_of() {
  sha256sum "$1" | cut -d ' ' -f 1
}

remote_git() {
  git -C "${REPO_DIR}" -c credential.helper= -c credential.helper='!gh auth git-credential' "$@"
}

verify_source_run() {
  local run_fields run_status run_conclusion run_path run_commit
  [ -n "${SOURCE_ACTIONS_READ_TOKEN:-}" ] \
    || fail "${EXIT_USAGE}" "thiếu secret SOURCE_ACTIONS_READ_TOKEN trong environment của job"
  run_fields="$(GH_TOKEN="${SOURCE_ACTIONS_READ_TOKEN}" gh api "repos/${SOURCE_REPOSITORY}/actions/runs/${run_id}" \
    --jq '[.status // "none", .conclusion // "none", .path // "none", .head_sha // "none"] | @tsv')" \
    || fail "${EXIT_FAILURE}" "không đọc được run ${run_id} của ${SOURCE_REPOSITORY} (sai run id, hoặc token đọc hết hạn)"
  IFS=$'\t' read -r run_status run_conclusion run_path run_commit <<<"${run_fields}"
  [ "${run_status}" = "completed" ] && [ "${run_conclusion}" = "success" ] \
    || fail "${EXIT_INVALID_BUNDLE}" "run ${run_id} chưa thành công: ${run_status}/${run_conclusion}"
  [ "${run_path%%@*}" = "${BUILD_WORKFLOW_PATH}" ] \
    || fail "${EXIT_INVALID_BUNDLE}" "run ${run_id} thuộc ${run_path}, không phải ${BUILD_WORKFLOW_PATH}"
  [[ "${run_commit}" =~ ^[0-9a-f]{40}$ ]] \
    || fail "${EXIT_INVALID_BUNDLE}" "run ${run_id} không có commit hợp lệ: ${run_commit}"
  log_info "run ${run_id}: thành công, commit ${run_commit}"
  printf 'artifact=release-bundle-%s\n' "${TAG}"
  printf 'source_commit=%s\n' "${run_commit}"
}

require_exact_bundle_files() {
  local expected_names actual_names irregular_entries listed_names
  expected_names="$(printf '%s\n' "${BUNDLE_CONTENT_NAMES[@]}" | LC_ALL=C sort)"
  irregular_entries="$(find "${bundle_dir}" -mindepth 1 ! -type f)" \
    || fail "${EXIT_INVALID_BUNDLE}" "không đọc được thư mục gói"
  [ -z "${irregular_entries}" ] || fail "${EXIT_INVALID_BUNDLE}" "gói có mục không phải file: ${irregular_entries}"
  actual_names="$(cd "${bundle_dir}" && find . -type f ! -path "./${CHECKSUMS_NAME}" | sed 's#^\./##' | LC_ALL=C sort)"
  [ "${actual_names}" = "${expected_names}" ] \
    || fail "${EXIT_INVALID_BUNDLE}" "gói phải có đúng: ${BUNDLE_CONTENT_NAMES[*]}; đang có: $(printf '%s' "${actual_names}" | tr '\n' ' ')"
  [ -f "${bundle_dir}/${CHECKSUMS_NAME}" ] || fail "${EXIT_INVALID_BUNDLE}" "gói thiếu ${CHECKSUMS_NAME}"
  listed_names="$(sed -E 's/^[0-9a-f]{64} [ *]//' "${bundle_dir}/${CHECKSUMS_NAME}" | LC_ALL=C sort)"
  [ "${listed_names}" = "${expected_names}" ] \
    || fail "${EXIT_INVALID_BUNDLE}" "${CHECKSUMS_NAME} không liệt kê đúng các file của gói"
}

verify_checksums() {
  (cd "${bundle_dir}" && sha256sum --check --strict --quiet "${CHECKSUMS_NAME}") >&2 \
    || fail "${EXIT_INVALID_BUNDLE}" "có file lệch ${CHECKSUMS_NAME}"
  CHECKSUMS_DIGEST="$(sha256_of "${bundle_dir}/${CHECKSUMS_NAME}")"
  if [ -n "${expected_checksums_digest}" ] && [ "${CHECKSUMS_DIGEST}" != "${expected_checksums_digest}" ]; then
    fail "${EXIT_INVALID_BUNDLE}" "${CHECKSUMS_NAME} khác bản job verify đã kiểm và người duyệt đã xem"
  fi
}

require_manifest_value() {
  local key="$1" expected_value="$2" actual_value
  actual_value="$(sed -n "s/^${key}=//p" "${bundle_dir}/${MANIFEST_NAME}")"
  [ "${actual_value}" = "${expected_value}" ] \
    || fail "${EXIT_INVALID_BUNDLE}" "${MANIFEST_NAME}: ${key} là '${actual_value}', mong đợi '${expected_value}'"
}

verify_manifest() {
  require_manifest_value product "${product}"
  require_manifest_value version "${version}"
  require_manifest_value tag "${TAG}"
  require_manifest_value source_tag "${SOURCE_TAG}"
  require_manifest_value source_commit "${source_commit}"
}

require_safe_archive() {
  local archive="$1"
  local entry_types unsafe_entries
  # Links could redirect a later entry outside the extraction directory.
  entry_types="$(tar -tPvzf "${archive}" | cut -c 1 | LC_ALL=C sort -u | tr -d '\n')" \
    || fail "${EXIT_INVALID_BUNDLE}" "không đọc được package nén"
  case "${entry_types}" in
    "-" | "-d") ;;
    *) fail "${EXIT_INVALID_BUNDLE}" "package nén chỉ được có file và thư mục, đang có loại: ${entry_types}" ;;
  esac
  unsafe_entries="$(tar -tPzf "${archive}" | awk -v managed_entries="${MANAGED_ENTRIES[*]}" '
    BEGIN {
      entry_count = split(managed_entries, entry_names, " ")
      for (position = 1; position <= entry_count; position++) is_managed[entry_names[position]] = 1
    }
    {
      part_count = split($0, parts, "/")
      is_unsafe = !(parts[1] in is_managed)
      for (position = 1; position <= part_count; position++) {
        if (parts[position] == "." || parts[position] == ".." || tolower(parts[position]) == ".git") is_unsafe = 1
      }
      if (is_unsafe) print
    }
  ')" || fail "${EXIT_INVALID_BUNDLE}" "không đọc được danh sách file của package nén"
  [ -z "${unsafe_entries}" ] \
    || fail "${EXIT_INVALID_BUNDLE}" "package nén có đường dẫn không được phép: ${unsafe_entries}"
}

stage_package() {
  local archive="${bundle_dir}/iOSSupport-${version}.tar.gz"
  local file_entry directory_entry
  require_safe_archive "${archive}"
  tar -xzf "${archive}" -C "${CONTENT_DIR}" --no-same-owner \
    || fail "${EXIT_INVALID_BUNDLE}" "không giải nén được package"
  for file_entry in Package.swift LICENSE CHANGELOG.md; do
    [ -f "${CONTENT_DIR}/${file_entry}" ] || fail "${EXIT_INVALID_BUNDLE}" "package thiếu file ${file_entry}"
  done
  for directory_entry in Frameworks Sources; do
    [ -d "${CONTENT_DIR}/${directory_entry}" ] || fail "${EXIT_INVALID_BUNDLE}" "package thiếu thư mục ${directory_entry}"
  done
}

verify_seccore_metadata() {
  local zip_sha256 xcode_build
  zip_sha256="$(sha256_of "${bundle_dir}/${SECCORE_ZIP_NAME}")" \
    || fail "${EXIT_INVALID_BUNDLE}" "không tính được SHA-256 của ${SECCORE_ZIP_NAME}"
  xcode_build="$(sed -n 's/^xcode_build=//p' "${bundle_dir}/${MANIFEST_NAME}")"
  [ -n "${xcode_build}" ] || fail "${EXIT_INVALID_BUNDLE}" "${MANIFEST_NAME} thiếu xcode_build"
  python3 -I -c "${SECCORE_METADATA_PROGRAM}" "${bundle_dir}/${SECCORE_METADATA_NAME}" \
    "version=${version}" "sha256=${zip_sha256}" "source_commit=${source_commit}" "xcode_build=${xcode_build}" \
    "download_url=https://github.com/${GITHUB_REPOSITORY}/releases/download/${TAG}/${SECCORE_ZIP_NAME}" >&2 \
    || fail "${EXIT_INVALID_BUNDLE}" "${SECCORE_METADATA_NAME} không khớp gói"
}

podspec_zip_sha256() {
  sed -nE "s/^.*:sha256 => '([0-9a-f]{64})'.*\$/\\1/p" "${bundle_dir}/${PODSPEC_NAME}"
}

require_podspec_text() {
  grep -qF -- "$1" "${bundle_dir}/${PODSPEC_NAME}" || fail "${EXIT_INVALID_BUNDLE}" "${PODSPEC_NAME} thiếu: $1"
}

stage_podspec() {
  local zip_sha256
  zip_sha256="$(sha256_of "${bundle_dir}/${SECCORE_ZIP_NAME}")"
  require_podspec_text "spec.version = '${version}'"
  require_podspec_text "'https://github.com/${GITHUB_REPOSITORY}/releases/download/${TAG}/${SECCORE_ZIP_NAME}'"
  [ "$(podspec_zip_sha256)" = "${zip_sha256}" ] \
    || fail "${EXIT_INVALID_BUNDLE}" "SHA-256 trong ${PODSPEC_NAME} khác ${SECCORE_ZIP_NAME}"
  cp "${bundle_dir}/${PODSPEC_NAME}" "${CONTENT_DIR}/${PODSPEC_NAME}"
}

fetch_remote() {
  remote_git fetch --quiet --no-tags origin \
    "+refs/heads/${RELEASE_BRANCH}:${REMOTE_BRANCH_REF}" '+refs/tags/*:refs/tags/*' >&2 \
    || fail "${EXIT_FAILURE}" "không lấy được ${RELEASE_BRANCH} và tag từ remote"
}

write_content_tree() {
  local git_dir
  git_dir="$(git -C "${REPO_DIR}" rev-parse --absolute-git-dir)" || return 1
  (
    cd "${CONTENT_DIR}" || exit 1
    export GIT_DIR="${git_dir}" GIT_WORK_TREE="${CONTENT_DIR}" GIT_INDEX_FILE="${WORK_DIR}/content-index"
    git add -f -- "${MANAGED_ENTRIES[@]}" && git write-tree
  )
}

overlay_managed_entries() {
  local base_commit="$1" content_source="$2"
  (
    cd "${REPO_DIR}" || exit 1
    export GIT_INDEX_FILE="${WORK_DIR}/overlay-index"
    rm -f "${GIT_INDEX_FILE}"
    git read-tree "${base_commit}" \
      && git rm -r -q -f --cached --ignore-unmatch -- "${MANAGED_ENTRIES[@]}" >&2 \
      && git ls-tree -r -z --full-tree "${content_source}" -- "${MANAGED_ENTRIES[@]}" \
      | git update-index -z --index-info \
      && git write-tree
  )
}

managed_entries_of() {
  git -C "${REPO_DIR}" ls-tree --full-tree "$1" -- "${MANAGED_ENTRIES[@]}"
}

newest_version() {
  sort -t. -k1,1n -k2,2n -k3,3n | tail -n 1
}

newest_released_version() {
  git -C "${REPO_DIR}" for-each-ref --format='%(refname:strip=2)' "$@" refs/tags \
    | sed -nE "s/^${TAG_PREFIX}(${VERSION_REGEX})\$/\\1/p" | newest_version
}

is_newer_version() {
  local candidate="$1" reference="$2"
  [ "${candidate}" != "${reference}" ] \
    && [ "$(printf '%s\n%s\n' "${candidate}" "${reference}" | newest_version)" = "${candidate}" ]
}

fetched_tag_commit() {
  git -C "${REPO_DIR}" rev-parse -q --verify "refs/tags/${TAG}^{commit}" || true
}

release_ids_of_tag() {
  local is_draft="$1"
  gh api --paginate "repos/${GITHUB_REPOSITORY}/releases?per_page=100" \
    --jq ".[] | select(.tag_name == \"${TAG}\" and .draft == ${is_draft}) | .id"
}

require_asset_matches_bundle() {
  local asset_name="$1" asset_id="$2" failure_code="$3"
  local downloaded_asset="${WORK_DIR}/downloaded-${asset_name}"
  local released_sha256 bundle_sha256
  gh api -H 'Accept: application/octet-stream' "repos/${GITHUB_REPOSITORY}/releases/assets/${asset_id}" \
    >"${downloaded_asset}" || fail "${EXIT_FAILURE}" "không tải lại được ${asset_name} từ release"
  released_sha256="$(sha256_of "${downloaded_asset}")" || fail "${EXIT_FAILURE}" "không tính được SHA-256 của ${asset_name}"
  bundle_sha256="$(sha256_of "${bundle_dir}/${asset_name}")" || fail "${EXIT_FAILURE}" "không tính được SHA-256 của ${asset_name}"
  [ "${released_sha256}" = "${bundle_sha256}" ] \
    || fail "${failure_code}" "${asset_name} trên release có SHA-256 khác file trong gói"
}

require_published_assets_match() {
  local asset_name asset_id
  for asset_name in "${RELEASE_ASSET_NAMES[@]}"; do
    asset_id="$(gh api --paginate "repos/${GITHUB_REPOSITORY}/releases/${PUBLISHED_RELEASE_ID}/assets?per_page=100" \
      --jq ".[] | select(.name == \"${asset_name}\") | .id")" \
      || fail "${EXIT_FAILURE}" "không đọc được file đính kèm của release ${TAG}"
    [ -n "${asset_id}" ] || fail "${EXIT_RELEASE_CONFLICT}" "release ${TAG} đã công bố nhưng thiếu ${asset_name}"
    require_asset_matches_bundle "${asset_name}" "${asset_id}" "${EXIT_RELEASE_CONFLICT}"
  done
}

require_published_release_matches() {
  local tag_commit="$1"
  local released_entries bundle_entries release_body released_source_commit
  [ -n "${tag_commit}" ] || fail "${EXIT_RELEASE_CONFLICT}" "release ${TAG} đã công bố nhưng không thấy tag"
  released_entries="$(managed_entries_of "${tag_commit}")" || fail "${EXIT_FAILURE}" "không đọc được commit của tag ${TAG}"
  bundle_entries="$(managed_entries_of "${CONTENT_TREE}")" || fail "${EXIT_FAILURE}" "không đọc được nội dung gói"
  [ "${released_entries}" = "${bundle_entries}" ] \
    || fail "${EXIT_RELEASE_CONFLICT}" "release ${TAG} đã công bố với nội dung khác gói này"
  release_body="$(gh api "repos/${GITHUB_REPOSITORY}/releases/${PUBLISHED_RELEASE_ID}" --jq '.body // ""')" \
    || fail "${EXIT_FAILURE}" "không đọc được mô tả release ${TAG}"
  released_source_commit="$(printf '%s\n' "${release_body}" | tr -d '\r' | sed -n 's/^source_commit=//p')"
  [ "${released_source_commit}" = "${source_commit}" ] \
    || fail "${EXIT_RELEASE_CONFLICT}" "release ${TAG} đã công bố từ commit nguồn '${released_source_commit}', gói này từ ${source_commit}"
  require_published_assets_match
}

require_newest_package_version() {
  local newest_released
  [ "${product}" = "iossupport" ] || return 0
  newest_released="$(newest_released_version)" || fail "${EXIT_FAILURE}" "không đọc được các tag đã phát hành"
  if [ -n "${newest_released}" ] && ! is_newer_version "${version}" "${newest_released}"; then
    fail "${EXIT_RELEASE_CONFLICT}" "${version} phải lớn hơn ${newest_released}"
  fi
}

resolve_release_state() {
  local tag_commit
  PUBLISHED_RELEASE_ID="$(release_ids_of_tag false)" || fail "${EXIT_FAILURE}" "không đọc được danh sách release"
  tag_commit="$(fetched_tag_commit)"
  if [ -n "${PUBLISHED_RELEASE_ID}" ]; then
    require_published_release_matches "${tag_commit}"
    RELEASE_COMMIT="${tag_commit}"
    return
  fi
  [ -z "${tag_commit}" ] || fail "${EXIT_RELEASE_CONFLICT}" "tag ${TAG} đã có mà không có release đã công bố"
  require_newest_package_version
}

report_release_plan() {
  local candidate_tree change_summary changed_files
  report_line "## ${RELEASE_TITLE}"
  report_line ""
  report_line "- **Run nguồn**: https://github.com/${SOURCE_REPOSITORY}/actions/runs/${run_id}"
  report_line "- **Commit nguồn**: ${source_commit}"
  report_line "- **Tag**: ${TAG}"
  report_line "- **SHA-256 của ${CHECKSUMS_NAME}**: ${CHECKSUMS_DIGEST}"
  report_block "${CHECKSUMS_NAME}" "$(cat "${bundle_dir}/${CHECKSUMS_NAME}")"
  if [ -n "${PUBLISHED_RELEASE_ID}" ]; then
    report_line "Release ${TAG} đã công bố và khớp gói; chỉ còn đưa ${RELEASE_BRANCH} tới commit đó và xoá nhánh tạm nếu chưa xong."
    return
  fi
  candidate_tree="$(overlay_managed_entries "${REMOTE_BRANCH_REF}" "${CONTENT_TREE}")" \
    || fail "${EXIT_FAILURE}" "không dựng được nội dung sẽ đăng"
  change_summary="$(git -C "${REPO_DIR}" diff --shortstat --no-renames "${REMOTE_BRANCH_REF}" "${candidate_tree}")"
  changed_files="$(git -C "${REPO_DIR}" diff --name-status --no-renames "${REMOTE_BRANCH_REF}" "${candidate_tree}" \
    | awk -v limit="${MAX_LISTED_CHANGES}" 'NR <= limit { print } END { if (NR > limit) printf "... và %d file nữa\n", NR - limit }')"
  report_block "Thay đổi sẽ đăng so với ${RELEASE_BRANCH}:${change_summary:- không có}" "${changed_files}"
}

prepare_release() {
  log_step "kiểm gói ${TAG}"
  require_exact_bundle_files
  verify_checksums
  verify_manifest
  WORK_DIR="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/iossupport-publish.XXXXXX")"
  WORK_DIR="$(cd "${WORK_DIR}" && pwd -P)"
  CONTENT_DIR="${WORK_DIR}/content"
  mkdir "${CONTENT_DIR}"
  case "${product}" in
    iossupport)
      verify_seccore_metadata
      stage_package
      ;;
    zgseccore) stage_podspec ;;
  esac
  log_step "so với ${GITHUB_REPOSITORY}"
  fetch_remote
  CONTENT_TREE="$(write_content_tree)" || fail "${EXIT_FAILURE}" "không ghi được nội dung gói vào git local"
  resolve_release_state
  report_release_plan
}

discard_drafts() {
  local draft_ids draft_id
  draft_ids="$(release_ids_of_tag true)" || fail "${EXIT_FAILURE}" "không đọc được danh sách release nháp"
  while IFS= read -r draft_id; do
    [ -n "${draft_id}" ] || continue
    log_info "bỏ release nháp ${draft_id} của lần chạy trước"
    gh api --method DELETE "repos/${GITHUB_REPOSITORY}/releases/${draft_id}" >&2 \
      || fail "${EXIT_FAILURE}" "không xoá được release nháp ${draft_id}"
  done <<<"${draft_ids}"
}

push_candidate_commit() {
  local candidate_tree
  candidate_tree="$(overlay_managed_entries "${REMOTE_BRANCH_REF}" "${CONTENT_TREE}")" \
    || fail "${EXIT_FAILURE}" "không dựng được nội dung sẽ đăng"
  RELEASE_COMMIT="$(git -C "${REPO_DIR}" commit-tree "${candidate_tree}" -p "${REMOTE_BRANCH_REF}" -m "${RELEASE_TITLE}")" \
    || fail "${EXIT_FAILURE}" "không tạo được commit phát hành"
  remote_git push --quiet origin "+${RELEASE_COMMIT}:refs/heads/${CANDIDATE_BRANCH}" >&2 \
    || fail "${EXIT_FAILURE}" "không đẩy được nhánh ${CANDIDATE_BRANCH}"
}

upload_release_assets() {
  local asset_upload_url="$1" asset_name asset_id
  for asset_name in "${RELEASE_ASSET_NAMES[@]}"; do
    # gh sanitizes application/json responses, so a JSON asset stored under that type may not download byte for byte.
    asset_id="$(gh api --method POST -H 'Content-Type: application/octet-stream' \
      "${asset_upload_url}?name=${asset_name}" --input "${bundle_dir}/${asset_name}" --jq '.id')" \
      || fail "${EXIT_FAILURE}" "không tải được ${asset_name} lên release nháp"
    require_asset_matches_bundle "${asset_name}" "${asset_id}" "${EXIT_FAILURE}"
  done
}

require_tag_on_release_commit() {
  local attempt tag_commit=""
  for ((attempt = 1; attempt <= TAG_LOOKUP_ATTEMPTS; attempt++)); do
    fetch_remote
    tag_commit="$(fetched_tag_commit)"
    [ -z "${tag_commit}" ] || break
    sleep "${TAG_LOOKUP_DELAY_SECONDS}"
  done
  [ "${tag_commit}" = "${RELEASE_COMMIT}" ] \
    || fail "${EXIT_FAILURE}" "tag ${TAG} trỏ '${tag_commit}', không phải commit phát hành ${RELEASE_COMMIT}"
}

publish_new_release() {
  local notes_file="${WORK_DIR}/release-notes.md"
  local draft_fields draft_id upload_url release_url
  log_step "đăng ${TAG}"
  discard_drafts
  push_candidate_commit
  {
    printf '```text\n'
    printf 'source_repository=%s\n' "${SOURCE_REPOSITORY}"
    printf 'source_commit=%s\n' "${source_commit}"
    printf 'source_run_id=%s\n' "${run_id}"
    printf '```\n'
  } >"${notes_file}"
  draft_fields="$(gh api --method POST "repos/${GITHUB_REPOSITORY}/releases" \
    -f tag_name="${TAG}" -f target_commitish="${RELEASE_COMMIT}" -f name="${RELEASE_TITLE}" \
    -F body="@${notes_file}" -F draft=true -f make_latest="${MAKE_LATEST}" --jq '[.id, .upload_url] | @tsv')" \
    || fail "${EXIT_FAILURE}" "không tạo được release nháp ${TAG}"
  IFS=$'\t' read -r draft_id upload_url <<<"${draft_fields}"
  upload_release_assets "${upload_url%%\{*}"
  # Publishing onto an existing tag would silently ignore target_commitish.
  fetch_remote
  [ -z "$(fetched_tag_commit)" ] || fail "${EXIT_RELEASE_CONFLICT}" "tag ${TAG} vừa xuất hiện trước khi công bố"
  # GitHub defaults make_latest to true when a draft is published, whatever the draft was created with.
  release_url="$(gh api --method PATCH "repos/${GITHUB_REPOSITORY}/releases/${draft_id}" \
    -F draft=false -f make_latest="${MAKE_LATEST}" --jq '.html_url')" \
    || fail "${EXIT_FAILURE}" "không công bố được release ${TAG}; chạy lại workflow với cùng input"
  require_tag_on_release_commit
  report_line "- **Release**: ${release_url}"
}

merge_release_into_main() {
  local main_commit="$1"
  local newest_on_main merged_tree
  newest_on_main="$(newest_released_version --merged="${main_commit}")" || return 1
  if [ -n "${newest_on_main}" ] && is_newer_version "${newest_on_main}" "${version}"; then
    merged_tree="$(git -C "${REPO_DIR}" rev-parse "${main_commit}^{tree}")" || return 1
  else
    merged_tree="$(overlay_managed_entries "${main_commit}" "${RELEASE_COMMIT}")" || return 1
  fi
  git -C "${REPO_DIR}" commit-tree "${merged_tree}" -p "${main_commit}" -p "${RELEASE_COMMIT}" -m "Merge release ${TAG}"
}

advance_main() {
  local attempt main_commit next_commit
  log_step "đưa ${RELEASE_BRANCH} tới ${TAG}"
  for ((attempt = 1; attempt <= MAIN_PUSH_ATTEMPTS; attempt++)); do
    fetch_remote
    main_commit="$(git -C "${REPO_DIR}" rev-parse "${REMOTE_BRANCH_REF}")"
    if git -C "${REPO_DIR}" merge-base --is-ancestor "${RELEASE_COMMIT}" "${main_commit}"; then
      return
    fi
    next_commit="${RELEASE_COMMIT}"
    if ! git -C "${REPO_DIR}" merge-base --is-ancestor "${main_commit}" "${RELEASE_COMMIT}"; then
      next_commit="$(merge_release_into_main "${main_commit}")" \
        || fail "${EXIT_FAILURE}" "không tạo được merge commit cho ${RELEASE_BRANCH}"
    fi
    if remote_git push --quiet origin "${next_commit}:refs/heads/${RELEASE_BRANCH}" >&2; then
      return
    fi
    log_info "${RELEASE_BRANCH} chưa nhận commit (lần ${attempt}/${MAIN_PUSH_ATTEMPTS})"
  done
  fail "${EXIT_FAILURE}" "release ${TAG} đã công bố nhưng chưa đưa được vào ${RELEASE_BRANCH}; chạy lại workflow với cùng input"
}

delete_candidate_branch() {
  local remote_branch
  remote_branch="$(remote_git ls-remote origin "refs/heads/${CANDIDATE_BRANCH}")" \
    || fail "${EXIT_FAILURE}" "không đọc được nhánh ${CANDIDATE_BRANCH}"
  [ -n "${remote_branch}" ] || return 0
  remote_git push --quiet origin ":refs/heads/${CANDIDATE_BRANCH}" >&2 \
    || fail "${EXIT_FAILURE}" "không xoá được nhánh ${CANDIDATE_BRANCH}; chạy lại workflow với cùng input"
}

parse_arguments() {
  while [ "$#" -gt 0 ]; do
    [ "$#" -ge 2 ] || fail_usage "thiếu giá trị cho $1"
    case "$1" in
      --product) product="$2" ;;
      --version) version="$2" ;;
      --run-id) run_id="$2" ;;
      --source-commit) source_commit="$2" ;;
      --bundle) bundle_dir="$2" ;;
      --checksums-digest) expected_checksums_digest="$2" ;;
      *) fail_usage "tham số lạ: $1" ;;
    esac
    shift 2
  done
  [[ "${version}" =~ ^${VERSION_REGEX}$ ]] || fail_usage "version phải có dạng X.Y.Z"
  [[ "${run_id}" =~ ^[0-9]+$ ]] || fail_usage "run id phải là số"
}

require_release_context() {
  [ -d "${bundle_dir}" ] || fail_usage "không thấy thư mục gói: '${bundle_dir}'"
  bundle_dir="$(cd "${bundle_dir}" && pwd)"
  [[ "${source_commit}" =~ ^[0-9a-f]{40}$ ]] || fail_usage "source commit phải là SHA đầy đủ"
  [ -n "${GH_TOKEN:-}" ] || fail_usage "thiếu GH_TOKEN"
  [ -n "${GITHUB_REPOSITORY:-}" ] || fail_usage "thiếu GITHUB_REPOSITORY"
}

trap cleanup_publish EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

subcommand="${1:-}"
[ "$#" -gt 0 ] && shift
case "${subcommand}" in
  source-run | check | publish) ;;
  *) fail_usage "lệnh lạ: '${subcommand}'" ;;
esac
parse_arguments "$@"

case "${product}" in
  iossupport)
    TAG_PREFIX=""
    SOURCE_TAG="v${version}"
    RELEASE_TITLE="Release ${version}"
    MANAGED_ENTRIES=(Package.swift Frameworks Sources LICENSE CHANGELOG.md)
    RELEASE_ASSET_NAMES=("${SECCORE_ZIP_NAME}" "${SECCORE_METADATA_NAME}")
    BUNDLE_CONTENT_NAMES=("iOSSupport-${version}.tar.gz" "${RELEASE_ASSET_NAMES[@]}" "${MANIFEST_NAME}")
    MAKE_LATEST="true"
    ;;
  zgseccore)
    TAG_PREFIX="zgseccore-"
    SOURCE_TAG="zgseccore-${version}"
    RELEASE_TITLE="Release ZGSecCore ${version}"
    MANAGED_ENTRIES=("${PODSPEC_NAME}")
    RELEASE_ASSET_NAMES=("${SECCORE_ZIP_NAME}")
    BUNDLE_CONTENT_NAMES=("${PODSPEC_NAME}" "${RELEASE_ASSET_NAMES[@]}" "${MANIFEST_NAME}")
    # releases/latest/download/ must keep resolving to the iOSSupport release.
    MAKE_LATEST="false"
    ;;
  *) fail_usage "product phải là iossupport hoặc zgseccore" ;;
esac
readonly TAG_PREFIX SOURCE_TAG RELEASE_TITLE MANAGED_ENTRIES RELEASE_ASSET_NAMES BUNDLE_CONTENT_NAMES MAKE_LATEST
readonly TAG="${TAG_PREFIX}${version}"
readonly CANDIDATE_BRANCH="release-candidate/${TAG}"

case "${subcommand}" in
  source-run)
    require_tools gh
    verify_source_run
    ;;
  check)
    require_tools gh git tar sha256sum awk python3
    require_release_context
    prepare_release
    printf 'checksums_digest=%s\n' "${CHECKSUMS_DIGEST}"
    ;;
  publish)
    require_tools gh git tar sha256sum awk python3
    require_release_context
    [[ "${expected_checksums_digest}" =~ ^[0-9a-f]{64}$ ]] || fail_usage "publish cần --checksums-digest của job verify"
    prepare_release
    if [ -z "${PUBLISHED_RELEASE_ID}" ]; then
      publish_new_release
    fi
    advance_main
    delete_candidate_branch
    report_line "- **Kết quả**: ${TAG} đã công bố và nằm trong ${RELEASE_BRANCH}"
    ;;
esac
exit 0
