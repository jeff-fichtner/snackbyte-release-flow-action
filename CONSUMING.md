# Consuming this Action

How to add the manifest-driven release flow to any repo. Two recipes — an **app** and a
**library** — each copy-paste complete. If you are an agent wiring this into a new repo, pick the
recipe that matches the repo type and follow it end to end.

## Decide: app or library?

| Your repo is… | Use `version-strategy` | Why |
|---|---|---|
| A **deployable app / service** (deploys per branch; the version is an artifact identity) | `build-id` (the default — omit the input) | The PATCH is a global build counter; dev→main promotion reuses it. |
| A **published library / package** (people `npm install` it; the version is a compatibility promise) | `package-json` | The version must be intentional SemVer you set in `package.json`. A build counter can't be a SemVer promise. |

If unsure: does anything *depend on this repo's published version* to decide compatibility? Yes →
library (`package-json`). No → app (`build-id`).

---

## What every consumer needs (both recipes)

1. **`environments.json` at the repo root** — one row per release branch/channel. Minimum shape:

   ```jsonc
   {
     "environments": [
       { "name": "production", "branch": "main", "isPublicFace": true,  "noindex": false, "tagSuffix": ""     },
       { "name": "staging",    "branch": "dev",  "isPublicFace": false, "noindex": true,  "tagSuffix": "-dev" }
     ]
   }
   ```
   The flow reads only `branch` (is this a release branch? which one?) and `tagSuffix` (stamped on
   the tag). The other facets are for your app/library code. Adding a channel is a one-row edit.

2. **A workflow that checks out full history and calls the Action.** `fetch-depth: 0` is required —
   the derivation refuses a shallow clone (it would hide tags).

3. **`permissions: contents: write`** on the job (or the workflow) — this is what grants the tag
   push. The repository's own default stays read-only.

4. **Repo settings.** The default branch, branch protection and the SHA-pinning policy are not
   expressible in YAML — they are repo config, and the flow is unenforced or drifts without them.
   See **Repo settings** below.

5. **Few jobs.** Every job bills at least a minute, so the recipes keep to the fewest the security
   boundaries allow. See **Keep the Actions bill down** below.

---

## Repo settings the flow needs

The commands below run from a clone of the repository: `gh` fills `{owner}` and `{repo}` from
its remote (or from `GH_REPO=owner/repo`), and fails loudly outside one. Each needs admin on the
repo, which the creating account has.

### Workflow permissions — leave the repository default at read

The Action pushes the version tag with the job's `GITHUB_TOKEN`, and the job's
`permissions: contents: write` is what lets it. The repository's **Workflow permissions** setting
(`default_workflow_permissions`) is only the *default*: what a job gets when its workflow declares
no `permissions:` block. It does not cap an explicit grant. Keep it at `read`: a job then holds
write access only where its workflow asks for it.

Check it:

```bash
gh api 'repos/{owner}/{repo}/actions/permissions/workflow'
```

