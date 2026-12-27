# Runbook: self-hosted CI runners

Run any harness app's GitHub Actions CI on your own machine at $0 billed minutes.
The infra lives in [`ci-runner/`](../../ci-runner/) — a shared **base image** +
**per-stack toolchain images**, driven by thin **per-app config**. Centrally owned
here, like the shared Postgres and the global rule tiers.

## The model

- **Base image** (`ci-runner/images/base`) — stack-agnostic: the Actions runner
  agent, docker CLI, a writable tool cache, `tzdata`, `python3`, the
  ephemeral-registration entrypoint. ~90% of the work, shared by every app.
- **Per-stack image** (`ci-runner/images/<stack>`) — `FROM base`, adds the stack
  toolchain. `rails` is validated (kyra); `expo`/`godot` are stubs.
- **Per-app config** (`ci-runner/apps/<app>.env`) — `REPO_OWNER`, `REPO_NAME`,
  `STACK`, `RUNNER_LABELS`, `RUNNER_NAME`. The PAT is in `apps/<app>.secret.env`
  (gitignored).
- **Launcher** (`ci-runner/bin/ci-runner`) — builds base+stack once, then runs N
  parallel runner+dind pairs registered to the app's repo.

Each runner shares its own dind's network namespace, so the job's `services:` land
on `localhost` exactly like a hosted runner — the app's `ci.yml` only needs
`runs-on: [self-hosted, …, <app>]`. Each pair also shares a per-pair `runner-work`
volume at `/home/runner/_work` between `runner` and `dind`, so bind mounts of workspace
paths resolve in the nested daemon instead of becoming empty directories (VEN-1522/VEN-1523).
`entrypoint.sh` chowns the fresh volume to `runner` (and recursively repairs any nested
root-owned entries without following symlinks), prunes stale top-level workspace dirs
and `_work/_temp`, and preserves the current repo's warm checkout plus `_tool`/`_actions`
caches; see [`ci-runner/README.md`](../../ci-runner/README.md#how-it-works).

## Run runners for an app

```bash
cd ci-runner
cp apps/secret.env.example apps/<app>.secret.env   # set GITHUB_PAT (Administration: r/w on the repo)
bin/ci-runner <app> up 2                            # 2 parallel pairs
bin/ci-runner <app> status | logs [i] | down
bin/ci-runner <app> reset 2                         # clean recovery: down → clear registrations → up
bin/runner-dashboard                               # web dashboard for all apps at http://127.0.0.1:8787/
```

`up N` is additive: it builds the image and adds/starts only the missing pairs in `1..N`
without stopping, restarting, or recreating existing ones, so it is safe while jobs are
running. `reset` recovers runners stuck after a restart/cutover (same-name GitHub
"session already exists" conflicts): it clears the app's registrations and re-registers
fresh; it is also the command that applies image/config changes and shrinks the pair count.
`down-pair N` stops one idle pair and refuses unless GitHub reports that runner idle (and no
local `Runner.Worker` is running).

### Auto-scaling

Set `CI_RUNNER_MIN` and `CI_RUNNER_MAX` in `apps/<app>.env` — or use the app tab's
**Autoscale…** button in the dashboard, which edits the same two keys — to let
`bin/runner-dashboard` reconcile the pair count automatically on each poll: desired = clamp(max(busy pairs, active
jobs) + queued jobs, min, max), counting only running pairs. Scale-up uses the additive `up N`
(skipping the image build when pair containers already exist); scale-down stops the
highest-numbered idle running pair after a 5-minute idle window via `down-pair N`, which
re-checks GitHub idle and local worker state first (a small non-atomic window remains).
Apps without `CI_RUNNER_MAX` stay manual. Size `MAX` to Docker-VM RAM;
`--no-autoscale` on `runner-dashboard` disables the controller. While autoscaling is enabled
the min pair is restored after a manual `down`/`reset` on the next poll.

After pulling a change to `ci-runner/compose.yaml` and/or `ci-runner/entrypoint.sh` (for
example the shared `runner-work` workspace volume), **rebuild the base image** and recreate
every existing pair with `bin/ci-runner <app> reset N`, where `N` is the current replica
count (e.g. `reset 2` when scaled to two; `reset` alone defaults to 1 or
`CI_RUNNER_REPLICAS`), or `down` then `up N`. Do **not** use `SKIP_IMAGE_BUILD=1` for this
migration: `entrypoint.sh` is baked into `harness-runner:base`, so an old image's entrypoint
will not chown `/home/runner/_work`. Compose only adds the new mount when it recreates the
containers. The `runner-work` volume itself survives `down`/`reset`, like `bundle-cache`
and `dind-storage`; remove `<project>_runner-work` to wipe the workspace and its caches.

`bin/runner-dashboard` gives the at-a-glance view across every configured app: container and
dind health, GitHub online/busy state, the local runner lifecycle, current/queued self-hosted
jobs, and resource usage. Read its alert banner first:

- **GitHub online but local `disconnected`** (or container up but registration offline/absent)
  is the silent-dead/retry-loop shape the watchdog is meant to bound — check VM RAM and the
  runner container's recent re-registers; `reset` is the manual recovery if it persists.
- **dind unhealthy/stopped, runner restarting/exited** — pair-local failure; inspect
  `bin/ci-runner <app> logs N`, then `reset N`.
- **Queued jobs > online idle runners** — work is waiting; either runners are down/starved
  or you need more pairs (size to VM RAM first).
- **Busy mismatch** — GitHub and the local log disagree briefly around job transitions; a
  persistent mismatch points at a stuck listener or stale session.
- **Data-source errors** — e.g. `gh` unauthenticated or Docker unavailable; the dashboard
  still renders whatever local data it could collect.
- **Job output** — in an app tab, click **View logs** on an active/current job to open the
  log lightbox modal (close with ×, Escape, or the backdrop). The **Latest run** section
  lists its jobs with **View logs** buttons too, so completed output is viewable locally. It
  streams the runner's local log pages while the job runs (auto-refresh every 2s, optional
  follow-tail) and falls back to the GitHub Actions job log after it completes; output is
  capped to the last 256 KiB. Some steps buffer their own stdout, so their output may appear
  later or at completion.
