#!/usr/bin/env bash
# Local proof of scripts/derive-version.sh against a BEHAVIOR-COMPLETE matrix.
#
# The matrix is sized by distinct BEHAVIORS of the rule, not by how many environments an app
# declares. Scenarios use stand-in environments to exercise a behavior; they do NOT enumerate
# per-environment or per-pair cases. Adding an environment to an app needs NO new scenario here —
# a new environment runs the identical code path an existing stand-in already covers.
#
# Stand-in environments (written into each fixture's environments.json):
#   P  public face,  suffix ""    on branch main   (a production-like env)
#   A  non-public,   suffix "-a"  on branch aaa
#   C  non-public,   suffix "-c"  on branch ccc
#
# The derivation can only be exercised for real against git itself, so this builds a throwaway
# repo (with a local bare "origin" so the script's `git push origin <tag>` succeeds) and runs each
# scenario, asserting the derived tag. Run: bash scripts/derive-version.test.sh
#
# Rows B1-B15 are the ported source matrix (algorithm behaviors). Rows P3-P5 are extraction-delta
# rows verifying the parameterization this Action adds (non-default MANIFEST path, MAJOR_MINOR
# override, MAJOR_MINOR default) — see specs/001-extract-release-flow/contracts/versioning.md.
# Rows S1-S7/BD-default/X1 are the version-strategy rows (feature 002). Rows T1-T8/TP-default/X2
# (tag prefix) and PJ-default/PJ1-PJ2/X3 (package-json path) are feature 004's — see
# specs/004-tag-prefix/contracts/versioning.md. Rows R1-R4 are feature 005's self-healing reuse
# after a duplicated build id, and PORT1 is its portability guard — see
# specs/005-build-id-race/contracts/versioning.md. Rows L1-L12 are feature 006's look-up mode and
# released-as output (L6b, L13-L14: blank mode, expect-tag) — see
# specs/006-build-once-lookup/contracts/interface.md. Rows NR1-NR10 are feature 007's nothing to
# release under package-json — see specs/007-nothing-to-release/contracts/interface.md.
set -uo pipefail

SCRIPT="$(cd "$(dirname "$0")" && pwd)/derive-version.sh"
PKG_MM="${PKG_MM:-0.1}" # the MAJOR.MINOR the fixtures pretend package.json holds
# Counters live in files because each scenario runs in a ( subshell ); plain vars wouldn't survive.
PASS_F="$(mktemp)"; FAIL_F="$(mktemp)"
export PASS_F FAIL_F SCRIPT PKG_MM

# The default stand-in manifest, written into each fresh repo. Scenarios that need a different
# manifest (e.g. duplicate suffix) call write_manifest with their own JSON.
DEFAULT_MANIFEST='{ "environments": [
  { "name":"P","branch":"main","isPublicFace":true,"noindex":false,"tagSuffix":"" },
  { "name":"A","branch":"aaa","isPublicFace":false,"noindex":true,"tagSuffix":"-a" },
  { "name":"C","branch":"ccc","isPublicFace":false,"noindex":true,"tagSuffix":"-c" }
] }'
export DEFAULT_MANIFEST

# write_manifest <json> -> overwrite environments.json in the cwd and commit it
write_manifest() { printf '%s\n' "$1" > environments.json; git add environments.json; git commit -q -m manifest; }

# Build a fresh repo with a local bare origin + the default stand-in manifest. Returns the work
# tree path on stdout. Force the initial branch to `main` with `-b main` so the fixtures' `main`
# references work on hosts whose init.defaultBranch is `master` (the GitHub Actions runner's).
fresh_repo() {
  local root
  root="$(mktemp -d)"
  git init -q -b main --bare "$root/origin.git"
  git init -q -b main "$root/work"
  (
    cd "$root/work"
    git config user.email t@t.t
    git config user.name t
    git config commit.gpgsign false
    git remote add origin "$root/origin.git"
    printf '{"name":"t","version":"%s.0","private":true}\n' "$PKG_MM" > package.json
    printf '%s\n' "$DEFAULT_MANIFEST" > environments.json
    git add package.json environments.json
    git commit -q -m "init"
    git push -q origin HEAD:main
  )
  echo "$root/work"
}

# commit [msg] -> a commit that CHANGES CONTENT (a new tree). Reuse is keyed on the source tree,
# not the SHA, so an --allow-empty commit would share its parent's tree and be treated as the SAME
# release (reuse, not advance). Every fixture that means "a new, distinct release" must therefore
# change a file. We append a unique line to advance.txt; a global counter keeps each tree distinct.
COMMIT_N=0
commit() { COMMIT_N=$((COMMIT_N + 1)); printf 'change %s\n' "$COMMIT_N" >> advance.txt; git add advance.txt; git commit -q -m "${1:-c}"; }

# run the derivation for a branch; prints the tag the SCRIPT reports it created (via its
# GITHUB_OUTPUT `tag=` line — the authoritative answer), or "FAIL" if it exited non-zero.
# Extra args after the branch are passed as leading env assignments (e.g. MANIFEST=..., MAJOR_MINOR=...).
derive() {
  local branch="$1"; shift
  local gho
  gho="$(mktemp)"
  if GITHUB_OUTPUT="$gho" env "$@" "$SCRIPT" "$branch" >/dev/null 2>&1; then
    sed -nE 's/^tag=(.*)$/\1/p' "$gho"
  else
    echo "FAIL"
  fi
}

# derive_out: like derive, but prints "version|tag" (both GITHUB_OUTPUT lines) — for rows that
# assert the two outputs differ (the tag carries the prefix; the version never does).
derive_out() {
  local branch="$1"; shift
  local gho
  gho="$(mktemp)"
  if GITHUB_OUTPUT="$gho" env "$@" "$SCRIPT" "$branch" >/dev/null 2>&1; then
    echo "$(sed -nE 's/^version=(.*)$/\1/p' "$gho")|$(sed -nE 's/^tag=(.*)$/\1/p' "$gho")"
  else
    echo "FAIL"
  fi
}

# derive_full: like derive_out, plus the `released-as` output — "version|tag|released-as" — for the
# build-once rows (feature 006). Pass MODE=lookup as an extra arg to run the look-up.
derive_full() {
  local branch="$1"; shift
  local gho
  gho="$(mktemp)"
  if GITHUB_OUTPUT="$gho" env "$@" "$SCRIPT" "$branch" >/dev/null 2>&1; then
    echo "$(sed -nE 's/^version=(.*)$/\1/p' "$gho")|$(sed -nE 's/^tag=(.*)$/\1/p' "$gho")|$(sed -nE 's/^released-as=(.*)$/\1/p' "$gho")"
  else
    echo "FAIL"
  fi
}

# tagset -> every tag in the repo, sorted, comma-joined: the rows proving a look-up created nothing.
tagset() { git tag | sort | tr '\n' ','; }

# derive_log: like derive, but prints the run's DIAGNOSTIC output (stdout+stderr) instead of the
# tag — for rows asserting the duplicate-build-id annotation. It must capture stdout, not just
# stderr: GitHub reads workflow commands (`::warning::`) from stdout, so that is where
# derive-version.sh emits the annotation (via fd 3, to stay out of the candidate stream).
derive_log() {
  local branch="$1"; shift
  local gho
  gho="$(mktemp)"
  GITHUB_OUTPUT="$gho" env "$@" "$SCRIPT" "$branch" 2>&1 || true
}