`"default_workflow_permissions":"read"` is the state you want. If it says `write`, set it back
(or web UI: **Settings → Actions → General → Workflow permissions → "Read repository contents and
packages permissions" → Save**):

```bash
gh api -X PUT 'repos/{owner}/{repo}/actions/permissions/workflow' -f default_workflow_permissions=read
```

A tag push that **403s** means the job's token lacks `contents: write`: the workflow declares no
`permissions:` block, or declares one without `contents: write` (declaring any permission sets
every unlisted one to `none`). Fix the workflow and re-run the failed job — nothing needs to be
reverted. Raising the repository default to `write` would also make the push work, and would hand
every job in the repository write access it never asked for.

### Default branch = `dev` — for a repo that promotes `dev` → `main`

Once `dev` exists, make it the default branch:

```bash
gh api -X PATCH 'repos/{owner}/{repo}' -f default_branch=dev
```

`main` stays the default only in a single-branch repo.

The default branch is the **integration branch** — where the latest work lands — not the branch
that is live. Which branch deploys production is set by CI, by branch name (`environments.json`),
never by the default branch. GitHub, though, aims everything automatic at the default branch: new
pull requests take it as their base, clones check it out, closing keywords close an issue only
when the PR merges into it, and **Dependabot security-update PRs always target it** — they ignore
`target-branch` in `dependabot.yml` ("security updates always use the default branch for the
repository", GitHub's Dependabot options reference). With `main` as the default, those PRs skip
staging, and merging one puts a commit on `main` that `dev` lacks: `main` diverges from `dev`, and
the next promotion can no longer fast-forward.

Known cost: Dependabot alerts and code search describe `dev`, not production. With fast-forward
promotion the gap is only the work not yet promoted, so promote security fixes promptly. A
`schedule:`-triggered workflow also runs from the default branch, so after the switch it runs
`dev`'s copy.

### Branch protection — the merge gate is repo config, not YAML

A workflow can *run* a quality gate on a PR; it cannot *require* it for merge. That is branch
protection. List your environment branches in the loop:

```bash
for BRANCH in main dev; do
  gh api -X PUT "repos/{owner}/{repo}/branches/${BRANCH}/protection" \
    --input - <<'JSON'
{
  "required_status_checks": { "strict": false, "contexts": ["validate (merge gate)"] },
  "required_pull_request_reviews": null,
  "enforce_admins": false,
  "restrictions": null,
  "allow_force_pushes": true
}
JSON
done
```

Each knob is deliberate:

- **`contexts: ["validate (merge gate)"]`** — the required check is the **job name**, not the
  workflow's UI label. Get it wrong and the check is never matched, so the gate silently
  enforces nothing.
- **`strict: false`** — a PR does not have to be up to date with the branch before it merges.
  **Promotion between channels** below says why this stays off on every branch.
- **`required_pull_request_reviews: null`** — do **not** require PRs. Requiring them breaks
  fast-forward promotion (a fast-forward is not a PR).
- **`enforce_admins: false`** — admin override stays available as an explicit at-own-risk
  escape hatch. It is also what lets an admin push a fast-forward to a commit that never ran the
  PR-only gate (a merge commit made on `dev`, say).
- **`allow_force_pushes: true`** — leaves room for a promotion that has to rewrite the branch. A
  plain fast-forward is not a force push and does not need it.

Branch protection is the *merge* gate. The authoritative backstop is your workflow's own
push-side gate: re-run the checks on the push and let the Action tag only on pass, so a tag —
and therefore a deploy — exists only if the gate passed. That holds for a PR merge, an admin
override, and a direct push alike.

#### Hardened variant — no admin override, no rewritten history

For a repo whose promotion never needs an admin override or a force push:

```bash
for BRANCH in main dev; do
  gh api -X PUT "repos/{owner}/{repo}/branches/${BRANCH}/protection" \
    --input - <<'JSON'
{
  "required_status_checks": { "strict": false, "contexts": ["validate (merge gate)"] },
  "required_pull_request_reviews": null,
  "enforce_admins": true,
  "restrictions": null,
  "allow_force_pushes": false,
  "allow_deletions": false
}
JSON
done
```

Three knobs change:

- **`enforce_admins: true`** — the gate binds admins too. Nothing lands on the branch unless that
  exact commit already carries a passing `validate (merge gate)`.
- **`allow_force_pushes: false`** — the branch's history cannot be rewritten.
- **`allow_deletions: false`** — the branch cannot be deleted.

What it costs: **promote through a pull request**. A command-line fast-forward
(`git push origin dev:main`) is not a force push, so `allow_force_pushes: false` does not stop it.
The required check does: it is evaluated on the exact commit pushed, `enforce_admins: true` now
applies it to admins as well, and a commit made on `dev` by merging a PR has never been checked,
because the gate runs on `pull_request`. Open a `dev` → `main` PR instead: the gate runs on
`dev`'s head, and when `main` has nothing `dev` lacks, merging it leaves the tree identical, so
`main` reuses `dev`'s number (see **How the version is derived**). `strict` stays `false` here
too: **Promotion between channels** below says why, and what to check instead.

### Pin every action to a commit SHA — and make the repo require it

Every `uses:` in the recipes below names a full commit SHA, with the release it is in a comment:

```yaml
- uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1
```

A tag is a pointer its owner can move, and whatever it points at runs with your job's token —
here, one that can push to your repo. A commit SHA cannot be moved. Two pieces of setup make that
hold for every workflow, not only the ones you remember to pin.

**1. Require it.** The repository's Actions policy can refuse any `uses:` that is not a full SHA.
Turn it on only after **every workflow file that runs on any branch** is pinned — an unpinned one
then fails at job setup. To list what is still unpinned on the checked-out branch (repeat on each
branch that carries workflows):

```bash
grep -rnE 'uses:[[:space:]]' .github/workflows | grep -vE 'uses:[[:space:]]+\./' | grep -vE '@[0-9a-f]{40}([[:space:]]|$)'
```

No output means every remote `uses:` is pinned (a local `./` action needs no pin). Then:

```bash
ALLOWED="$(gh api 'repos/{owner}/{repo}/actions/permissions' --jq '.allowed_actions')"
gh api -X PUT 'repos/{owner}/{repo}/actions/permissions' -F enabled=true -f allowed_actions="${ALLOWED:?could not read allowed_actions}" -F sha_pinning_required=true
```

The block reads the repo's current `allowed_actions` and sends it back unchanged, so the call
changes only the pinning rule. Sending `all` instead would silently widen a `selected` or
`local_only` policy. Read it back with `gh api 'repos/{owner}/{repo}/actions/permissions'`:
expect `"sha_pinning_required":true` beside your original `allowed_actions`.

**2. Let Dependabot move the pins.** A pinned SHA never updates itself; Dependabot rewrites the
SHA and its comment when a new release lands. `.github/dependabot.yml`, where `directory: /` is
where Dependabot looks for `.github/workflows`, `target-branch: dev` aims its version updates at the
integration branch (drop the line in a single-branch repo), and the group puts minor and patch
bumps together in one PR:

```yaml
version: 2
updates:
  - package-ecosystem: github-actions
    directory: /
    target-branch: dev
    schedule:
      interval: weekly
    groups:
      actions-minor-and-patch:
        patterns: ['*']
        update-types: ['minor', 'patch']
```

A major bump matches no group, so it arrives in a PR of its own: a major can change what an
action does with the job's token, so it gets a deliberate review instead of riding along with
routine bumps.

Two things about Dependabot that this file cannot change: it reads `dependabot.yml` from the
**default branch** only, so the file takes effect once it is there (one more reason the default
branch should be `dev`); and **security-update PRs ignore `target-branch`** — they always target
the default branch, and the options in this entry do not apply to them.

---

## How the version is derived

The pushed branch is used only as **data** — its `tagSuffix`, looked up in `environments.json`.
One rule covers every environment:

1. **Reuse** if *any* version number is already tagged on a commit carrying *this exact source
   tree*, whatever suffix it bears. The key is the **repository tree hash**, not the commit SHA, so
   a promotion reuses the number whether it fast-forwards, merges, squashes, or rebases cleanly;
   the number is stamped with this environment's suffix, so the same content ends up carrying both
   tags. A rebase that absorbs divergent changes yields a different tree and mints a new number.
2. **Otherwise advance** to `max(all vMM.* tags) + 1`. The max is over **every** tag — every
   suffix, every environment — so two distinct trees cannot share a number **provided the
   derivations are serialized**. The tag scan and the tag push are not atomic: two runs that both
   read the tag set before either pushes will both mint the same number. That is what the
   concurrency group in every recipe below is for, and why it is keyed on the *releasable* rather
   than the branch. Should a duplicate reach the tag set anyway, step 1 heals it — a number whose
   tag for this environment already belongs to a different tree is skipped, with a warning
   annotation, instead of being reused into a permanently wedged promotion.

A fresh repo with no tags mints `vMM.0` on its first push, however many commits precede it.

**Two accepted trade-offs**, both intentional:

- The PATCH is **not in the repo** — it lives in the tags, the built artifact, and whatever your
  app reports at runtime. `package.json` holds only `MAJOR.MINOR`.
- Patch numbers **have gaps**. A number consumed on one branch raises the next mint on the other,
  so a channel can skip ahead. The patch is a build id, not a release counter; gaps are normal and
  informative.

**CI commits nothing.** The Action creates a tag on the pushed commit and pushes only the tag —
no `chore: release` commit, no `[skip ci]`, no `npm version`. Because nothing is committed back,
release branches never diverge: fast-forward, merge, and PR promotion all work with no resync.

### Promotion between channels (e.g. `dev` → `main`)

Promote by bringing the downstream branch up to the upstream commit so it is a **fast-forward**.
That guarantees the existing suffixed tag is on the new HEAD, so the promoted branch **reuses that
number** (dropping the suffix) rather than minting a fresh one — production ships the exact number
staging validated.

The fast-forward requirement also makes divergent code **unpromotable**: if `dev` has not absorbed
a `main` hotfix, it cannot fast-forward, so it cannot carry stale code to production under a wrong
number. A command-line promotion enforces that by itself: git refuses a push that is not a
fast-forward, and only a deliberate force push gets past it.

Branch protection's "require branches to be up to date before merging" (`"strict": true`) is
**not** the enforcement, and both branch-protection recipes leave it `false`. It applies only to
pull-request merges, and there it costs more than it catches:

- **On a promotion target (`main`)** it would block every promotion after the first. GitHub's
  merge button never fast-forwards: a merge, a squash and a rebase-merge each leave `main` holding
  a commit `dev` lacks, even when the tree is identical. The next `dev` → `main` PR is then out of
  date until `dev` absorbs that commit, which under the hardened variant takes a PR of its own:
  after every promotion, hotfix or not.
- **On the integration branch (`dev`)** every open PR would have to be updated each time another
  one lands: a push, a fresh CI run, and a fresh automated review where the repo has one.

What it would catch, a promotion PR whose `dev` lacks a `main` hotfix, shows in the tag instead.
A clean promotion leaves `main` with `dev`'s exact tree, so `main` reuses `dev`'s number. A merge
that combined the two matches no tagged tree, so `main` mints a new number: production shipped a
tree staging never ran. Follow the fast-forward rule as a reflex regardless.

### Why no personal access token is needed

The tag is pushed with the default `GITHUB_TOKEN`. A `GITHUB_TOKEN`-pushed tag does **not**
trigger another workflow run (GitHub's recursion guard). That is fine, and deliberate: gate your
deploy as a chained `needs:` job in the *same* run, so no second event is required.

One case is beyond the `GITHUB_TOKEN`: a tag on a commit that the branch has already moved past,
when a later commit changed a workflow file. It comes up whenever merges land close together and
one of them changes a workflow (a Dependabot bump of a pinned action is one), since the recipes
queue release runs. Nothing is lost when it happens, and it needs no standing token. **Tag refused
after a workflow change** under Gotchas says what to do.

---

## Keep the Actions bill down

GitHub bills every job as at least one whole minute: a 4-second job bills 60 seconds. Cheaper is
the default, so the recipes below use as few jobs as they can:

- **Trigger on the environment branches only.** The release workflow's push trigger lists them
  (`branches: [main, dev]`), never `branches-ignore`. A push to a work branch then runs nothing;
  its checks run on its pull request.
- **One check job, named as the required check.** Lint, the merge gate and every package's checks
  run as steps of a single job, `validate (merge gate)`, which is the name branch protection
  requires. A job that only reports other jobs' results bills a minute and checks nothing.
- **The push-side checks run in the job that tags.** The checks run first and the Action runs
  after them, so a failed check leaves no tag. Their own job would cost one more billed minute
  per release push, and buy little: a deploy job already runs the same dependencies with cloud
  credentials.
- **Jobs stay apart only for security or speed.** A job that holds a different credential or write
  permission is its own job: the deploy job, scoped to its environment's credentials, stays
  separate from the tag-writing job, and so does an npm publish job. Splitting checks out to
  finish sooner costs minutes; weigh it case by case.
- **Superseded pull-request runs cancel.** A new push to a pull request cancels the run it
  replaces. Release runs never cancel (see the concurrency notes below).

---

## Recipe A — deployable app (`build-id`, the default)

Two workflow files: the pull-request gate, and the release on push.

`.github/workflows/ci.yml`:

```yaml
name: ci
on:
  pull_request:
permissions:
  contents: read
concurrency:
  group: ci-${{ github.ref }}
  cancel-in-progress: true  # a new push to the PR replaces the run in flight
jobs:
  validate:
    name: validate (merge gate)   # the check branch protection requires
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1
      - uses: actions/setup-node@949feb2413d6458794dcd2491c4babbbce0c15c1 # v7.1.0
        with: { node-version: "24", cache: npm }
      - run: npm ci
      - run: npm run check     # lint, typecheck, tests: every check, one job
```

`.github/workflows/release.yml`:

```yaml
name: release
on:
  push:
    branches: [main, dev]   # your environment branches; work branches run only on their PR
permissions:
  contents: read
concurrency:
  # Per RELEASABLE, not per branch. Under build-id the number is global across every environment
  # branch, so `release-${{ github.ref_name }}` would let a main push and a dev push race to the
  # same number for different trees — and the duplicate wedges the next promotion.
  group: release
  cancel-in-progress: false
  queue: max                # let runs wait their turn. Without this GitHub keeps only ONE run
                            # waiting, and the next push throws it out — losing that release.
jobs:
  release:
    runs-on: ubuntu-latest
    permissions:
      contents: write       # push the tag
    outputs:
      is-env: ${{ steps.release.outputs.is-env }}
      tag: ${{ steps.release.outputs.tag }}
    steps:
      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1
        with: { fetch-depth: 0 }
      - uses: actions/setup-node@949feb2413d6458794dcd2491c4babbbce0c15c1 # v7.1.0
        with: { node-version: "24", cache: npm }
      - run: npm ci
      - run: npm run check     # the push-side gate: a failed check leaves no tag
      - id: release
        uses: jeff-fichtner/snackbyte-release-flow-action@01d5fa53356ad4b04b2388a43eda867cc947b670 # v1.2.7
        # all inputs default: branch=github.ref_name, manifest=./environments.json,
        # package-json=./package.json (supplies major-minor), version-strategy=build-id
  deploy:
    needs: release
    if: needs.release.outputs.is-env == 'true'
    runs-on: ubuntu-latest
    steps:
      - run: echo "Deploy $TAG"   # your deploy, keyed off the tag
        env:
          TAG: ${{ needs.release.outputs.tag }}
```

The deploy is its own job because it holds different credentials from the tag-writing job: give
it the `environment:` its cloud credentials are scoped to, and any `permissions:` its login needs
(`id-token: write` for a keyless cloud login). Its steps read the tag from `env:` rather than from
`${{ … }}` written inside `run:`. An expression inside `run:` is pasted into the script before the
shell parses it; through `env:` it stays data.

Replace `npm run check` with whatever runs your checks; keep them steps of the one job. The two
files hold one job each per event: a pull request bills one job, a release push bills the release
job plus the deploy.

`package.json` supplies only MAJOR.MINOR (e.g. `"version": "1.4.0"` → the `1.4` line); the Action
derives the PATCH. Push to `main` → `v1.4.0`, next distinct build → `v1.4.1`, etc.

> **On the group name.** Concurrency groups are scoped to the *repository*, so `release` is shared
> with any other workflow that happens to use it. If that happens, err toward leaving it shared:
> two unrelated things serializing costs only wall-clock. The failure that matters is the opposite
> one — **one releasable split across two groups**, which is exactly the bug this recipe fixes. So
> if you split this workflow in two (say `release.yml` and `release-dev.yml`), keep both on the
> *same* group name.
>
> (`queue: max` can hold 100 waiting runs. You will not hit that.)

---

## Build once — promote staging's build

Recipe A builds and checks every push, so a `dev` → `main` promotion rebuilds and rechecks a tree
staging already built and checked. This variant does that work once. The release job **looks up**
the push first: when the tree is already released (a promotion), the look-up names the tag it was
released as, the job skips its checks, and the deploy ships the image staging built instead of
building another. New code is checked and built exactly as in Recipe A.

It is safe to skip the checks because, in these recipes, the checks run before the tag in the same
job: a tag on a tree means that tree passed them. That holds only for tags made under this shape, so
the first promotion after switching should be of a tree `dev` released after the switch. It needs
v1.2.7 or later. An older pin ignores `mode: lookup` with only a warning and **tags at once, before
the checks**, so move the pin first; a tag an older pin left on a tree whose checks then failed
must be deleted before that tree is promoted.

**What your images must be first.** Production deploys the very image staging runs, so the image
must not know which environment it is in. Anything environment-specific (an environment name, an
origin, the version label) is a runtime setting given at deploy time, not a build argument, and
code that reads it in the browser reads it at runtime. Each image is pushed tagged with its release
tag (`:v1.4.7-dev`), which is how the promotion finds it.

`.github/workflows/release.yml` (the pull-request gate stays Recipe A's `ci.yml`):

```yaml
name: release
on:
  push:
    branches: [main, dev]
permissions:
  contents: read
concurrency:
  group: release            # per releasable, as in Recipe A; it also keeps look-up and tag in step
  cancel-in-progress: false
  queue: max
jobs:
  release:
    runs-on: ubuntu-latest
    permissions:
      contents: write       # push the tag
    outputs:
      is-env: ${{ steps.release.outputs.is-env }}
      tag: ${{ steps.release.outputs.tag }}
      version: ${{ steps.release.outputs.version }}
      released-as: ${{ steps.lookup.outputs.released-as }}
    steps:
      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1
        with: { fetch-depth: 0 }
      - id: lookup
        uses: jeff-fichtner/snackbyte-release-flow-action@01d5fa53356ad4b04b2388a43eda867cc947b670 # v1.2.7
        with:
          mode: lookup      # derive and report; creates nothing
      - if: steps.lookup.outputs.released-as == ''
        uses: actions/setup-node@949feb2413d6458794dcd2491c4babbbce0c15c1 # v7.1.0
        with: { node-version: "24", cache: npm }
      - if: steps.lookup.outputs.released-as == ''
        run: npm ci
      - if: steps.lookup.outputs.released-as == ''
        run: npm run check  # skipped on a promotion: this tree passed when it was first tagged
      - id: release
        uses: jeff-fichtner/snackbyte-release-flow-action@01d5fa53356ad4b04b2388a43eda867cc947b670 # v1.2.7
        with:
          expect-tag: ${{ steps.lookup.outputs.tag }}   # refuse any tag the look-up did not report
  deploy:
    needs: release
    if: needs.release.outputs.is-env == 'true'
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1   # always: a deploy step may read repository files
      - if: needs.release.outputs.released-as == ''
        run: echo "Build the image and push it as :$TAG"   # new code: build once, here
        env:
          TAG: ${{ needs.release.outputs.tag }}
      - if: needs.release.outputs.released-as != ''
        run: echo "Add the tag :$TAG to the image :$SOURCE"   # a registry retag, not a build
        env:
          TAG: ${{ needs.release.outputs.tag }}
          SOURCE: ${{ needs.release.outputs.released-as }}
      - run: echo "Deploy the image tagged :$SOURCE, by digest, with version $VERSION"
        env:
          SOURCE: ${{ needs.release.outputs.released-as || needs.release.outputs.tag }}
          VERSION: ${{ needs.release.outputs.version }}
```

How it fits together:

- **The look-up** runs the whole derivation and every refusal (a re-run of a released push, a
  shallow clone, a bad input), so a job that is going to fail fails before its checks. It needs no
  write permission. Pushing is the one thing it cannot rehearse: a missing `contents: write` or a
  tag rule on the remote still shows up at the tag step.
- **`released-as`** is the tag this exact tree was already released as (`v1.4.7-dev`), or empty for
  new code. Under `package-json` it is always empty, so this variant is for apps.
- **`expect-tag`** makes the tag step refuse to create anything but what the look-up reported, so
  the two calls cannot drift apart inside the job (different inputs, or a step in between that
  changes the local tags). Both read the tags the checkout fetched; changes on the remote are what
  the per-releasable concurrency group keeps out.
- **Every step that checks or builds** carries the same `if:` on `released-as`. A step you add to
  that set needs it too, or it runs on every promotion.
- **The deploy** resolves `:$SOURCE` to its digest in your registry and deploys that digest, so
  production runs byte for byte what staging ran. It gives the version as a runtime setting: the
  image itself was labelled when staging built it. A promotion also adds its own release tag to
  that image (no rebuild), so every release tag has an image and any of them can be `released-as`
  later. If staging's image is missing (its build failed after the tag), the deploy fails loudly:
  re-run staging's deploy, then re-run only the failed deploy job of the promotion's run. Re-running
  the whole run, or pushing again, is refused, because the promotion's tag already exists.
- **Cost.** A promotion's release job is checkout, look-up and tag; its deploy builds nothing.

**Check that it works** on the first promotion after switching: in the `main` run, the look-up's
`released-as` names staging's tag, the setup, install and check steps show as skipped, the deploy
has no build step, and the digest production runs is the digest of staging's image.

---

## Recipe B — published library (`version-strategy: package-json`)

The pull-request gate is Recipe A's `ci.yml`, unchanged. `.github/workflows/release.yml`:

```yaml
name: release
on:
  push:
    branches: [main]        # your release channel(s)
permissions:
  contents: read
concurrency:
  group: release            # per releasable (see Recipe A) — one group, every release channel
  cancel-in-progress: false
  queue: max
jobs:
  release:
    runs-on: ubuntu-latest
    permissions:
      contents: write       # push the tag
    outputs:
      is-env: ${{ steps.release.outputs.is-env }}
    steps:
      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1
        with: { fetch-depth: 0 }
      - uses: actions/setup-node@949feb2413d6458794dcd2491c4babbbce0c15c1 # v7.1.0
        with: { node-version: "24", cache: npm }
      - run: npm ci
      - run: npm run check     # the push-side gate: a failed check leaves no tag
      - id: release
        uses: jeff-fichtner/snackbyte-release-flow-action@01d5fa53356ad4b04b2388a43eda867cc947b670 # v1.2.7
        with:
          version-strategy: package-json   # <-- the one line that makes it a library release
  publish:
    needs: release
    if: needs.release.outputs.is-env == 'true'
    runs-on: ubuntu-latest
    permissions:
      contents: read
      id-token: write       # npm trusted publishing: the job's OIDC token is the npm credential
    steps:
      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1
      - uses: actions/setup-node@949feb2413d6458794dcd2491c4babbbce0c15c1 # v7.1.0
        with: { node-version: "24", registry-url: "https://registry.npmjs.org" }
      - run: npm publish
```

Publishing is its own job because it holds a different credential: the token that can publish to
npm never shares a job with the token that can push to the repository.

**Publish without a stored token.** The recipe uses npm's
[trusted publishing](https://docs.npmjs.com/trusted-publishers): npm accepts the job's
short-lived OIDC token in place of a secret, and attaches provenance to the release on its own.
On npmjs.com, open the package's **Settings → Trusted publishing**, choose GitHub Actions, and
enter your repository and this workflow's file name (`release.yml`). The publish job needs
`id-token: write` (above) and npm 11.5.1 or later. A stored `NPM_TOKEN` also works, but npm no
longer issues tokens that last: a write token expires within 90 days, and the release breaks
when it does.

**The release ritual for a library:**
1. Edit `package.json` `version` to the SemVer you intend (e.g. `1.5.0` for a new feature).
2. Merge/push to `main`.
3. The Action tags `v1.5.0`, and the publish job releases `1.5.0`.
4. If you forget to bump, the tag `v1.5.0` already exists → the Action **fails loudly**. That is the
   guard, not a bug: bump `package.json` and push again.

Channels map to npm dist-tags via `tagSuffix`: a `next` channel with `tagSuffix: "-next"` tags
`v1.5.0-next` (and you'd `npm publish --tag next` accordingly).

---

## Consuming from an app with parts (`web/`, `server/`)

An app composed by the `snackbyte-base` hub is one app made of parts: a front end in `web/`, a
server in `server/`, each its own project with its own dependencies and checks, and a root that
runs them together. It is still a deployable app at the repo root, so it takes Recipe A (or Build
once) with `build-id`. Only the install and check steps change.

What the root holds, and what it means for CI:

- **`package.json` with no dependencies.** It carries the version line and the scripts that run
  every part: `npm run setup` installs each part, `npm run check:all` runs each part's checks.
  Its `version` is MAJOR.MINOR only (`"0.1"`), which is all `build-id` reads: the first release is
  `v0.1.0`.
- **`package-lock.json` with nothing in it.** It exists so the root `npm ci` works. That step
  installs nothing today and keeps working the day the root gains a dependency.
- **`environments.json`.** The parts have none of their own, so the Action's defaults (the root
  manifest, the root `package.json`) are already right: no `manifest:` or `package-json:` inputs.
- **`.nvmrc`.** The Node version the app runs on. The recipe reads it, so CI and development
  cannot drift apart.

`.github/workflows/ci.yml` (a Node server):

```yaml
name: ci
on:
  pull_request:
permissions:
  contents: read
concurrency:
  group: ci-${{ github.ref }}
  cancel-in-progress: true  # a new push to the PR replaces the run in flight
jobs:
  validate:
    name: validate (merge gate)   # the check branch protection requires
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1
      - uses: actions/setup-node@949feb2413d6458794dcd2491c4babbbce0c15c1 # v7.1.0
        with:
          node-version-file: .nvmrc
          cache: npm
          cache-dependency-path: |
            web/package-lock.json
            server/package-lock.json
      - run: npm ci             # the root: no dependencies, so this installs nothing
      - run: npm run setup      # each part's install
      - run: npm run check:all  # each part's checks: every check, one job
```

`.github/workflows/release.yml` is Recipe A's with the same three steps in the job that tags:

```yaml
name: release
on:
  push:
    branches: [main, dev]
permissions:
  contents: read
concurrency:
  group: release            # per releasable, as in Recipe A
  cancel-in-progress: false
  queue: max
jobs:
  release:
    runs-on: ubuntu-latest
    permissions:
      contents: write       # push the tag
    outputs:
      is-env: ${{ steps.release.outputs.is-env }}
      tag: ${{ steps.release.outputs.tag }}
    steps:
      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1
        with: { fetch-depth: 0 }
      - uses: actions/setup-node@949feb2413d6458794dcd2491c4babbbce0c15c1 # v7.1.0
        with:
          node-version-file: .nvmrc
          cache: npm
          cache-dependency-path: |
            web/package-lock.json
            server/package-lock.json
      - run: npm ci
      - run: npm run setup
      - run: npm run check:all  # the push-side gate: a failed check leaves no tag
      - id: release
        uses: jeff-fichtner/snackbyte-release-flow-action@01d5fa53356ad4b04b2388a43eda867cc947b670 # v1.2.7
  deploy:
    needs: release
    if: needs.release.outputs.is-env == 'true'
    runs-on: ubuntu-latest
    steps:
      - run: echo "Deploy $TAG"   # your deploy, keyed off the tag
        env:
          TAG: ${{ needs.release.outputs.tag }}
```

**A C# server** (`server/` holds a .NET solution, not a `package-lock.json`) changes two things,
in both files. The npm cache lists only the front end's lockfile, and the .NET SDK is installed
from the version `server/global.json` names, before `npm run setup` (whose server half is
`dotnet restore`):

```yaml
      - uses: actions/setup-node@949feb2413d6458794dcd2491c4babbbce0c15c1 # v7.1.0
        with:
          node-version-file: .nvmrc
          cache: npm
          cache-dependency-path: web/package-lock.json
      - uses: actions/setup-dotnet@0f4a354dd5547a28c70b7853dbd95d5b67886e73 # v6.1.0
        with:
          global-json-file: server/global.json   # the SDK the server builds with, from one place
      - run: npm ci
      - run: npm run setup
      - run: npm run check:all
```

Reading the version from `global.json` means moving the server to another .NET release is a
one-file change, and CI follows it. The NuGet cache stays off: `setup-dotnet` keys it on
`packages.lock.json` files, which the server does not commit, and its restore takes seconds.

**Build once** works the same way: the `setup-node`, `setup-dotnet`, install, setup and check steps
are the steps that build and check, so each carries the look-up's `if:`.

---

## Consuming from a subdirectory (the app is not at the repo root)

GitHub only discovers workflows in the **repo root** `.github/workflows/`, so a monorepo runs
one workflow at the root and points it into the subdirectory. Three edits, all mechanical:

1. **Run npm from the subdirectory.** Add a `defaults` block, at the job level on the jobs that
   run npm or once at the top level:

   ```yaml
   defaults:
     run:
       working-directory: <app>
   ```

2. **Tell the Action where the manifest and the `package.json` are.** `working-directory` affects
   only `run:` steps, so it does **not** reach a `uses:` step — the Action runs at the checkout
   root and resolves both files from there. Pass both paths explicitly:

   ```yaml
   - uses: jeff-fichtner/snackbyte-release-flow-action@01d5fa53356ad4b04b2388a43eda867cc947b670 # v1.2.7
     with:
       manifest: <app>/environments.json
       package-json: <app>/package.json
   ```

   The Action reads the manifest for `branch` → `tagSuffix`, and the `package.json` for the
   version (`MAJOR.MINOR` under `build-id`; the whole version under `package-json`). Its git calls
   are cwd-independent — git walks up to `.git` itself. Omit `package-json:` and the Action reads
   the **root** `package.json` — a hard failure if there is none, the wrong version line if there
   is one.

3. **Fix the npm cache key.** `cache: 'npm'` with no path assumes a root lockfile:

   ```yaml
   - uses: actions/setup-node@949feb2413d6458794dcd2491c4babbbce0c15c1 # v7.1.0
     with:
       node-version: '24'
       cache: 'npm'
       cache-dependency-path: <app>/package-lock.json
   ```

**Optional — scope the triggers** with `paths:` (`<app>/**` plus the workflow file itself) so
unrelated changes elsewhere in the repo don't trigger a run. Know the trade-off: a push touching
only files outside `<app>/` then produces no run, hence no tag and no deploy. That is usually
what you want — nothing about the app changed — but it couples the release cadence to changes
under `<app>/` rather than to every push.

### Two releasables in one repository

Git tags are repo-global, so a repository that holds **two releasables** — say a deployed app under
`packages/service/` and a published library under `packages/client-node/` — would, out of the box,
have them share one tag namespace: both start at `v0.1.0`, the second to land fails the
exists-guard, and the app's "highest `vMM.*`" scan would count the library's tags. The
**`tag-prefix`** input gives each releasable its own namespace. The recipe:

**One pull-request gate for the whole repository.** A single `ci.yml`, shaped like Recipe A's,
runs every package's checks as steps of its one `validate (merge gate)` job (each step with its own
`working-directory:`). Two packages are not a reason for two check jobs.

**One release workflow per releasable, both at the repo root.** Each has its own
`defaults.run.working-directory`, its own `manifest:` and `package-json:`, its own `tag-prefix`
(the library's; the app keeps the bare `v`), and a `paths:` filter so a change under one
directory does not cut a release of the other. Each runs its own package's checks in the job
that tags, as in Recipes A and B. The app:

```yaml
# .github/workflows/release-service.yml
name: release-service
on:
  push:
    branches: [main, dev]
    paths: ['packages/service/**', '.github/workflows/release-service.yml']
permissions:
  contents: read
concurrency:
  # One group per RELEASABLE, never per branch. The app and the library get SEPARATE groups:
  # their tag namespaces cannot collide, so neither should ever wait on the other.
  group: release-service    # the app owns the bare `v…` namespace
  cancel-in-progress: false
  queue: max
defaults:
  run:
    working-directory: packages/service
jobs:
  release:
    runs-on: ubuntu-latest
    permissions:
      contents: write
    outputs:
      is-env: ${{ steps.release.outputs.is-env }}
      tag: ${{ steps.release.outputs.tag }}
    steps:
      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1
        with: { fetch-depth: 0 }
      - uses: actions/setup-node@949feb2413d6458794dcd2491c4babbbce0c15c1 # v7.1.0
        with:
          node-version: "24"
          cache: npm
          cache-dependency-path: packages/service/package-lock.json
      - run: npm ci
      - run: npm run check     # the service's checks; a failed check leaves no tag
      - id: release
        uses: jeff-fichtner/snackbyte-release-flow-action@01d5fa53356ad4b04b2388a43eda867cc947b670 # v1.2.7
        with:
          manifest: packages/service/environments.json
          package-json: packages/service/package.json   # MAJOR.MINOR from the service's own file
          # tag-prefix omitted: the app owns the bare v0.1.N namespace
  deploy:
    needs: release
    if: needs.release.outputs.is-env == 'true'
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1
      - run: echo "Deploy $TAG"   # v0.1.N / v0.1.N-dev; runs in packages/service, so check out first
        env:
          TAG: ${{ needs.release.outputs.tag }}
```

The library:

```yaml
# .github/workflows/release-client-node.yml
name: release-client-node
on:
  push:
    branches: [main]
    paths: ['packages/client-node/**', '.github/workflows/release-client-node.yml']
permissions:
  contents: read
concurrency:
  # The library's own group — separate from the app's, per the note in release-service.yml.
  group: release-client-node   # keyed to this releasable, whose namespace is `client-node-v…`
  cancel-in-progress: false
  queue: max
defaults:
  run:
    working-directory: packages/client-node
jobs:
  release:
    runs-on: ubuntu-latest
    permissions:
      contents: write
    outputs:
      is-env: ${{ steps.release.outputs.is-env }}
    steps:
      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1
        with: { fetch-depth: 0 }
      - uses: actions/setup-node@949feb2413d6458794dcd2491c4babbbce0c15c1 # v7.1.0
        with:
          node-version: "24"
          cache: npm
          cache-dependency-path: packages/client-node/package-lock.json
      - run: npm ci
      - run: npm run check     # the library's checks; a failed check leaves no tag
      - id: release
        uses: jeff-fichtner/snackbyte-release-flow-action@01d5fa53356ad4b04b2388a43eda867cc947b670 # v1.2.7
        with:
          manifest: packages/client-node/environments.json
          package-json: packages/client-node/package.json   # the version that gets tagged + published
          version-strategy: package-json
          tag-prefix: client-node-    # tags client-node-v<version>; invisible to the app's scans
  publish:
    needs: release
    if: needs.release.outputs.is-env == 'true'
    runs-on: ubuntu-latest
    permissions:
      contents: read
      id-token: write
    steps:
      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1
      - uses: actions/setup-node@949feb2413d6458794dcd2491c4babbbce0c15c1 # v7.1.0
        with:
          node-version: "24"
          registry-url: "https://registry.npmjs.org"
      - run: npm publish --access public   # publishes packages/client-node's version
```

What the prefix does and does not do:

- **Namespaces are mutually blind.** The library's derivation reads only `client-node-v…` tags for
  its exists-guard; the app's reads only bare `v…` tags for its reuse and max. `v0.1.0` and
  `client-node-v0.1.0` on the same commit is the normal first-push state, not a collision. The
  `tag` output carries the prefix; the `version` output never does.
- **Two build-id releasables** work the same way — give each its own prefix (`service-`,
  `worker-`); their PATCH counters advance independently.
- **The `paths:` trade-off.** A push touching only files outside both directories triggers
  *neither* workflow — a change to a shared root file (a lockfile, a shared config) cuts no release
  unless that path is listed. List shared paths under the workflow that should react to them, or
  accept that such changes ship with the next in-directory change.
- **The promotion-reuse key is the *repository* tree hash**, not the subdirectory's. A
  library-only change alters the tree for the app too. Under `build-id` that is harmless — the
  app's workflow does not run without a `paths:` match, and if it did run it would mint a fresh,
  still-unique number rather than a wrong one — but it is why the `paths:` filter is part of the
  recipe, not an optional nicety.
- **Each releasable names its own `package.json`.** Both `manifest:` and `package-json:` are
  resolved from the checkout root (step 2 above); with `package-json:` omitted the Action would
  read the root file for both, and the library would tag and publish the wrong version.

---

## Inputs / outputs reference

**Inputs** (all optional): `branch` (default `github.ref_name`), `manifest` (default
`./environments.json`), `package-json` (default `./package.json`; the file whose `version` is
read, resolved from the checkout root like `manifest` — set it for a subdirectory releasable),
`major-minor` (default: read the `package-json` file; ignored under `package-json` strategy),
`version-strategy` (`build-id` default | `package-json`), `tag-prefix` (default `""`; e.g.
`client-node-` — the tag becomes `<prefix>v<version><suffix>` and the derivation sees only tags
with that prefix; allowed `[A-Za-z0-9._-]`, starting alphanumeric, ending in `-`), `mode` (`tag`
default | `lookup`: derive and report, create nothing; v1.2.7+), `expect-tag` (default `""`; the tag
a look-up reported — any other derived tag is refused; v1.2.7+).

**Outputs**: `is-env` (`"true"`/`"false"` — gate your deploy/publish on this), `version` and `tag`
(set only for a release-branch push; `tag` carries any `tag-prefix`, `version` never does; under
`lookup` they are what the tag step would produce), `released-as` (an existing tag already carrying
this number on this exact tree, e.g. `v1.4.7-dev` on a promotion; empty for new code and under
`package-json`; v1.2.7+).

## Gotchas

- **The runner needs Node.js, git and bash.** The scripts read the manifest and `package.json`
  with `node`. GitHub-hosted runners have all three; a self-hosted runner or a job `container:`
  may not, and the step then fails with `node: command not found`.
- **Shallow clone → hard fail.** Always `fetch-depth: 0`. This is deliberate (a shallow clone hides
  tags and would mint a wrong number).
- **Non-release branch → clean short-circuit.** A push to a branch not in `environments.json` sets
  `is-env=false` and does nothing. Gate downstream steps on `is-env == 'true'`. A manifest that
  is missing, is not valid JSON, or has no `environments` array fails the step instead: the flow
  cannot tell whether the branch is an environment.
- **The version must be a version.** Under `package-json` it must be SemVer (`1.4.0`,
  `1.4.0-rc.1`); under `build-id`, MAJOR.MINOR must be two numbers. Anything else fails the step
  before a tag is made.
- **Tag refused after a workflow change.** The tag step fails with
  `! [remote rejected] v0.1.4 -> v0.1.4 (refusing to allow a GitHub App to create or update workflow
  .github/workflows/<file> without workflows permission)`. GitHub refuses a new tag from the job's
  `GITHUB_TOKEN` when the tagged commit's `.github/workflows` files match no branch tip. That
  happens when the branch has moved past the commit and a later commit changed a workflow:
  typically two merges in quick succession, the second (or the first, a Dependabot bump of a
  pinned action) touching a workflow, with the first run still queued behind the concurrency group
  when the second push lands. The run for the newest commit tags normally, because its workflow
  files are the branch tip's.
  - **What it costs:** the run goes red, and that commit gets no tag and no deploy. The next push's
    release ships everything the refused one would have, so usually nothing is lost.
  - **What to do:** usually nothing; check that a later run on the same branch tagged. Re-running
    the failed job fails the same way while the branch tip's workflows differ. No `permissions:`
    entry helps: a `GITHUB_TOKEN` cannot be given the workflows permission.
  - **To release that exact commit anyway** (a rollback target, say): push the tag yourself, from
    a clone, with credentials that can change workflows (`gh auth login` asks for the `workflow`
    scope). Check the number first: the refused run made no tag, so the run for the newer commit
    usually derived the same number and took it (`git ls-remote --tags origin <tag>` prints it if
    so). If it is free, push it as the run's error shows. If it is taken, tag the commit with the
    next free patch number under `build-id`; under `package-json` the newer commit was released as
    that version, so releasing this one needs a new version. Its deploy does not run, since a tag
    pushed by hand starts no workflow in these recipes; deploy it the way you deploy any existing
    tag.
  - Releases after v1.2.8 name this cause in the run's error; older pins show only git's refusal.
- **The Action tags; it does not deploy or publish.** The tag is the trigger; the deploy/`npm publish`
  is your step, keyed off the outputs.
- **Pin to a commit SHA, with the release in a comment** —
  `@01d5fa53356ad4b04b2388a43eda867cc947b670 # v1.2.7`, as every recipe here does, and let
  Dependabot move the pin when a release lands (see **Pin every action to a commit SHA**). The
  `v1` alias still exists and is fix-forwarded onto each non-breaking release, so `@v1` follows
  the major on its own — but it is a moving tag, exactly what `sha_pinning_required` refuses.
  `v2` is reserved for an intentional breaking change to the inputs/outputs.
