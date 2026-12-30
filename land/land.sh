#!/usr/bin/env bash
# Commits files and lands the commit on the branch of the run, or on base, with
# a push or with a pull request, then checks out the landed commit. With a version, the
# message, the branch and the body of a release are the defaults.
# The inputs of land/action.yml arrive as environment variables.
set -euo pipefail

# shellcheck disable=SC2034 # Read by die in lib/common.sh.
SCRIPT_NAME=land
LIB="$(cd "$(dirname "${BASH_SOURCE[0]}")/../lib" && pwd)"
# shellcheck disable=SC1091 # lib/common.sh is linted as a file of its own.
source "${LIB}/common.sh"
# shellcheck disable=SC1091 # lib/version.sh is linted as a file of its own.
source "${LIB}/version.sh"

MODE="${MODE:-}"
FILES="${FILES:-}"
VERSION="${VERSION:-}"
TAG_PREFIX="${TAG_PREFIX:-}"
MESSAGE="${MESSAGE:-}"
PR_BRANCH="${PR_BRANCH:-}"
BODY="${BODY:-}"
MERGE="${MERGE:-auto}"
MERGE_METHOD="${MERGE_METHOD:-squash}"
WAIT="${WAIT:-true}"
ALLOW_UNCHANGED="${ALLOW_UNCHANGED:-false}"
BASE="${BASE:-}"
BRANCH="${BASE:-${GITHUB_REF_NAME:-}}"
REPOSITORY="${GITHUB_REPOSITORY:-}"
# A number input of a workflow renders as 1800.0, so a whole number may carry a zero fraction.
MERGE_TIMEOUT="${MERGE_TIMEOUT:-600}"
if [[ "${MERGE_TIMEOUT}" =~ ^([0-9]+)\.0+$ ]]; then
  MERGE_TIMEOUT="${BASH_REMATCH[1]}"
fi
POLL_INTERVAL="${LAND_POLL_INTERVAL:-10}"
BLOCKED_AFTER="${LAND_BLOCKED_AFTER:-120}"
MERGE_GRACE="${LAND_MERGE_GRACE:-30}"
LABELS="${LABELS:-}"
ASSIGNEES="${ASSIGNEES:-}"
LABEL='Type: CI/CD :robot:'

require_tools git
case "${MODE}" in
push | pull-request) ;;
*) die "mode is '${MODE}'. Use push or pull-request." ;;
esac
if [[ -n "${VERSION}" ]]; then
  [[ "${VERSION}" =~ ${VERSION_REGEX} ]] || die "version is '${VERSION}'. Pass the version output of the bump action."
  [[ -z "${BASE}" ]] || die "base is ${BASE}, and a release lands on the branch of the run. Leave base empty."
elif [[ -z "${MESSAGE}" ]]; then
  die "message is empty and there is no version. Pass a commit message, or the version of a release."
fi
require_tag_prefix "${TAG_PREFIX}"
[[ -n "${BRANCH}" ]] || die "GITHUB_REF_NAME is not set. Run land in a workflow on a branch, or pass base."
[[ "${MERGE_TIMEOUT}" =~ ^[1-9][0-9]*$ ]] || die "merge-timeout is '${MERGE_TIMEOUT}'. Use a number of seconds above 0."
[[ "${BLOCKED_AFTER}" =~ ^[0-9]+$ ]] || die "blocked-after is '${BLOCKED_AFTER}'. Use a number of seconds."
case "${MERGE}" in
auto | none) ;;
*) die "merge is '${MERGE}'. Use auto or none." ;;
esac
case "${MERGE_METHOD}" in
squash | merge) ;;
*) die "merge-method is '${MERGE_METHOD}'. Use squash or merge." ;;
esac
require_bool wait "${WAIT}"
require_bool allow-unchanged "${ALLOW_UNCHANGED}"
require_tools gh
[[ -n "${REPOSITORY}" ]] || die "GITHUB_REPOSITORY is not set."
credentials_key="http.${GITHUB_SERVER_URL:-https://github.com}/.extraheader"