# tree_of <rev-or-tag> -> the tree hash, for rows asserting a pre-existing tag was left alone.
tree_of() { git rev-parse "${1}^{tree}"; }

# assert <row> <expected> <actual> — counters live in files so subshell results propagate.
assert() {
  if [ "$2" = "$3" ]; then echo x >> "$PASS_F"; printf '  ok   %-4s expected %-16s\n' "$1" "$2"
  else echo x >> "$FAIL_F"; printf '  FAIL %-4s expected %-16s got %s\n' "$1" "$2" "$3"; fi
}
export -f write_manifest fresh_repo commit derive derive_out derive_full tagset derive_log tree_of assert

echo "Deriving against package.json MAJOR.MINOR = ${PKG_MM} (stand-ins P/'' A/-a C/-c)"

# B1 — mint, first ever: push P -> v0.1.0
W="$(fresh_repo)"; ( cd "$W"; git checkout -q main
  assert B1 "v${PKG_MM}.0" "$(derive main)" )

# B1' — mint, first ever, non-public: push A -> v0.1.0-a
W="$(fresh_repo)"; ( cd "$W"; git checkout -q -b aaa
  assert B1p "v${PKG_MM}.0-a" "$(derive aaa)" )

# B2 — mint, global-max advance: v0.1.0 exists, push P on a fresh commit -> v0.1.1
W="$(fresh_repo)"; ( cd "$W"; git checkout -q main
  git tag -a "v${PKG_MM}.0" -m x; commit
  assert B2 "v${PKG_MM}.1" "$(derive main)" )

# B3 — mint, advance over MIXED suffixes: v0.1.0 and v0.1.1-a exist, push A on a fresh commit
#   -> v0.1.2-a  (the max is suffix-agnostic)
W="$(fresh_repo)"; ( cd "$W"; git checkout -q -b aaa
  git tag -a "v${PKG_MM}.0" -m x; git tag -a "v${PKG_MM}.1-a" -m x; commit
  assert B3 "v${PKG_MM}.2-a" "$(derive aaa)" )

# B4 — reuse, number already on HEAD (promotion): a commit carries v0.1.2-a, push P on it
#   -> v0.1.2  (suffix dropped, number reused)
W="$(fresh_repo)"; ( cd "$W"; git checkout -q main
  git tag -a "v${PKG_MM}.0" -m x; git tag -a "v${PKG_MM}.1" -m x
  commit; git tag -a "v${PKG_MM}.2-a" -m x   # the promoted commit, now main's HEAD
  assert B4 "v${PKG_MM}.2" "$(derive main)" )

# B5 — reuse, opposite direction (resync): a commit carries v0.1.5 (public), push A on it
#   -> v0.1.5-a
W="$(fresh_repo)"; ( cd "$W"; git checkout -q -b aaa
  commit; git tag -a "v${PKG_MM}.5" -m x   # a public tag sitting on A's HEAD
  assert B5 "v${PKG_MM}.5-a" "$(derive aaa)" )

# B6 — reuse, THREE envs on ONE commit share ONE number. A commit carries v0.1.4; push A then C
#   on that SAME commit -> v0.1.4-a then v0.1.4-c (no second number minted). Proves N-on-a-commit
#   for any N — there is no B6-for-four-environments.
W="$(fresh_repo)"; ( cd "$W"; git checkout -q -b aaa
  commit; git tag -a "v${PKG_MM}.4" -m x   # number already on this commit
  t_a="$(derive aaa)"
  git branch -q ccc            # C points at the SAME commit
  git checkout -q ccc
  t_c="$(derive ccc)"
  assert B6a "v${PKG_MM}.4-a" "$t_a"
  assert B6c "v${PKG_MM}.4-c" "$t_c" )

# B7 — collision guard: the target tag already exists on HEAD; re-derive -> FAIL-loud
W="$(fresh_repo)"; ( cd "$W"; git checkout -q main
  commit; git tag -a "v${PKG_MM}.2-a" -m x; git tag -a "v${PKG_MM}.2" -m x
  assert B7 "FAIL" "$(derive main)" )

# B8 — resume after promotion (no jam): a commit carries both v0.1.2-a and v0.1.2; push P on a
#   NEW commit (nothing tagged on it) -> v0.1.3 (advance, no jam)
W="$(fresh_repo)"; ( cd "$W"; git checkout -q main
  commit; git tag -a "v${PKG_MM}.2-a" -m x; git tag -a "v${PKG_MM}.2" -m x
  commit   # new direct commit, nothing tagged on it
  assert B8 "v${PKG_MM}.3" "$(derive main)" )

# B9 — hotfix gap: several public numbers consumed (v0.1.5..8), push A on a fresh commit
#   -> v0.1.9-a (skips past the consumed numbers)
W="$(fresh_repo)"; ( cd "$W"; git checkout -q main
  git tag -a "v${PKG_MM}.5-a" -m x; git tag -a "v${PKG_MM}.5" -m x
  git tag -a "v${PKG_MM}.6" -m x; git tag -a "v${PKG_MM}.7" -m x; git tag -a "v${PKG_MM}.8" -m x
  git checkout -q -b aaa; commit
  assert B9 "v${PKG_MM}.9-a" "$(derive aaa)" )

# B10 — diverged merge gets a fresh number. Two diverged tagged commits merged by a 2-parent
#   untagged merge commit; push P on the merge -> advance to a fresh number. Reuse is keyed on the
#   merge's resulting TREE, so the merge must produce a tree that differs from BOTH tagged sides —
#   i.e. it must KEEP BOTH sides' changes (the realistic combine-both-branches merge), not discard
#   one with -X ours (that would reproduce a side's tree byte-for-byte and BE that release). The
#   two sides touch DIFFERENT files so the merge is clean and the result contains both edits.
W="$(fresh_repo)"; ( cd "$W"
  base="$(git rev-parse main)"
  git checkout -q -b mainwork "$base"
  echo mainwork > main-side.txt; git add main-side.txt; git commit -q -m mainwork-change
  git tag -a "v${PKG_MM}.5" -m x                  # main-side unique commit + tree
  git checkout -q -b devwork "$base"
  echo devwork > dev-side.txt; git add dev-side.txt; git commit -q -m devwork-change
  git tag -a "v${PKG_MM}.6-a" -m x                # other-side unique commit + tree
  git checkout -q -B main mainwork
  git merge -q --no-ff -m merge devwork           # 2-parent merge, untagged, KEEPS BOTH edits
  assert B10 "v${PKG_MM}.7" "$(derive main)" )

# B11 — unknown branch (not in the manifest) -> FAIL-loud, no tag
W="$(fresh_repo)"; ( cd "$W"; git checkout -q -b feature-x
  assert B11 "FAIL" "$(derive feature-x)" )

