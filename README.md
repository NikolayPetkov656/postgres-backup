# Postgres Backup

**A backup is real only once it has been restored.** This one restores itself.

```
Postgres → dump → encrypt → storage → prune → test restore → alert
```

| | |
|---|---|
| **Safe** | Encrypted before it leaves the server |
| **Small** | Only changes are stored |
| **Bounded** | 7 daily, 4 weekly, 6 monthly |
| **Proven** | Weekly restore into a throwaway database |
| **Loud** | Alerts on failure and on silence |
| **Portable** | Hetzner or AWS: one setting |

## Start

Needs Docker, beside Postgres.

**Hetzner:** enable SSH on the Storage Box, add your public key.

**AWS:** create an S3 bucket and an access key; use the S3 lines in `.env`. Skip the `ssh` steps.

```bash
cp .env.example .env                  # fill in
cp ssh/config.example ssh/config      # Hetzner only; add id_ed25519
ssh-keyscan -p 23 HOST > ssh/known_hosts
docker compose up -d --build
docker compose exec backup pgb run    # first backup, now
docker compose exec backup pgb verify # prove it
```

Fill in `.env`:

| Setting | Value |
|---|---|
| `PG_MAJOR` | Production version: `SELECT version();` |
| `DB_NETWORK`, `PGHOST` | Docker network and container name of Postgres |
| `PGUSER`, `PGPASSWORD`, `DATABASES` | A superuser login; what to back up |
| `RESTIC_REPOSITORY` | Where backups go |
| `RESTIC_PASSWORD` | New, long, random. Save a copy elsewhere |
| `PING_URL` | Alert link from healthchecks.io |

## Use

`docker compose exec backup pgb …`

| Command | Does |
|---|---|
| `run` | Back up; test restore on verify days |
| `verify` | Test restore now |
| `list` | Show backups |
| `restore DB NEW_NAME [SNAPSHOT]` | Restore beside the original. Never overwrites |
| `globals` | Print roles |

## Recover

**Bad data:** `restore app app_restored`, check, swap names.

**Lost server:** new empty Postgres, same `.env`, then:

```bash
docker compose run --rm -T backup globals > roles.sql   # apply with psql; "postgres already exists" is fine
docker compose run --rm backup restore app app
```

## Rules

1. Keep `RESTIC_PASSWORD` outside the server. Lost key, lost backups.
2. Turn on storage snapshots. A hacked server can delete its own backups.
3. Store in another location.
4. `PG_MAJOR` matches production.

## Limits

- Up to one day of data can be lost. Need less: pgBackRest.
- Test restores need free disk the size of the database.
- S3 buckets must exist first.
- Postgres extensions must be added to the `Dockerfile`.

## Test

`bash test/run.sh` — loses data on purpose, brings it back.
