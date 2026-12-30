#!/usr/bin/env bash
# Used by .github/workflows/zmk-upstream.yml.
#   check   find firmware changes in ZMK since the last report
#   report  write them to the tracking issue
#
# The issue body records the reported range in a hidden comment, so the issue
# doubles as the record of which ZMK commit was checked last.
set -euo pipefail

LABEL="zmk-upstream"
# Starting point when there is no tracking issue yet.
INITIAL_SHA="603bc3c75759ae59ead26d7e772f91157833a2e8"
PATHS=(app ":(exclude)app/tests")
# redirect.github.com keeps our issue from showing up on ZMK's pull requests.
ZMK_URL="https://redirect.github.com/zmkfirmware/zmk"

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

clone_zmk() {
  git clone --quiet --bare --filter=blob:none --single-branch --branch main \
    https://github.com/zmkfirmware/zmk "$tmp/zmk"
}

zmk_log() { git -C "$tmp/zmk" log --no-merges -E "$@" -- "${PATHS[@]}"; }

check() {
  local issue="" state="" from="" to="" previous head found markers
  if [[ -n "${SINCE:-}" ]]; then
    [[ "$SINCE" =~ ^[0-9a-f]{40}$ ]] || { echo "::error::'since' must be a full commit SHA"; exit 1; }
    from=$SINCE
    previous=$SINCE
  else
    found=$(gh issue list --label "$LABEL" --state all --limit 1 --json number,state,body)
    if [[ $(jq length <<<"$found") -eq 0 ]]; then
      from=$INITIAL_SHA
      previous=$INITIAL_SHA
    else
      issue=$(jq -r '.[0].number' <<<"$found")
      state=$(jq -r '.[0].state' <<<"$found")
      markers=$(jq -r '.[0].body | capture("<!-- zmk-range: (?<from>[0-9a-f]{40}) (?<to>[0-9a-f]{40}) -->") | "\(.from) \(.to)"' <<<"$found")
      read -r from to <<<"$markers" || true
      [[ -n "$to" ]] || { echo "::error::Issue #$issue has lost its zmk-range comment"; exit 1; }
      previous=$to
      # A closed issue has been dealt with, so start a new one from there.
      if [[ "$state" != OPEN ]]; then
        from=$to
        issue=""
      fi
    fi
  fi

  clone_zmk
  head=$(git -C "$tmp/zmk" rev-parse HEAD)
  local commits changed=false
  commits=$(zmk_log --format=%h "$previous..$head")
  [[ -z "$commits" ]] || changed=true
  echo "ZMK firmware changes in $previous..$head: $changed"
  {
    echo "changed=$changed"
    echo "from=$from"
    echo "previous=$previous"
    echo "to=$head"
    echo "issue=$issue"
  } >>"$GITHUB_OUTPUT"
}

# Turn "<sha> <subject>" lines into a list, linking PRs and defusing @mentions.
format_commits() {
  sed -E \
    -e 's/@/@\&#8203;/g' \
    -e "s~#([0-9]+)~[#\\1]($ZMK_URL/pull/\\1)~g" \
    -e "s~^([0-9a-f]+) (.*)~- \\2 ([\`\\1\`]($ZMK_URL/commit/\\1))~"
}

section() { # title, commits
  [[ -n "$2" ]] || return 0
  printf '### %s\n\n%s\n\n' "$1" "$(format_commits <<<"$2")"
}

changes() { # range
  local breaking='^BREAKING[ -]CHANGE|^[a-z]+(\([^)]*\))?!:' all rest
  local feat='^[0-9a-f]+ feat(\([^)]*\))?:' fix='^[0-9a-f]+ fix(\([^)]*\))?:'
  all=$(zmk_log --format='%h %s' --grep="$breaking" "$1")
  rest=$(zmk_log --format='%h %s' --grep="$breaking" --invert-grep "$1")
  section "⚠️ Breaking changes" "$all"
  section "New features" "$(grep -E "$feat" <<<"$rest" || true)"
  section "Fixes" "$(grep -E "$fix" <<<"$rest" || true)"
  section "Other" "$(grep -vE "$feat|$fix" <<<"$rest" || true)"
}

report() {
  local build
  if [[ "$BUILD_RESULT" == success ]]; then
    build="✅ Your firmware builds with these changes. [Download the \`firmware\` artifact]($RUN_URL#artifacts) (kept for a limited time)."
  else
    build="❌ **Your firmware did not build with these changes.** [See the build logs]($RUN_URL)."
  fi

  clone_zmk
  {
    echo "<!-- zmk-range: $FROM $TO -->"
    echo "$build"
    echo
    echo "Changes to ZMK's firmware code ([full diff]($ZMK_URL/compare/$FROM...$TO)). Some may be for boards you don't use."
    echo
    changes "$FROM..$TO"
    echo "---"
    echo "Close this issue once you've flashed. Later changes will go into a new one."
  } >"$tmp/body.md"

  if [[ "${PREVIEW:-false}" == true ]]; then
    cat "$tmp/body.md" >>"$GITHUB_STEP_SUMMARY"
    return
  fi

  if [[ -n "$ISSUE" ]]; then
    # Editing an issue notifies nobody, so also comment with what is new.
    {
      echo "$build"
      echo
      changes "$PREVIOUS..$TO"
    } >"$tmp/comment.md"
    gh issue comment "$ISSUE" --body-file "$tmp/comment.md"
    gh issue edit "$ISSUE" --body-file "$tmp/body.md"
  else
    gh label create "$LABEL" --force --color 1d76db --description "New ZMK firmware changes"
    gh issue create --title "ZMK firmware updates available" --label "$LABEL" --body-file "$tmp/body.md"
  fi
}

case "${1:-}" in
  check | report) "$1" ;;
  *) echo "usage: $0 check|report" >&2; exit 2 ;;
esac