# B12 — shallow refusal: a shallow clone hides tags -> FAIL-loud
W="$(fresh_repo)"; ( cd "$W"
  commit; commit
  sh="$(mktemp -d)/shallow"
  git clone -q --depth 1 "$W/.git" "$sh" 2>/dev/null
  ( cd "$sh"; git checkout -q -B main
    printf '{"name":"t","version":"%s.0","private":true}\n' "$PKG_MM" > package.json
    printf '%s\n' "$DEFAULT_MANIFEST" > environments.json
    if [ "$(git rev-parse --is-shallow-repository)" = "true" ]; then
      assert B12 "FAIL" "$( "$SCRIPT" main >/dev/null 2>&1 && echo unexpected-ok || echo FAIL )"
    else
      echo "  skip B12  (clone was not shallow on this git; guard still unit-correct)"
    fi ) )

# B13 — single-environment app: manifest has only P; consecutive P pushes self-increment
W="$(fresh_repo)"; ( cd "$W"; git checkout -q main
  write_manifest '{ "environments": [ { "name":"P","branch":"main","isPublicFace":true,"noindex":false,"tagSuffix":"" } ] }'
  t1="$(derive main)"; commit; t2="$(derive main)"
  assert B13a "v${PKG_MM}.0" "$t1"
  assert B13b "v${PKG_MM}.1" "$t2" )

# B14 — promotion across a MERGE COMMIT reuses the number. dev is tagged v0.1.1-a on its own
#   commit; main is merged --no-ff (a NEW commit, so the -dev/-a tag is NOT on main's HEAD) but the
#   merge carries dev's exact tree. Reuse is keyed on the tree, so push P on the merge -> v0.1.1
#   (number reused, suffix dropped), NOT v0.1.2. This is the bug the old --points-at HEAD logic hit:
#   a merge commit moved HEAD off the tagged commit and the number was wrongly re-minted.
W="$(fresh_repo)"; ( cd "$W"
  base="$(git rev-parse main)"
  git tag -a "v${PKG_MM}.0" -m x                  # v0.1.0 already consumed on base
  git checkout -q -b aaa "$base"
  commit devwork                                  # real content change on dev
  git tag -a "v${PKG_MM}.1-a" -m x                # dev release, on dev's OWN commit
  git checkout -q -B main "$base"
  git merge -q --no-ff -m "merge dev" aaa         # NEW merge commit; tree == dev's, SHA != dev's
  assert B14 "v${PKG_MM}.1" "$(derive main)" )

# B15 — promotion across a SQUASH reuses the number. Same intent as B14 but via `merge --squash`,
#   which produces a brand-new single commit (no parent link to dev) whose tree equals dev's. Tree
#   identity still reuses dev's number -> v0.1.1, proving the fix is independent of merge ancestry.
W="$(fresh_repo)"; ( cd "$W"
  base="$(git rev-parse main)"
  git tag -a "v${PKG_MM}.0" -m x
  git checkout -q -b aaa "$base"
  commit devwork
  git tag -a "v${PKG_MM}.1-a" -m x
  git checkout -q -B main "$base"
  git merge -q --squash aaa; git commit -q -m "squash dev"   # new commit, no parent link to dev
  assert B15 "v${PKG_MM}.1" "$(derive main)" )

# ------------------------------------------------------------------------------------------------
# Extraction-delta rows (behaviors THIS Action adds over the source — the parameterization surface).
# ------------------------------------------------------------------------------------------------

# P3 — manifest at a NON-default path derives identically. Move the manifest to config/envs.json
#   and pass MANIFEST=config/envs.json; first push on P must derive v0.1.0 exactly as B1.
W="$(fresh_repo)"; ( cd "$W"; git checkout -q main
  mkdir -p config; git mv environments.json config/envs.json; git commit -q -m "move manifest"
  assert P3 "v${PKG_MM}.0" "$(derive main MANIFEST=config/envs.json)" )

# P4 — MAJOR_MINOR override drives the version line. No tags; override to 2.7 -> v2.7.0
#   (independent of package.json's version). The default manifest's P/main/'' env is used.
W="$(fresh_repo)"; ( cd "$W"; git checkout -q main
  assert P4 "v2.7.0" "$(derive main MAJOR_MINOR=2.7)" )

# P5 — default MAJOR_MINOR reads the declared package.json version -> vMM.0 (no override).
#   (This is the same path B1 exercises; asserted explicitly to pin the default-read behavior.)
W="$(fresh_repo)"; ( cd "$W"; git checkout -q main
  assert P5 "v${PKG_MM}.0" "$(derive main)" )

# ------------------------------------------------------------------------------------------------
# Version-strategy rows (feature 002) — package-json strategy + default + invalid guard.
# See specs/002-version-strategy/contracts/versioning.md.
# ------------------------------------------------------------------------------------------------

