<div align="center">

# 🩹 aaptaapt

**One bash script that patches a list of Ubuntu hosts over SSH from macOS: update, list the missing patches per host, upgrade, verify, reboot.**

![Bash](https://img.shields.io/badge/bash-3.2%2B-4EAA25?logo=gnubash&logoColor=white)
![Runs on](https://img.shields.io/badge/runs%20on-macOS%20%7C%20Linux-000000?logo=apple&logoColor=white)
![Targets](https://img.shields.io/badge/targets-Ubuntu-E95420?logo=ubuntu&logoColor=white)
![aaptaapt](https://img.shields.io/badge/aaptaapt-v1-2EA44F)
![Dependencies](https://img.shields.io/badge/dependencies-none-brightgreen)
![Upgrade and reboot](https://img.shields.io/badge/upgrade%20%26%20reboot-typed%20yes%2Fno-yellow)
![License](https://img.shields.io/badge/license-MIT-blue)

</div>

The script connects to every host in parallel, always refreshes the package lists, shows what is missing per IP, and changes nothing until the operator types the full word `yes`. After the upgrade it checks every host and marks the ones that did not install cleanly.

---

## 📁 Files

| File | Purpose | Runs on |
|---|---|---|
| `aaptaapt.sh` v1 | The tool: connect, `apt-get update`, pending list, upgrade, verification, reboot, summary | macOS or Linux workstation |
| `ips.txt` | Host list, one IP or hostname per line; created by the script on request, not tracked by git | next to the script |
| [`ips.txt.example`](ips.txt.example) | Example host list with documentation addresses | n/a |
| `logs/<timestamp>/` | Full output per host: `<host>.update.log`, `<host>.upgrade.log`; not tracked by git | next to the script |

## 📦 Requirements

- macOS with the stock tools: bash 3.2 and the built-in OpenSSH client. Nothing has to be installed
- Password login needs OpenSSH 8.4 or newer on the workstation (macOS 12 Monterey and later). On older systems the script uses `sshpass` if it is installed
- Targets: Ubuntu with `sshd`, reachable as `root`, or as another user with passwordless `sudo` (see `-u`)
- Root password login must be allowed on the target (`PermitRootLogin yes` in `sshd_config`). The Ubuntu default is `prohibit-password`, which allows keys only

## 🔒 Safety model

1. **Update always, upgrade never without asking.** `apt-get update` runs on every reachable host. The upgrade starts only after the operator has seen the pending list.
2. **Typed confirmation.** Upgrade and reboot accept only the full word `yes` or `no`. Anything else repeats the question.
3. **Dead hosts do not block.** Every connection has a 5 second timeout and all hosts are contacted in parallel. An unreachable host is reported and skipped.
4. **Never removes packages.** The upgrade installs new versions and new dependencies (such as a new kernel) and keeps existing configuration files on conflict.
5. **Passwords stay in memory.** They are never written to disk, to the logs or to a command line.
6. **Host keys.** An unknown host key is stored on first contact. A changed host key is refused and the host is skipped.
7. **Full log per host** in `logs/<timestamp>/`.

## 🚀 Quick start

```bash
chmod +x aaptaapt.sh
```

```bash
./aaptaapt.sh
```

Run against specific hosts only, ignoring `ips.txt` for this run:

```bash
./aaptaapt.sh 192.0.2.10 192.0.2.11
```

The steps run in this order:

| Step | What it does | Asks |
|---|---|---|
| Hosts | Reads `ips.txt`; if it is missing or empty, asks for the addresses and offers to save them | save `yes` / `no` |
| Connect | Contacts all hosts in parallel, tries keys first, then a password where the key is rejected | password, hidden |
| Update | `apt-get update` on every reachable host | never, always runs |
| Pending list | Missing patches per host: package, installed version, new version, security flag | |
| Upgrade | `apt-get upgrade` on all hosts with pending packages, in parallel | `yes` / `no` |
| Verify | Checks every upgraded host and highlights failures per IP in red | |
| Reboot | Lists hosts that need a reboot; all at once or host by host | `yes` / `no` |
| Summary | One row per host and the path to the logs | |

## 🎛️ Options

| Option | Meaning | Default |
|---|---|---|
| `-u USER` | SSH user; a non-root user needs passwordless sudo | `root` |
| `-p PORT` | SSH port | `22` |
| `-i FILE` | Private key file | ssh-agent and `~/.ssh` defaults |
| `-P` | Skip key login and ask for a password right away | off |
| `-f FILE` | Host list file | `ips.txt` next to the script |
| `-t SEC` | Connect timeout per host | `5` |
| `-j N` | Hosts handled in parallel | `20` |
| `-w SEC` | How long to wait for rebooted hosts; `0` does not wait | `300` |
| `-h` | Help | |

## 📋 Host list

`ips.txt` holds one IP or hostname per line. Empty lines and `#` comments are ignored.

```text
# web servers
192.0.2.10
192.0.2.11
```

- If the file is missing or empty, the script asks for the addresses, separated by spaces or commas.
- Hosts given on the command line are the only ones used in that run.
- Any host used in a run that is not in the file yet is offered for saving. Existing entries are never duplicated.

## 🔑 Authentication

- **Keys first.** The ssh-agent, the default keys or the file given with `-i` are tried without any prompt. A key with a passphrase has to be loaded into the agent beforehand with `ssh-add`.
- **Password as fallback.** Hosts that reject the key trigger one hidden password prompt, and the password is tried on all of them. If some hosts reject it, the script asks again for those only, so different passwords per host work. An empty password skips the remaining hosts.
- **Password only.** `-P` skips the key attempt.

## 🔎 Reading the results

- **Pending list**: the packages are the `Inst` lines of `apt-get -s --with-new-pkgs upgrade`, which is exactly what the upgrade step installs. Packages that apt holds, phases or keeps back appear as a separate note and are not counted as failures.
- **Verification**: a host is `FAILED` when any of these is true, and the packages still missing are printed under it:
  - the connection dropped before the upgrade finished;
  - `apt-get upgrade` ended with a non-zero exit code;
  - `dpkg --audit` reports half-installed packages;
  - `apt-get check` reports broken dependencies;
  - the simulation still lists packages after the upgrade.
- **Reboot**: needed when `/var/run/reboot-required` exists on the host. A reboot that was pending before the run is offered too. A host counts as back when its kernel boot ID has changed.
- **Summary colours**: green is done, yellow is an open item (upgrade skipped, reboot required and not done), red is a failure or an unreachable host.
- **Exit code**: `0` everything fine, `1` at least one host unreachable or failed, `2` usage error.

## ⚠️ Known limitations (v1)

- All hosts share one user, port and key file per run.
- Service restarts after an upgrade follow each host's own `needrestart` configuration.
- The upgrade waits up to 120 seconds for a busy apt lock, then fails on that host.
- Tested against a stand-in SSH layer and real apt on Ubuntu 24.04; not yet verified against a real SSH server or on macOS bash 3.2.

## 🧹 Hygiene

No hostnames, addresses, account names or organisation identifiers are embedded. Example values use the documentation range `192.0.2.0/24`. `ips.txt` and `logs/` contain the real addresses of the environment the script was run in; both are listed in `.gitignore` and stay out of the repository.

## 🏷️ Version

aaptaapt v1, README v2, 2026-12-04. The script passes `bash -n`. Version history is kept at the top of the script.

## 📄 License

MIT, see [`LICENSE`](LICENSE).