# Gives git the token input for origin, through the environment so that the
# token stays out of the process list.
use_input_token() {
  local count="${GIT_CONFIG_COUNT:-0}"
  export "GIT_CONFIG_KEY_${count}=${credentials_key}"
  export "GIT_CONFIG_VALUE_${count}=AUTHORIZATION: basic $(printf 'x-access-token:%s' "${GH_TOKEN:-}" | base64 | tr -d '\n')"
  export GIT_CONFIG_COUNT=$((count + 1))
}

# Sets GH_TOKEN to the token that actions/checkout keeps in the git config, so
# that the checkout token makes the commit of a push. When the checkout keeps
# none, git uses the token input.
use_checkout_token() {
  local header token
  header="$(git config --get "${credentials_key}" || true)"
  if [[ "${header}" == "AUTHORIZATION: basic "* ]] &&
    token="$(printf '%s' "${header#AUTHORIZATION: basic }" | base64 -d 2>/dev/null)" &&
    [[ "${token}" == "x-access-token:"?* ]]; then
    export GH_TOKEN="${token#x-access-token:}"
  else
    use_input_token
  fi
}

if [[ "${MODE}" == "push" ]]; then
  require_tools jq base64
  use_checkout_token
fi
if [[ "${MODE}" == "pull-request" ]]; then
  if [[ -z "${PR_BRANCH}" && -z "${VERSION}" ]]; then
    die "branch is empty and there is no version. Pass the head branch of the pull request."
  fi
  if ! git config --get-all "${credentials_key}" >/dev/null; then
    require_tools base64
    use_input_token
  fi
fi

# Splits a list separated by commas or newlines into SPLIT. Items are trimmed and empty ones
# dropped; a name keeps its inner spaces.
split_list() {
  local -a parts=()
  local item
  SPLIT=()
  IFS=',' read -r -a parts <<<"${1//$'\n'/,}" || true
  for item in ${parts[@]+"${parts[@]}"}; do
    item="${item#"${item%%[![:space:]]*}"}"
    item="${item%"${item##*[![:space:]]}"}"
    [[ -z "${item}" ]] || SPLIT+=("${item}")
  done
}

# Says which assignees a failed pull request call asked for. The labels are
# checked before the push.
assignee_hint() {
  [[ ${#assignee_names[@]} -eq 0 ]] ||
    printf ' Assignees asked for: %s. Each must be able to take the pull request.' "$(join_list "${assignee_names[@]}")"
}

join_list() {
  local out="" item
  for item in "$@"; do
    out="${out:+${out}, }'${item}'"
  done
  printf '%s' "${out}"
}

split_list "${LABELS}"
label_names=(${SPLIT[@]+"${SPLIT[@]}"})
split_list "${ASSIGNEES}"
assignee_names=(${SPLIT[@]+"${SPLIT[@]}"})
if [[ "${MODE}" == "push" && (${#label_names[@]} -gt 0 || ${#assignee_names[@]} -gt 0) ]]; then
  warn "labels and assignees only apply to a pull request, and mode is push: ignored."
fi

tag="${TAG_PREFIX}${VERSION}"
if [[ -n "${VERSION}" ]]; then
  push_message="${MESSAGE:-ci: release ${tag} [skip ci]}"
  pr_message="${MESSAGE:-ci: release ${tag}}"
  PR_BRANCH="${PR_BRANCH:-release/${tag}}"
  BODY="${BODY:-Automated release of ${tag}.}"
  subject="the bump"
  by_hand="merge it by hand and create the release"
  landed="the bump of ${tag} with no release"
  recovery="create the release by hand on the landed commit, or revert it with a pull request and dispatch the workflow again"
else
  push_message="${MESSAGE}"
  pr_message="${MESSAGE}"
  BODY="${BODY:-${MESSAGE}}"
  subject="the change"
  by_hand="merge it by hand"
  landed="the change"
  recovery="check it before you dispatch the workflow again"
fi
# A release tags what it lands, so it lands on the default branch only. The
# event payload names that branch; the API answers when there is no payload or
# no jq.
if [[ -n "${VERSION}" ]]; then
  default_branch=""
  if [[ -n "${GITHUB_EVENT_PATH:-}" && -f "${GITHUB_EVENT_PATH}" ]] && command -v jq >/dev/null; then
    default_branch="$(jq -r '.repository.default_branch // empty' "${GITHUB_EVENT_PATH}")" ||
      die "could not read ${GITHUB_EVENT_PATH}, the event payload of the run."
  fi
  if [[ -z "${default_branch}" ]]; then
    default_branch="$(gh api "repos/${REPOSITORY}" --jq .default_branch)" ||
      die "could not read the default branch of ${REPOSITORY}. Check that the token can read it."
  fi
  [[ -n "${default_branch}" ]] || die "GitHub named no default branch for ${REPOSITORY}."
  [[ "${default_branch}" == "${BRANCH}" ]] ||
    die "a release lands on ${default_branch}, and this run is on ${BRANCH}. Dispatch the workflow from ${default_branch}."
fi
if [[ "${MODE}" == "pull-request" && "${PR_BRANCH}" == "${BRANCH}" ]]; then
  die "branch is ${PR_BRANCH}, the branch the pull request merges into. Pass another head branch."
fi

files=()
while IFS= read -r file; do
  if [[ -n "${file}" ]]; then
    # A tracked file that the workflow deleted is a change to land.
    if [[ ! -e "${file}" && -z "$(git ls-files -- "${file}")" ]]; then
      die "files lists ${file}, which does not exist and is not tracked. Pass the files output of the bump action, or paths in the repository."
    fi
    files+=("${file}")
  fi
done <<<"${FILES}"
if [[ ${#files[@]} -eq 0 ]]; then
  [[ "${ALLOW_UNCHANGED}" == "true" ]] || die "files is empty. Pass the files output of the bump action."
  printf 'files is empty: nothing to land.\n'
  set_output changed false
  set_output sha ""
  exit 0
fi

# A push reads only the commit of HEAD, so a checkout pinned to a commit lands
# as it is.
if [[ "${MODE}" == "pull-request" ]] && ! git symbolic-ref -q HEAD >/dev/null; then
  die "HEAD is not on a branch. Check out ${BRANCH} before land."
fi

# A base that origin lacks would be created by the push, and a HEAD that does
# not build on it would bring other commits into the pull request.
if [[ -n "${BASE}" ]]; then
  status=0
  git ls-remote --exit-code --heads origin "refs/heads/${BASE}" >/dev/null || status=$?
  case "${status}" in
  0) ;;
  2) die "base is ${BASE}, which origin does not have. Pass the name of an existing branch, such as main." ;;
  *) die "could not read the branches of origin to find ${BASE}. Check that the token can read the repository." ;;
  esac
  git fetch -q origin "refs/heads/${BASE}" || die "could not fetch ${BASE}."
  git merge-base --is-ancestor FETCH_HEAD HEAD ||
    die "HEAD does not build on ${BASE}. Check out ${BASE} before land, for example with the ref input of actions/checkout."
fi

if [[ "${MODE}" == "pull-request" ]] &&
  [[ -z "$(git config user.name || true)" || -z "$(git config user.email || true)" ]]; then
  git config user.name 'github-actions[bot]'
  git config user.email '41898282+github-actions[bot]@users.noreply.github.com'
fi

# Only the listed paths count and land, whatever an earlier step staged.
git add -A -- "${files[@]}" ||
  die "could not stage ${files[*]}. A path that .gitignore matches cannot land: list another path, or stop ignoring it."
if git diff --cached --quiet -- "${files[@]}"; then
  if [[ "${ALLOW_UNCHANGED}" == "true" ]]; then
    printf 'No change in %s: nothing to land.\n' "${files[*]}"
    set_output changed false
    set_output sha ""
    exit 0
  fi
  if [[ -n "${VERSION}" ]]; then
    die "no change in ${files[*]} against HEAD. The bump may already be on ${BRANCH}: check it before you dispatch the workflow again."
  fi
  die "no change in ${files[*]} against HEAD."
fi

# The labels of the repository, read before the push, so that a missing label
# stops the step before anything changes on origin. Without labels to check, a
# failed read only drops the default label.
repo_labels=""
if [[ "${MODE}" == "pull-request" ]]; then
  if ! repo_labels="$(gh label list --repo "${REPOSITORY}" --limit 1000 --json name --jq '.[].name' 2>&1)"; then
    [[ ${#label_names[@]} -eq 0 ]] ||
      die "could not list the labels of ${REPOSITORY}: ${repo_labels}. Check that the token can read ${REPOSITORY}."
    repo_labels=""
  fi
  missing=()
  for name in ${label_names[@]+"${label_names[@]}"}; do
    grep -qxF -- "${name}" <<<"${repo_labels}" || missing+=("${name}")
  done
  [[ ${#missing[@]} -eq 0 ]] ||
    die "labels lists $(join_list "${missing[@]}"), which ${REPOSITORY} does not have. Create them in the repository, or remove them from labels."
fi

# Prints the tip of the branch on origin when it is the commit that land asked
# for: one commit on top of HEAD, with the same headline, the staged files and
# no other change.
find_landed_commit() {
  local head="$1" headline="$2" tip
  tip="$(git ls-remote origin "refs/heads/${BRANCH}")" || return 1
  tip="${tip%%[[:space:]]*}"
  [[ -n "${tip}" && "${tip}" != "${head}" ]] || return 1
  git fetch -q origin "${tip}" || return 1
  [[ "$(git rev-parse "${tip}^@")" == "${head}" ]] || return 1
  [[ "$(git log -1 --format=%s "${tip}")" == "${headline}" ]] || return 1
  git diff --cached --quiet "${tip}" -- "${files[@]}" || return 1
  [[ "$(git diff --no-renames --name-only "${head}" "${tip}")" == "$(git diff --cached --no-renames --name-only -- "${files[@]}")" ]] ||
    return 1
  printf '%s\n' "${tip}"
}

# GitHub makes the commit of a push through the API, and signs it, so that it
# shows as verified. The API sets no file mode, so only regular files land.
land_push() {
  local head remote work changes meta path old new headline body sha error
  head="$(git rev-parse HEAD)"
  remote="$(git ls-remote origin "refs/heads/${BRANCH}")" ||
    die "could not read ${BRANCH} on origin. Check that the token can read the repository."
  remote="${remote%%[[:space:]]*}"
  [[ -n "${remote}" ]] || die "origin has no branch ${BRANCH}. A push lands on an existing branch only: create ${BRANCH} first."
  [[ "${remote}" == "${head}" ]] ||
    die "HEAD is not the tip of ${BRANCH} on origin. If ${BRANCH} moved, dispatch the workflow again. A push lands the files only, not local commits: use mode: pull-request to land local commits."
  work="$(mktemp -d "$(temp_dir)/land-push.XXXXXX")"
  # land_push runs in a subshell, so this trap removes the copies on every exit.
  # shellcheck disable=SC2064 # The path is expanded now, as work is local and gone at exit.
  trap "rm -rf $(printf '%q' "${work}")" EXIT
  changes="${work}/changes"
  : >"${changes}"
  while IFS= read -r -d '' meta && IFS= read -r -d '' path; do
    case "${meta}" in
    *" D")
      jq -nc --arg path "${path}" '{deletion: {path: $path}}' >>"${changes}"
      ;;
    ":100644 100644 "* | ":000000 100644 "*)
      git cat-file blob ":${path}" | base64 | tr -d '\n' >"${work}/contents"
      jq -nc --arg path "${path}" --rawfile contents "${work}/contents" \
        '{addition: {path: $path, contents: $contents}}' >>"${changes}"
      ;;
    *)
      read -r old new _ <<<"${meta#:}"
      if [[ "${new}" == 100644 ]]; then
        die "${path} changes mode from ${old} to ${new}, and a push cannot change a file mode. Use mode: pull-request for it."
      fi
      die "${path} has mode ${new}, and a push lands regular files only. Use mode: pull-request for it."
      ;;
    esac
  done < <(git diff --cached --no-renames --raw -z -- "${files[@]}")

  headline="${push_message%%$'\n'*}"
  body=""
  if [[ "${push_message}" == *$'\n'* ]]; then
    body="${push_message#*$'\n'}"
    body="${body#"${body%%[!$'\n']*}"}"
  fi
  jq -s --arg repository "${REPOSITORY}" --arg branch "${BRANCH}" --arg head "${head}" \
    --arg headline "${headline}" --arg body "${body}" '{
      query: "mutation($input: CreateCommitOnBranchInput!) { createCommitOnBranch(input: $input) { commit { oid } } }",
      variables: {input: {
        branch: {repositoryNameWithOwner: $repository, branchName: $branch},
        expectedHeadOid: $head,
        message: ({headline: $headline} + (if $body == "" then {} else {body: $body} end)),
        fileChanges: {
          additions: [.[] | .addition | select(.)],
          deletions: [.[] | .deletion | select(.)]
        }
      }}
    }' "${changes}" >"${work}/payload.json"

  if ! sha="$(gh api graphql --input "${work}/payload.json" --jq .data.createCommitOnBranch.commit.oid 2>"${work}/error")"; then
    error="$(cat "${work}/error")"
    # GitHub can make the commit of a large payload and still send back an
    # empty or broken answer, so the tip of the branch says what happened.
    if ! sha="$(find_landed_commit "${head}" "${headline}")"; then
      die "the token could not commit to ${BRANCH}: ${error%.}. If ${BRANCH} moved, dispatch the workflow again. Otherwise add the App to the bypass list of the branch ruleset, or use mode: pull-request."
    fi
    warn "GitHub answered the commit with an error (${error%.}), but ${BRANCH} holds the commit ${sha}: landed."
  fi
  [[ -n "${sha}" ]] || die "GitHub returned no commit for ${BRANCH}. Check ${BRANCH} before you dispatch the workflow again."
  git fetch -q origin "${sha}" || die_landed "could not fetch the commit ${sha}."
  printf '%s\n' "${sha}"
}

# Says what to do when the change is on the branch but the run cannot go on.
die_landed() {
  die "$1 ${BRANCH} holds ${landed}: ${recovery}."
}

# Pushes the head branch and prints the URL of its pull request. An open pull
# request on the branch, from an earlier run, is updated rather than replaced,
# so its review comments stay, and its branch is left alone when it already
# holds the same files, so its approvals and checks stay too.
open_pull_request() {
  local head="$1" open="" name url="" labels=() assignees=() edit_args=()
  # The commit that the branch must still hold at the push. Empty means that
  # origin must not have the branch.
  local lease="" output status
  if git ls-remote --exit-code --heads origin "${head}" >/dev/null 2>&1; then
    open="$(gh pr list --repo "${REPOSITORY}" --head "${head}" --state open --json number,url \
      --jq '.[0] | select(.) | "\(.number) \(.url)"')" ||
      die "could not list the pull requests of ${head}. Check that the token can read ${REPOSITORY}."
    git fetch -q origin "${head}" || die "could not fetch ${head}."
    lease="$(git rev-parse FETCH_HEAD)"
    # The branch is force-pushed below, so it must hold nothing but an earlier
    # commit of land, or commits that are already on the base branch.
    if [[ -z "${open}" && "$(git log -1 --format=%s FETCH_HEAD)" != "${pr_message%%$'\n'*}" ]] &&
      ! git merge-base --is-ancestor FETCH_HEAD HEAD; then
      die "${head} already exists and holds commits that land did not make. Pass another branch, or delete ${head} if nobody needs it."
    fi
  fi
  if [[ -n "${open}" ]] && git diff --quiet FETCH_HEAD -- "${files[@]}"; then
    printf 'The pull request of %s already holds these files.\n' "${head}" >&2
  else
    git checkout -q -B "${head}"
    git commit -q -m "${pr_message}" -- "${files[@]}" ||
      die "could not commit ${files[*]}. Check the git setup of the job, such as commit signing."
    status=0
    output="$(git push -q --force-with-lease="refs/heads/${head}:${lease}" origin "HEAD:refs/heads/${head}" 2>&1)" || status=$?
    [[ -z "${output}" ]] || printf '%s\n' "${output}" >&2
    if ((status != 0)); then
      [[ "${output}" != *"stale info"* ]] ||
        die "${head} moved while land was running, so the push was refused. Dispatch the workflow again."
      die "the token could not push ${head}. Check that it has contents: write on ${REPOSITORY}."
    fi
  fi
  if [[ -n "${open}" ]]; then
    for name in ${label_names[@]+"${label_names[@]}"}; do
      edit_args+=(--add-label "${name}")
    done
    for name in ${assignee_names[@]+"${assignee_names[@]}"}; do
      edit_args+=(--add-assignee "${name}")
    done
    gh pr edit "${open%% *}" --repo "${REPOSITORY}" --title "${pr_message}" --body "${BODY}" \
      ${edit_args[@]+"${edit_args[@]}"} >&2 ||
      die "could not update the pull request #${open%% *} of ${head}.$(assignee_hint)"
    printf '%s\n' "${open#* }"
    return 0
  fi
  if grep -qxF -- "${LABEL}" <<<"${repo_labels}"; then
    labels=(--label "${LABEL}")
  fi
  # A caller that lists the default label gets it once.
  for name in ${label_names[@]+"${label_names[@]}"}; do
    [[ "${name}" == "${LABEL}" ]] || labels+=(--label "${name}")
  done
  for name in ${assignee_names[@]+"${assignee_names[@]}"}; do
    assignees+=(--assignee "${name}")
  done
  # gh prints the pull request URL as the last line of its output.
  url="$(gh pr create --repo "${REPOSITORY}" --base "${BRANCH}" --head "${head}" \
    --title "${pr_message}" --body "${BODY}" \
    ${labels[@]+"${labels[@]}"} ${assignees[@]+"${assignees[@]}"})" ||
    die "could not create the pull request of ${head}.$(assignee_hint)"
  printf '%s\n' "${url}" | tail -n 1
}

land_pull_request() {
  local deadline=$((SECONDS + MERGE_TIMEOUT)) blocked_after=$((SECONDS + BLOCKED_AFTER))
  local url info mergeable="UNKNOWN" state="" sha="" merge_state="UNKNOWN" review="" checks="" checks_warned=""
  local merge_error="" merge_failed_at=""
  local merge_args=(--repo "${REPOSITORY}" "--${MERGE_METHOD}" --delete-branch)

  url="$(open_pull_request "${PR_BRANCH}")"
  [[ -n "${url}" ]] || die "gh pr create printed no URL for ${PR_BRANCH}."
  set_output pull-request "${url}"
  [[ "${MERGE}" == "auto" ]] || return 0

  # The merge state decides between a direct merge and auto-merge, so it has
  # to be known too.
  while [[ "${mergeable}" == "UNKNOWN" || ("${mergeable}" == "MERGEABLE" && "${merge_state}" == "UNKNOWN") ]]; do
    if info="$(gh pr view "${url}" --repo "${REPOSITORY}" --json mergeable,mergeStateStatus \
      --jq '"\(.mergeable)|\(.mergeStateStatus)"')"; then
      mergeable="${info%%|*}"
      merge_state="${info#*|}"
    fi
    if [[ "${mergeable}" == "UNKNOWN" || "${merge_state}" == "UNKNOWN" ]]; then
      [[ ${SECONDS} -lt ${deadline} ]] || die "GitHub did not say whether ${url} can merge within ${MERGE_TIMEOUT}s. Raise merge-timeout, or ${by_hand}."
      sleep "${POLL_INTERVAL}"
    fi
  done
  [[ "${mergeable}" == "MERGEABLE" ]] ||
    die "${url} is ${mergeable}, so ${subject} cannot be merged. Close it, bring ${BRANCH} back to a state ${subject} applies to, and dispatch the workflow again."

  # A pull request that nothing blocks merges at once; enabling auto-merge on
  # it would fail with "Pull request is in clean status".
  case "${merge_state}" in
  CLEAN | HAS_HOOKS | UNSTABLE) ;;
  *) merge_args+=(--auto) ;;
  esac
  # gh can fail after the merge has landed, so the state decides, for
  # MERGE_GRACE seconds.
  if ! merge_error="$(gh pr merge "${url}" "${merge_args[@]}" 2>&1)"; then
    merge_failed_at=${SECONDS}
    [[ "${WAIT}" == "true" ]] || die "gh pr merge failed for ${url}: ${merge_error}"
    warn "gh pr merge failed; checking whether ${url} merged. ${merge_error}"
  fi
  [[ "${WAIT}" == "true" ]] || return 0

  while :; do
    # The checks are not in this read: a token that cannot read them fails the
    # whole call, and the merge would go unseen.
    info="$(gh pr view "${url}" --repo "${REPOSITORY}" \
      --json state,mergeCommit,mergeStateStatus,reviewDecision \
      --jq '[.state, (.mergeCommit.oid // ""), (.mergeStateStatus // ""), (.reviewDecision // "")] | join("|")')" || info=""
    if [[ -n "${info}" ]]; then
      IFS='|' read -r state sha merge_state review <<<"${info}"
    fi
    case "${state}" in
    MERGED) [[ -z "${sha}" ]] || break ;;
    CLOSED) die "${url} was closed without merging. Dispatch the workflow again to open a new one." ;;
    esac
    if [[ -n "${merge_failed_at}" && ${SECONDS} -ge $((merge_failed_at + MERGE_GRACE)) && "${state}" != "MERGED" ]]; then
      die "gh pr merge failed and ${url} did not merge: ${merge_error} Correct the cause, close the pull request, and dispatch the workflow again."
    fi
    # A push by the default token triggers no workflow, so a branch that
    # requires checks waits for checks that never start.
    if [[ ${SECONDS} -ge ${blocked_after} && "${merge_state}" == "BLOCKED" && "${review}" != "REVIEW_REQUIRED" ]]; then
      if ! checks="$(gh pr view "${url}" --repo "${REPOSITORY}" --json statusCheckRollup --jq '.statusCheckRollup | length' 2>&1)"; then
        [[ -n "${checks_warned}" ]] ||
          warn "the token cannot read the checks of ${url} (${checks%.}), so land waits for merge-timeout if the pull request stays blocked. To stop earlier when no check runs, give the token actions: read, checks: read and statuses: read."
        checks_warned=true
        checks=""
      fi
      [[ "${checks}" != "0" ]] || die "${url} is blocked and no check runs against it. Either the branch requires status checks and the push started none, as a push by the default token does: use an App token, or a token from the token input. Or another branch rule blocks the merge, such as signed commits, linear history or resolved conversations: merge it by hand."
    fi
    if [[ ${SECONDS} -ge ${deadline} ]]; then
      if [[ "${state}" == "MERGED" ]]; then
        die_landed "${url} merged but reported no merge commit."
      fi
      die "${url} did not merge within ${MERGE_TIMEOUT}s. Raise merge-timeout if the checks of ${BRANCH} take longer, or ${by_hand}."
    fi
    sleep "${POLL_INTERVAL}"
  done

  git fetch -q origin "${sha}" || die_landed "could not fetch the merge commit ${sha} of ${url}."
  printf '%s\n' "${sha}"
}

case "${MODE}" in
push) sha="$(land_push)" ;;
pull-request) sha="$(land_pull_request)" ;;
esac

if [[ -n "${sha}" ]]; then
  git checkout -q --detach "${sha}" || die_landed "could not check out ${sha}."
fi
set_output changed true
set_output sha "${sha}"
