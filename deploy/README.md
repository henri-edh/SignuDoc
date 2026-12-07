# Deploying this copy to the server

This fork is the source of truth for the internal SignuDoc install on `llm1`
(`https://signudoc.flightscope.co.za`). It is not deployed by Vercel; it is
built and started on the server itself by GitHub Actions.

The loop, which is [upstream's update
section](https://github.com/NYLLON-SOFTWARE/SignuDoc/blob/main/docs/self-hosting.md#keep-your-install-up-to-date)
with the Vercel half replaced by `deploy/deploy.sh`:

```
NYLLON-SOFTWARE/SignuDoc release
   │  .github/workflows/update-signudoc.yml  (weekly Monday, or Run workflow)
   ▼
merge into main of this fork  ──►  .github/workflows/deploy-signudoc.yml
   │                                        │  self-hosted runner on llm1
   │                                        ▼
   │                                deploy/deploy.sh
   │                                  snapshot db + data + .env
   │                                  build signudoc:<commit>
   │                                  docker compose up -d --wait
   │                                  poll the app, roll back if silent
   ▼
https://signudoc.flightscope.co.za
```

`SIGNUDOC_AUTO_MERGE=1` is set as a repository variable, so a release that
merges cleanly goes straight into `main` and is deployed without anyone
pressing anything. A release that clashes stops the update run instead and
lists the files.

## What lives here, and what does not

| Path | Purpose |
|---|---|
| `deploy/Dockerfile` | production image; upstream ships none |
| `deploy/docker-entrypoint.sh` | `db/migrate.mjs`, then `next start` |
| `deploy/docker-compose.yml` | the real stack: app + Postgres, loopback `127.0.0.1:3210` |
| `deploy/deploy.sh` | snapshot, build, swap, health check, roll back |
| `.github/workflows/deploy-signudoc.yml` | runs `deploy.sh` on push to `main` |
| `.dockerignore` | keeps `.git`, `node_modules`, `e2e` out of the build |

Not in this repository, on purpose: `.env` (secrets, `BETTER_AUTH_SECRET`,
Resend key), `data/` (PDFs, sealed copies, the seal key), the Postgres volume
`signudoc-db`, `/etc/ssl/signudoc*` and the Apache vhost. Those are the
install's, and stay on the host at `/home/henri/repos/signudoc`.

## The runner

A self-hosted GitHub Actions runner on `llm1`, installed as a service:

```bash
sudo systemctl status  actions.runner.henri-edh-SignuDoc.llm1-signudoc.service
journalctl -u actions.runner.henri-edh-SignuDoc.llm1-signudoc.service -f
```

It is labelled `signudoc` (and `llm1`), which is what the workflow's
`runs-on` asks for. It runs as `henri`, who is in the `docker` group.

Because this repository is public, the workflow deliberately triggers on
`push` to `main` and `workflow_dispatch` only — never `pull_request`, so a
pull request from a fork cannot execute on the server that holds signed
documents. Do not add a `pull_request` trigger to it.

## Deploying by hand

```bash
cd /home/henri/actions-runner-signudoc/_work/SignuDoc/SignuDoc   # or any checkout of main
./deploy/deploy.sh
```

Overridable with environment variables: `SIGNUDOC_ENV_FILE`,
`SIGNUDOC_DATA_DIR`, `SIGNUDOC_BACKUP_DIR`, `HEALTH_URL`, `HEALTH_TIMEOUT`.

## When something goes wrong

- **The run is red, the site is fine.** A failed build or a failed health
  check puts the previous image back before exiting, so the site keeps
  serving the version it had. Read the run's log; nothing was left half-done.
- **The site is down.** `./deploy/deploy.sh` again, or put the previous image
  back by hand:
  `SIGNUDOC_IMAGE=signudoc:<previous commit> docker compose -f deploy/docker-compose.yml --project-directory . --env-file /home/henri/repos/signudoc/.env up -d`
- **Migrations.** They are forward-only: rolling the image back does not roll
  the schema back. Every deploy writes
  `/home/henri/backups/signudoc/pre-deploy-<stamp>/{db.dump,data.tar.gz,env.bak}`
  first; restoring that by hand is the way to go back across a schema change
  (see `README-DEPLOY.md` in `/home/henri/repos/signudoc`).

## The one local patch

`src/lib/auth/server.ts` adds `EXTRA_TRUSTED_ORIGINS` (comma separated) to
Better Auth's trusted origins, so sign-in works over the tailnet name
`llm1.vaquita-beaver.ts.net` and the short name `signudoc`, not only `APP_URL`.
Upstream has no such setting; every other origin is still refused with
`INVALID_ORIGIN`.

It sits in `trustedOrigins` in `betterAuth({...})`, after the
`resolveDeploymentOrigins(env)` loop. If a release ever changes those lines,
the update run stops and lists this file instead of guessing — re-apply the
patch by hand, then merge.
