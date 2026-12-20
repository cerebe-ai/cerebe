#!/bin/sh
# Signed default-flow smoke test (no CEREBE_INSTALL_DIR, CI, or CEREBE_SKIP_REPO).
# Pinned to v9.32.0, the first stable signed release carrying
# dark-factory#14707 (unadopted-repo doctor advisory fix) and #14711.
# Verifies real cosign + slsa-verifier checks, $HOME-only `cerebe setup --scope home`,
# `cerebe doctor` inside an unadopted repo and outside any repo, and zero repo mutation.
#
#   sh tests/install/signed-default-flow.sh
set -eu

HERE=$(cd "$(dirname "$0")" && pwd)
INSTALLER=${INSTALLER:-"$HERE/../../install.sh"}
V=9.32.0
W=$(mktemp -d)
trap 'rm -rf "$W"' EXIT

if [ -d /usr/local/bin ] && [ -w /usr/local/bin ]; then
  echo "refusing to run default-flow smoke test while /usr/local/bin is writable" >&2
  exit 1
fi

if command -v sha256sum >/dev/null 2>&1; then sha256() { sha256sum "$@"; }
else sha256() { shasum -a 256 "$@"; }; fi

n=0; failed=0
say() { n=$((n+1)); if [ "$1" = yes ]; then printf 'ok %d - %s\n' "$n" "$2"; else printf 'not ok %d - %s\n' "$n" "$2"; failed=$((failed+1)); fi; }

HOME_DIR="$W/home"
XDG_CONFIG="$HOME_DIR/.config"
XDG_DATA="$HOME_DIR/.local/share"
XDG_CACHE="$HOME_DIR/.cache"
TMP_DIR="$W/tmp"
REPO="$W/repo"
OUTSIDE="$W/outside"
mkdir -p "$HOME_DIR" "$XDG_CONFIG" "$XDG_DATA" "$XDG_CACHE" "$TMP_DIR" "$REPO" "$OUTSIDE"

# Release object fetched authenticated when gh is available; install.sh itself
# runs under env -i with no token and still performs every signature/provenance check.
if [ -n "${TEST_RELEASE_JSON:-}" ]; then
  cp "$TEST_RELEASE_JSON" "$W/release.json"
elif command -v gh >/dev/null 2>&1; then
  gh api "repos/cerebe-ai/cerebe/releases/tags/v${V}" > "$W/release.json"
else
  curl -fsSL -H 'Accept: application/vnd.github+json' -H 'X-GitHub-Api-Version: 2022-11-28' \
    "https://api.github.com/repos/cerebe-ai/cerebe/releases/tags/v${V}" -o "$W/release.json"
fi

# Create a fresh unadopted repository with an existing AGENTS.md and active hooks.
git -C "$REPO" init -q
printf '# Fixture\n' > "$REPO/README.md"
printf '# Existing agent instructions\nKeep this file untouched.\n' > "$REPO/AGENTS.md"
git -C "$REPO" add README.md AGENTS.md
git -C "$REPO" -c user.name='Fixture' -c user.email='fixture@example.invalid' commit -q -m 'initial'
mkdir -p "$REPO/.git/hooks"
printf '#!/bin/sh\n# existing user pre-commit hook sentinel\nexit 0\n' > "$REPO/.git/hooks/pre-commit"
printf '#!/bin/sh\n# existing user pre-push hook sentinel\nexit 0\n' > "$REPO/.git/hooks/pre-push"
chmod 0755 "$REPO/.git/hooks/pre-commit" "$REPO/.git/hooks/pre-push"

snapshot_repo() { # snapshot_repo PREFIX
  prefix=$1
  git -C "$REPO" rev-parse HEAD > "$W/${prefix}.head"
  git -C "$REPO" status --porcelain=v1 -uall > "$W/${prefix}.status"
  git -C "$REPO" diff > "$W/${prefix}.diff"
  git -C "$REPO" diff --cached > "$W/${prefix}.cached"
  git -C "$REPO" ls-files --stage > "$W/${prefix}.index"
  (cd "$REPO" && sha256 README.md AGENTS.md) > "$W/${prefix}.sha256"
  find "$REPO" -path "$REPO/.git" -prune -o -print | LC_ALL=C sort > "$W/${prefix}.tree"
  if [ -d "$REPO/.git/hooks" ]; then
    (
      cd "$REPO/.git/hooks"
      find . -mindepth 1 | LC_ALL=C sort | while IFS= read -r entry; do
        if [ -L "$entry" ]; then
          printf 'symlink\t%s\t%s\n' "$entry" "$(readlink "$entry")"
        elif [ -f "$entry" ]; then
          mode=nonexec
          [ -x "$entry" ] && mode='exec'
          hash=$(sha256 "$entry" | awk '{print $1}')
          printf 'file\t%s\t%s\t%s\n' "$mode" "$entry" "$hash"
        elif [ -d "$entry" ]; then
          printf 'dir\t%s\n' "$entry"
        else
          printf 'other\t%s\n' "$entry"
        fi
      done
    ) > "$W/${prefix}.hooks"
  else
    : > "$W/${prefix}.hooks"
  fi
  if [ -f "$REPO/.git/config" ]; then
    (cd "$REPO" && sha256 .git/config) > "$W/${prefix}.gitconfig"
  else
    : > "$W/${prefix}.gitconfig"
  fi
}

