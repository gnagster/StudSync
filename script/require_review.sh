#!/usr/bin/env bash
set -euo pipefail
# master and scheduled scans do not need a PR review.
[[ "${GITHUB_EVENT_NAME:-}" == pull_request_review ]] || exit 0
fail() { echo "::error title=Review gate::$*" >&2; exit 1; }
number="$(jq -er '.pull_request.number' "$GITHUB_EVENT_PATH")"
expected="$(jq -er '.pull_request.head.sha' "$GITHUB_EVENT_PATH")"
base="$(jq -er '.pull_request.base.sha' "$GITHUB_EVENT_PATH")"
repo="${GITHUB_REPOSITORY:?}"
pr="$(gh api "repos/$repo/pulls/$number")"
# Fork PRs are not reviewed through this gate; fail closed.
jq -e --arg sha "$expected" --arg base "$base" --arg repo "$repo" '.state == "open" and .draft == false and .head.sha == $sha and .base.sha == $base and .head.repo.full_name == $repo' <<< "$pr" > /dev/null \
    || fail "PR #$number must be an open, non-draft PR from a branch of $repo whose head ($expected) and base ($base) match this review event. Re-run the gate for the current head."
dependabot=false
jq -e '.user.login == "dependabot[bot]" and .user.type == "Bot"' <<< "$pr" > /dev/null && dependabot=true

reviews="$(gh api --paginate --slurp "repos/$repo/pulls/$number/reviews?per_page=100")"
coderabbit="$(jq -c '[ .[][] | select(.user.login == "coderabbitai[bot]" and .user.type == "Bot") ] | max_by(.id)' <<< "$reviews")"

comments="$(gh api --paginate --slurp "repos/$repo/issues/$number/comments?per_page=100")"
codex_body="$(jq -c '
  [ .[][] | select(.user.login == "chatgpt-codex-connector[bot]" and .user.type == "Bot")
    | select(.body | contains("<!-- codex-review-state:v1 ")) ]
  | max_by(.id) | .body' <<< "$comments")"
codex=null
if [[ "$codex_body" != null ]]; then
    codex="$(jq -c 'capture("<!-- codex-review-state:v1 (?<state>[^\\r\\n]+) -->").state | fromjson' <<< "$codex_body" 2> /dev/null)" \
        || fail "The latest Codex review summary on PR #$number has an unreadable codex-review-state marker."
fi
clean_review='.status == "completed" and .commit_sha == $sha and .has_any_findings == false and .has_unresolved_findings == false'
codex_clean() {
    jq -e --arg sha "$expected" "
      (.code_review | $clean_review)
      and (.security_review | . == null
        or . == {status: null, commit_sha: null, has_any_findings: null, has_unresolved_findings: null}
        or ($clean_review))" <<< "$codex" > /dev/null
}

if [[ "$dependabot" == true ]]; then
    # CodeRabbit skips bot PRs and Codex does not review them reliably, so a maintainer's
    # owner's approval of the current head replaces both bot reviews. Bot findings still block.
    jq -e --arg sha "$expected" '
      [ .[][] | select(.user.type == "User" and .author_association == "OWNER"
          and (.state | IN("APPROVED", "CHANGES_REQUESTED", "DISMISSED"))) ]
      | max_by(.id) | . != null and .state == "APPROVED" and .commit_id == $sha
    ' <<< "$reviews" > /dev/null \
        || fail "Dependabot PR #$number needs the repository owner's approving review of the current head $expected (CodeRabbit and Codex do not reliably review bot PRs)."
    # Comment-only reviews do not lift an earlier change request.
    if jq -e --arg sha "$expected" '
      [ .[][] | select(.user.login == "coderabbitai[bot]" and .user.type == "Bot"
          and (.state | IN("APPROVED", "CHANGES_REQUESTED", "DISMISSED"))) ]
      | max_by(.id) | . != null and .state == "CHANGES_REQUESTED" and .commit_id == $sha
    ' <<< "$reviews" > /dev/null; then
        fail "CodeRabbit requested changes on head $expected of Dependabot PR #$number; handle its feedback first."
    fi
    # Each Codex review section that refers to the current head must be clean on its own.
    jq -e --arg sha "$expected" "[.code_review, .security_review] | map(select(. != null and .commit_sha == \$sha)) | all($clean_review)" <<< "$codex" > /dev/null \
        || fail "Codex reviewed head $expected of Dependabot PR #$number but its code or security review is not clean (findings or unfinished review)."
    who="Dependabot PR: the owner approved"
else
    [[ "$coderabbit" != null ]] \
        || fail "CodeRabbit has not reviewed PR #$number yet. Comment '@coderabbitai review' if it skipped the PR."
    jq -e --arg sha "$expected" '.state == "APPROVED" and .commit_id == $sha' <<< "$coderabbit" > /dev/null \
        || fail "CodeRabbit's latest review of PR #$number is $(jq -r '.state' <<< "$coderabbit") on $(jq -r '.commit_id' <<< "$coderabbit"); it must approve the current head $expected."
    [[ "$codex" != null ]] \
        || fail "No Codex review summary (codex-review-state marker from chatgpt-codex-connector[bot]) found on PR #$number. Wait for Codex or request a review with '@codex review'."
    codex_clean \
        || fail "Codex's latest summary on PR #$number is not a clean, completed review of the current head $expected: $(jq -c '.code_review' <<< "$codex")"
    who="Codex completed cleanly and CodeRabbit approved"
fi

threads="$(gh api graphql --paginate --slurp -F owner="${repo%/*}" -F name="${repo#*/}" -F number="$number" -f query='
query($owner:String!, $name:String!, $number:Int!, $endCursor:String) {
  repository(owner:$owner, name:$name) {
    pullRequest(number:$number) {
      reviewThreads(first:100, after:$endCursor) {
        nodes { isResolved }
        pageInfo { hasNextPage endCursor }
      }
    }
  }
}')"
jq -e 'length > 0 and all(.[]; .data.repository.pullRequest.reviewThreads.nodes != null)' <<< "$threads" > /dev/null \
    || fail "Could not read the review threads of PR #$number from GitHub's GraphQL API."
jq -e 'all(.[]; all(.data.repository.pullRequest.reviewThreads.nodes[]; .isResolved == true))' <<< "$threads" > /dev/null \
    || fail "PR #$number still has unresolved review conversations."
# Do not authorize a different head if the branch changed during the queries.
gh api "repos/$repo/pulls/$number" --jq '.head.sha' | grep -Fxq "$expected" \
    || fail "The head of PR #$number changed while the gate ran; the new head needs its own reviews."
echo "$who $expected; all review conversations are resolved."
