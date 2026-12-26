#!/bin/bash
# Fails if a real Apple Developer Team ID or a non-noreply email address is
# about to land in git.
#
#   tools/check-secrets.sh               check what's staged, plus your git identity
#                                        (the pre-commit hook runs this)
#   tools/check-secrets.sh --tree        check every tracked file at HEAD
#   tools/check-secrets.sh --range A..B  check the commits in A..B: author,
#                                        committer, message and added lines
#
# Rules
#   - DEVELOPMENT_TEAM / DevelopmentTeam may only be empty, a $(VARIABLE), or
#     the YOUR_TEAM_ID placeholder. The real value belongs in the git-ignored
#     Config/Signing.local.xcconfig.
#   - Config/Signing.local.xcconfig itself must never be committed.
#   - Email addresses must be noreply addresses (or example.com/org).
#   - If Config/Signing.local.xcconfig exists, its team value must not appear
#     anywhere, in any form.
#
# Install the hook once per clone:  git config core.hooksPath .githooks
set -euo pipefail

cd "$(git rev-parse --show-toplevel)"

LOCAL_CONFIG="Config/Signing.local.xcconfig"
EMAIL_RE='[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)*\.[A-Za-z]{2,}'
# Retina asset names like icon@2x.png (which Xcode writes into
# Assets.xcassets/*/Contents.json) look like emails; skip matches whose
# "domain" is a scale suffix. Digit-led domains like 163.com still match.
SCALE_SUFFIX_RE='@[0-9]+(\.[0-9]+)?x\.'
ALLOWED_EMAIL_RE='(noreply|no-reply)|@(users\.)?noreply\.github\.com$|@example\.(com|org)$'
TEAM_RE='(DEVELOPMENT_TEAM|DevelopmentTeam)[[:space:]]*=[[:space:]]*[^;[:space:]]*'
ALLOWED_TEAM_VALUE_RE='^("")?$|^"?\$\([A-Za-z0-9_]+\)"?$|^"?YOUR_TEAM_ID"?$'

failures=0
fail() {
  echo "check-secrets: $*" >&2
  failures=$((failures + 1))
}

local_team=""
if [ -f "$LOCAL_CONFIG" ]; then
  local_team=$(sed -n 's/^[[:space:]]*DEVELOPMENT_TEAM[[:space:]]*=[[:space:]]*"\{0,1\}\([A-Za-z0-9]*\).*/\1/p' "$LOCAL_CONFIG" | tail -n 1)
  [ "$local_team" = "YOUR_TEAM_ID" ] && local_team=""
fi

# check_text LABEL < text
# Feed it with a redirect or process substitution, never a pipe: a pipe runs
# it in a subshell and its failures would be lost.
check_text() {
  local label=$1 text match value
  text=$(cat)

  while IFS= read -r match; do
    [ -n "$match" ] || continue
    value=${match#*=}
    value=$(printf '%s' "$value" | tr -d '[:space:]')
    if ! [[ $value =~ $ALLOWED_TEAM_VALUE_RE ]]; then
      fail "$label: real team ID in '${match%%=*}=…'. Keep it in $LOCAL_CONFIG and leave it empty in the project."
    fi
  done < <(printf '%s\n' "$text" | grep -Eo "$TEAM_RE" || true)

  while IFS= read -r match; do
    [ -n "$match" ] || continue
    printf '%s' "$match" | grep -Eq "$SCALE_SUFFIX_RE" && continue
    if ! printf '%s' "$match" | grep -Eiq "$ALLOWED_EMAIL_RE"; then
      fail "$label: email address '$match' is not a noreply address."
    fi
  done < <(printf '%s\n' "$text" | grep -Eo "$EMAIL_RE" || true)

  if [ -n "$local_team" ] && printf '%s\n' "$text" | grep -Fq "$local_team"; then
    fail "$label: contains your team ID from $LOCAL_CONFIG."
  fi
}

check_email() {
  local label=$1 email=$2
  if ! printf '%s' "$email" | grep -Eiq "$ALLOWED_EMAIL_RE"; then
    fail "$label email '$email' is not a noreply address. Run: git config user.email <id>+<user>@users.noreply.github.com"
  fi
}

check_path() {
  case "$1" in
    "$LOCAL_CONFIG") fail "$1 holds your team ID and must not be committed." ;;
  esac
}

mode=${1:---staged}
case "$mode" in
  --staged)
    check_email "git author" "$(git var GIT_AUTHOR_IDENT | sed -n 's/.*<\(.*\)>.*/\1/p')"
    check_email "git committer" "$(git var GIT_COMMITTER_IDENT | sed -n 's/.*<\(.*\)>.*/\1/p')"
    while IFS= read -r -d '' path; do
      check_path "$path"
      LC_ALL=C grep -Iq . < <(git show ":$path") 2>/dev/null || continue  # skip binary/empty
      check_text "$path (staged)" < <(git show ":$path")
    done < <(git diff --cached --name-only --diff-filter=ACMR -z)
    ;;
  --tree)
    while IFS= read -r -d '' path; do
      check_path "$path"
      [ -f "$path" ] && LC_ALL=C grep -Iq . "$path" 2>/dev/null || continue
      check_text "$path" < "$path"
    done < <(git ls-files -z)
    ;;
  --range)
    range=${2:?usage: $0 --range A..B}
    for commit in $(git rev-list "$range"); do
      short=$(git rev-parse --short "$commit")
      check_email "$short author" "$(git show -s --format=%ae "$commit")"
      check_email "$short committer" "$(git show -s --format=%ce "$commit")"
      check_text "$short message" < <(git show -s --format=%B "$commit")
      while IFS= read -r path; do
        check_path "$path"
      done < <(git diff-tree --no-commit-id --name-only -r --root "$commit")
      check_text "$short diff" < <(git show --format= --no-color --unified=0 "$commit" \
        | grep -E '^\+' | grep -Ev '^\+\+\+ ' || true)
    done
    ;;
  *)
    echo "usage: $0 [--staged | --tree | --range A..B]" >&2
    exit 2
    ;;
esac

if [ "$failures" -gt 0 ]; then
  echo "check-secrets: $failures problem(s) found." >&2
  exit 1
fi
