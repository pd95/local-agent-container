#!/bin/bash
set -euo pipefail

project="$1"
output="$2"
checkout="$(cd "$project/.." && pwd -P)"
git_args=(-C "$project")

# A linked worktree can be shared between the Mac and a development container.
# Find its Git directory in the enclosing checkout if the absolute link is stale.
if ! git "${git_args[@]}" rev-parse --verify HEAD >/dev/null 2>&1 && [[ -f "$checkout/.git" ]]; then
  IFS= read -r link < "$checkout/.git" || link=
  if [[ "$link" == "gitdir: "*/worktrees/* ]]; then
    worktree="${link##*/}"
    ancestor="$(dirname "$checkout")"
    while [[ "$ancestor" != / ]]; do
      git_dir="$ancestor/.git/worktrees/$worktree"
      if [[ -f "$git_dir/commondir" && -f "$git_dir/HEAD" ]]; then
        git_args+=(--git-dir="$git_dir" --work-tree="$checkout")
        break
      fi
      ancestor="$(dirname "$ancestor")"
    done
  fi
fi

revision="$(git "${git_args[@]}" rev-parse --short=12 HEAD 2>/dev/null)" || revision=
if [[ -n "$revision" ]]; then
  changes="$(GIT_OPTIONAL_LOCKS=0 git "${git_args[@]}" status --porcelain --untracked-files=normal -- \
    Guest GuestSupport AgentVM.xcodeproj/project.pbxproj stamp-guest-revision.sh 2>/dev/null)" || changes=unknown
  if [[ -n "$changes" ]]; then revision="$revision+"; fi
fi

mkdir -p "$(dirname "$output")"
if [[ ! -f "$output" ]] || [[ "$(cat "$output")" != "$revision" ]]; then
  printf '%s\n' "$revision" > "$output"
fi

# Hash the actual Guest inputs, including local edits, independently of Git and signing.
fingerprint_output="$(dirname "$output")/GuestBuildFingerprint.txt"
hash_files() {
  if [[ -x /usr/bin/shasum ]]; then
    /usr/bin/shasum -a 256 "$@"
  else
    sha256sum "$@"
  fi
}

fingerprint="$(
  cd "$project"
  export LC_ALL=C
  find Guest GuestSupport -type f -name '*.swift' -print | sort |
    while IFS= read -r source; do hash_files "$source"; done |
    hash_files | cut -d ' ' -f 1
)"
if [[ ! -f "$fingerprint_output" ]] || [[ "$(cat "$fingerprint_output")" != "$fingerprint" ]]; then
  printf '%s\n' "$fingerprint" > "$fingerprint_output"
fi
