# Shared self-hosted CI runners

Run any harness app's GitHub Actions CI on your own machine at **$0 billed minutes**,
instead of GitHub-hosted runners. GitHub still orchestrates everything (PR checks,
branch protection, the Actions UI) — only the *compute* moves here.

This is the centrally-owned runner infra, mirroring how this repo owns the shared
Postgres and the global rule tiers: one **base image** + **per-stack toolchain
images**, driven by thin **per-app config**. First proven on `kyra_api`
(VEN-937/940).

## How it works

```
        GitHub (orchestration, PR checks)  ──dispatch jobs by label──►  your Mac
                                                                          │
  ┌───────────────────────────────────────────────────────────────────┐ │
  │  Docker Desktop                                                     │ │
  │   pair = [ runner ]◄──shares netns──►[ dind ]   (× N in parallel)   │ │
  │            actions agent              nested dockerd:               │ │
  │            (job steps run here)       services:, supabase, docker   │ │
  └───────────────────────────────────────────────────────────────────┘ │
```

Each **pair** is an Actions runner sharing its own dind's network namespace, so the
job's `services:` publish to `localhost` exactly like a hosted `ubuntu-latest`
runner — the app's `ci.yml` needs no changes beyond `runs-on: [self-hosted, …]`.
Runners are **ephemeral** (one job, then re-register). Run **N pairs** for
concurrency.

