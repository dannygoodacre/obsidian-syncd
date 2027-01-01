# obsidian-syncd

Self-hosted sync for an Obsidian vault: a single Go binary backed by SQLite, plus an Obsidian plugin. Built for one user's devices over Tailscale.

## Status

In development, not yet usable.

| Component | State |
|---|---|
| Server: store (M1) | Done |
| Server: HTTP API (M2) | Done |
| Server: config, shutdown, GC ticker (M3) | Done |
| Plugin: settings and Test connection (P1) | Done |
| Plugin: pull (P2) | Done |
| Plugin: push, conflicts and automatic sync (P3) | Done |
| Plugin: first link and hardening (P4) | In progress |

## Repository layout

```
specs/      the specs: api.md (shared contract), server.md, plugin.md
server/     Go server (module root)
CLAUDE.md   instructions for coding agents working in this repo
```

## Development

The server needs the Go version in `server/go.mod`.

```sh
cd server
go test ./...
```

CI runs `gofmt`, `go vet` and `go test -race` on every pull request.

## Running the server

### Build

There are no release binaries. Build from source with the Go version in `server/go.mod`:

```sh
cd server
go build -o syncd ./cmd/syncd
```

To build for another machine, name its system and turn off cgo, so the binary doesn't depend on this machine's C library:

```sh
CGO_ENABLED=0 GOOS=linux GOARCH=amd64 go build -o syncd ./cmd/syncd
```

### Generate a token

```sh
openssl rand -hex 32
```

The plugin needs the same token.

### Configure

syncd is configured with environment variables. Only `SYNC_TOKEN` is required.

| Var | Default | Notes |
|---|---|---|
| `SYNC_ADDR` | `127.0.0.1:8080` | Listen address |
| `SYNC_DB` | `./vault.db` | SQLite file path |
| `SYNC_TOKEN` | none (required) | At least 32 bytes, no whitespace |
| `SYNC_MAX_BYTES` | `52428800` (50 MiB) | Max upload size |
| `SYNC_BLOB_RETENTION` | `720h` | How long unreferenced blobs are kept before GC deletes them |
| `SYNC_SHUTDOWN_TIMEOUT` | `10s` | How long shutdown waits for in-flight requests |

Durations use Go's `time.ParseDuration` format (`90m`, `720h`). An invalid value stops syncd at startup with exit code `2` and a message naming the variable.

Each upload is held in memory while it's written, so `SYNC_MAX_BYTES` is also roughly the RAM one upload can use. There's deliberately no upper limit, so size it to your machine.

To try it out:

```sh
SYNC_TOKEN=<token> ./syncd
curl http://127.0.0.1:8080/healthz   # ok
```

### Run as a service

[`install.sh`](server/deploy/install.sh) installs syncd as a systemd service ([unit file](server/deploy/syncd.service)). It needs Linux with systemd; `--help` lists its options. It runs as a dedicated `syncd` user, keeps the database in `/var/lib/syncd`, and logs to journald. After building, from the root of the repo:

```sh
sudo server/deploy/install.sh
sudo cat /etc/syncd.env   # the token, for the plugin
journalctl -u syncd -f    # the logs
```

The first run generates the token and writes it to `/etc/syncd.env`, which only root can read. To use an address other than `127.0.0.1:8080`, run it as `sudo SYNC_ADDR=127.0.0.1:9000 server/deploy/install.sh`. To change a setting later, edit that file and run `sudo systemctl restart syncd`.

To upgrade, build the new version and run the script again. It keeps the token, settings and database.

To install on another machine, copy the binary and the `server/deploy` folder there, and pass the binary's path to the script.

### Expose on the tailnet

syncd listens on `127.0.0.1` only. Tailscale Serve proxies it to your tailnet over HTTPS:

```sh
sudo tailscale serve --bg 8080
```