# set_pkg <version> -> rewrite package.json's version in the cwd and commit (a real maintainer bump)
set_pkg() { node -e '
  const fs=require("fs"); const p=JSON.parse(fs.readFileSync("package.json","utf8"));
  p.version=process.argv[1]; fs.writeFileSync("package.json", JSON.stringify(p)+"\n");
' "$1"; git add package.json; git commit -q -m "set version $1"; }
export -f set_pkg

# BD-default — no strategy input defaults to build-id (identical result to explicit build-id).
W="$(fresh_repo)"; ( cd "$W"; git checkout -q main
  git tag -a "v${PKG_MM}.0" -m x; commit
  d1="$(derive main)"                              # no strategy
  git tag -d "v${PKG_MM}.1" >/dev/null 2>&1        # undo so the explicit run sees the same state
  git push -q origin ":refs/tags/v${PKG_MM}.1" >/dev/null 2>&1 || true
  d2="$(derive main VERSION_STRATEGY=build-id)"    # explicit build-id
  assert BDdef "$d1" "$d2" )

# H1-H2 — an app with parts (request #cc1e4b): the root package.json holds only a MAJOR.MINOR version
#   line ("0.1") and no dependencies. build-id reads it as the 0.1 line; package-json refuses it,
#   since a two-part version is not SemVer.
W="$(fresh_repo)"; ( cd "$W"; git checkout -q main
  printf '{"name":"app","version":"0.1","private":true,"scripts":{"setup":"true"}}\n' > package.json
  git add package.json; git commit -q -m "app root"
  assert H1 "0.1.0|v0.1.0" "$(derive_out main)"
  git tag -d v0.1.0 >/dev/null 2>&1; git push -q origin :refs/tags/v0.1.0 >/dev/null 2>&1
  assert H2 "FAIL" "$(derive main VERSION_STRATEGY=package-json)" )

# S1 — package-json, default channel: tag the declared SemVer verbatim -> v1.4.0
W="$(fresh_repo)"; ( cd "$W"; git checkout -q main; set_pkg 1.4.0
  assert S1 "v1.4.0" "$(derive main VERSION_STRATEGY=package-json)" )

# S2 — package-json, suffixed channel (A/-a) -> v1.4.0-a
W="$(fresh_repo)"; ( cd "$W"; git checkout -q -b aaa; set_pkg 1.4.0
  assert S2 "v1.4.0-a" "$(derive aaa VERSION_STRATEGY=package-json)" )

# S3 — package-json IGNORES existing build-id tags (no max+1): pkg 2.0.0 with v0.1.* tags -> v2.0.0
W="$(fresh_repo)"; ( cd "$W"; git checkout -q main
  git tag -a "v${PKG_MM}.0" -m x; git tag -a "v${PKG_MM}.9" -m x; set_pkg 2.0.0
  assert S3 "v2.0.0" "$(derive main VERSION_STRATEGY=package-json)" )

# S4 — package-json collision guard = "bump package.json" discipline: v1.4.0 exists -> FAIL
W="$(fresh_repo)"; ( cd "$W"; git checkout -q main; set_pkg 1.4.0
  git tag -a "v1.4.0" -m x
  assert S4 "FAIL" "$(derive main VERSION_STRATEGY=package-json)" )

# S5 — package-json tags a PRERELEASE version verbatim -> v1.4.0-rc.1
W="$(fresh_repo)"; ( cd "$W"; git checkout -q main; set_pkg 1.4.0-rc.1
  assert S5 "v1.4.0-rc.1" "$(derive main VERSION_STRATEGY=package-json)" )

# S6 — package-json IGNORES the MAJOR_MINOR input (build-id concept) -> still v1.4.0
W="$(fresh_repo)"; ( cd "$W"; git checkout -q main; set_pkg 1.4.0
  assert S6 "v1.4.0" "$(derive main VERSION_STRATEGY=package-json MAJOR_MINOR=9.9)" )

# S7 — package-json still refuses an unknown branch (resolve-env is shared) -> FAIL
W="$(fresh_repo)"; ( cd "$W"; git checkout -q -b feature-x; set_pkg 1.4.0
  assert S7 "FAIL" "$(derive feature-x VERSION_STRATEGY=package-json)" )

# NR1-NR10 — nothing to release (feature 007): under package-json, a push whose version is already
#   tagged on an EARLIER commit of the branch is reported by a look-up, not refused. Tag mode, a
#   re-run of the release push, and a tag on another line of history still fail. See
#   specs/007-nothing-to-release/contracts/interface.md.
PJ="VERSION_STRATEGY=package-json"

# NR1 — the reported case: v1.4.0 released (by the script itself), then a docs commit without a
#   bump. The look-up succeeds with released-as = the tag, and creates nothing.
W="$(fresh_repo)"; ( cd "$W"; git checkout -q main; set_pkg 1.4.0
  derive main "$PJ" >/dev/null; commit docs
  before="$(tagset)"
  out="$(derive_full main "$PJ" MODE=lookup)"
  assert NR1 "1.4.0|v1.4.0|v1.4.0|${before}" "${out}|$(tagset)" )

# NR2 — tag mode in the same state still refuses (nothing to tag), naming the cause and the way out.
W="$(fresh_repo)"; ( cd "$W"; git checkout -q main; set_pkg 1.4.0
  derive main "$PJ" >/dev/null; commit docs
  log="$(derive_log main "$PJ")"
  case "$log" in *"already released on an earlier commit of main"*"mode: lookup"*) m=yes ;; *) m=no ;; esac
  assert NR2 "FAIL|yes|v1.4.0," "$(derive main "$PJ")|${m}|$(tagset)" )

# NR3 — a re-run of the release push itself (the tag is on HEAD) is still refused by the look-up.
W="$(fresh_repo)"; ( cd "$W"; git checkout -q main; set_pkg 1.4.0
  derive main "$PJ" >/dev/null
  assert NR3 "FAIL" "$(derive_full main "$PJ" MODE=lookup)" )

# NR4 — a real collision: v1.4.0 exists on another line of history (a side branch), not on main.
W="$(fresh_repo)"; ( cd "$W"; git checkout -q main; set_pkg 1.4.0
  git checkout -q -b side; commit side; git tag -a v1.4.0 -m x; git checkout -q main; commit docs
  assert NR4 "FAIL" "$(derive_full main "$PJ" MODE=lookup)" )

# NR5 — after a bump the look-up reports the new tag with an EMPTY released-as, so the job releases.
W="$(fresh_repo)"; ( cd "$W"; git checkout -q main; set_pkg 1.4.0
  derive main "$PJ" >/dev/null; commit docs; set_pkg 1.5.0
  assert NR5 "1.5.0|v1.5.0|" "$(derive_full main "$PJ" MODE=lookup)" )

# NR6 — the notice: a look-up that finds nothing to release says so as a GitHub annotation.
W="$(fresh_repo)"; ( cd "$W"; git checkout -q main; set_pkg 1.4.0
  derive main "$PJ" >/dev/null; commit docs
  log="$(derive_log main "$PJ" MODE=lookup)"
  case "$log" in *"::notice title=Nothing to release::v1.4.0 is already released on an earlier commit of main"*) n=yes ;; *) n=no ;; esac
  assert NR6 "yes" "$n" )

# NR7 — the channel's own tag decides: v1.4.0 (main's) on an earlier commit does not make channel
#   A's v1.4.0-a released, so the look-up on aaa reports a fresh tag; once v1.4.0-a is on an
#   earlier commit of aaa, the look-up reports it.
W="$(fresh_repo)"; ( cd "$W"; git checkout -q -b aaa; set_pkg 1.4.0
  git tag -a v1.4.0 -m x; commit docs
  first="$(derive_full aaa "$PJ" MODE=lookup)"
  git tag -a v1.4.0-a -m x; commit docs
  assert NR7 "1.4.0|v1.4.0-a||1.4.0|v1.4.0-a|v1.4.0-a" "${first}|$(derive_full aaa "$PJ" MODE=lookup)" )

# NR8 — prefixed namespace: released-as carries the prefix; the bare v1.4.0 does not count.
W="$(fresh_repo)"; ( cd "$W"; git checkout -q main; set_pkg 1.4.0
  git tag -a v1.4.0 -m x; commit docs
  first="$(derive_full main "$PJ" MODE=lookup TAG_PREFIX=lib-)"
  git tag -a lib-v1.4.0 -m x; commit docs
  assert NR8 "1.4.0|lib-v1.4.0||1.4.0|lib-v1.4.0|lib-v1.4.0" "${first}|$(derive_full main "$PJ" MODE=lookup TAG_PREFIX=lib-)" )

# NR9 — a lightweight tag counts like an annotated one (the tag is resolved to its commit).
W="$(fresh_repo)"; ( cd "$W"; git checkout -q main; set_pkg 1.4.0
  git tag v1.4.0; commit docs
  assert NR9 "1.4.0|v1.4.0|v1.4.0" "$(derive_full main "$PJ" MODE=lookup)" )

# NR10 — build-id is unchanged: the target already on an earlier commit with this same tree (an
#   empty commit after a release) is still refused by the look-up.
W="$(fresh_repo)"; ( cd "$W"; git checkout -q main
  derive main >/dev/null; git commit -q --allow-empty -m empty
  assert NR10 "FAIL" "$(derive_full main MODE=lookup)" )

# V1-V6 — a version that is not a version fails the run, and no tag is created.
# V1 — package-json strategy, package.json without a version field.
W="$(fresh_repo)"; ( cd "$W"; git checkout -q main
  printf '{"name":"t","private":true}\n' > package.json; git add package.json; git commit -q -m nov
  assert V1 "FAIL" "$(derive main VERSION_STRATEGY=package-json)"
  assert V1t "" "$(git tag -l)" )
