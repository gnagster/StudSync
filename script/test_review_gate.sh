#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
mkdir "$scratch/bin"
cat > "$scratch/bin/gh" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
if [[ "$2" == graphql ]]; then
    cat "$REVIEW_FIXTURE/threads"
elif [[ "$*" == *'/comments?'* ]]; then
    cat "$REVIEW_FIXTURE/comments"
elif [[ "$*" == *'/reviews?'* ]]; then
    cat "$REVIEW_FIXTURE/reviews"
elif [[ "$*" == *'--jq'* ]]; then
    jq -r '.head.sha' "$REVIEW_FIXTURE/pr"
else
    cat "$REVIEW_FIXTURE/pr"
fi
MOCK
chmod +x "$scratch/bin/gh"
export PATH="$scratch/bin:$PATH" REVIEW_FIXTURE="$scratch" GITHUB_EVENT_NAME=pull_request_review GITHUB_REPOSITORY=owner/repo GITHUB_EVENT_PATH="$scratch/event"
echo '{"pull_request":{"number":1,"head":{"sha":"reviewed","repo":{"full_name":"owner/repo"}},"base":{"sha":"base"}}}' > "$scratch/event"
echo '{"state":"open","draft":false,"head":{"sha":"reviewed","repo":{"full_name":"owner/repo"}},"base":{"sha":"base"}}' > "$scratch/pr"
echo '[[{"id":1,"user":{"login":"coderabbitai[bot]","type":"Bot"},"state":"APPROVED","commit_id":"reviewed"}]]' > "$scratch/reviews"
echo '[{"data":{"repository":{"pullRequest":{"reviewThreads":{"nodes":[{"isResolved":true}]}}}}}]' > "$scratch/threads"
jq -n --arg body '<!-- codex-review-state:v1 {"code_review":{"status":"completed","commit_sha":"reviewed","has_any_findings":false,"has_unresolved_findings":false}} -->' '[[{id:1,user:{login:"chatgpt-codex-connector[bot]",type:"Bot"},body:$body}]]' > "$scratch/comments"
"$ROOT/script/require_review.sh"
# Codex reports an unrun security review as an object whose fields are all null.
jq 'map(map(.body |= sub("}} -->"; "},\"security_review\":{\"commit_sha\":null,\"has_any_findings\":null,\"has_unresolved_findings\":null,\"status\":null}} -->")))' "$scratch/comments" > "$scratch/unrun"
cp "$scratch/comments" "$scratch/plain"; cp "$scratch/unrun" "$scratch/comments"
"$ROOT/script/require_review.sh"
cp "$scratch/plain" "$scratch/comments"
reject() {
    if "$ROOT/script/require_review.sh" > "$scratch/log" 2>&1; then
        echo "Unexpected review authorization: $1" >&2; exit 1
    fi
}
cp "$scratch/comments" "$scratch/clean"
for replacement in 'in_progress' 'older' 'true' 'null'; do
    case "$replacement" in
        in_progress) filter='map(map(.body |= sub("completed"; "in_progress")))' ;;
        older) filter='map(map(.body |= sub("reviewed"; "older")))' ;;
        true) filter='map(map(.body |= gsub("false"; "true")))' ;;
        null) filter='map(map(.body |= gsub("false"; "null")))' ;;
    esac
    jq "$filter" "$scratch/clean" > "$scratch/comments"
    reject "Codex $replacement"
