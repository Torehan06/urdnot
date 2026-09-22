# Week 1: Linux server runbook

Runs `urdnot-api` directly on an Ubuntu 24.04 server with systemd and Nginx, plus a health-check timer, a local DNS name, a restricted SSH account and a firewall.

## Layout

| Repository file | Install path | Purpose |
| --- | --- | --- |
| `urdnot.service` | `/etc/systemd/system/urdnot.service` | Run the API as an unprivileged user |
| `urdnot.nginx.conf` | `/etc/nginx/sites-available/urdnot` | Proxy port 80 to `127.0.0.1:8000` |
| `urdnot-healthcheck` | `/usr/local/bin/urdnot-healthcheck` | Exit nonzero if health or readiness fails |
| `urdnot-log-summary` | `/usr/local/bin/urdnot-log-summary` | Count statuses in the current Nginx access log |
| `urdnot-healthcheck.service` and `.timer` | `/etc/systemd/system/` | Run the check about once a minute |
| `urdnot-dns.conf` and `urdnot-dns.service` | `/etc/urdnot-dns.conf` and `/etc/systemd/system/` | Serve an isolated `urdnot.test` DNS answer |
| `90-week1ops.conf` | `/etc/ssh/sshd_config.d/` | Restrict a separate SSH account |

## Prepare the server

- Install `nginx`, `curl`, `dnsmasq-base`, `ufw` and `openssh-server`.
- Clone the repository to `/opt/urdnot`, owned by an unprivileged `urdnot` system user, and install the Python 3.12 dependencies in `/opt/urdnot/app/.venv`.
- Create `/etc/urdnot.env`, owned by root with mode `600`. Set `HOST=127.0.0.1`, `PORT=8000`, empty `DATABASE_URL` and `REDIS_URL`, and your own `CLAN_SECRET`, for example from `openssl rand -hex 16`. Never commit this file.
- In `urdnot-dns.conf`, replace the example address `172.16.0.2` with the server's own. The DNS service listens on `127.0.0.2` only and doesn't change the server's normal resolver.
- For the SSH account `week1ops`, put a public key in `/home/week1ops/.ssh/authorized_keys`, prefixed with `restrict,from="127.0.0.1"`. Keep `.ssh` at mode `700` and `authorized_keys` at `600`. Test a new key before removing the old one.

## Install and verify

After copying the files to the paths above, enable the units and the Nginx site:

```bash
sudo ln -s /etc/nginx/sites-available/urdnot /etc/nginx/sites-enabled/urdnot
sudo chmod 755 /usr/local/bin/urdnot-healthcheck /usr/local/bin/urdnot-log-summary
sudo systemd-analyze verify /etc/systemd/system/urdnot.service /etc/systemd/system/urdnot-dns.service /etc/systemd/system/urdnot-healthcheck.service /etc/systemd/system/urdnot-healthcheck.timer
sudo nginx -t
sudo sshd -t
sudo systemctl daemon-reload
sudo systemctl enable --now urdnot nginx urdnot-dns urdnot-healthcheck.timer
urdnot-healthcheck
sudo urdnot-log-summary
dig @127.0.0.2 urdnot.test A +short
```

On a fresh Ubuntu image, remove the default Nginx site symlink before enabling this `default_server` site. `urdnot-healthcheck.service` is a oneshot unit, so it is normally inactive between timer runs. It logs to the journal and doesn't send alerts:

```bash
systemctl list-timers urdnot-healthcheck.timer
sudo journalctl -u urdnot-healthcheck -n 20 --no-pager
```

## Firewall

Deny incoming traffic, allow outgoing, and allow SSH (22/tcp) and HTTP (80/tcp). Check which ports your provider needs for its own management access first. **Schedule an automatic rollback before enabling UFW remotely,** and cancel it only after a fresh SSH session and the website both work.

```bash
sudo ufw status verbose
sudo ss -lntp
sudo journalctl -k --no-pager | grep 'UFW BLOCK'
```
