# Repository Guidelines

This repository publishes `ghcr.io/netspeedy/odysseusai` container images of
upstream Odysseus (`odysseus-dev/odysseus`) and the Compose bundle that runs
them. It is an independent packaging project: application code stays
upstream, and only narrow compatibility changes are applied here, to the
temporary build context.

## Layout

- The deployment bundle is `docker-compose.yml`, `.env.example`, `LICENSE`,
  `config/searxng/`, `docker/*.yml` and `scripts/migrate_searxng_settings.py`.
  Everything except `config/searxng/limiter.toml` is generated from upstream
  main by `.github/scripts/sync-upstream-runtime.sh`. Don't hand-edit those
  files; change the sync script, which owns the packaging overrides. The list
  of synced files lives in `.github/scripts/lib/bundle.sh`, and the automated
  pull request may only touch those paths. The one other writer is Dependabot,
  which moves the ChromaDB and ntfy pins in `docker-compose.yml`. The SearXNG
  pin is the sync's alone: after regenerating the files, the sync job moves it
  to SearXNG's newest release on Docker Hub with `searxng_pin.py`, only ever
  forward. `compose_pins.py` keeps a pin of ours through the sync when it is
  at least as new as upstream's.
- The sync accepts both SearXNG entrypoints upstream has: main's shell
  wrapper, which it patches line by line, and dev's
  `docker/searxng/bootstrap.py`, which runs as the service user with no
  capabilities. For the bootstrap it writes the same wrapper itself, replacing
  files by rename because an existing volume's files may be root's, and drops
  the bootstrap mount, so the bundle's files and SearXNG behaviour stay the
  same when main picks it up. Once upstream main has the bootstrap, remove
  the shell-wrapper rules. The smoke tests' seed runs as root with
  `DAC_OVERRIDE` for the same reason: it has to write into a volume owned by
  the service user.
- Packaging patches are `.github/patches/NNNN-name.patch`, applied in order to
  a fresh upstream checkout. Dependency pins are
  `.github/constraints/requirements.txt`. Both are fingerprinted into the image
  labels, so changing either triggers a rebuild.
- Pipeline scripts are in `.github/scripts/`, with unit tests in
  `.github/scripts/tests/` (stdlib `unittest`). `image_pipeline.py` plans,
  promotes and verifies publications.
- `make readme-hero` generates `assets/odysseusai-readme-hero.svg` and the
  social card, `assets/odysseusai-social-card.png`, with
  `scripts/readme/build_readme_hero.py`. Edit the script, not the generated
  files. It needs `uv` and Chrome or Chromium (set `CHROME` if it isn't
  found). `measure_headline.py` is shared byte-for-byte with the other
  netspeedy repositories; leave it as it is.

## Workflows

These run unattended; nothing needs a person unless a run fails.

- Sync Deployment Bundle (`sync-bundle.yml`, 03:41 UTC): syncs the bundle
  from upstream main in a job with no write credentials, moves the SearXNG pin
  to its newest release, renders every Compose file combination
  `.env.example` documents and smoke-tests SearXNG, then a
  second job applies only the allowlisted files and opens or updates one pull
  request on `automation/sync-deployment-bundle`, authored as `netspeedy[bot]`,
  listing the upstream commit, the changed files and any image pin changes.
  `open-automation-pr.sh` does both with a token the job mints from the
  netspeedy GitHub App's key (`NETSPEEDY_APP_PRIVATE_KEY`, in the `release`
  Environment): GitHub makes the commit through `github-commit.sh`, so it's
  signed as netspeedy[bot]'s, and the pull request is the App's, so its own
  `pull_request` Build and Validate run starts straight away and, once it
  passes, wakes the merge sweep through `workflow_run`. A pull request opened
  with `GITHUB_TOKEN` would start no checks of its own and wait for the
  scheduled sweep. Keep that split: the job that can push must never run
  upstream code.
- Build and Validate (`build-and-validate.yml`): pull requests, pushes to
  main and dispatch. Lints, unit tests, patches against upstream main and dev
  together with upstream's tests for the patched code, and the bundle checks,
  ending with the full Compose stack on the published stable image so pin
  bumps are booted before they merge.