done
jq 'map(map(.body |= sub("}} -->"; "},\"security_review\":{\"commit_sha\":\"reviewed\"}} -->")))' "$scratch/clean" > "$scratch/comments"; reject 'partial Codex security review'
jq 'map(map(.body |= sub("}} -->"; "},\"security_review\":{}} -->")))' "$scratch/clean" > "$scratch/comments"; reject 'empty Codex security review'
echo '[]' > "$scratch/comments"; reject 'missing Codex summary'
grep -q 'No Codex review summary' "$scratch/log" || { echo 'Missing Codex summary lacks a clear error' >&2; cat "$scratch/log" >&2; exit 1; }
jq 'map(map(.user.login = "someone"))' "$scratch/clean" > "$scratch/comments"; reject 'spoofed Codex summary'
jq '.[1] = [(.[0][0] | .id = 2 | .body = "<!-- codex-review-state:v1 invalid -->")]' "$scratch/clean" > "$scratch/comments"; reject 'malformed latest Codex summary on another page'
cp "$scratch/clean" "$scratch/comments"
cp "$scratch/reviews" "$scratch/approved"
for field in '.state = "COMMENTED"' '.state = "CHANGES_REQUESTED"' '.state = "DISMISSED"' '.commit_id = "older"' '.user.login = "someone"' '.user.type = "User"'; do
    jq "map(map($field))" "$scratch/approved" > "$scratch/reviews"
    reject "$field"
done
echo '[]' > "$scratch/reviews"; reject 'missing review'
# A newer request-changes on another page supersedes an older approval.
jq '.[1] = [ (.[0][0] | .id = 2 | .state = "CHANGES_REQUESTED") ]' "$scratch/approved" > "$scratch/reviews"
reject 'newer review on another page'
cp "$scratch/approved" "$scratch/reviews"
cp "$scratch/threads" "$scratch/resolved"
jq '.[1] = .[0] | .[1].data.repository.pullRequest.reviewThreads.nodes[0].isResolved = false' "$scratch/resolved" > "$scratch/threads"
reject 'unresolved thread on another page'
echo '[{"errors":[{"message":"denied"}]}]' > "$scratch/threads"; reject 'missing GraphQL data'
cp "$scratch/resolved" "$scratch/threads"
echo '{"state":"open","draft":false,"head":{"sha":"new","repo":{"full_name":"owner/repo"}},"base":{"sha":"base"}}' > "$scratch/pr"; reject 'new head'
echo '{"state":"closed","draft":false,"head":{"sha":"reviewed","repo":{"full_name":"owner/repo"}},"base":{"sha":"base"}}' > "$scratch/pr"; reject 'closed PR'
echo '{"state":"open","draft":true,"head":{"sha":"reviewed","repo":{"full_name":"owner/repo"}},"base":{"sha":"base"}}' > "$scratch/pr"; reject 'draft PR'
echo '{"state":"open","draft":false,"head":{"sha":"reviewed","repo":{"full_name":"owner/repo"}},"base":{"sha":"changed"}}' > "$scratch/pr"; reject 'changed base'
echo '{"state":"open","draft":false,"head":{"sha":"reviewed","repo":{"full_name":"fork/repo"}},"base":{"sha":"base"}}' > "$scratch/pr"; reject 'fork PR'
# Dependabot PRs: the owner's current-head approval replaces the bot reviews.
echo '{"state":"open","draft":false,"head":{"sha":"reviewed","repo":{"full_name":"owner/repo"}},"base":{"sha":"base"}}' > "$scratch/plain_pr"
jq '.user = {login: "dependabot[bot]", type: "Bot"}' "$scratch/plain_pr" > "$scratch/pr"
echo '[]' > "$scratch/comments"
echo '[]' > "$scratch/reviews"; reject 'Dependabot without maintainer approval'
grep -q 'needs the repository owner' "$scratch/log" || { echo 'Dependabot rejection lacks a clear error' >&2; cat "$scratch/log" >&2; exit 1; }
owner='{"id":5,"user":{"login":"owner","type":"User"},"author_association":"OWNER","state":"APPROVED","commit_id":"reviewed"}'
echo "[[$owner]]" > "$scratch/reviews"
"$ROOT/script/require_review.sh"
echo "[[$owner, {\"id\":6,\"user\":{\"login\":\"coderabbitai[bot]\",\"type\":\"Bot\"},\"state\":\"APPROVED\",\"commit_id\":\"reviewed\"}]]" > "$scratch/reviews"
"$ROOT/script/require_review.sh"
cp "$scratch/clean" "$scratch/comments"; "$ROOT/script/require_review.sh"
jq 'map(map(.body |= sub("reviewed"; "older") | .body |= gsub("false"; "true")))' "$scratch/clean" > "$scratch/comments"
"$ROOT/script/require_review.sh"  # findings on an older head do not block
jq 'map(map(.body |= gsub("false"; "true")))' "$scratch/clean" > "$scratch/comments"; reject 'Dependabot with Codex findings on head'
jq 'map(map(.body |= sub("reviewed"; "older") | .body |= sub("}} -->"; "},\"security_review\":{\"status\":\"completed\",\"commit_sha\":\"reviewed\",\"has_any_findings\":true,\"has_unresolved_findings\":true}} -->")))' "$scratch/clean" > "$scratch/comments"; reject 'Dependabot with Codex security findings on head'
jq 'map(map(.body |= sub("}} -->"; "},\"security_review\":{\"status\":\"completed\",\"commit_sha\":\"older\",\"has_any_findings\":true,\"has_unresolved_findings\":true}} -->")))' "$scratch/clean" > "$scratch/comments"
"$ROOT/script/require_review.sh"  # security findings on an older head do not block
echo '[]' > "$scratch/comments"
for field in '.commit_id = "older"' '.author_association = "NONE"' '.author_association = "COLLABORATOR"' '.author_association = "MEMBER"' '.user.type = "Bot"' '.state = "COMMENTED"'; do
    jq -c "$field" <<< "$owner" | jq -s '[.]' > "$scratch/reviews"; reject "Dependabot maintainer review $field"
