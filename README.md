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

`verify-and-merge`, `review-and-merge`, and `review-only` run an automated check against the public npm registry. Each signal is read for the exact version the PR bumps to (including in grouped PRs) and compared with the version it replaces:

| Signal | Blocks the merge when | Otherwise |
|---|---|---|
| **Provenance** | the previous version had a provenance attestation and the new one does not, or the attested source repository changed | missing on both versions → warning only (adoption is still growing) |
| **Install scripts** | a `preinstall` / `install` / `postinstall` script (or an implicit `node-gyp` build) is added, or its command changed | unchanged scripts are listed |
| **New dependencies** | the new version depends on packages the previous one did not — those packages are not checked | — |
| **Release age** | the version is younger than `min-release-age-days` (off by default) | age is reported |

The check **fails closed**: a dependency whose version cannot be resolved, that is not on the public registry (private packages, git/URL dependencies), or whose registry lookup fails is reported as `fail`, never as `pass`.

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
| `reviewer-login` | No | `""` | Deprecated and ignored — the AI reviewer no longer submits reviews itself |

## Outputs

| Name | Description |
|---|---|
| `strategy` | The strategy that was applied |
| `update-type` | The semver update level (`patch`, `minor`, `major`) |
| `provenance-result` | Supply-chain check result: `pass`, `warn`, `fail`, or `skip` |
| `merged` | `true` when this run merged the pull request |

## Required Permissions

### `github-token` (GitHub App or PAT)

- **Pull requests**: Read & Write (comment, approve)
- **Contents**: Read & Write (merge PRs)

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
- **The AI reviewer cannot act.** PR bodies and diffs contain upstream release notes — text controlled by whoever published the package, which may try to instruct the model. The reviewer can run two fixed read-only commands (`gh pr view`, `gh pr diff` for this PR), cannot edit, post, approve, merge or browse the web, and does not load Claude settings from the repository. It returns a verdict; a separate step applies it.
- **An AI approval never overrides the supply-chain check.** `review-and-merge` does not merge when the check failed.
- **Unverified is not verified.** Lookup failures, unresolved versions and unsupported ecosystems do not count as a pass.

**What it does not prove**

- Provenance shows that a release was built by CI from a given repository. It does not show the code is safe: a compromised maintainer account or repository yields validly attested malicious releases. The registry's attestation is read over TLS; the Sigstore bundle is not re-verified here.
- Only the dependencies named in the Dependabot metadata are checked. Other lockfile changes (transitive updates) and the contents of install scripts whose command line is unchanged are not.
- An AI review can be wrong or manipulated. Treat `review-and-merge` as a convenience on top of the deterministic checks, and keep `review-only` for anything you would not want merged unattended.

**Recommended setup**

- Protect the base branch. This action merges as soon as its own checks pass and does not wait for your CI.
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