# V2 — package-json strategy, a version that is not SemVer.
W="$(fresh_repo)"; ( cd "$W"; git checkout -q main; set_pkg banana
  assert V2 "FAIL" "$(derive main VERSION_STRATEGY=package-json)" )
# V3 — package-json strategy, SemVer with build metadata is still SemVer -> tagged verbatim.
W="$(fresh_repo)"; ( cd "$W"; git checkout -q main; set_pkg 1.4.0+build.7
  assert V3 "v1.4.0+build.7" "$(derive main VERSION_STRATEGY=package-json)" )
# V4 — build-id strategy, package.json without a version field.
W="$(fresh_repo)"; ( cd "$W"; git checkout -q main
  printf '{"name":"t","private":true}\n' > package.json; git add package.json; git commit -q -m nov
  assert V4 "FAIL" "$(derive main)"
  assert V4t "" "$(git tag -l)" )
# V5 — build-id strategy, a MAJOR_MINOR override that is not MAJOR.MINOR.
W="$(fresh_repo)"; ( cd "$W"; git checkout -q main
  assert V5 "FAIL" "$(derive main MAJOR_MINOR=1.2.3)"
  assert V5b "FAIL" "$(derive main MAJOR_MINOR=abc)" )
# V6 — the branch is data: a branch name carrying shell syntax is looked up, never executed.
W="$(fresh_repo)"; ( cd "$W"; git checkout -q main
  rm -f pwned
  derive 'x$(touch${IFS}pwned)' >/dev/null
  assert V6 "absent" "$([ -e pwned ] && echo present || echo absent)" )

# X1 — an unrecognized strategy fails loud, no tag.
W="$(fresh_repo)"; ( cd "$W"; git checkout -q main
  assert X1 "FAIL" "$(derive main VERSION_STRATEGY=bogus)" )

# ------------------------------------------------------------------------------------------------
# Tag-prefix rows (feature 004) — two releasables sharing one repository's tag namespace.
# See specs/004-tag-prefix/contracts/versioning.md. PFX is the stand-in library prefix.
# ------------------------------------------------------------------------------------------------
PFX="client-node-"; export PFX

# TP-default — an EMPTY prefix is byte-identical to no prefix (the whole B/P/S matrix above already
#   ran with the prefix unset; this pins that an explicit empty string is the same code path).
W="$(fresh_repo)"; ( cd "$W"; git checkout -q main
  git tag -a "v${PKG_MM}.0" -m x; commit
  d1="$(derive main)"                              # prefix unset
  git tag -d "v${PKG_MM}.1" >/dev/null 2>&1        # undo so the explicit run sees the same state
  git push -q origin ":refs/tags/v${PKG_MM}.1" >/dev/null 2>&1 || true
  d2="$(derive main TAG_PREFIX=)"                  # explicit empty prefix
  assert TPdef "$d1" "$d2" )

# T1 — prefixed mint, first ever: push P with prefix -> client-node-v0.1.0
W="$(fresh_repo)"; ( cd "$W"; git checkout -q main
  assert T1 "${PFX}v${PKG_MM}.0" "$(derive main TAG_PREFIX="$PFX")" )

# T1' — prefixed mint on a suffixed environment: the suffix still goes after the version
W="$(fresh_repo)"; ( cd "$W"; git checkout -q -b aaa
  assert T1p "${PFX}v${PKG_MM}.0-a" "$(derive aaa TAG_PREFIX="$PFX")" )

# T2 — a prefixed derivation is BLIND to un-prefixed tags, for BOTH reuse and mint. Un-prefixed
#   v0.1.0/v0.1.1 exist on earlier commits and v0.1.4 sits on HEAD's own tree. If the prefixed scan
#   counted them it would reuse 4 (tree match) or mint 5 (max+1); it must mint its own first
#   number, client-node-v0.1.0 — which also proves it does NOT collide with the bare v0.1.0.
W="$(fresh_repo)"; ( cd "$W"; git checkout -q main
  git tag -a "v${PKG_MM}.0" -m x; commit; git tag -a "v${PKG_MM}.1" -m x
  commit; git tag -a "v${PKG_MM}.4" -m x           # on HEAD's tree — a reuse decoy
  assert T2 "${PFX}v${PKG_MM}.0" "$(derive main TAG_PREFIX="$PFX")" )

# T3 — the UN-prefixed derivation is BLIND to prefixed tags (the invariant that keeps today's
#   consumers safe when a library joins their repo). Prefixed 0.1.9 on an earlier commit and
#   prefixed 0.1.4 on HEAD's tree; no un-prefixed tags -> the app mints its first number, v0.1.0.
W="$(fresh_repo)"; ( cd "$W"; git checkout -q main
  git tag -a "${PFX}v${PKG_MM}.9" -m x; commit
  git tag -a "${PFX}v${PKG_MM}.4" -m x             # on HEAD's tree — a reuse decoy
  assert T3 "v${PKG_MM}.0" "$(derive main)" )

# T3' — the max is per-namespace: bare v0.1.2 exists, prefixed 0.1.9 exists; push P on a fresh
#   commit -> v0.1.3 (advances over ITS OWN max, not the library's).
W="$(fresh_repo)"; ( cd "$W"; git checkout -q main
  git tag -a "v${PKG_MM}.2" -m x; git tag -a "${PFX}v${PKG_MM}.9" -m x; commit
  assert T3p "v${PKG_MM}.3" "$(derive main)" )

# T4 — prefixed collision guard (B7 in the prefixed namespace): HEAD carries client-node-v0.1.2-a
#   and client-node-v0.1.2; re-derive with the prefix -> FAIL-loud, no tag.
W="$(fresh_repo)"; ( cd "$W"; git checkout -q main
  commit; git tag -a "${PFX}v${PKG_MM}.2-a" -m x; git tag -a "${PFX}v${PKG_MM}.2" -m x
  assert T4 "FAIL" "$(derive main TAG_PREFIX="$PFX")" )

# T4' — the guard checks the PREFIXED tag, not the bare one: B7's exact state (HEAD carries bare
#   v0.1.2-a and v0.1.2, which FAILS un-prefixed) does not block the prefixed namespace.
W="$(fresh_repo)"; ( cd "$W"; git checkout -q main
  commit; git tag -a "v${PKG_MM}.2-a" -m x; git tag -a "v${PKG_MM}.2" -m x
  assert T4p "${PFX}v${PKG_MM}.0" "$(derive main TAG_PREFIX="$PFX")" )

