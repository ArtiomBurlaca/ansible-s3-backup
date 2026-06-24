# Ansible Backup to S3

Backs up PostgreSQL databases (Docker `pg_dump`) and document folders to S3-compatible object storage.

**All real configuration stays on your machine** in a local `.env` file. The Git repository contains only scripts and `example.env` with placeholders.

## 1) Install dependencies

```bash
ansible-galaxy collection install -r requirements.yml
chmod +x run-backup.sh run-restore.sh
```

## 2) Create your local env file

```bash
cp example.env local.env
```

Edit the file and fill in:

- SSH target (`BACKUP_ANSIBLE_HOST`, `BACKUP_ANSIBLE_USER`)
- S3 credentials and bucket settings
- PostgreSQL containers, database names, users, passwords (`DB_N_*`)
- Document folder paths (`DOC_N_*`)

`local.env` is gitignored and must never be pushed to GitHub. For multiple servers, keep separate files (e.g. `server-a.env`, `server-b.env`) and pass the file name to the run script.

## 3) Run

Install cron + run backup:

```bash
./run-backup.sh
```

Use a specific env file:

```bash
./run-backup.sh server-a.env
```

Tags:

```bash
./run-backup.sh --tags install --skip-tags always
./run-backup.sh --tags backup --skip-tags always
```

Restore (destructive):

```bash
./run-restore.sh -e restore_confirm=true
```

## 4) What gets deployed to the server

When you run the playbook, Ansible reads your **local** env file and deploys:

| Server path | Purpose |
|---|---|
| `/etc/s3-backup/backup.env` | Config + secrets for the cron script (`0600`) |
| `/usr/local/sbin/s3-backup.sh` | Backup script (no secrets inside) |
| `/etc/cron.d/s3-backup` | Cron schedule |
| `/var/log/s3-backup-history.tsv` | Backup activity table (one row per upload operation) |
| `/var/log/s3-backup.log` | Errors only (not per-file output) |

### Backup log table

File: `/var/log/s3-backup-history.tsv`

Each completed operation writes **one row** (not one row per file):

| Column | Description |
|---|---|
| `started_at_utc` | Operation start (UTC) |
| `finished_at_utc` | Operation end (UTC) |
| `duration` | Elapsed time (`0h12m34s`) |
| `object_type` | `database` or `files` |
| `files_count` | `1` for a DB dump; number of uploaded files for a folder sync |
| `volume_mb` | Uploaded size in MB (2 decimals) |

Example after one cron run (2 databases + 2 document folders):

```text
started_at_utc          finished_at_utc         duration   object_type  files_count  volume_mb
2026-06-24T14:00:01Z    2026-06-24T14:02:10Z    0h2m9s     database     1            512.45
2026-06-24T14:02:10Z    2026-06-24T14:04:05Z    0h1m55s    database     1            89.12
2026-06-24T14:04:05Z    2026-06-24T14:52:30Z    0h48m25s   files        152340       38400.50
2026-06-24T14:52:30Z    2026-06-24T14:53:01Z    0h0m31s    files        0            0.00
```

View on the server:

```bash
column -t -s $'\t' /var/log/s3-backup-history.tsv | tail -20
```

To update server config after changing your local env file:

```bash
./run-backup.sh --tags install --skip-tags always
```

## 5) Repository layout

| File | In Git? |
|---|---|
| `example.env` | Yes — template with placeholders |
| `local.env` / other `*.env` | No — your local secrets |
| `run-backup.sh` | Yes — loads env and runs Ansible |
| `site.yml` | Yes — main playbook |
| `restore_latest_databases.yml` | Yes — restore playbook |
| `inventories/backup/` | Yes — generic inventory shell |

## 6) Operational notes

- Test restores regularly, not only backups.
- Use bucket lifecycle rules and encryption on the object storage side.
- Rotate S3 keys if they were ever committed or shared.
