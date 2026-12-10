---
name: ship-pr
description: Take an icloud-mcp change from branch to production - npm run check, open the PR, wait for CI, merge, and confirm the Deploy workflow and /healthz picked up the new version.
---

# Ship a PR

Use when a change is ready to go out. Merging to `main` deploys to production automatically, so
only merge when the project owner has said you may (a standing permission counts).

## 1. Before pushing

```sh
npm run format && npm run check   # typecheck + lint + format:check + tests
npm run build                     # CI builds too; catches src-only tsconfig issues
```

- No personal data in the diff: the repo is public. Use placeholders (`mcp.example.com`,
  `<owner>`, `you@icloud.com`), never a real domain, Apple ID, email, Azure id or local path.
- Feature PRs don't touch `infra/` or `.github/workflows/` unless that is the point of the PR.
- New or changed tools: `README.md` tables updated; write tools follow `add-write-tool`.

## 2. Open the PR

- Branch, commit, push. Title says what users get ("Let agents …", "Fix …").
- Body: what changed and why, the safety story for any write (what the preview shows, what's
  refused), `npm run check` passed, and whether it was smoke-tested against real iCloud
  (`icloud-smoke-test`; cloud sessions usually can't reach iCloud, so say so rather than claim it).

## 3. CI

`.github/workflows/ci.yml` runs on every PR: `check (22)`, `check (24)` (typecheck, lint,
format, tests, build) and `infra` (Bicep build, Docker build). With only `gh api`:

```sh
gh api "repos/<owner>/icloud-mcp/commits/<head sha>/check-runs" \
  --jq '.check_runs[] | [.name, .status, .conclusion] | @tsv'
```

On a failure, read the job log, fix it in a new commit and push; never skip or disable a test to
get green. Re-run only the failing tests locally while fixing.

## 4. Merge

When every check is green and the PR is mergeable (merge `main` in and let CI re-run if it moved):

```sh
gh api -X PUT "repos/<owner>/icloud-mcp/pulls/<n>/merge" -f merge_method=squash
```

## 5. Deploy and verify

The merge triggers CI on `main`, then `Deploy` (`deploy.yml`, `workflow_run` after CI success):
build and push `ghcr.io/<owner>/icloud-mcp:<sha>`, OIDC login to Azure, deploy `infra/app.bicep`,
wait for `/healthz`.

```sh
gh api "repos/<owner>/icloud-mcp/actions/workflows/deploy.yml/runs?branch=main&per_page=1" \
  --jq '.workflow_runs[0] | [.head_sha, .status, .conclusion, .html_url] | @tsv'
curl -fsS https://<host>/healthz    # {"status":"ok","version":"…"}
```

- The deploy run's `head_sha` should be the merge commit. App Service can take a few minutes to
  swap containers after the workflow reports success.
- If Deploy fails at "Check the image is public", the ghcr package visibility needs a one-time
  manual change (see `docs/deploy.md`). Azure login failures are OIDC subject/permission problems,
  not code: report them to the owner rather than editing the workflow in a feature PR.
- A behaviour check against real iCloud needs credentials and network access to iCloud: run
  `npm run smoke` with `MCP_URL=https://<host>/mcp` from a machine that has both, or ask someone
  with a connected client to try the changed tool. A write should be tried as preview first, then
  committed once, on a harmless item.

## Rolling back

Revert the bad commit with a PR (it deploys like any other merge), or, for an immediate fix, set
an older image tag in the Azure portal (Deployment Center). Every commit's image stays on
ghcr.io, tagged with its SHA.
