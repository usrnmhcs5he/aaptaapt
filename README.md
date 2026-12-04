# aaptaapt

One bash script that patches a list of Ubuntu hosts over SSH from macOS (or Linux).

Applies to `aaptaapt.sh` v1.

## What it does

1. Reads the hosts from `ips.txt` (same folder as the script, one per line).
2. Connects to all hosts in parallel. A host that does not answer within 5 seconds is marked unreachable and skipped, so a dead machine never blocks the run.
3. Always runs `apt-get update` on every reachable host.
4. Lists the missing patches per host (package, installed version, new version, security flag).
5. Asks whether to upgrade. Only the full word `yes` or `no` is accepted.
6. After the upgrade it verifies every host and highlights failures per IP in red.
7. Lists the hosts that need a reboot and asks, again strictly `yes` or `no`, whether to reboot. With more than one host you can reboot all at once or decide host by host.
8. Waits for rebooted hosts to come back and prints a summary table.

## Requirements

- macOS with the stock tools (bash 3.2 and the built-in OpenSSH client). Nothing has to be installed.
- Password login needs OpenSSH 8.4 or newer on the Mac (macOS 12 Monterey and later). On older systems the script falls back to `sshpass` if it is installed.
- Targets: Ubuntu with `sshd`, reachable as `root` (or as another user with passwordless `sudo`, see `-u`).

## Usage

```bash
chmod +x aaptaapt.sh
```

```bash
./aaptaapt.sh
```

Run only against specific hosts, ignoring `ips.txt` for this run:

```bash
./aaptaapt.sh 192.0.2.10 192.0.2.11
```

| Option | Meaning | Default |
| --- | --- | --- |
| `-u USER` | SSH user. Non-root users need passwordless sudo. | `root` |
| `-p PORT` | SSH port | `22` |
| `-i FILE` | Private key file | ssh-agent and `~/.ssh` defaults |
| `-P` | Skip key login, ask for a password right away | off |
| `-f FILE` | Host list file | `ips.txt` next to the script |
| `-t SEC` | Connect timeout per host | `5` |
| `-j N` | Hosts handled in parallel | `20` |
| `-w SEC` | How long to wait for rebooted hosts (`0` = do not wait) | `300` |
| `-h` | Help | |

## Host list

`ips.txt` holds one IP or hostname per line. Empty lines and `#` comments are ignored. See `ips.txt.example`.

- If `ips.txt` is missing or empty, the script asks for the addresses (separated by spaces or commas).
- Any host used in a run that is not in the file yet is offered for saving. Existing entries are never duplicated.

`ips.txt` and `logs/` are listed in `.gitignore` so that real addresses do not end up in the repository.

## Authentication

- Keys are tried first (ssh-agent, default keys, or the file given with `-i`). A key with a passphrase has to be loaded into the agent first (`ssh-add`), because the key attempt is non-interactive.
- Hosts that reject the key trigger one hidden password prompt. The password is tried on all of them. If some hosts reject it, the script asks again for just those, so different passwords per host work. An empty password skips the remaining hosts.
- The password is kept in memory only. It is never written to disk, to the logs or to the command line.
- Root password login must be allowed on the target (`PermitRootLogin yes` in `sshd_config`). The Ubuntu default is `prohibit-password`, which only allows keys.
- Unknown host keys are accepted and stored on first contact (`StrictHostKeyChecking=accept-new`). A changed host key is refused and the host is skipped.

## How pending patches and verification work

- Pending list: the `Inst` lines of `apt-get -s --with-new-pkgs upgrade`, which is exactly what the upgrade step will install. Packages that apt holds back, phases or keeps back are reported as a separate note and are not counted as failures.
- Upgrade: `apt-get -y --with-new-pkgs upgrade` (the same behaviour as `apt upgrade`: installs new dependencies such as new kernels, never removes packages). It runs non-interactively and keeps existing config files on conflict (`--force-confdef --force-confold`). It waits up to 120 seconds for a busy apt lock.
- A host is marked FAILED when any of these is true: the connection dropped before the run finished, `apt-get upgrade` exited non-zero, `dpkg --audit` reports half-installed packages, `apt-get check` reports broken dependencies, or the simulation still lists packages afterwards. The packages that are still missing are printed under the host.
- Reboot need: presence of `/var/run/reboot-required` on the host. A reboot that was already pending before the run is offered too.
- Reboot confirmation: a host counts as back when its kernel boot ID has changed.

## Output

- Full per-host output is stored in `logs/<timestamp>/<host>.update.log` and `<host>.upgrade.log`.
- Exit code `0`: everything fine. `1`: at least one host was unreachable or failed. `2`: usage error.

## Limits

- Service restarts after an upgrade follow each host's own `needrestart` configuration.
- All hosts share one user, port and key file per run.
