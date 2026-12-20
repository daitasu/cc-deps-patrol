# cc-deps-patrol

A GitHub Composite Action that merges Dependabot PRs with configurable strategies per semver level (patch / minor / major). By default, patch updates are merged only after passing a supply-chain trust check (`verify-and-merge`).

Uses [Claude Code Action](https://github.com/anthropics/claude-code-action) for AI-powered reviews.

## Strategies

| Strategy | Behavior |
|---|---|
| `auto-merge` | Approve and merge immediately |
| `verify-and-merge` | Check supply-chain trust signals, merge if passed |
| `review-and-merge` | AI reviews the PR — merged if it approves and the supply-chain check did not fail |
| `review-only` | AI review is posted as a comment (no merge) |
| `none` | Do nothing |

Before any strategy runs, the action confirms that the pull request is an untouched Dependabot PR: opened by `dependabot[bot]`, not from a fork, and made up **only** of verified Dependabot commits. A PR that someone has pushed extra commits to is refused, and every approval and merge is pinned to the head commit that was checked — if the branch changes while the action runs, GitHub rejects the merge.

### Supply-chain trust check

`verify-and-merge`, `review-and-merge`, and `review-only` run an automated check against the public npm registry. It covers every package version the PR would newly install: the dependencies Dependabot names **and** every other entry the PR adds to a lockfile (transitive updates), read from `package-lock.json` / `npm-shrinkwrap.json`, `yarn.lock` (classic and berry) and `pnpm-lock.yaml`. Each signal is read for the exact new version and compared with the version it replaces:

| Signal | Blocks the merge when | Otherwise |
|---|---|---|
| **Provenance** | the previous version had a provenance attestation and the new one does not, or the attested source repository changed | missing on both versions → warning only (adoption is still growing) |
| **Install scripts** | a `preinstall` / `install` / `postinstall` script (or an implicit `node-gyp` build) is added, or its command changed | unchanged scripts are listed |
| **New packages** | the lockfile gains a package that was not in the dependency tree at all, or resolves a package from somewhere other than the npm registry (git, URL, another registry). Without a lockfile change: the new version declares dependencies the previous one did not | — |
| **Release age** | the version is younger than `min-release-age-days` (off by default) | age is reported |

The check **fails closed**: a dependency whose version cannot be resolved, that is not on the public registry (private packages, git/URL dependencies), or whose registry lookup fails is reported as `fail`, never as `pass`. The same goes for a changed lockfile that cannot be downloaded or parsed, or that adds more than 300 package versions in one PR.

Only dependencies named by Dependabot and transitive packages with a blocking finding are listed in the PR comment; the comment states how many further packages were checked.

For ecosystems other than npm the check cannot run and reports `skip`. `verify-and-merge` then leaves the PR for manual review unless you set `allow-unverified-merge: true`.

What the check does **not** prove — see [Security model](#security-model).

### Defaults

| semver level | default strategy |
|---|---|
| patch | `verify-and-merge` |
| minor | `review-and-merge` |
| major | `review-only` |

Updates Dependabot does not classify are treated as major.

## Usage

> **Note:** Dependabot PRs cannot access repository secrets with the `pull_request` event.
> Use `pull_request_target` instead — and never check out the pull request's head in this workflow.

```yaml
name: Dependabot Auto Merge
on:
  pull_request_target:
    types: [opened, reopened, ready_for_review]

permissions: {}

concurrency:
  group: dependabot-automerge-${{ github.event.pull_request.number }}
  cancel-in-progress: true

jobs:
  dependabot-automerge:
    if: github.event.pull_request.user.login == 'dependabot[bot]'
    runs-on: ubuntu-latest
    timeout-minutes: 15
    permissions:
      contents: read
      pull-requests: read
    steps:
      - name: Generate App Token
        id: app-token
        uses: actions/create-github-app-token@acaece7d8da19e4b5d04e168913c70a76932682e # v3.5.0
        with:
          client-id: ${{ vars.BOT_CLIENT_ID }}
          private-key: ${{ secrets.BOT_PRIVATE_KEY }}

      # Checks out the base branch (trusted). Do not add `ref:` pointing at the PR.
      - uses: actions/checkout@11d5960a326750d5838078e36cf38b85af677262 # v4.4.0
        with:
          persist-credentials: false

      - uses: daitasu/cc-deps-patrol@v1 # pin to a commit SHA in production
        with:
          github-token: ${{ steps.app-token.outputs.token }}
          anthropic-api-key: ${{ secrets.ANTHROPIC_API_KEY }}
          claude-github-token: ${{ github.token }} # read-only, see permissions above
          # patch-strategy: 'verify-and-merge'  # default
          # minor-strategy: 'review-and-merge'  # default
          # major-strategy: 'review-only'       # default
```

The AI review has no step-level timeout, so keep `timeout-minutes` on the job.

### Wait for CI before merging

By default the action merges as soon as its own checks pass. If branch protection requires status checks that are still running, that merge is rejected and the run fails. With `wait-for-required-checks: true` the merge is handed to [GitHub auto-merge](https://docs.github.com/en/pull-requests/collaborating-with-pull-requests/incorporating-changes-from-a-pull-request/automatically-merging-a-pull-request) instead: GitHub merges the PR once the required checks pass, and the `merged` output is `pending`.

```yaml
on:
  pull_request_target:
    types: [opened, reopened, ready_for_review, synchronize]
# ...
      - uses: daitasu/cc-deps-patrol@v1
        with:
          github-token: ${{ steps.app-token.outputs.token }}
          wait-for-required-checks: true
```

This needs some setup, because a pending auto-merge outlives the run that requested it:

- Enable **Allow auto-merge** in the repository settings, and make your CI a **required status check** on the base branch. GitHub only waits for required checks — without any, the PR merges at once.
- Keep `synchronize` in the trigger types. Every run starts by withdrawing a pending auto-merge and only re-arms it after the pull request has passed all checks again, so a commit pushed to the branch afterwards is not merged unreviewed.
- If the branch requires reviews, turn on **Dismiss stale pull request approvals when new commits are pushed**. That closes the short window between a push and the next run.

### Supply-chain verified auto-merge

```yaml
- uses: daitasu/cc-deps-patrol@v1
  with:
    github-token: ${{ steps.app-token.outputs.token }}
    patch-strategy: "verify-and-merge"
    minor-strategy: "verify-and-merge"
    major-strategy: "review-only"
    anthropic-api-key: ${{ secrets.ANTHROPIC_API_KEY }}     # only for review-only
    claude-github-token: ${{ github.token }}
```

### Patch-only auto-merge (no AI review)

```yaml
- uses: daitasu/cc-deps-patrol@v1
  with:
    github-token: ${{ steps.app-token.outputs.token }}
    patch-strategy: "auto-merge"
    minor-strategy: "none"
    major-strategy: "none"
```

### AI review + merge for all levels

```yaml
- uses: daitasu/cc-deps-patrol@v1
  with:
    github-token: ${{ steps.app-token.outputs.token }}
    anthropic-api-key: ${{ secrets.ANTHROPIC_API_KEY }}
    claude-github-token: ${{ github.token }}
    patch-strategy: "review-and-merge"
    minor-strategy: "review-and-merge"
    major-strategy: "review-and-merge"
```

### Stricter supply-chain gate

```yaml
- uses: daitasu/cc-deps-patrol@v1
  with:
    github-token: ${{ steps.app-token.outputs.token }}
    patch-strategy: "verify-and-merge"
    minor-strategy: "verify-and-merge"
    major-strategy: "none"
    min-release-age-days: "7"   # block versions published less than a week ago
```

The action runs once when the PR is opened, so a PR blocked for being too new is not retried on its own. Pair this with Dependabot's [`cooldown`](https://docs.github.com/en/code-security/dependabot/working-with-dependabot/dependabot-options-reference) option so PRs are opened only after the waiting period.

### Japanese review comments

```yaml
- uses: daitasu/cc-deps-patrol@v1
  with:
    github-token: ${{ steps.app-token.outputs.token }}
    anthropic-api-key: ${{ secrets.ANTHROPIC_API_KEY }}
    claude-github-token: ${{ github.token }}
    review-language: "ja"
```

## Inputs

| Name | Required | Default | Description |
|---|---|---|---|
| `patch-strategy` | No | `verify-and-merge` | Strategy for patch updates |
| `minor-strategy` | No | `review-and-merge` | Strategy for minor updates |
| `major-strategy` | No | `review-only` | Strategy for major updates |
| `github-token` | **Yes** | - | GitHub token used to read the PR, comment, approve and merge (e.g. GitHub App token or PAT) |
| `anthropic-api-key` | No | `""` | Anthropic API key (required for `review-and-merge` / `review-only`) |
| `claude-github-token` | No | `""` | GitHub token handed to the AI reviewer (required for `review-and-merge` / `review-only`). Read-only access is enough |
| `claude-model` | No | `sonnet` | Claude model for AI review |
| `review-language` | No | `en` | Language for AI review comments (`en`, `ja`, etc.) |
| `allow-unverified-merge` | No | `false` | Let `verify-and-merge` merge updates the supply-chain check cannot cover (non-npm ecosystems) |
| `min-release-age-days` | No | `0` | Fail the supply-chain check for npm versions published fewer than this many days ago (`0` = report only) |
| `wait-for-required-checks` | No | `false` | Merge through GitHub auto-merge so the PR is merged once required status checks pass — see [Wait for CI before merging](#wait-for-ci-before-merging) |
| `reviewer-login` | No | `""` | Deprecated and ignored — the AI reviewer no longer submits reviews itself |

## Outputs

| Name | Description |
|---|---|
| `strategy` | The strategy that was applied |
| `update-type` | The semver update level (`patch`, `minor`, `major`) |
| `provenance-result` | Supply-chain check result: `pass`, `warn`, `fail`, or `skip` |
| `merged` | `true` when this run merged the pull request, `pending` when the merge was handed to GitHub auto-merge |

## Required Permissions

### `github-token` (GitHub App or PAT)

- **Pull requests**: Read & Write (comment, approve, enable auto-merge)
- **Contents**: Read & Write (read lockfiles, merge PRs)

This is the only token that writes. It is never given to the AI reviewer.

### `claude-github-token`

The reviewer only reads the pull request, so pass a token that cannot write — the workflow's own `GITHUB_TOKEN` with the permissions below is enough. Passing the merge-capable `github-token` here works, but gives up that separation.

### Workflow permissions

```yaml
permissions:
  contents: read
  pull-requests: read
```

> These only apply to `GITHUB_TOKEN`. GitHub App tokens use their own permission set.

## Security model

This action approves and merges code with a privileged token in a `pull_request_target` workflow, so it treats everything a pull request carries as untrusted.

**What it enforces**

- **Only genuine Dependabot changes are merged.** Every commit must be authored by `dependabot[bot]`, committed through GitHub and carry a verified signature. `dependabot/fetch-metadata` checks only the first commit; without this, a collaborator could push a commit to a Dependabot branch and have it approved and merged past required reviews.
- **What was checked is what gets merged.** Approvals name the verified commit and merges use `--match-head-commit`.
- **The AI reviewer cannot act.** PR bodies and diffs contain upstream release notes — text controlled by whoever published the package, which may try to instruct the model. The reviewer can run two fixed read-only commands (`gh pr view`, `gh pr diff` for this PR), cannot edit, post, approve, merge or browse the web, and does not load Claude settings from the repository. It runs with an explicit permission mode in which nothing outside that list is allowed, and the action asks Claude Code to strip credentials from the environment of the commands it runs. It returns a verdict; a separate step applies it.
- **An AI approval never overrides the supply-chain check.** `review-and-merge` does not merge when the check failed.
- **The lockfile is checked, not just the PR title.** Every package version a PR adds to a lockfile goes through the same checks as the dependency named by Dependabot.
- **Unverified is not verified.** Lookup failures, unresolved versions, unreadable lockfiles and unsupported ecosystems do not count as a pass.

**What it does not prove**

- Provenance shows that a release was built by CI from a given repository. It does not show the code is safe: a compromised maintainer account or repository yields validly attested malicious releases. The registry's attestation is read over TLS; the Sigstore bundle is not re-verified here.
- The checks compare registry metadata. The contents of a package — including an install script whose command line is unchanged — are not inspected.
- Lockfiles are read for what they add. Lockfile formats other than the ones listed above (for example `bun.lock`) are not analysed; for those, only the dependencies named by Dependabot are checked.
- A package that is new to the dependency tree always blocks an automatic merge. That is deliberate — nothing is known about it yet — and means updates that pull in a new transitive package need a manual merge.
- An AI review can be wrong or manipulated. Treat `review-and-merge` as a convenience on top of the deterministic checks, and keep `review-only` for anything you would not want merged unattended.

**Recommended setup**

- Protect the base branch. By default this action merges as soon as its own checks pass; to merge only after your CI is green, use [`wait-for-required-checks`](#wait-for-ci-before-merging).
- Give the reviewer a read-only token and keep `permissions:` minimal, as in the example above.
- Never check out the pull request's head in the `pull_request_target` job.
- Pin this action and the others in your workflow to commit SHAs.
- Use Dependabot's `cooldown` so brand-new releases are not proposed immediately.

## Development

```sh
bash tests/run.sh                                   # script tests (gh and curl are stubbed)
shellcheck -x scripts/*.sh tests/run.sh tests/bin/*
```

## License

MIT