done
jq -c '.state = "CHANGES_REQUESTED" | .id = 7' <<< "$owner" | jq -s --argjson o "$owner" '[[$o, .[0]]]' > "$scratch/reviews"; reject 'newer maintainer change request'
echo "[[$owner, {\"id\":6,\"user\":{\"login\":\"coderabbitai[bot]\",\"type\":\"Bot\"},\"state\":\"CHANGES_REQUESTED\",\"commit_id\":\"reviewed\"}]]" > "$scratch/reviews"; reject 'Dependabot with CodeRabbit change request'
echo "[[$owner, {\"id\":6,\"user\":{\"login\":\"coderabbitai[bot]\",\"type\":\"Bot\"},\"state\":\"CHANGES_REQUESTED\",\"commit_id\":\"older\"}]]" > "$scratch/reviews"
"$ROOT/script/require_review.sh"  # a change request on an older head does not block
echo "[[$owner, {\"id\":6,\"user\":{\"login\":\"coderabbitai[bot]\",\"type\":\"Bot\"},\"state\":\"CHANGES_REQUESTED\",\"commit_id\":\"reviewed\"}, {\"id\":7,\"user\":{\"login\":\"coderabbitai[bot]\",\"type\":\"Bot\"},\"state\":\"COMMENTED\",\"commit_id\":\"reviewed\"}]]" > "$scratch/reviews"; reject 'CodeRabbit change request followed by a comment-only review'
echo "[[$owner]]" > "$scratch/reviews"
jq '.[1] = .[0] | .[1].data.repository.pullRequest.reviewThreads.nodes[0].isResolved = false' "$scratch/resolved" > "$scratch/threads"; reject 'Dependabot unresolved thread'
cp "$scratch/resolved" "$scratch/threads"
jq '.user.login = "someone"' "$scratch/pr" > "$scratch/spoof"; cp "$scratch/spoof" "$scratch/pr"; reject 'non-Dependabot PR with only maintainer approval'
cp "$scratch/approved" "$scratch/reviews"; cp "$scratch/clean" "$scratch/comments"; cp "$scratch/plain_pr" "$scratch/pr"
GITHUB_EVENT_NAME=push "$ROOT/script/require_review.sh"
echo 'Review gate regressions passed.'