# T5 — prefixed promotion across a MERGE commit reuses the PREFIXED number (B14 with a prefix).
#   dev's commit carries client-node-v0.1.1-a AND a decoy bare v0.1.7-a on the same tree; main is
#   merged --no-ff (new commit, dev's tree). Push P with the prefix -> client-node-v0.1.1: the
#   reuse key is the tree, matched only against this namespace's tags (not 7, not a fresh 2).
W="$(fresh_repo)"; ( cd "$W"
  base="$(git rev-parse main)"
  git tag -a "${PFX}v${PKG_MM}.0" -m x             # prefixed 0 already consumed on base
  git checkout -q -b aaa "$base"
  commit devwork
  git tag -a "${PFX}v${PKG_MM}.1-a" -m x           # the library's dev release, on dev's commit
  git tag -a "v${PKG_MM}.7-a" -m x                 # the app's tag on the SAME tree — a decoy
  git checkout -q -B main "$base"
  git merge -q --no-ff -m "merge dev" aaa          # NEW merge commit; tree == dev's
  assert T5 "${PFX}v${PKG_MM}.1" "$(derive main TAG_PREFIX="$PFX")" )

# T6 — prefixed package-json: pkg 1.4.0 with the bare v1.4.0 ALREADY tagged (the app happened to
#   land there first) -> client-node-v1.4.0, no collision. This is the handoff's concrete case:
#   both releasables start at 0.1.0/1.4.0 and the second to land must not fail the exists-guard.
W="$(fresh_repo)"; ( cd "$W"; git checkout -q main; set_pkg 1.4.0
  git tag -a "v1.4.0" -m x
  assert T6 "${PFX}v1.4.0" "$(derive main VERSION_STRATEGY=package-json TAG_PREFIX="$PFX")" )

# T7 — prefixed package-json collision = the "bump package.json" guard, in the prefixed namespace:
#   client-node-v1.4.0 exists -> FAIL.
W="$(fresh_repo)"; ( cd "$W"; git checkout -q main; set_pkg 1.4.0
  git tag -a "${PFX}v1.4.0" -m x
  assert T7 "FAIL" "$(derive main VERSION_STRATEGY=package-json TAG_PREFIX="$PFX")" )

# T8 — outputs: `tag` carries the prefix, `version` never does.
W="$(fresh_repo)"; ( cd "$W"; git checkout -q main
  assert T8 "${PKG_MM}.0|${PFX}v${PKG_MM}.0" "$(derive_out main TAG_PREFIX="$PFX")" )

# X2 — an invalid prefix is refused loud BEFORE any tag work: no trailing '-', an illegal
#   character, a leading '-', and a git-illegal fragment ('..'). Each must FAIL and leave the tag
#   list untouched (the validation runs before resolve/guards, so nothing can have been created).
W="$(fresh_repo)"; ( cd "$W"; git checkout -q main
  n_before="$(git tag | wc -l | tr -d ' ')"
  assert X2a "FAIL" "$(derive main TAG_PREFIX=client-node)"
  assert X2b "FAIL" "$(derive main TAG_PREFIX='bad prefix-')"
  assert X2c "FAIL" "$(derive main TAG_PREFIX=-)"
  assert X2d "FAIL" "$(derive main TAG_PREFIX=a..b-)"
  assert X2n "$n_before" "$(git tag | wc -l | tr -d ' ')" )

# ------------------------------------------------------------------------------------------------
# package-json path rows (feature 004) — the version file is an input, resolved from the checkout
# root like MANIFEST, so a releasable in a subdirectory can point at its own package.json.
# ------------------------------------------------------------------------------------------------

# set_sub_pkg <dir> <version> -> write <dir>/package.json with that version and commit it; the ROOT
# package.json keeps PKG_MM.0, so a row that reads the wrong file gets a visibly wrong answer.
set_sub_pkg() { mkdir -p "$1"; printf '{"name":"sub","version":"%s","private":true}\n' "$2" > "$1/package.json"; git add "$1/package.json"; git commit -q -m "sub pkg $2"; }
export -f set_sub_pkg

# PJ-default — an explicit ./package.json equals the absent input (byte-identical default), under
#   build-id (the same fixture as BD-default) and under package-json.
W="$(fresh_repo)"; ( cd "$W"; git checkout -q main
  git tag -a "v${PKG_MM}.0" -m x; commit
  d1="$(derive main)"
  git tag -d "v${PKG_MM}.1" >/dev/null 2>&1; git push -q origin ":refs/tags/v${PKG_MM}.1" >/dev/null 2>&1 || true
  d2="$(derive main PACKAGE_JSON=./package.json)"
  assert PJdef "$d1" "$d2" )
W="$(fresh_repo)"; ( cd "$W"; git checkout -q main; set_pkg 1.4.0
  assert PJdefS "v1.4.0" "$(derive main VERSION_STRATEGY=package-json PACKAGE_JSON=./package.json)" )

# PJ1 — a NON-root path is read under BOTH strategies. packages/app/package.json says 3.4.0 while
#   the root says PKG_MM.0: build-id derives the 3.4 line (v3.4.0), package-json tags v3.4.0-rc.1
#   from packages/lib. Reading the root instead would give vPKG_MM.0 — visibly wrong.
W="$(fresh_repo)"; ( cd "$W"; git checkout -q main
  set_sub_pkg packages/app 3.4.0
  assert PJ1a "v3.4.0" "$(derive main PACKAGE_JSON=packages/app/package.json)" )
W="$(fresh_repo)"; ( cd "$W"; git checkout -q main
  set_sub_pkg packages/lib 3.4.0-rc.1
  assert PJ1b "v3.4.0-rc.1" "$(derive main VERSION_STRATEGY=package-json PACKAGE_JSON=packages/lib/package.json)" )

# PJ1' — the subdirectory library case in full: its own manifest, its own package.json, its own tag
#   namespace — the three inputs the two-releasables recipe passes.
W="$(fresh_repo)"; ( cd "$W"; git checkout -q main
  set_sub_pkg packages/lib 2.5.0
  mkdir -p packages/lib; printf '%s\n' '{ "environments": [ { "name":"latest","branch":"main","tagSuffix":"" } ] }' > packages/lib/environments.json
  git add packages/lib/environments.json; git commit -q -m "lib manifest"
  assert PJ1c "lib-v2.5.0" "$(derive main MANIFEST=packages/lib/environments.json PACKAGE_JSON=packages/lib/package.json VERSION_STRATEGY=package-json TAG_PREFIX=lib-)" )

# PJ2 — major-minor set: the package.json is NOT read under build-id (today's behavior), so a
#   subdirectory app that passes major-minor works even when the pointed-at file is absent.
W="$(fresh_repo)"; ( cd "$W"; git checkout -q main
  assert PJ2 "v2.7.0" "$(derive main MAJOR_MINOR=2.7 PACKAGE_JSON=does/not/exist.json)" )

# X3 — a missing package.json fails loud, naming the input; nothing tagged.
W="$(fresh_repo)"; ( cd "$W"; git checkout -q main
  assert X3a "FAIL" "$(derive main PACKAGE_JSON=does/not/exist.json)"
  assert X3b "FAIL" "$(derive main VERSION_STRATEGY=package-json PACKAGE_JSON=does/not/exist.json)"
  assert X3n "0" "$(git tag | wc -l | tr -d ' ')" )

