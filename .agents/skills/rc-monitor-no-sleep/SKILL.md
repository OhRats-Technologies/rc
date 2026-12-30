---
name: rc-monitor-no-sleep
description: Never sleep-poll when waiting on builds, deploys, CI, or remote state. Use native blocking watchers, server-side monitor scripts, or scheduled automations, and resume on the completion notification. Load whenever a task involves waiting for anything external.
---

# No Sleep-Polling: Monitor, Don't Nap

Incident (2026-12-30): an agent ran `sleep 240; ssh coolify ...` in the
foreground to wait out a Coolify deployment. The turn blocked for minutes,
did no useful work, and the user had to correct it. Waiting is a monitoring
problem, not a shell problem.

## The rule

**Never** use local `sleep` (or a local loop containing `sleep`) in agent
orchestration to wait for external state: deployments, CI runs, container
health, build completion, remote queues. This includes:

- `sleep 240; <check>` in the foreground
- `while ! <check>; do sleep 10; done` run locally
- repeatedly reading a background command's streaming output file
- re-issuing the same status query turn after turn

There is exactly one place a wait-loop may live: **on the side that owns the
state**, inside a monitor that exits once on a terminal condition.

## Approved patterns (pick the first that fits)

### 1. Native blocking watcher, backgrounded

Prefer the tool's own watch mode; run the shell call with `background: true`
and end your response. You are resumed automatically on completion.

```sh
gh run watch <run-id> --exit-status --interval 20   # GitHub Actions
docker wait <container>                             # container exit
gh release view <tag> ...                           # after the run ends
```

### 2. Server-side monitor script over SSH

When the state lives on a remote host (Coolify DB, docker, a service), put
the loop **there**. The local shell just blocks on `ssh` in the background
and prints one final result:

```sh
ssh coolify 'bash -s' <<'REMOTE'
for i in $(seq 1 60); do
  st=$(docker exec coolify-db psql -U coolify -d coolify -t -A -c \
    "select status from application_deployment_queues order by created_at desc limit 1;")
  case "$st" in finished|failed) break ;; esac
  sleep 20   # server-side: this is the state owner's clock, not the agent's
done
echo "DEPLOY_STATUS=$st"
docker ps --format "{{.Image}} {{.Status}}" | grep <app>
curl -fsS https://<host>/api/v1/health
REMOTE
```

Bound the loop (`seq 1 60` ≈ 20 min max) so a wedged deploy fails loud
instead of monitoring forever. Print the decisive facts once at the end:
terminal status, resulting artifact id (image tag/commit), health endpoint.

### 3. Scheduled automation

For waits longer than a build horizon, or check-backs at a wall-clock time,
schedule a one-off automation job (see the `automation` namespace) instead
of holding a shell open. It re-invokes you with the result.

### 4. Subagent / background shell

Delegate a long watch to a background shell call or subagent, then **stop
and end your response**. The completion notification is the trigger to
resume — never poll the output file, never sleep to "give it time".

## What is NOT covered by this rule

- Sleeps inside the product or test code under test (e.g. `time.sleep` in
  `node-e2e.py` waiting for a PTY echo, retry loops in shipped clients).
  Those are protocol timing, not agent orchestration.
- A server-side loop inside an approved monitor (pattern 2).
- The `--interval` refresh of a native watcher you did not write
  (`gh run watch`): that is the tool's own polling, run in background.

## When a monitor reports failure

Act on the terminal output immediately (read the deploy/CI logs server-side
in the same monitor style). Do not re-queue blindly: the 2026-12-30 deploy
failed on `python3: not found` in the lean-build image — the fix was a
one-line Dockerfile change found by reading the failure log, not by waiting
longer.