- Automation Auto Merge (04:05 UTC, and after Build and Validate) merges
  Dependabot and bundle sync pull requests once Build and Validate has passed
  for the head revision, ahead of the image run. Both are squash-merged, and a
  squash commit is authored by whoever opened the pull request, so a sync lands
  on main as netspeedy[bot]'s and GitHub signs it. It takes the App's pull
  requests (and netspeedybot's, from before the App) only from this
  repository's `automation/` branches, and approves them with `GITHUB_TOKEN`,
  since the App can't approve its own. Never go
  back to a rebase merge: GitHub rewrites the commit unsigned, and the bot
  check then reads it as a person's (`60154601`, bundle sync #64).
  Before merging it runs `automated-only.sh --commit` on every commit the
  branch adds (`.github/scripts/automated-pr.sh`), and leaves a pull request
  with anyone else's commit on it for a person, naming the commit in the run's
  summary.
  On its schedule and on dispatch, once the merges are done, it also merges
  main into every Dependabot pull request that has fallen behind
  (`refresh-stale.sh` and `refresh-from-main.sh`, byte-identical with cctx's
  and access's), with the App's token so Build and Validate runs
  again, marked `[dependabot skip]` so Dependabot keeps managing the branch.
  Dependabot rebases by itself only on a conflict, so without it a pull
  request that failed against an older main stays red: #51 did for a week in
  December 2026, and a `@dependabot rebase` from a person didn't move it.
  Anything else that needs a person (a pull request whose newest Build and
  Validate run for its head failed, timed out or was cancelled, with none
  passing or still going; a check that can't run because GitHub doesn't list
  or serve the commits or gives no verdict on one; a merge or approval GitHub
  refuses; or a run that fails) goes in the issue "The merge
  sweep needs attention", which the run's last step opens or adds to
  (`.github/scripts/automated-pr-issue.sh`) and which closes itself once every
  pull request it names has merged, been closed or gone through a run cleanly.
  It merges with the App's token, whose merges start push
  workflows, so a merged sync or pin bump that touches `docker-compose.yml`
  or `config/searxng/` goes straight into an image run against the new
  bundle.
- Odysseus Container Pipeline (`build-image.yml`, 04:17 UTC and on pushes
  that touch the pipeline): per channel, a plan job reads GHCR anonymously,
  decides the tags and runs upstream's tests for the patched code with
  `test-upstream.sh`. It has no registry credential, so upstream code never
  runs next to one; keep it that way. It uploads the plan before the tests
  and a `tested-<branch>` marker after them. A build leg per platform
  (`linux/amd64` on `ubuntu-24.04`, `linux/arm64` on `ubuntu-24.04-arm`)
  builds the planned commit, pushes it by digest only and gates it natively
  with `smoke-test-image.sh` and `smoke-test-compose.sh`. The publish job
  promotes only when every platform passed, as one index to the channel and
  upstream tags, then verifies the labels and platforms. Each
  channel's legs depend only on that channel's artifacts, so a failed dev
  build never holds back stable. Failed candidates are deleted, but never
  once promotion has started: a promoted candidate is an untagged child of a
  tagged index, and deleting it breaks every tag. At 05:17 UTC on Sundays
  both channels are rebuilt without the layer cache (`fresh_build`) and
  published, because upstream's requirements are mostly unpinned and the
  cached pip layer would otherwise keep old releases until the base image or
  requirements change. A last job prunes package versions no tag reaches,
  such as the image a rebuild replaced; `prunable_versions` keeps anything a
  tagged index still holds and anything younger than an hour. A dispatch
  with `upstream_commit` backfills one older upstream main commit: only its
  pin, plus its `X.Y.Z` if that release has no image, and the dev leg and
  the landing version are left alone.
- Dependabot (`.github/dependabot.yml`, daily) covers the Compose images
  except SearXNG, the GitHub Actions and the actionlint image in
  `scripts/actionlint/Dockerfile`.

## Rules

- Only people, `netspeedy[bot]` and, in older commits, `netspeedybot` appear
  in this repository's history. Automated commits are authored as
  netspeedy[bot] (`372500979+netspeedy[bot]@users.noreply.github.com`), the
  netspeedy GitHub App, never as `github-actions[bot]` and never as a person
  who didn't write them. Nobody uses the App's key by hand.
- A patch must be a compatibility fix that upstream doesn't have, with the
  reason in the patch's own comments and in the README's "What the packaging
  changes" section. Features belong upstream. When upstream fixes something,
  drop the patch rather than keeping it as a no-op.
- If a patch changes behaviour that an upstream test asserts, the same patch
  updates that test. `upstream_tests.py` selects the upstream test files a
  patch edits or that import a module it edits, and `test-upstream.sh` runs
  them on the Python version of upstream's Dockerfile.
- Registry and network calls retry: use `registry_output` in
  `image_pipeline.py` and `retry` from `.github/scripts/lib/retry.sh`. A
  registry error must never be read as "tag not published".
- Docker Hub refuses GitHub's runners often enough to break the pipeline, so
  every job that reaches it (the actionlint image, the Compose smoke tests,
  the base image lookups in planning and every Buildx job) starts with the
  "Use the Docker Hub mirror" step. It points dockerd at `DOCKER_HUB_MIRROR`
  (mirror.gcr.io, in each workflow's `env`) and logs out of Docker Hub, and
  setup-buildx takes its `buildkitd-config` output, which is also how
  `imagetools inspect` reaches the mirror. Anything the mirror can't serve
  still comes from Docker Hub, and an empty `DOCKER_HUB_MIRROR` turns the step
  off. Copy it unchanged into any new job that pulls from Docker Hub, before
  setup-buildx.
- Workflows declare least-privilege permissions per job; the repository default
  token is read-only. Pin actions to major versions (`@v7`). setup-uv
  publishes no major tags, so it's pinned to its exact release and Dependabot
  moves it.
- Every version this repository pins must be one Dependabot can move. Don't
  put an image or tool version where it can't see it, such as a workflow
  `env:` value or a `docker://` reference; actionlint lives in a Dockerfile
  for that reason. The exceptions are the README hero generator's PEP 723
  pins, which keep rebuilds byte-identical, are shared with the other
  netspeedy repositories and ship nothing, and the SearXNG image, which the
  bundle sync moves because once Dependabot lands on a SearXNG tag whose
  short hash is all digits (`2026.12.6-760026281`), it only considers such
  tags and stops seeing new releases.
- Publish the tags upstream publishes. Upstream tags main `X.Y.Z` and
  `X.Y.Z-<sha7>` and dev `X.Y.Z-dev.<sha7>`, from `APP_VERSION` in
  `src/constants.py`; `app_version` and `upstream_tags` in `image_pipeline.py`
  mirror its docker-publish workflow, so change them when upstream changes
  that. The commit pins are immutable upstream, so a pin is promoted only by
  the first build of its commit that has every platform in `PLATFORMS`; a
  pin missing one is republished once. Publish nothing else: stable is
  `latest`, `X.Y.Z` and the pin, dev is `dev` and its pin, chosen by
  `publication_tags`. The image's `org.opencontainers.image.version` is
  upstream's number too (`X.Y.Z` on main, the dev pin on dev, from
  `image_version`). Our build label, `io.netspeedy.odysseus.build`, is the
  UTC date and the run number, and planning reads it to decide whether a
  channel is current.
- Use Conventional Commit subjects. Bodies are prose that explain why and how
  the change was checked.

## Checks

Before handing work back, run what applies:

```bash
make test
shellcheck -x .github/scripts/*.sh
make actionlint
.github/scripts/validate-bundle.sh
.github/scripts/smoke-test-searxng.sh
```

For a patch change, run `python3 .github/scripts/image_pipeline.py prepare`
against fresh clones of upstream main and dev, then
`.github/scripts/test-upstream.sh <clone>` on each. Only the image workflow
builds images, so a new candidate's image and Compose smoke tests run after
merge. Build and Validate boots the Compose stack with the published image.

## Documentation sync

- Update the README's "What the packaging changes" section whenever a patch,
  constraint or Compose override changes.
- Update the README's download-only file list and `lib/bundle.sh` together
  when upstream adds or removes a bundle file.
- Update the README's intro and "Image tags" section when how often images
  are rebuilt, the gates a candidate passes or the published tags change.
  Workflow roles and schedules are described under Workflows above, not in
  the README.
- After changing the hero copy or scene, run `make readme-hero`, then upload
  the new PNG by hand in Settings > General > Social preview, since GitHub
  has no API for it. If the headline's words change, measure them first with
  `uv run scripts/readme/measure_headline.py` and update `ADVANCE` in the
  generator.
