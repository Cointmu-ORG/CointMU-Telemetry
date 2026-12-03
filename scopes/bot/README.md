# Scope bot: CointMU bot logs

Ships the logs of the CointMU bot ([Cointmu-ORG/CointMU-Bot](https://github.com/Cointmu-ORG/CointMU-Bot), Telegram
and Discord `#block-update`) from the telemetry VM, where the bot runs next to this stack, to Loki:

```
bot container ──journald driver──▶ host journal ──▶ Alloy ──HTTPS + login──▶ nginx /loki/api/v1/push ──▶ Loki
 (secrets it knows               CONTAINER_NAME=     level label, debug dropped,
  already redacted)              cointmu-telegram-   secrets, user/chat IDs and
                                 bot-bot-1           addresses redacted
```

The bot's `docker-compose.yml` logs to journald, so Alloy reads the journal and needs no access to the Docker
socket (that would make it root-equivalent).

| File | Goes to |
|---|---|
| `bot.alloy`, `agent/push-logs.alloy` | `/etc/alloy/conf.d/` (loaded as one config) |
| `agent.manifest` | what `scripts/enroll.sh` bundles and `agent/install-agent.sh` installs |

## What it sends

- **Labels:** `job="cointmu-bot"`, `scope="bot"`, `host` (`AGENT_HOST`), `level` (`info`, `warn`, `error`;
  lines that are not JSON, such as a crash trace, have none).
- **Dropped:** `debug` lines.
- **Redacted** (`check-redaction.sh` proves each one):
  - Telegram bot tokens → `<bot-token>`
  - Discord bot tokens (`<base64 bot ID>.<6>.<HMAC>`, not inside a longer dotted value) → `<discord-token>`
  - Discord webhook URLs, with or without the host → `<discord-webhook>`
  - the one-time admin `claimCode` → `"<claim-code>"`
  - the announcement signing key (`0x` + 64 hex), only after a `signing_key`/`signingKey`/`private_key` name, so block and transaction hashes stay → `<signing-key>`
  - the Expo access token, after `EXPO_ACCESS_TOKEN=`, `accessToken` or `Bearer` (any bearer token) → `<access-token>`
  - user IDs (`userId`, and the Discord user IDs `user` and `adminId`) → `"<user>"`, and Discord mentions in
    text, `<@id>` → `<@<user>>`
  - chat IDs (`chatId`, and `channelId` for Discord channels) → `"<chat>"`
  - IPv4 and IPv6 addresses → `<ip>` (the same expressions as `scopes/cointmu/alloy/`)

  Values become quoted strings, so JSON lines stay JSON. A new Discord ID field joins the user or chat stage
  by name. The unredacted lines stay on the VM (`docker compose logs bot` in `/opt/cointmu-bot`), where the
  claim code is needed.
- **Timestamps** are the journal's.

## Settings (`/etc/default/alloy`)

| Key | Default | Meaning |
|---|---|---|
| `BOT_CONTAINER` | `cointmu-telegram-bot-bot-1` | container name, fixed by the bot's compose project |

## Install

On the VM, as the admin user (RUNBOOK.md, "Enroll a host"):

```bash
cd /opt/CointMU-Telemetry
scripts/enroll.sh add <host> <VM address> --scopes bot --ssh <admin user>@<VM alias>
```

The VM is both the host and the push target, so `<VM address>` is the address nginx sees for its pushes
(BIND_IP). Then run the printed commands on your workstation, in order, in a terminal: `install-agent.sh` needs
`sudo` on the VM. `verify` passes once a `{job="cointmu-bot",scope="bot",host="<host>"}` line arrives; the bot
logs every final block, so that takes about a minute.

## Alert

`alerting/rules.yml`: "Bot silent" in #infra, when the bot logged in the last 24 h but not in the last 15 min
while the chain still makes blocks (the newest block is under 600 s old). RUNBOOK.md, "Alerts", has the first
steps.

## Check

```bash
scopes/bot/check-redaction.sh   # needs the stack's Loki running; CI runs it on every PR
```