- **Runner actions** — in an app tab, **Reset runners…**, **Scale up…**, and **Bring
  down…** run `bin/ci-runner <app> reset <N>`, `up <N>`, or `down` after a confirmation
  dialog that shows the exact command (and prefills the current pair count). **Autoscale…**
  opens a dialog to enable/disable autoscaling and edit `CI_RUNNER_MIN` / `CI_RUNNER_MAX`
  (1–20, min ≤ max); Save writes the app env file via `POST /api/autoscale/<app>` and the
  change takes effect on the next collector poll. A pair's
  recovery row also has a **Reset runners…** button. **Scale up…** only adds missing pairs
  and never stops or replaces existing ones, so it does not need Force and is safe with
  running jobs. `reset`/`down` terminate running jobs: if a pair is busy the dialog
  requires checking **Force** (and the server rejects the request without `force: true`).
  Output streams live, and one runner action can run per app at a time. Actions require
  the dashboard to bind localhost. Apps configured with `CI_RUNNER_MIN`/`CI_RUNNER_MAX`
  are also reconciled automatically by the dashboard process (see Auto-scaling above) and
  show an `autoscale MIN–MAX` badge.
- **Archive tab** — runs the shared Linear archiver (`script/archive_done_linear_tickets.rb`)
  from the UI with scope/state/threshold filters. Always click **Dry run (preview)** first;
  **Archive…** becomes enabled only for a matching successful preview and asks for an inline
  confirmation before archiving. Write actions are available only when the dashboard binds
  to localhost; `LINEAR_API_KEY` comes from the environment or the login shell (`SHELL` must
  be set for LaunchAgent use). Output is capped to the last 256 KiB and recent runs stay in
  memory for the life of the server.
- Use `bin/runner-dashboard --once` for a JSON snapshot in scripts or while debugging.

A runner that has gone **silently offline** — up in `docker ps` (and maybe still "online" on
GitHub) but taking no jobs because its session was dropped server-side — is now handled
automatically: `entrypoint.sh`'s liveness watchdog forces a fresh re-register within minutes
(`RUNNER_IDLE_MAX_SECONDS`, default 900). It only ever acts while the runner is idle, so it never
touches a running job. The root cause is Docker-VM RAM starvation; see
[`ci-runner/README.md` → Sizing](../../ci-runner/README.md#sizing--resource-limits). Reach for
`reset` when the watchdog can't help: a wedged `/home/runner` filesystem, or stale same-name
registrations left after a cutover.

Confirm on GitHub → app repo → Settings → Actions → Runners (Idle). Keep the runners
up while you expect PRs (ephemeral — jobs queue/fail if all are down); before marking
the self-hosted checks *required*, make sure a runner is reliably up.

## Onboarding an app — checklist

1. `ci-runner/apps/<app>.env` (repo, stack, labels, name prefix).
2. `cp ci-runner/apps/secret.env.example ci-runner/apps/<app>.secret.env`; set the PAT.
3. If the stack image isn't ready (`expo`/`godot` are stubs), fill
   `ci-runner/images/<stack>/Dockerfile` and validate against the app's `ci.yml`.
4. Flip the app's `ci.yml` jobs to `runs-on: [self-hosted, linux, <app>]`
   (add `timeout-minutes`). Validate one job on the runner before requiring the checks.
5. `bin/ci-runner <app> up N`.

## Registering a new stack

If the app's framework isn't `rails`/`expo`/`godot`:

1. Add `ci-runner/images/<stack>/Dockerfile` (`FROM ${BASE_IMAGE}`, add toolchain).
2. Set `STACK=<stack>` in the relevant `apps/<app>.env`.
3. Build + validate one job on the runner before requiring checks.

## Notes / known follow-ups

- **Bake Node/Ruby into stack images** — ephemeral runners re-download them per job
  via `setup-node`/`setup-ruby`; under heavy parallel load that occasionally flakes.
  Baking them in removes the flake and speeds jobs.
- **Always-on host** — for a 24/7 gate without a laptop, the same stack runs on an
  Oracle Cloud "Always Free" ARM VM (arm64-native).