The [Tailscale docs](https://tailscale.com/kb/1242/tailscale-serve) say only `http://127.0.0.1` targets are supported, which is syncd's default. `--bg` keeps the config across reboots. syncd is then at `https://<host>.<tailnet>.ts.net`.

If the machine already serves something else over HTTPS (port 443), give syncd its own port instead, so it doesn't replace that service. syncd is then at `https://<host>.<tailnet>.ts.net:8443`:

```sh
sudo tailscale serve --bg --https=8443 8080
```

To check the config, or to turn off only syncd's part of it:

```sh
tailscale serve status
sudo tailscale serve --https=443 off    # or --https=8443, whichever port syncd uses
```

`tailscale serve reset` removes every Serve config on the machine, including other services'.

### Back up

[`backup.sh`](server/deploy/backup.sh) makes a consistent copy of the database with `VACUUM INTO` while syncd keeps serving writes, and gives it to [restic](https://restic.net), which encrypts it and sends it off the machine. A [systemd timer](server/deploy/syncd-backup.timer) runs it every 6 hours. It keeps every backup for 7 days, then 4 weekly and 12 monthly ones. It needs `sqlite3` and `restic` 0.14 or newer.

1. Create somewhere to store the backups, in any [storage restic supports](https://restic.readthedocs.io/en/stable/030_preparing_a_new_repo.html). For Backblaze B2, create a private bucket with the lifecycle setting "Keep only the last version of the file", because B2 otherwise keeps, and charges for, the data restic deletes. Then create a read and write key for that bucket only.

2. Write the repository's address, a new password and the keys to `/etc/syncd-backup.env`, which only root can read:

   ```sh
   sudo install -m 0600 /dev/null /etc/syncd-backup.env
   sudoedit /etc/syncd-backup.env
   ```

   ```
   RESTIC_REPOSITORY=s3:https://<endpoint>/<bucket>
   RESTIC_PASSWORD=<a long random password>
   AWS_ACCESS_KEY_ID=<key ID>
   AWS_SECRET_ACCESS_KEY=<key>
   ```

   > [!WARNING]
   > Keep a copy of this file somewhere other than the server, such as a password manager. Without the restic password, nobody can read the backups.

3. Create the repository:

   ```sh
   sudo bash -c 'set -a; . /etc/syncd-backup.env; restic init'
   ```

4. Install the script and the timer, and run the first backup:

   ```sh
   sudo install -m 0755 server/deploy/backup.sh /usr/local/bin/syncd-backup
   sudo install -m 0644 server/deploy/syncd-backup.service server/deploy/syncd-backup.timer /etc/systemd/system/
   sudo systemctl daemon-reload
   sudo systemctl enable --now syncd-backup.timer
   sudo systemctl start syncd-backup
   ```

Nothing alerts you when a backup fails, so check from time to time:

```sh
systemctl status syncd-backup          # how the last run ended
journalctl -u syncd-backup --since -7d # the logs, including the database size
sudo bash -c 'set -a; . /etc/syncd-backup.env; restic snapshots'
```

Don't use `sqlite3 .backup` instead: under steady writes it can restart indefinitely, and a killed run can leave a file that passes `PRAGMA integrity_check` but has no tables.

### Restore

1. Fetch the latest backup, or name a snapshot from `restic snapshots` in place of `latest`:

   ```sh
   sudo bash -c 'set -a; . /etc/syncd-backup.env; restic restore latest --target /root/syncd-restore'
   ```

2. Stop syncd: `sudo systemctl stop syncd`.
3. Replace the database with the backup, and delete any leftover `-wal` and `-shm` files so they aren't applied to the restored copy:

   ```sh
   sudo install -m 0600 -o syncd -g syncd /root/syncd-restore/var/cache/syncd-backup/vault.db /var/lib/syncd/vault.db
   sudo rm -f /var/lib/syncd/vault.db-wal /var/lib/syncd/vault.db-shm
   ```

4. Give the restored database a new epoch, so devices can tell it is a different history:

   ```sh
   sudo -u syncd sqlite3 /var/lib/syncd/vault.db "UPDATE meta SET epoch = lower(hex(randomblob(16)))"
   ```

5. Start syncd: `sudo systemctl start syncd`, then delete `/root/syncd-restore`.

> [!WARNING]
> Don't skip step 4. Without a new epoch, a device can tell that the server was restored only while its cursor is ahead of the server's seq. Usually that's just the first device to sync, and the others silently miss edits. If you forgot it, stop syncd, do step 4 and start it again: every device then asks.

Anything written after the backup is gone from the server, but not from your devices. At its next sync, each device sees the new epoch and asks before it combines its files with the server's. Nothing syncs on that device until you choose **Combine**; "Sync now" asks again if you closed the dialog. Then:

- Files that only one side has are copied to the other.
- Where the two differ, the server's version keeps the name, and the device's is saved beside it as a conflict copy.
- Files you deleted after the backup come back, since the restored server still has them.
- Files the restored server has recorded as deleted stay on the device but aren't synced until you choose, in a second dialog, to keep and upload them or delete them there. "Show sync status" lists the ones that wait.

This needs a plugin newer than 0.6.0. With 0.6.0 or older, sync pauses after a restore.

To get back one note without restoring the server, do step 1 and then:

```sh
sudo sqlite3 /root/syncd-restore/var/cache/syncd-backup/vault.db "SELECT writefile('Note.md', data) FROM files JOIN blobs USING (hash) WHERE path = 'Folder/Note.md'"
```

## How this is built

This project is a deliberate exercise in spec-driven development with a coding agent (Claude Code).

1. **Spec first.** Behaviour is defined in `specs/` before code is written: data model, invariants, HTTP contract and Given/When/Then acceptance tests. The API contract lives apart from the component specs, because both the server and the plugin depend on it.
2. **Tickets from the spec.** Each milestone is broken into GitHub issues that quote the spec sections they implement. Anything the spec doesn't answer is raised as a question for the human, not guessed by the agent, and the answer is written back into the spec.
3. **The human decides, the agent builds.** The agent writes code, tests, CI and docs. Every open question about behaviour goes to the human, and the agent doesn't guess. Reviews are done by running the code in a scratch copy rather than by reading it. M1 (the store) was written by hand. From M2 on, the agent writes the code.
4. **Verification as the gate.** Every invariant and acceptance test maps to at least one Go test against a real SQLite database, and CI must pass before merge.
5. **Small, conventional PRs.** One concern per PR, conventional commit titles, and release-please for versioning.

The rules the agent follows are in [CLAUDE.md](CLAUDE.md).

## License

[MIT](LICENSE)
