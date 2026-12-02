# vAll Mirror Action

Keep a live mirror or an append-only backup of a repo on another git host, from your own CI. For orgs that can't install
the [vAll Mirror](https://mirror.vall.fyi) GitHub App, and for repos hosted on Forgejo, Gitea or GitLab.

Two ways:

- **direct** (default): the runner clones every branch and tag and pushes them to `remote` with credentials from your
  repo's secrets. vAll never sees your code. Add `vall-key` to see each run in Mirror (Settings → GitHub Action).
- **via vall**: the workflow asks Mirror to sync (`POST https://mirror.vall.fyi/api/v1/trigger`). Mirror fetches with the
  GitHub App and pushes to the destinations, modes and metadata (issues, PRs, releases, wiki) you set up there.

## Direct, on every change

```yaml
# .github/workflows/mirror.yml
name: Mirror
on: { push: {}, delete: {}, workflow_dispatch: {} }
concurrency: { group: mirror, cancel-in-progress: false }   # one run at a time, one queued
permissions: { contents: read }
jobs:
  mirror:
    runs-on: ubuntu-latest
    steps:
      - uses: vall-fyi/mirror-action@v1
        with:
          remote: https://gitlab.com/acme/api.git
          username: oauth2
          token: ${{ secrets.MIRROR_TOKEN }}
          mode: backup                         # or mirror
          # include: main refs/tags/*          # only main and tags
          # exclude: wip/* dependabot/**
          vall-key: ${{ secrets.VALL_KEY }}    # optional: report to Mirror
```

Daily instead: `on: { schedule: [{ cron: "0 3 * * *" }], workflow_dispatch: {} }`.
SSH instead of a token: `remote: git@codeberg.org:acme/api.git`, `ssh-key: ${{ secrets.MIRROR_SSH_KEY }}` and
`known-hosts: ${{ vars.MIRROR_KNOWN_HOSTS }}` (output of `ssh-keyscan codeberg.org`).

**Modes.** `backup` is append-only: new branches, tags and fast-forwards are pushed; before a branch or tag is
force-moved, its old tip is pushed to `refs/vall-backup/<UTC timestamp>/<ref>`; refs deleted at the source stay at the
destination. `mirror` makes the destination match: force-pushes and deletes propagate (only within `include`/`exclude`).

**LFS.** When `git-lfs` is on the runner (it is on GitHub's) and the repo uses LFS, objects are pushed first (`lfs: false` to skip).

## Via vAll

```yaml
name: Mirror via vAll
on: { push: {}, delete: {}, issues: {}, issue_comment: {}, pull_request: {}, release: {}, gollum: {} }
concurrency: { group: mirror, cancel-in-progress: false }
permissions: {}
jobs:
  trigger:
    runs-on: ubuntu-latest
    steps:
      - uses: vall-fyi/mirror-action@v1
        with: { via: vall, vall-key: "${{ secrets.VALL_KEY }}" }
```

`VALL_KEY` is a Mirror token with **Trigger only** access (Mirror → Tokens).

## Forgejo and Gitea Actions

The same workflow runs there (put it in `.forgejo/workflows/` or `.gitea/workflows/`). If your instance doesn't resolve
GitHub actions by name, use the full URL: `uses: https://github.com/vall-fyi/mirror-action@v1`. Set `repo:` and pass the
instance's token as `source-token` (the defaults read `github.repository` and `github.token`, which act-based runners provide).

## GitLab CI

```yaml
include:
  - remote: https://raw.githubusercontent.com/vall-fyi/mirror-action/v1/gitlab/mirror.gitlab-ci.yml
mirror:
  extends: .vall-mirror
  variables:
    MIRROR_REMOTE: https://github.com/acme/api.git
    MIRROR_USERNAME: x-access-token
    MIRROR_MODE: backup
```

with masked CI/CD variables `MIRROR_TOKEN` (or `MIRROR_SSH_KEY` + `MIRROR_KNOWN_HOSTS`) and optionally `VALL_KEY`.

## Anywhere else

`mirror.sh` needs bash, git and curl. Environment: `MIRROR_REMOTE`, `MIRROR_USERNAME`, `MIRROR_TOKEN` | `MIRROR_SSH_KEY`
(+ `MIRROR_KNOWN_HOSTS`), `MIRROR_MODE`, `MIRROR_INCLUDE`, `MIRROR_EXCLUDE`, `MIRROR_LFS`, `MIRROR_SOURCE` (clone URL;
default `https://github.com/$MIRROR_REPO.git`), `MIRROR_SOURCE_TOKEN`, `MIRROR_REPO`, `MIRROR_VIA`, `VALL_KEY`, `VALL_URL`.
Tokens go in an HTTP header, never in URLs or the log.

Tested by `bun test/local.ts` in the vall-mirror repo (direct backup/mirror pushes, patterns, reporting, via vall).