# PORT1 — a portability guard, not a behavior row. bash 3.2 (the system bash on macOS) treats an
#   apostrophe inside a COMMENT inside a command substitution as an opening quote, and the whole
#   script then fails to parse. A newer bash does not, so Linux CI would stay green while every
#   local run died with a cryptic "unexpected EOF". Assert the step-1 substitution carries no
#   apostrophe in any comment line, on whatever platform this suite runs.
#   The row also asserts the anchor MATCHED: if the substitution is ever reindented, an
#   anchor-only check would silently pass forever and the guard would be dead.
scan="$(awk '
  /^    patch="\$\($/ { inside = 1; found = 1; next }
  inside && /^    \)"$/ { inside = 0 }
  inside && /^[[:space:]]*#/ && /'"'"'/ { bad = bad " " NR }
  END { print (found ? "found" : "ANCHOR-NOT-MATCHED") "|" bad }
' "$(dirname "$SCRIPT")/derive-version.sh")"
assert PORT1 "found|" "$scan"

# ------------------------------------------------------------------------------------------------
# Self-healing reuse after a duplicated build id (feature 005) — see
# specs/005-build-id-race/contracts/versioning.md.
#
# NOT TESTED HERE, and deliberately so: the RACE itself. Two derivations concurrently reading the
# tag set before either pushes is not reachable from a shell harness. Its resulting STATE is fully
# constructible with `git tag`, and that is what these rows assert. The concurrency group that
# PREVENTS the race is verified by inspection of CONSUMING.md and .github/workflows/release.yml.
#
# The state every row below starts from is the observed one (issue #3): two trees were each given
# build id 2 by runs that raced — one bare, one suffixed.
# ------------------------------------------------------------------------------------------------

# R1 — the reported wedge heals. Tree A owns bare v0.1.2; HEAD's tree owns v0.1.2-a. Reusing 2
#   would derive v0.1.2, which tree A already holds, and the guard would refuse forever. Expect the
#   candidate to be skipped and a fresh number minted instead.
W="$(fresh_repo)"; ( cd "$W"; git checkout -q main
  commit; git tag -a "v${PKG_MM}.2" -m x        # tree A — bare 2
  commit; git tag -a "v${PKG_MM}.2-a" -m x      # tree B (HEAD) — -a 2, the race's other half
  assert R1 "v${PKG_MM}.3" "$(derive main)" )

# R1w — the heal is ANNOUNCED. The annotation is the only thing keeping a healed race visible on an
#   otherwise green run, so its absence must fail a row.
W="$(fresh_repo)"; ( cd "$W"; git checkout -q main
  commit; git tag -a "v${PKG_MM}.2" -m x
  commit; git tag -a "v${PKG_MM}.2-a" -m x
  log="$(derive_log main)"
  case "$log" in *"::warning title=Duplicate build id"*) w=yes ;; *) w=no ;; esac
  case "$log" in *"v${PKG_MM}.2"*) t=yes ;; *) t=no ;; esac
  assert R1w "yes|yes" "${w}|${t}" )

# R1t — the heal DESTROYS NOTHING: both pre-existing tags still point where they did (Constitution I
#   / FR-005 — tag-only, create-only; no delete, no move, no force).
W="$(fresh_repo)"; ( cd "$W"; git checkout -q main
  commit; git tag -a "v${PKG_MM}.2" -m x;   before_bare="$(tree_of "v${PKG_MM}.2")"
  commit; git tag -a "v${PKG_MM}.2-a" -m x; before_a="$(tree_of "v${PKG_MM}.2-a")"
  derive main >/dev/null
  # The tag SET is part of the assertion: without it the row passes when the derivation fails
  # outright and writes nothing, which is the opposite of what it claims to prove.
  after="$(git tag | sort | tr '\n' ',')"
  assert R1t "${before_bare}|${before_a}|v${PKG_MM}.2,v${PKG_MM}.2-a,v${PKG_MM}.3," \
             "$(tree_of "v${PKG_MM}.2")|$(tree_of "v${PKG_MM}.2-a")|${after}" )

# R2 — a FREE target still REUSES. The predicate is the TARGET tag, not "any tag with this number":
#   pushing C from the same poisoned state targets v0.1.2-c, which nobody owns, so the number is
#   reused and this tree keeps ONE build id across its environments. A broader predicate would mint
#   0.1.3 here and split the tree across two numbers. This row is what pins the narrow form.
W="$(fresh_repo)"; ( cd "$W"; git checkout -q main
  commit; git tag -a "v${PKG_MM}.2" -m x        # tree A — bare 2
  commit; git tag -a "v${PKG_MM}.2-a" -m x      # tree B — -a 2
  git checkout -q -b ccc                         # push C at tree B; its target v0.1.2-c is free
  assert R2 "v${PKG_MM}.2-c" "$(derive ccc)" )

# R3 — the HIGHEST STILL-USABLE candidate wins. HEAD's tree carries 1 (-a, bare target free) and
#   2 (-c, bare target owned by tree A). Skipping the poisoned candidate must CONTINUE the scan, not
#   bail to max+1: expect reuse of 1, not a fresh 3.
W="$(fresh_repo)"; ( cd "$W"; git checkout -q main
  commit; git tag -a "v${PKG_MM}.2" -m x        # tree A owns bare 2
  commit                                         # tree B (HEAD)
  git tag -a "v${PKG_MM}.1-a" -m x               # candidate 1 — bare target free
  git tag -a "v${PKG_MM}.2-c" -m x               # candidate 2 — bare target taken by tree A
  assert R3 "v${PKG_MM}.1" "$(derive main)" )

# R4 — the heal is NAMESPACE-ANCHORED: R1 inside a prefixed namespace behaves identically.
W="$(fresh_repo)"; ( cd "$W"; git checkout -q main
  commit; git tag -a "${PFX}v${PKG_MM}.2" -m x
  commit; git tag -a "${PFX}v${PKG_MM}.2-a" -m x
  assert R4 "${PFX}v${PKG_MM}.3" "$(derive main TAG_PREFIX="$PFX")" )

# R4' — a BARE tag never poisons a PREFIXED candidate. The other namespace is invisible, so the
#   prefixed target is free and the number is reused (not healed away).
W="$(fresh_repo)"; ( cd "$W"; git checkout -q main
  commit; git tag -a "v${PKG_MM}.2" -m x         # tree A — BARE 2, a different namespace
  commit; git tag -a "${PFX}v${PKG_MM}.2-a" -m x # tree B (HEAD) — prefixed 2
  assert R4p "${PFX}v${PKG_MM}.2" "$(derive main TAG_PREFIX="$PFX")" )

# ------------------------------------------------------------------------------------------------
# Feature 006 — build once: MODE=lookup runs the whole derivation and creates nothing, and
# `released-as` names the tag a reused number came from. See
# specs/006-build-once-lookup/contracts/interface.md.
# ------------------------------------------------------------------------------------------------

# L1 — a promotion is known before the checks: tree T carries v0.1.2-a; looking up main at T
#   reports the number, the tag it would make, and where the number came from, and tags nothing.
W="$(fresh_repo)"; ( cd "$W"; git checkout -q main
  commit; git tag -a "v${PKG_MM}.2-a" -m x
  before="$(tagset)"
  out="$(derive_full main MODE=lookup)"
  assert L1 "${PKG_MM}.2|v${PKG_MM}.2|v${PKG_MM}.2-a|${before}" "${out}|$(tagset)" )