Each pair also mounts one per-pair `runner-work` named volume at `/home/runner/_work` in
**both** `runner` and `dind`. A job step runs in `runner`, but its `docker` commands talk
to the daemon in `dind`, so any bind mount of a workspace path (for example the Supabase
CLI's email templates) must resolve in dind's filesystem too. Without the shared volume
Docker silently creates an empty directory for the missing bind source and the container
starts without its files (VEN-1522/VEN-1523).

- **Ownership:** a fresh named volume is root-owned (dind starts first and runs as root,
  and neither image has `/home/runner/_work`). `entrypoint.sh` chowns it to the `runner`
  user before `config.sh`/checkout, then recursively scans the workspace without following
  symlinks and chowns the tree again if any nested entry dind created as root remains.
- **Cleanup:** at each ephemeral cycle start, `entrypoint.sh` removes stale top-level
  checkout dirs (anything other than the current `REPO_NAME` and runner-managed `_*` dirs)
  and clears `_work/_temp`; the current repo's warm checkout and `_tool`/`_actions` caches
  are preserved. The volume persists across `down`/`reset`; remove
  `<project>_runner-work` to wipe it completely.
- **Per pair, not shared:** `bin/ci-runner` uses one Compose project per pair
  (`<app>-runner-N`), so Compose namespaces each pair's volume as
  `<app>-runner-N_runner-work` (`kyra-runner-1_runner-work`, `kyra-runner-2_runner-work`,
  …). Pairs never share a workspace.
- **Migration:** this change needs both recreated pairs **and a rebuilt base image**:
  `entrypoint.sh` is baked into `harness-runner:base`, so the new ownership repair only
  exists after rebuilding. Do **not** use `SKIP_IMAGE_BUILD=1` for this migration — it
  reuses an old image whose entrypoint never chowns `/home/runner/_work`. Recreate every
  existing replica with `bin/ci-runner <app> reset N`, where `N` is the current replica
  count (e.g. `reset 2` when scaled to two; the default is 1 or `CI_RUNNER_REPLICAS`), or
  `down` then `up N`. Old bogus empty directories Docker created under
  `/home/runner/_work` in dind's container layer are removed with the old container and,
  once the mount exists, shadowed by the volume.

```
ci-runner/
  images/base/Dockerfile      # stack-agnostic: actions runner, docker CLI, tool cache, tzdata, python3
  images/rails/Dockerfile     # + postgresql-client, chromium, ruby build deps   (kyra, pamm, postcard)
  images/expo/Dockerfile      # + Node, watchman, …  (cooldown)  — STUB
  images/godot/Dockerfile     # + Godot + export templates  (riftling, terminal-ai)  — STUB
  compose.yaml                # parameterized runner+dind pair
  entrypoint.sh               # generic ephemeral registration (baked into base)
  bin/ci-runner               # launcher
  apps/<app>.env              # per-app: REPO_OWNER, REPO_NAME, STACK, RUNNER_LABELS, RUNNER_NAME
  apps/<app>.secret.env       # per-app PAT (gitignored)
```

## Prerequisites

- **Docker Desktop** running. **≥ 8 GB** memory for heavy stacks (Rails
  `supabase-parity` ~10 containers, `system-test` headless Chromium).
- A **fine-grained GitHub PAT** per app, scoped to that app's repo with
  **Administration: Read and write** (to mint runner registration tokens).

## Sizing & resource limits

Every pair (runner + dind) runs in the **one shared Docker Desktop VM**, so max concurrent
jobs across all apps == total registered pairs — there is no cross-app semaphore. That VM also
hosts the always-on containers (harness-db, each app's dev stack, agent workloads), which
already consume several GB. On an **8-CPU / 16 GB VM** the realistic safe steady state is
**one heavy Rails CI job at a time**; two concurrent heavy Rails pairs (e.g. a postcard and a
pamm job at once) oversubscribe the VM, it swaps, and starved runner agents miss their GitHub
heartbeat — surfacing as **"The self-hosted runner lost communication with the server"** (a
job-level failure that spares light jobs and strikes heavy Ruby/Node steps). Keep each Rails
app at **1 pair**, and for reliable concurrency raise the VM to **≥ 24 GB** (Docker Desktop →
Settings → Resources → Memory; only if the Mac has ≥ 32 GB physical).

The per-pair ceilings below bound a **single runaway/leaky job** so it can't consume the whole
VM and take every co-tenant runner down with it — they are *not* a substitute for enough VM
RAM to fit the concurrency you run. Defaults are Rails-sized and deliberately generous so they
don't clip a real job (dind hosts the job's `services:` — for kyra the ~10-container
supabase-parity stack). Override per app in `apps/<app>.env`; if a real job OOMs, raise that
app's value rather than lowering the default:

| var           | default | caps                                    |
|---------------|---------|-----------------------------------------|
| `RUNNER_MEM`  | `4g`    | runner memory (rspec + Chromium)        |
| `DIND_MEM`    | `5g`    | dind memory (job `services:` + builds)  |
| `RUNNER_CPUS` | `2.5`   | runner CPUs                             |
| `DIND_CPUS`   | `1.5`   | dind CPUs                               |

Expo/godot pairs set lighter values (`RUNNER_MEM=2g`, `DIND_MEM=1g`, `*_CPUS` 1.5/1) in their
env. `CI_RUNNER_REPLICAS` in `apps/<app>.env` sets the default pair count for `up`/`reset`
(kyra is pinned to `1`).

Changing a limit takes effect when the pairs are **recreated**. To apply it — or to scale an
app **down** (e.g. kyra 2 → 1) — use `bin/ci-runner <app> reset N` (or `down` then `up N`).
A plain `up N` is additive and never recreates a container: it builds the image, creates or
starts only the missing pairs in `1..N`, leaves existing pairs running on their current image
and config, and leaves any pair above `N` alone. `up` is therefore safe while a job is
running; `reset` is the command that stops jobs.

### Auto-scaling (`CI_RUNNER_MIN` / `CI_RUNNER_MAX`)

Set both in `apps/<app>.env` (e.g. `CI_RUNNER_MIN=1`, `CI_RUNNER_MAX=2`) — or open the app
tab in the dashboard and use **Autoscale…**, which edits the same two keys in the env file
(with the same loopback + `X-Runner-Dashboard-Action` guard) — to let
`bin/runner-dashboard` reconcile the app's pair count on every poll (default 15s):

```
desired = clamp(max(busy pairs, active jobs) + queued jobs, CI_RUNNER_MIN, CI_RUNNER_MAX)
```

- Capacity counts only **running** runner+dind pairs: a stopped/exited pair is not live
  capacity and is never chosen as a scale-down target. Demand counts only self-hosted jobs
  whose labels can match this app's runners.
- **Scale up** runs the additive `bin/ci-runner <app> up N` (missing pairs only; running
  pairs are untouched, and stopped pair containers are started). It skips the image build
  when pair containers already exist, so a scale-up burst does not depend on the registry.
  A 30s cooldown limits retries.
- **Scale down** stops the highest-numbered running pair once it has been idle for 5
  minutes, through `bin/ci-runner <app> down-pair N`. That command refuses unless GitHub
  reports the runner idle and no local `Runner.Worker` is running. A job assigned in the
  tiny window between that check and `compose down` can still be interrupted; the race is
  narrow but not atomic.
- `CI_RUNNER_MAX` enables autoscaling (1–20); `CI_RUNNER_MIN` defaults to 1 and must be
  `<= CI_RUNNER_MAX`. Apps without `CI_RUNNER_MAX` stay manual. Any GitHub read error,
  Docker collection error, stale snapshot, or unconfigured app skips reconciliation; an
  invalid autoscale config raises a dashboard warning.
- The controller lives in the always-on `runner-dashboard` process; `--no-autoscale` disables
  it for a run. While an app is autoscaled, manual `down`/`reset` are corrected on the next
  poll (at least `CI_RUNNER_MIN` stays up) — remove the config to take it out of autoscale.
- Size `CI_RUNNER_MAX` to the Docker VM RAM. The min pair stays warm; extra pairs exist only
  while there is queued/running work.

> Runners register with `--disableupdate`, so they never self-update off the version baked in
> `images/base/Dockerfile` (currently 2.335.1). Bump that pin and rebuild periodically, or
> GitHub may eventually refuse jobs from a too-old runner.

### When a starved runner goes silently offline

The same oversubscription has a second, quieter failure mode. A starved runner can miss its
GitHub heartbeat, GitHub drops its session server-side, and the runner keeps long-polling a dead
registration — so `docker ps` shows it up and GitHub may still show it *online*, while it silently
takes no jobs. Two shapes, both observed:

- **Silent-dead** — no error is logged at all; the listener just stops receiving work. On
  2026-07-21 the kyra runner listened from 22:31Z, first logged an error at 23:22Z, and only
  recovered at 23:33Z when the restart re-registered it — **~1h effectively offline**.
- **Retry-loop** — it notices (`Retrying until reconnected.` / `listener exit with retryable
  error, re-launch runner in 5 seconds.`) and `run.sh` relaunches the listener *in place* against
  the dead session. On 2026-07-19 the ephemeral runner looped this way 23:33Z → 02:09Z, **~2.5h**.

Because the runner never *exits*, `restart: always` never re-registers it. `entrypoint.sh` now runs
a **liveness watchdog** that bounds both to minutes: when the runner is idle (no job in flight) and
either shows a persistent disconnect or has simply sat idle past `RUNNER_IDLE_MAX_SECONDS`, it ends
`run.sh` so the EXIT trap deregisters and the restart mints a *fresh* registration — which succeeds
where an in-place relaunch against a dropped session cannot. It only ever acts while idle; a job in
flight always stands it down, so it cannot fail a running job.

| var                      | default | effect                                                               |
|--------------------------|---------|----------------------------------------------------------------------|
| `RUNNER_IDLE_MAX_SECONDS`| `900`   | force a fresh re-register after this long idle with no job (`0` off) |
| `RUNNER_WATCH_INTERVAL`  | `30`    | watchdog poll interval (seconds)                                     |

Override per app in `apps/<app>.env`, same as the sizing ceilings.

This bounds the **symptom**. The **cause** is VM RAM (above): raise the VM to ≥ 24 GB or keep fewer
always-on apps, and the starvation that drops the session in the first place goes away.

## Run runners for an app

```bash
cd ci-runner
cp apps/secret.env.example apps/kyra.secret.env    # paste the PAT into GITHUB_PAT
bin/ci-runner kyra up 2                             # build base+rails once, start 2 parallel pairs
```

Verify on GitHub → the app repo → Settings → Actions → Runners (`kyra-mac-runner-1/2`,
Idle). Manage with:

```bash
bin/ci-runner kyra status | logs [i] | down
bin/ci-runner kyra up 3        # add pairs without touching running ones (size N to RAM; each pair carries its own dind + job containers)
bin/ci-runner kyra down-pair 2 # stop one idle pair (refuses if GitHub reports it busy)
bin/ci-runner kyra reset 2     # clean recovery: down → clear stale GitHub registrations → up
```

Use **`reset`** if runners get stuck after a restart/cutover (containers up but
unregistered, or jobs failing mid-run): reusing the same runner names triggers GitHub
"session already exists" conflicts, and `reset` clears them and re-registers fresh.

The app's `ci.yml` jobs must target the app's labels, e.g.
`runs-on: [self-hosted, linux, kyra]`.

## Runner status dashboard

`bin/runner-dashboard` starts a local web dashboard covering **every**
configured app and its runner pairs at once — Docker containers, dind health, the
local runner lifecycle, GitHub registrations, active/queued self-hosted jobs, and
live CPU/memory usage — plus an **Archive** tab for the shared Linear ticket
archiver and per-app runner recovery actions:

```bash
cd ci-runner
bin/runner-dashboard                  # http://127.0.0.1:8787/ (Ctrl-C to stop)
bin/runner-dashboard --port 9000      # different port
bin/runner-dashboard --interval 30    # slower background poll (default 15s)
bin/runner-dashboard --once           # one JSON snapshot to stdout, then exit
bin/runner-dashboard --no-autoscale   # disable CI_RUNNER_MIN/MAX reconciliation
```

The **Archive** tab and each app tab's **Runner actions** are the action surfaces.
All actions run validated argv (no shell), and are disabled unless the server binds
loopback and receives a same-origin JSON `POST` with the
`X-Runner-Dashboard-Action: 1` header. It binds `127.0.0.1` by default and never puts
PATs, Linear keys, or other secrets in the page or JSON.

The UI has an **Overview** tab (summary, alerts, and app status tiles), a **Project**
drop-down that selects each app (deep-linkable via `#/app/<app>`), and an **Archive**
tab (`#/archive`). Status auto-refreshes every 5s from `/api/status`; the background
poller refreshes the snapshot every `--interval` seconds and keeps the previous
snapshot (marked stale) if collection fails. Apps with autoscaling configured show an
`autoscale MIN–MAX` badge (or a misconfiguration warning).

The dashboard process also runs the **autoscaler** for apps that set
`CI_RUNNER_MIN` / `CI_RUNNER_MAX` (see *Auto-scaling* above); `--no-autoscale` turns it off.

Data sources and requirements:

- **Docker** (`docker inspect` / `docker stats` / a read-only `docker exec` into the
  runner to read `/home/runner/_run.log` and check for `Runner.Worker`) — pair
  discovery comes from the `com.docker.compose.project` label.
- **GitHub** — prefers an authenticated `gh api` (it has the Actions read access
  needed for runs/jobs); if `gh` is unavailable, the per-app `*.secret.env`
  `GITHUB_PAT` is used as a fallback for the runner list only, and runs/jobs show
  as unavailable with a visible error.
- Apps without a `apps/<app>.secret.env` are shown as not configured (GitHub
  checks skipped) rather than failing the poll.

Alerts call out the states that matter operationally: a running container whose
GitHub registration is offline or not registered, a local listener that is
`disconnected`/retrying (the silent-dead state above), unhealthy/stopped dind,
restarting/exited containers, GitHub-busy vs local-busy mismatches, queued jobs
exceeding online idle runners, configured apps with no pairs, and data-source errors.

**Job logs:** in an app tab, click **View logs** next to an active job (or a pair's
current job) to open a log lightbox modal (close with the × button, Escape, or by
clicking the backdrop). The **Latest run** section also lists that run's jobs
(skipped jobs omitted) with **View logs** buttons, so completed output can be read
locally instead of opening GitHub. While the job is running the server reads the
runner's masked web-console log pages from `/home/runner/_diag/pages` — live output
such as setup and test steps — via `GET /api/jobs/<app>/<job_id>/log`; the modal
auto-refreshes every 2s with optional follow-tail. After the job completes (or if
the runner is gone) it falls back to the GitHub Actions job log via `gh api`. Output
is capped to the last 256 KiB; GitHub links are kept for opening the job/run on
GitHub. (Steps whose own stdout is buffered may only appear once they flush or finish.)

**Archive tab (Linear tickets):** runs `script/archive_done_linear_tickets.rb` with
form filters for team key(s), project name(s)/ID(s), closed states (Done / Canceled /
Duplicate), threshold, keep, and archive-all. The flow is **preview, then confirm**:
*Dry run (preview)* shows the exact output and ticket list; *Archive…* is enabled only
after a matching successful preview and opens an inline confirmation before running.
The server requires `confirm: true` for non-dry-run requests and only passes `--yes`
for a confirmed whole-workspace `--all`. Runs execute in the background with live
output (redacted, capped to the last 256 KiB), recent-run history (last 10, in memory),
and cancel support. Endpoints: `GET /api/actions/archive`,
`POST /api/actions/archive/runs`, `GET /api/actions/archive/runs/<id>`,
`POST /api/actions/archive/runs/<id>/cancel`. `LINEAR_API_KEY` is read from the
server's environment or, if absent, the archiver asks your login shell for it — set
`SHELL` in a LaunchAgent environment if you rely on `~/.zshrc` (e.g. `SHELL=/bin/zsh`).

**Runner actions (app tabs):** each app tab has **Reset runners…**, **Scale up…**,
**Bring down…**, and **Autoscale…** controls, plus a **Reset runners…** button in each
pair's recovery row. **Autoscale…** opens a dialog to enable/disable autoscaling and set
`CI_RUNNER_MIN`/`CI_RUNNER_MAX` (1–20, min ≤ max); it writes the app's env file through
`POST /api/autoscale/<app>` (same loopback/origin/header guard) and the change applies on
the next collector poll.
They run `bin/ci-runner <app> reset <N>`, `up <N>`, or `down` in the background with
live output (redacted, capped to the last 256 KiB), cancel support, and one in-flight
runner action per app. The confirm dialog shows the exact command and prefills `N` with
the app's current pair count; you can change it (1–20). **Scale up…** (`up`) is additive:
it adds missing pairs and never stops or recreates existing ones, so it is allowed while
jobs are running. `reset` and `down` stop running jobs: if any pair for the app is busy the
server rejects them with 409 unless `force: true`, and the dialog requires checking
**Force** to confirm terminating the job. Endpoints: `GET /api/actions/runner`,
`POST /api/actions/runner/runs`, `GET /api/actions/runner/runs/<id>`,
`POST /api/actions/runner/runs/<id>/cancel`.

## Add an app

1. `apps/<app>.env` — `REPO_OWNER`, `REPO_NAME`, `STACK` (rails|expo|godot),
   `RUNNER_LABELS`, `RUNNER_NAME` (name prefix).
2. `cp apps/secret.env.example apps/<app>.secret.env` and set its PAT.
3. Make the app's `ci.yml` target the labels, then `bin/ci-runner <app> up N`.

## Add a stack

Add `images/<stack>/Dockerfile` (`FROM ${BASE_IMAGE}`, add the stack's toolchain),
then set `STACK=<stack>` in the app configs that use it. The `rails` image is the
worked example; `expo`/`godot` are stubs to fill against those apps' workflows.

## Security

**A job is root on this VM, by design.** Read that before anything else here. `runner` has
NOPASSWD sudo (parity with hosted runners), and `DOCKER_HOST` is an *unauthenticated,
privileged* Docker daemon sharing the runner's network namespace. A job step needs no sudo
to do this:

```
docker run --rm --privileged alpine sh -c "mount /dev/vda1 /mnt; ls /mnt/docker"
```

That reaches the host VM's `/var/lib/docker`: every pair's writable layer, and the image
layer store. So a job can reach **the other apps' pairs**, and can plant into the images
later containers are built from — which is why recreating a container, or `reset`, would
not evict it. Treat every pair as fully trusted with the whole VM and with every repo whose
PAT is on it. Runner "ephemerality" is a *registration* property; it is not a sandbox, and
no in-container mitigation makes it one. See VEN-1339.

What limits the blast radius today is that the repos are **private and single-owner**, so
there is no fork-PR path — a hostile job needs a compromised dependency (a gem executing
during `bundle install`), a compromised action, or a compromised collaborator.

Given that, the rest is hygiene rather than defence:

- **The PAT is in plain container env**, not an Actions secret, so no log masking applies —
  a `run: env` step prints it. It is currently the *same* token across kyra/pamm/postcard/
  ephemeral, each with `Administration: Read and write`, so any job on any pair holds admin
  on all four repos. Splitting it into four scoped PATs is VEN-1307.
- **State deliberately survives a job**, so don't read "ephemeral" as isolation:
  - `bundle-cache` is a persistent per-pair volume, and warming it is the whole point.
    Bundler does not prune it unless asked (`bundle clean`), so superseded gem versions
    stay resident; a job that poisons the cache poisons later jobs on that pair until it
    is removed by hand.
  - `dind-storage` persists the nested image cache. `entrypoint.sh` force-clears dind's
    containers and volumes each cycle, so a *job's* services don't survive — but the
    images do.
  - The runner container is restarted, never recreated, so its filesystem carries over.
    `entrypoint.sh` clears `/tmp` and `_diag` each cycle; `_work/` is kept deliberately
    (warm checkout + tool cache) and now lives in the shared `runner-work` volume, so it
    also survives `down`/`reset`. `entrypoint.sh` prunes stale top-level workspace dirs
    and `_work/_temp`, but a job that wedges the current checkout or the `_tool`/`_actions`
    caches poisons that pair until the volume is removed
    (`docker volume rm <project>_runner-work`) — a second cause of "stuck runners" besides
    the GitHub-side session conflicts.
  - `runner-work` is mounted in **both** `runner` and `dind`, so the job's nested daemon
    can bind-mount the checkout. That is scoped to `/home/runner/_work` and does not
    widen the pair's existing trust boundary: a job already has root and an unauthenticated
    privileged dind (above), and `_work` holds only the checkout and tool/action caches.

**Do not put an `ANTHROPIC_API_KEY` (or any cross-app secret) on this VM.** The
adversarial-review merge gate (VEN-1526, `ci-review/`) needs an Anthropic key but
runs on GitHub-hosted `ubuntu-latest`, not on this self-hosted pair, precisely
because a job here is root with an unauthenticated privileged dind: a co-tenant
job could read another pair's container env, so a key placed here would be
exposed to every app's jobs. The review needs no Rails toolchain anyway — see
[docs/runbooks/ci-adversarial-review.md](../docs/runbooks/ci-adversarial-review.md).

See [docs/runbooks/self-hosted-ci-runner.md](../docs/runbooks/self-hosted-ci-runner.md).