check_repo_unchanged() { # check_repo_unchanged LABEL
  label=$1
  snapshot_repo after
  bad=0
  for part in head status diff cached index sha256 tree hooks gitconfig; do
    if ! cmp -s "$W/before.${part}" "$W/after.${part}"; then
      printf '# repo %s changed:\n' "$part"
      diff -u "$W/before.${part}" "$W/after.${part}" | sed 's/^/#   /' || true
      bad=1
    fi
  done
  for extra in .cerebe cerebe.yaml cerebe/config.json; do
    if [ -e "$REPO/$extra" ] || [ -L "$REPO/$extra" ]; then
      printf '# unexpected repo entry: %s\n' "$extra"
      bad=1
    fi
  done
  if [ "$bad" -eq 0 ] && [ ! -s "$W/after.status" ]; then
    say yes "$label"
  else
    say no "$label"
  fi
}

run_isolated() { # run_isolated CWD CMD...
  cwd=$1; shift
  (
    cd "$cwd"
    env -i \
      PATH="$PATH" \
      HOME="$HOME_DIR" \
      XDG_CONFIG_HOME="$XDG_CONFIG" \
      XDG_DATA_HOME="$XDG_DATA" \
      XDG_CACHE_HOME="$XDG_CACHE" \
      TMPDIR="$TMP_DIR" \
      CEREBE_VERSION="$V" \
      CEREBE_RELEASE_JSON="$W/release.json" \
      "$@"
  )
}

snapshot_repo before
if grep -qF './pre-commit' "$W/before.hooks" && grep -qF './pre-push' "$W/before.hooks"; then
  say yes "fixture seeds active pre-commit and pre-push hooks with content hashes"
else
  say no "fixture seeds active pre-commit and pre-push hooks with content hashes"
  sed 's/^/#   /' "$W/before.hooks"
fi

# Run the real installer from inside the unadopted repo with no binaries-only overrides.
if run_isolated "$REPO" sh "$INSTALLER" > "$W/install.out" 2>&1; then
  say yes "default install.sh exits 0 on signed v${V}"
else
  say no "default install.sh exits 0 on signed v${V}"
  sed 's/^/#   /' "$W/install.out"
fi

if grep -qF 'cerebe setup --scope home' "$W/install.out" \
   && grep -qF 'cerebe setup:' "$W/install.out" \
   && grep -qF 'All checks passed.' "$W/install.out" \
   && ! grep -qF 'Skipping home setup' "$W/install.out"; then
  say yes "install.sh ran released cerebe setup --scope home and repo doctor (not binaries-only)"
else
  say no "install.sh ran released cerebe setup --scope home and repo doctor (not binaries-only)"
  sed 's/^/#   /' "$W/install.out"
fi

BIN="$HOME_DIR/.local/bin/cerebe"
if [ -x "$BIN" ] && [ -x "$HOME_DIR/.local/bin/cyclone" ] \
   && "$BIN" --version 2>&1 | grep -qF "$V"; then
  say yes "cerebe and cyclone v${V} installed into isolated HOME/.local/bin"
else
  say no "cerebe and cyclone v${V} installed into isolated HOME/.local/bin"
  sed 's/^/#   /' "$W/install.out"
fi

check_repo_unchanged "default install.sh leaves unadopted repo working tree, index, AGENTS.md, and hooks unchanged"

if [ -x "$BIN" ]; then
  if run_isolated "$REPO" "$BIN" doctor > "$W/doctor-repo.out" 2>&1 \
     && grep -qF 'All checks passed.' "$W/doctor-repo.out" \
     && grep -qF 'setup.harness-wiring' "$W/doctor-repo.out"; then
    say yes "installed cerebe doctor exits 0 and passes inside unadopted repo"
  else
    say no "installed cerebe doctor exits 0 and passes inside unadopted repo"
    sed 's/^/#   /' "$W/doctor-repo.out"
  fi
  check_repo_unchanged "standalone cerebe doctor leaves unadopted repo unchanged"

  if run_isolated "$OUTSIDE" "$BIN" doctor > "$W/doctor-outside.out" 2>&1 \
     && grep -qF 'All checks passed.' "$W/doctor-outside.out"; then
    say yes "installed cerebe doctor exits 0 and passes outside any git repo"
  else
    say no "installed cerebe doctor exits 0 and passes outside any git repo"
    sed 's/^/#   /' "$W/doctor-outside.out"
  fi
fi

echo "1..$n"
if [ "$failed" -eq 0 ]; then echo "# all $n passed"; else echo "# $failed of $n FAILED"; fi
[ "$failed" -eq 0 ]