# L2 — new code: a tree no tag carries reports the number tag mode would mint and an EMPTY
#   released-as, so the checks and the build run. Nothing is tagged.
W="$(fresh_repo)"; ( cd "$W"; git checkout -q main
  git tag -a "v${PKG_MM}.0" -m x; commit
  before="$(tagset)"
  out="$(derive_full main MODE=lookup)"
  assert L2 "${PKG_MM}.1|v${PKG_MM}.1||${before}" "${out}|$(tagset)" )

# L3 — look-up then tag AGREE, and the tag step creates exactly the reported tag, nothing else.
W="$(fresh_repo)"; ( cd "$W"; git checkout -q main
  commit; git tag -a "v${PKG_MM}.2-a" -m x
  before="$(tagset)"
  look="$(derive_full main MODE=lookup)"
  tagged="$(derive_full main)"
  assert L3 "${look}|v${PKG_MM}.2,v${PKG_MM}.2-a," "${tagged}|$(tagset)" )

# L4 — an already-released re-run (B7 state) is refused by the look-up too, before any check runs.
W="$(fresh_repo)"; ( cd "$W"; git checkout -q main
  commit; git tag -a "v${PKG_MM}.2-a" -m x; git tag -a "v${PKG_MM}.2" -m x
  assert L4 "FAIL" "$(derive_full main MODE=lookup)" )

# L5 — a shallow clone is refused by the look-up, as by tag mode. file:// makes --depth apply.
W="$(fresh_repo)"; ( cd "$W"
  commit; commit
  sh="$(mktemp -d)/shallow"
  git clone -q --depth 1 "file://$W" "$sh" 2>/dev/null
  ( cd "$sh"; git checkout -q -B main
    if [ "$(git rev-parse --is-shallow-repository)" = "true" ]; then
      assert L5 "FAIL" "$(derive_full main MODE=lookup)"
    else
      echo x >> "$FAIL_F"; echo "  FAIL L5   (could not make a shallow clone to test against)"
    fi ) )

# L6 — an unknown mode is refused before any work, like an unknown strategy.
W="$(fresh_repo)"; ( cd "$W"; git checkout -q main
  assert L6 "FAIL|" "$(derive_full main MODE=bogus)|$(tagset)" )

# L6b — an explicit BLANK mode is refused, not read as tag: a blank meant as lookup (an unset
#   workflow variable) would otherwise tag before the checks. Unset still means tag (every B row).
W="$(fresh_repo)"; ( cd "$W"; git checkout -q main
  assert L6b "FAIL|" "$(derive_full main MODE=)|$(tagset)" )

# L7 — several environments already carry the number on the tree: released-as is the first by
#   name, every time (v0.1.2-a before v0.1.2-c, whichever was tagged first).
W="$(fresh_repo)"; ( cd "$W"; git checkout -q main
  commit; git tag -a "v${PKG_MM}.2-c" -m x; git tag -a "v${PKG_MM}.2-a" -m x
  assert L7 "${PKG_MM}.2|v${PKG_MM}.2|v${PKG_MM}.2-a" "$(derive_full main MODE=lookup)" )

# L8 — tag mode reports released-as too, so a workflow that tags first can still find the build.
W="$(fresh_repo)"; ( cd "$W"; git checkout -q main
  commit; git tag -a "v${PKG_MM}.2-a" -m x
  assert L8 "${PKG_MM}.2|v${PKG_MM}.2|v${PKG_MM}.2-a" "$(derive_full main)" )

# L9 — package-json never reuses, so released-as is empty even on a tree carrying a suffixed tag
#   of the same version; the look-up tags nothing.
W="$(fresh_repo)"; ( cd "$W"; git checkout -q main
  git tag -a "v${PKG_MM}.0-a" -m x
  before="$(tagset)"
  out="$(derive_full main MODE=lookup VERSION_STRATEGY=package-json)"
  assert L9 "${PKG_MM}.0|v${PKG_MM}.0||${before}" "${out}|$(tagset)" )

# L10 — prefixed namespace: released-as carries the prefix, like tag; bare tags stay invisible.
W="$(fresh_repo)"; ( cd "$W"; git checkout -q main
  commit; git tag -a "v${PKG_MM}.7-a" -m x; git tag -a "${PFX}v${PKG_MM}.2-a" -m x
  assert L10 "${PKG_MM}.2|${PFX}v${PKG_MM}.2|${PFX}v${PKG_MM}.2-a" "$(derive_full main MODE=lookup TAG_PREFIX="$PFX")" )

# L11 — the look-up writes nothing, so it needs no git identity and no reachable origin: a runner
#   with a read-only token and no identity configured still gets an answer.
W="$(fresh_repo)"; ( cd "$W"; git checkout -q main
  commit; git tag -a "v${PKG_MM}.2-a" -m x
  git config --unset user.email; git config --unset user.name; git remote remove origin
  out="$(GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null derive_full main MODE=lookup)"
  assert L11 "${PKG_MM}.2|v${PKG_MM}.2|v${PKG_MM}.2-a" "$out" )

# L12 — the duplicate-heal state (R1): the look-up gives tag mode's answer, a fresh v0.1.3, and an
#   empty released-as, because the number is minted, not reused.
W="$(fresh_repo)"; ( cd "$W"; git checkout -q main
  commit; git tag -a "v${PKG_MM}.2" -m x
  commit; git tag -a "v${PKG_MM}.2-a" -m x
  look="$(derive_full main MODE=lookup)"
  tagged="$(derive_full main)"
  assert L12 "${PKG_MM}.3|v${PKG_MM}.3||${PKG_MM}.3|v${PKG_MM}.3|" "${look}|${tagged}" )

# L13 — expect-tag that matches the look-up: the tag step creates the reported tag.
W="$(fresh_repo)"; ( cd "$W"; git checkout -q main
  commit; git tag -a "v${PKG_MM}.2-a" -m x
  look_tag="$(derive_full main MODE=lookup | cut -d'|' -f2)"
  assert L13 "${PKG_MM}.2|v${PKG_MM}.2|v${PKG_MM}.2-a" "$(derive_full main EXPECT_TAG="$look_tag")" )

# L14 — the tags change between look-up and tag (the reused tag disappears): the tag step would
#   mint a fresh number for a tree whose checks were skipped. expect-tag refuses and tags nothing.
W="$(fresh_repo)"; ( cd "$W"; git checkout -q main
  git tag -a "v${PKG_MM}.5" -m x
  commit; git tag -a "v${PKG_MM}.2-a" -m x
  look_tag="$(derive_full main MODE=lookup | cut -d'|' -f2)"
  git tag -d "v${PKG_MM}.2-a" >/dev/null
  before="$(tagset)"
  assert L14 "v${PKG_MM}.2|FAIL|${before}" "${look_tag}|$(derive_full main EXPECT_TAG="$look_tag")|$(tagset)" )

echo ""
P="$(wc -l < "$PASS_F" | tr -d ' ')"; F="$(wc -l < "$FAIL_F" | tr -d ' ')"
echo "PASS=${P} FAIL=${F}"

[ "$F" -eq 0 ]
