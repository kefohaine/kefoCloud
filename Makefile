.RECIPEPREFIX = >
# Use bash explicitly so SHELLFLAGS go to bash, not /bin/sh (dash on Debian).
# Without this, `dash -eu -c '<recipe>'` runs the recipe with `set -eu` and
# bites any line that references an unset variable
# "Operational gotchas" for the symptom and the fix.
SHELL := /bin/bash
.SHELLFLAGS := -eu -c

# USER is exported by every login shell (USER=root) and make imports the whole
# environment, so an account-targeting recipe would silently act on root when
# it was meant to require USER= on the command line. Blank the inherited copy
# once here; a command-line USER= still wins.
ifeq ($(origin USER),environment)
USER :=
endif

# The repo path is DERIVED from this Makefile's own location — never hardcoded.
# That is what lets the checkout be renamed or moved without editing the
# Makefile, and it is why every other path below hangs off $(REPO).
REPO       := $(patsubst %/,%,$(dir $(abspath $(lastword $(MAKEFILE_LIST)))))
# The recipe author contact is the checkout's GitHub identity, derived at run
# time — never a literal in a tracked file.
GITHUB_USER ?= $(shell git -C $(REPO) config user.name 2>/dev/null)
# The single untracked source of instance values.
CONF       := $(REPO)/data/instance.conf
DOMAIN     := $(shell sed -n 's/^DOMAIN=//p' $(CONF) 2>/dev/null | head -1)
# Instance tree (untracked). Read from the same conf the renderer uses, so a
# host that moved data/ keeps working; the repo-relative path is the norm.
DATA_DIR   := $(or $(shell sed -n 's/^DATA_DIR=//p' $(CONF) 2>/dev/null | head -1),$(REPO)/data)
RENDER_DIR := $(REPO)/data/rendered
COMPOSE  := docker compose
# The module names the catalog declares (+ the edge, which is not a module) —
# every MODULE=<m> recipe accepts these and nothing hardcodes the roster.
MODULES := $(shell awk '!/^#/ && NF>=4 {printf "%s ", $$1}' $(REPO)/config/modules.conf 2>/dev/null)edge
HOST     := ttyd dnsmasq goose kefocloud maintenance
# The tailnet device that receives files — one spelling for the taildrop
# helpers (TAILDROP_HOST is an alias). No
# default: shipping to an arbitrary device is worse than a usage error.
TAILDROP ?= $(TAILDROP_HOST)

# ─────────────────────────────────────────────────────────────────────────────
# Docker containers: dok-<action>-<ctn>
# `dok-` prefix marks container (docker) actions so they don't collide
# visually with host systemd actions (systemd-restart/systemd-log below).
# The container you name IS the container acted on. Its compose unit is read
# from that container at run time — the compose project's config file lives in
# its labels — so no container list is kept here, a compose file may rename or
# add a service freely, and a name that resolves to nothing fails on the spot
# instead of being refused by a roster. Every container of one compose project
# shares that project (mailu-* + roundcube, matrix + element-admin, …), so a
# project action on one affects all of them.
# ─────────────────────────────────────────────────────────────────────────────

.PHONY: dok-recreate-all dok-recreate
.PHONY: dok-restart-all dok-restart
.PHONY: dok-stop-all dok-stop
.PHONY: dok-logs-all dok-logs

# caddy rebuilds its image locally; the rest just pull.
# $(DOMAIN) = custom Dockerfile adds caddy-dns/cloudflare for ACME DNS-01
#   on every vhost; DNS-01 keeps cert issuance independent of the proxy.

# The compose argument list of one container ("-f a.yml" or "-f a.yml -f b.yml"
# for a project that ships several files), read from the container itself.
comma := ,
compose-of = $(patsubst %,-f %,$(subst $(comma), ,$(shell docker inspect --format '{{index .Config.Labels "com.docker.compose.project.config_files"}}' $(1) 2>/dev/null)))

# One compose unit's force-recreate, shared by dok-recreate-<ctn> and
# dok-recreate-all so the two can never drift. caddy rebuilds its image
# locally; compose v5.5.0 on Debian trixie ships buildx 0.13.1, which is too old
# for `compose ... --build` (needs >= 0.17) — try the compose build first and
# fall back to plain `docker build` + compose up (the installer pattern) so
# `make dok-recreate-caddy` works everywhere.
# --remove-orphans on every recreate: a container left over from a RENAMED or
# REMOVED service in the same compose file keeps running with the old name and
# the old config, and compose only warns ("Found orphan containers (...)"). The
# installer then probes the name it expects, finds nothing serving, and reports a
# failure on a stack that is actually healthy. Recreate is the one place the
# operator has asked for "this file, exactly as written", so the orphans go.
# $1 = absolute compose file path.
# $1 is the compose ARGUMENT LIST (one file, or "a.yml -f b.yml" for a project
# with several files) — never quoted, so `-f a -f b` stays two arguments.
define compose_recreate_cmds
case "$1" in \
  *modules/caddy/docker-compose.yml*) \
    if ! $(COMPOSE) $1 up -d --force-recreate --remove-orphans --build; then \
      scripts/lib/mklog warn "compose build unavailable (buildx < 0.17 on trixie) — falling back to docker build + compose up"; \
      docker build -t caddy:local $(REPO)/modules/caddy \
        && $(COMPOSE) $1 up -d --force-recreate --remove-orphans; \
    fi ;; \
  *) $(COMPOSE) $1 up -d --force-recreate --remove-orphans ;; \
esac
endef

dok-recreate-%:
>@$(call compose_recreate_cmds,$(call compose-of,$*))

# Restart / stop every container of the named container's compose project.
dok-restart-%:
>$(COMPOSE) $(call compose-of,$*) restart

dok-stop-%:
>$(COMPOSE) $(call compose-of,$*) stop

dok-logs-%:
>docker logs $* --tail 50 -f

# Shared loop: force-recreate every compose unit under modules/ (the same
# per-file body the -<ctn> rules use).
# Every compose FILE of a module dir, passed as one invocation (docker compose
# -f a -f b): a project that ships several files is never split, and no module
# dir is missed because its file is not docker-compose.yml.
# Destructive recipes refuse unless CONFIRM=yes: a
# shell that cannot answer a prompt must not take the whole stack down because
# someone recalled the target name wrong.
CONFIRM ?= no
guard_confirm = @case "$(CONFIRM)" in yes) ;; *) scripts/lib/mklog error "$(1) is destructive — re-run with CONFIRM=yes"; exit 1;; esac

dok-recreate-all:
>$(call guard_confirm,make dok-recreate-all)
>@for d in $(REPO)/modules/*/; do \
    set -- $$(ls $$d/docker-compose*.yml 2>/dev/null) || continue; \
    [ $$# -gt 0 ] || continue; \
    args="-f $$1"; shift; for f in "$$@"; do args="$$args -f $$f"; done; \
    $(call compose_recreate_cmds,"$$args"); \
  done

dok-restart-all:
>@for d in $(REPO)/modules/*/; do \
    set -- $$(ls $$d/docker-compose*.yml 2>/dev/null) || continue; \
    [ $$# -gt 0 ] || continue; \
    args="-f $$1"; shift; for f in "$$@"; do args="$$args -f $$f"; done; \
    $(COMPOSE) $$args restart; \
  done

dok-stop-all:
>$(call guard_confirm,make dok-stop-all)
>@for d in $(REPO)/modules/*/; do \
    set -- $$(ls $$d/docker-compose*.yml 2>/dev/null) || continue; \
    [ $$# -gt 0 ] || continue; \
    args="-f $$1"; shift; for f in "$$@"; do args="$$args -f $$f"; done; \
    $(COMPOSE) $$args stop; \
  done

# Every container that is running, tailed at once — the live list, never one
# kept here.
dok-logs-all:
>@stdbuf -oL bash -c 'for c in $$(docker ps --format "{{.Names}}"); do \
    docker logs "$$c" --tail 50 -f 2>&1 | stdbuf -oL sed "s/^/[$$c] /" & \
  done; wait'

TARGET ?=

# Container actions, TARGET= style: make dok-recreate TARGET=caddy
# (the -<ctn> suffixed targets stay as thin aliases; without TARGET the
# usage line names every accepted value).
.PHONY: dok-action
dok-action:
>@[ -n "$(TARGET)" ] || { scripts/lib/mklog error "usage: make $(ACTION) TARGET=<ctn>"; exit 1; }
>@$(MAKE) --no-print-directory $(ACTION)-$(TARGET)

dok-recreate:
>@$(MAKE) --no-print-directory ACTION=dok-recreate dok-action
dok-restart:
>@$(MAKE) --no-print-directory ACTION=dok-restart dok-action
dok-stop:
>@$(MAKE) --no-print-directory ACTION=dok-stop dok-action
dok-logs:
>@$(MAKE) --no-print-directory ACTION=dok-logs dok-action

# ─────────────────────────────────────────────────────────────────────────────
# Host services (systemd): systemd-restart / systemd-log
# Append -<svc> for one service (one of: $(HOST)) or -all for every service.
# ─────────────────────────────────────────────────────────────────────────────

.PHONY: $(addprefix systemd-restart-,$(HOST)) systemd-restart-all systemd-restart
.PHONY: $(addprefix systemd-log-,$(HOST)) systemd-log-all systemd-log

define systemd_restart_rule
systemd-restart-$1:
>sudo systemctl restart $1
endef
$(foreach s,$(HOST),$(eval $(call systemd_restart_rule,$s)))

define systemd_log_rule
systemd-log-$1:
>sudo journalctl -u $1 -n 50 -f
endef
$(foreach s,$(HOST),$(eval $(call systemd_log_rule,$s)))

systemd-restart-all:
>sudo systemctl restart $(HOST)

systemd-log-all:
>@stdbuf -oL bash -c 'for u in $(HOST); do \
    sudo journalctl -u $$u -n 50 -f 2>&1 | stdbuf -oL sed "s/^/[$$u] /" & \
  done; wait'

systemd-restart:
>@$(MAKE) --no-print-directory ACTION=systemd-restart systemd-action
systemd-log:
>@$(MAKE) --no-print-directory ACTION=systemd-log systemd-action

# Same TARGET= form as the dok-* family: make systemd-restart TARGET=goose
# (the -<svc> suffixed targets stay as thin aliases).
.PHONY: systemd-action
systemd-action:
>@case " $(HOST) " in \
    *" $(TARGET) "*) $(MAKE) --no-print-directory $(ACTION)-$(TARGET);; \
    *) scripts/lib/mklog error "usage: make $(ACTION) TARGET=<svc>  (one of: $(HOST)) — or make $(ACTION)-all"; exit 1;; \
  esac

# ─────────────────────────────────────────────────────────────────────────────
# Maintenance
# ─────────────────────────────────────────────────────────────────────────────

.PHONY: fetch fetch-more render smoke gh-web-health install-hooks update apt-upgrade install-config help matrix-gen matrix-update matrix-add-admin matrix-users matrix-add matrix-passwd matrix-flag-admin matrix-del matrix-status matrix-logs matrix-reset kopia-gen kopia-status kopia-init kopia-snapshot kopia-snapshots kopia-restore kopia-policy kopia-stats kopia-maint-info kopia-maint kopia-maint-owner kopia-expire kopia-delete kopia kopia-ignore-add kopia-ignore-rm kopia-verify kopia-logs
.PHONY: kuma-list-users kuma-add-user kuma-passwd kuma-del-user
.PHONY: vaultwarden-list-users vaultwarden-add-user vaultwarden-del-user
.PHONY: writefreely-users writefreely-add-user writefreely-passwd writefreely-del-user
.PHONY: immich-users immich-admin-pass immich-grant-admin ocis-status ocis-admin-pass ocis-logs ocis-webdav dns-sync
.PHONY: deploy backup module-remove

# The web terminal is ONE page and ONE shell: ttyd.$DOMAIN (the shell IS the
# homepage) attaches the single `main` tmux session (created by tmux-main.service at boot, or on first
# attach). There is no per-device registry and no way to name a session from the
# URL — a second shell is a tmux window INSIDE main (make tmux-new / tmux-open).

# One-screen dashboard (scripts/info/fetch.sh): banner, then a host block (ssh
# target, os, uptime, disk /, memory, swap, ip) and a state block (install
# checkpoint, git, tailnet, host units, tmux, docker, module count) — one
# aligned read, module-aware (wizard.state). Depth is `make fetch-more`.
# Render the skeleton into data/rendered/ (Caddy tree + config/) and refresh the
# instance block in every service .env. Everything that lands on the host or in
# a container comes from here, never from the tracked files directly.
render:
>@bash scripts/render/render-all.sh

fetch:
>@bash scripts/info/fetch.sh

# Deep dive (scripts/info/fetch-more.sh): the same system with the depth needed to
# answer "why isn't it okay" — memory breakdown, per-core busy, top cpu/mem/rss
# processes, zombies+threads, every listening socket, all units (active, failed,
# enabled-but-dead), timers, cron, journald caps, the docker engine's EFFECTIVE
# log caps with per-container cpu/mem/net/pids + restart counts + per-container
# log sizes and mount drift, image/volume/network inventory, per-mount disk +
# inodes + reboot-required, data/ growth, tailnet prefs/peers, dnsmasq + live
# DNS probes, ufw, git, module/vhost truth and TLS expiry. Read-only.
fetch-more:
>@bash scripts/info/fetch-more.sh

# apt is its own recipe, on purpose. A full `apt-get upgrade` is the
# riskiest line in the toolbox — a debconf/postinst/needrestart hiccup exits
# non-zero mid-upgrade, and under this Makefile's `-eu` that used to abort
# `make update` before a single container was touched (leaving a half-upgraded
# host and nothing recreated). Run it deliberately, on its own.
apt-upgrade:
>sudo apt-get update
>sudo apt-get upgrade -y
>@scripts/lib/mklog info "apt upgrade done — if the kernel/libc moved, reboot, then run: make update"

# Pull every image that isn't built locally, then recreate every DEPLOYED unit
# through scripts/stack/stack-up.sh: failures are COLLECTED so one broken unit can no
# longer abort the run, the Caddy edge goes LAST behind a config validate + a
# health gate with an automatic image rollback, and the PostgreSQL unit
# (docker-compose.db.yml) is included. Ends with the live edge smoke test.
update:
>@scripts/stack/stack-up.sh --update
>@bash scripts/stack/smoke-vhosts.sh || scripts/lib/mklog warn "smoke reported failures — see above (smoke runs only on a finished install)"

# Take ONE module out of the stack and record it as not installed
# (scripts/ops/module-remove.sh): its compose project is stopped (orphans
# included) and its name goes into data/uninstalled-modules.conf, so fetch,
# smoke, vhost-list, boot and `make update` stop counting it and the next
# installer run folds the record into wizard.state. Idempotent, so it also
# accepts a module a script already took down. Data dirs are KEPT — a confirmed
# data removal is scripts/install/uninstall.sh --granular.
module-remove:
>@[ -n "$(MODULE)" ] || { scripts/lib/mklog error "usage: make module-remove MODULE=<$(filter-out edge,$(MODULES))>"; exit 1; }
>@$(call guard_confirm,make module-remove)
>@bash scripts/ops/module-remove.sh "$(MODULE)"

# Live edge smoke test — every vhost must serve its real app. Runs ONLY on a finished install (wizard.state
# finished=true) and has no bypass. Run after any modules/caddy/ change or
# `docker restart caddy`. The pre-push hook runs this automatically.
smoke:
>@bash scripts/stack/smoke-vhosts.sh

# GitHub web git-data health. Run after any
# full-history rewrite + force-push: a rewritten history can leave the GitHub
# web page 404/500 while git stays healthy (2026-09-03 incident); the remedy
# is a nudge commit, which triggers GitHub's rebuild. The pre-push hook
# warns whenever a push replaces remote history.
gh-web-health:
>@bash scripts/info/gh-web-health.sh

# Install the repo's git hooks (pre-commit: identity + Caddy validate + app-vhost
# stub guard; prepare-commit-msg: auto-split a change wider than ten files
# into one commit per chunk of at most ten files;
# pre-push: live vhost smoke test + history-rewrite warning +
# auto-split/fill-revert over the pushed range). The installer runs this
# automatically; re-run manually after cloning or after editing a hook.
install-hooks:
>@mkdir -p .git/hooks
>@cp scripts/hooks/pre-commit scripts/hooks/prepare-commit-msg scripts/hooks/pre-push .git/hooks/
>@chmod +x .git/hooks/pre-commit .git/hooks/prepare-commit-msg .git/hooks/pre-push
>@scripts/lib/mklog info "installed git hooks: pre-commit (identity + Caddy validate + app-vhost stub guard), prepare-commit-msg (auto-split over the ten-file limit), pre-push (refuses main + live vhost smoke + history-rewrite warning + auto-split)"

# ─────────────────────────────────────────────────────────────────────────────
# Mailboxes (Mailu `flask mailu` CLI; `make help-more` lists the mail recipes).
# Passwords never land in shell history or the process list.
# Friends log in at https://mail.$(DOMAIN) with just the local part
# (ROUNDCUBEMAIL_USERNAME_DOMAIN=$(DOMAIN)); the full stack lives in the
# Mailu section below (status, doctor, domains, aliases, limits, registry).
# ─────────────────────────────────────────────────────────────────────────────

.PHONY: mail-gen mail-gen-alias mail-del mail-del-alias mail-quota mail-password mail-card

# Mailbox with everything auto-generated when the field is empty: MAIL =
# custom address or local part (empty = random 7-letter), PWD = custom
# password (empty = random 16-char, printed once), QUOTA = custom quota
# (empty = default from modules/mailserver/default-quota).
mail-gen:
>@bash scripts/modules/mail-gen.sh "$(MAIL)" "$(if $(filter command line,$(origin PWD)),$(PWD))" "$(QUOTA)"

# Disposable forwarding alias: random 7-digit local part forwarding to TO
# No mailbox is consumed; same-domain
# targets are refused by the script.
mail-gen-alias:
>@[ -n "$(TO)" ] || { scripts/lib/mklog error "usage: make mail-gen-alias TO=target@example.com"; exit 1; }
>@bash scripts/modules/mail-alias-gen.sh "$(TO)"

# Delete an address AND all its stored mailbox data (Mailu's user-delete only
# deactivates by default; -r removes the account and its mail).
mail-del:
>@[ -n "$(MAIL)" ] || { scripts/lib/mklog error "usage: make mail-del MAIL=name@$(DOMAIN)"; exit 1; }
>@if docker exec mailu-admin flask mailu user-delete -r "$(MAIL)" >/dev/null 2>&1; then \
    scripts/lib/mklog info "$(MAIL) deleted — account, aliases, quota and stored mail"; \
  else scripts/lib/mklog error "$(MAIL) not found — nothing deleted"; exit 1; fi

# Remove one target from an alias (Mailu aliases are a target list).
# Mailu 2.0 exports an alias as {email, destination:[...]} — selection is by
# email, and the list is rejoined into the comma string `alias` expects.
mail-del-alias:
>@[ -n "$(FROM)" ] && [ -n "$(TO)" ] || { scripts/lib/mklog error "usage: make mail-del-alias FROM=x@$(DOMAIN) TO=target@example.com"; exit 1; }
>@local=$${FROM%@*}; dom=$${FROM#*@}; \
  cur=$$(docker exec mailu-admin flask mailu config-export -j 2>/dev/null | jq -r --arg e "$(FROM)" '.alias[]? | select(.email==$$e) | (.destination // []) | if type=="array" then join(",") else . end' | head -1); \
  new=$$(printf '%s' "$$cur" | tr ',' '\n' | sed '/^$$/d' | grep -vxF "$(TO)" | paste -sd, -); \
  if [ -n "$$new" ]; then docker exec mailu-admin flask mailu alias "$$local" "$$dom" "$$new" >/dev/null; \
    scripts/lib/mklog info "alias $(FROM) -> $(TO) removed"; \
  else docker exec mailu-admin flask mailu alias-delete "$(FROM)" >/dev/null && scripts/lib/mklog info "alias $(FROM) removed (no targets left)"; fi

# Quota setter: with MAIL = per-mailbox quota; without MAIL = the default
# quota that mail-gen applies (persisted in modules/mailserver/default-quota).
# B/k/M/G/T suffix or 0 (no limit).
mail-quota:
>@[ -n "$(QUOTA)" ] || { scripts/lib/mklog error "usage: make mail-quota [MAIL=name@$(DOMAIN)] QUOTA=2G (MAIL empty = set the default for mail-gen)"; exit 1; }
>@echo "$(QUOTA)" | grep -qE '^([0-9]+(B|k|M|G|T)|0)$$' || { scripts/lib/mklog error "invalid QUOTA '$(QUOTA)' — B/k/M/G/T suffix, or 0 (no limit)"; exit 1; }
>@if [ -n "$(MAIL)" ]; then \
    local=$${MAIL%@*}; dom=$${MAIL#*@}; raw=$${QUOTA%B}; \
    bytes=$$(numfmt --from=iec "$$raw" 2>/dev/null || echo "$$raw"); \
    case "$$bytes" in ''|*[!0-9]*) scripts/lib/mklog error "cannot convert QUOTA '$(QUOTA)' to bytes"; exit 1;; esac; \
    hash=$$(docker exec mailu-admin flask mailu config-export -j 2>/dev/null | jq -r --arg e "$(MAIL)" '.user[]? | select(.email==$$e) | .password // empty' | head -1); \
    [ -n "$$hash" ] || { scripts/lib/mklog error "$(MAIL) not found — create it with make mail-gen"; exit 1; }; \
    printf 'users:\n  - localpart: %s\n    domain: %s\n    quota_bytes: %s\n    password_hash: %s\n' "$$local" "$$dom" "$$bytes" "$$hash" \
      | docker exec -i mailu-admin flask mailu config-update >/dev/null \
      && scripts/lib/mklog info "quota for $(MAIL) set to $(QUOTA) ($$bytes bytes)"; \
  else printf '%s\n' "$(QUOTA)" > modules/mailserver/default-quota && scripts/lib/mklog info "default quota for mail-gen set to $(QUOTA) (modules/mailserver/default-quota) — git add/commit to keep it"; fi

# Rotate a mailbox password. PWD empty = auto-generate a 16-char password and
# print it once. (PWD is make's cwd builtin — only a command-line PWD= is used.)
mail-password:
>@[ -n "$(MAIL)" ] || { scripts/lib/mklog error "usage: make mail-password MAIL=name@$(DOMAIN) [PWD=…]"; exit 1; }
>@local=$${MAIL%@*}; dom=$${MAIL#*@}; \
  if [ "$(origin PWD)" = "command line" ] && [ -n "$(PWD)" ]; then \
    docker exec mailu-admin flask mailu password "$$local" "$$dom" "$(PWD)" >/dev/null && scripts/lib/mklog info "password updated for $(MAIL)"; \
  else p=$$(openssl rand -base64 12 | tr -d '\n'); \
    docker exec mailu-admin flask mailu password "$$local" "$$dom" "$$p" >/dev/null && scripts/lib/mklog info "password for $(MAIL) updated — new password: $$p"; fi

# Card for one address: existence, quota, webmail URL. The password is hashed
# and cannot be shown — rotate with mail-password.
mail-card:
>@[ -n "$(MAIL)" ] || { scripts/lib/mklog error "usage: make mail-card MAIL=name@$(DOMAIN)"; exit 1; }
>@local=$${MAIL%@*}; \
  card=$$(docker exec mailu-admin flask mailu config-export -j 2>/dev/null | jq -r --arg e "$(MAIL)" '[.user[]? | select(.email==$$e)] as $$u | if ($$u|length)==0 then "" else "\($$u[0].email) \($$u[0].quota_bytes // "1G default") \($$u[0].global_admin // false)" end'); \
  if [ -n "$$card" ]; then set -- $$card; q="$$2"; \
    scripts/lib/mklog info "address $$1 — exists, quota $$q, webmail https://mail.$(DOMAIN) (login with '$$local')$$( [ "$$3" = true ] && echo ' · global admin' )"; \
    scripts/lib/mklog warn "password is hashed — rotate with make mail-password MAIL=$(MAIL)"; \
  else scripts/lib/mklog error "$(MAIL) not found — create with make mail-gen [MAIL=…]"; exit 1; fi

mail-list:
>@scripts/lib/mklog info "mailboxes for $(DOMAIN):"
>@docker exec mailu-admin flask mailu config-export -j 2>/dev/null \
  | jq -r '.user[]? | "\(.email) \(.quota_bytes // "1G default")\(if .global_admin then " · global admin" else "" end)"' \
  | sort -u | while IFS= read -r row; do scripts/lib/mklog info "$$row"; done

# ─────────────────────────────────────────────────────────────────────────────
# Mailserver stack (Mailu) — the compose unit itself. Lifecycle stays in the
# generic dok-* set, named by any mailu container (dok-recreate-mailu-front …,
# or dok-recreate TARGET=<ctn>); everything here is mail-specific:
# health, the /data ownership trap, per-service logs, domains, aliases, limits,
# the admin password, registry export/import, queue, DKIM, TLS.
# Every recipe reads the live .env — no instance value is hardcoded.
# ─────────────────────────────────────────────────────────────────────────────

.PHONY: mail-list mail-status mail-doctor mail-fix-perms mail-tls mail-logs mail-exec \
        mail-queue mail-queue-flush mail-dkim mail-domains mail-domain-add \
        mail-limits mail-manager mail-aliases mail-alias-add \
        mail-admin-password mail-config-export mail-config-import

MAIL_COMPOSE  := $(COMPOSE) -f $(REPO)/modules/mailserver/docker-compose.yml
MAIL_ADMIN    := docker exec mailu-admin flask mailu
MAIL_ENV      := $(REPO)/modules/mailserver/.env
# The mail project's containers, read from the project itself (recursive: the
# shell runs when a recipe expands it, so the list is whatever is there).
MAIL_CTNS      = $(shell $(MAIL_COMPOSE) ps -a --format '{{.Name}}' 2>/dev/null)
# Host path of the container's /data, and of /dkim + /mail.
MAIL_DATA_ROOT := $(or $(shell sed -n 's/^DATA_DIR=//p' $(MAIL_ENV) 2>/dev/null | head -1),$(REPO)/data)/mailserver
MAIL_DATA      := $(MAIL_DATA_ROOT)/data

# State/health table for every container in the mail stack, plus the image tag.
mail-status:
>@$(MAIL_COMPOSE) ps
>@echo ""
>@printf '  %-18s %-10s %s\n' CONTAINER STATE HEALTH
>@for c in $(MAIL_CTNS); do \
    st=$$(docker inspect -f '{{.State.Status}}' $$c 2>/dev/null || echo missing); \
    he=$$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}-{{end}}' $$c 2>/dev/null || echo -); \
    printf '  %-18s %-10s %s\n' "$$c" "$$st" "$$he"; \
  done
>@echo ""
>@scripts/lib/mklog info "image $$(docker inspect -f '{{.Config.Image}}' mailu-admin 2>/dev/null || echo '?') — admin https://admin.mail.$(DOMAIN)/admin/ · webmail https://mail.$(DOMAIN)"

# The 2026-10-19 outage in one command: /data was root:root 700, gunicorn runs
# as uid 100, so every DB route 500'd ("unable to open database file") while the
# healthcheck still said healthy. mail-doctor opens the DB AS uid 100:1000,
# which is the only probe that actually reproduces the failure.
mail-doctor:
>@fail=0; \
  echo "== /data ownership (admin runs as uid 100:1000)"; \
  if stat -c '  uid:gid %u:%g  mode %a  %n' "$(MAIL_DATA)" "$(MAIL_DATA)/main.db" 2>/dev/null; then :; \
  else scripts/lib/mklog error "$(MAIL_DATA) missing — check DATA_DIR in $(MAIL_ENV)"; fail=1; fi; \
  if docker exec -u 100:1000 mailu-admin python3 -c 'import sqlite3;c=sqlite3.connect("file:/data/main.db?mode=ro",uri=True);print("  db ok —",c.execute("select count(*) from user").fetchone()[0],"mailboxes")' 2>/dev/null; then :; \
  else scripts/lib/mklog error "admin cannot open /data/main.db as uid 100:1000 — every DB route returns 500; fix with: make mail-fix-perms"; fail=1; fi; \
  echo "== /mail ownership (dovecot imap runs as uid 8:12)"; \
  bad=$$(docker exec -u 8:12 mailu-imap sh -c 'find /mail -maxdepth 2 ! -user 8 -print -quit' 2>/dev/null || true); \
  if [ -z "$$bad" ]; then echo "  mail store traversable as 8:12"; \
  else scripts/lib/mklog error "$$bad is not owned by uid 8 — every IMAP folder LIST fails (login still succeeds, mailbox stays empty); fix with: make mail-fix-perms"; fail=1; fi; \
  echo "== admin http"; \
  code=$$(curl -s -o /dev/null -w '%{http_code}' --interface "$$(tailscale ip -4 | head -1)" --resolve "admin.mail.$(DOMAIN):443:$$(tailscale ip -4 | head -1)" "https://admin.mail.$(DOMAIN)/sso/login" 2>/dev/null || true); \
  if [ "$$code" = 200 ]; then echo "  sso/login 200"; \
  else scripts/lib/mklog error "sso/login returned $${code:-no answer} (500 = database, 404 = wrong route — the login page lives at /sso/login, not /admin/login)"; fail=1; fi; \
  echo "== tls"; \
  end=$$(timeout 8 openssl s_client -connect "127.0.0.1:443" -servername "admin.mail.$(DOMAIN)" </dev/null 2>/dev/null | openssl x509 -noout -enddate 2>/dev/null || true); \
  if [ -n "$$end" ]; then echo "  admin.mail.$(DOMAIN):443 $$end"; \
  else scripts/lib/mklog error "no TLS answer for admin.mail.$(DOMAIN)"; fail=1; fi; \
  echo "== containers"; \
  for c in $(MAIL_CTNS); do \
    st=$$(docker inspect -f '{{.State.Status}}' $$c 2>/dev/null || echo missing); \
    if [ "$$st" = running ]; then echo "  $$c running"; \
    else scripts/lib/mklog error "$$c $$st"; fail=1; fi; \
  done; \
  exit $$fail

# Re-own the bind mounts as the uids their containers actually run as:
# /data is the sqlite config store mailu-admin opens as 100:1000, /mail is the
# dovecot store whose imap children run as mail (8:12). main.db is the file
# sqlite needs write access to.
mail-fix-perms:
>@d="$(MAIL_DATA)"; \
  [ -d "$$d" ] || { scripts/lib/mklog error "$$d missing — nothing to fix (check DATA_DIR in $(MAIL_ENV))"; exit 1; }; \
  before=$$(stat -c '%u:%g %a' "$$d"); \
  sudo chown 100:1000 "$$d" && sudo chmod 700 "$$d"; \
  for f in main.db roundcube.db main.db-journal main.db-wal; do \
    [ -e "$$d/$$f" ] && sudo chown 100:1000 "$$d/$$f"; \
  done; \
  scripts/lib/mklog info "$$d: $$before → 100:1000 700"; \
  m="$(MAIL_DATA_ROOT)/mail"; \
  if [ -d "$$m" ]; then \
    mb=$$(stat -c '%u:%g %a' "$$m"); \
    sudo chown -R 8:12 "$$m" && sudo chmod 700 "$$m"; \
    scripts/lib/mklog info "$$m: $$mb → 8:12 700"; \
  fi; \
  docker exec -u 100:1000 mailu-admin python3 -c 'import sqlite3;c=sqlite3.connect("file:/data/main.db?mode=ro",uri=True);print("info:  db readable again —",c.execute("select count(*) from user").fetchone()[0],"mailboxes")' \
    || { scripts/lib/mklog error "still unreadable — container /data mount or ACLs, not ownership (see make mail-doctor)"; exit 1; }; \
  docker exec -u 8:12 mailu-imap sh -c 'test -r /mail && test -x /mail' \
    || { scripts/lib/mklog error "imap cannot traverse /mail as 8:12 — check the MAIL_DATA_ROOT path in $(MAIL_ENV)"; exit 1; }

# Certificates the mail stack actually serves: 443 (Caddy/admin SSO), 993
# (imaps), 465 (smtps). The mailu front reads $(MAIL_DATA_ROOT)/certs.
mail-tls:
>@for e in "https mail.$(DOMAIN) 443" "imaps 127.0.0.1 993" "smtps 127.0.0.1 465"; do \
    set -- $$e; \
    out=$$(echo | timeout 8 openssl s_client -connect "$$2:$$3" -servername "mail.$(DOMAIN)" 2>/dev/null | openssl x509 -noout -subject -enddate 2>/dev/null | tr '\n' ' ' || true); \
    printf '  %-8s %-28s %s\n' "$$1" "$$2:$$3" "$${out:-no answer}"; \
  done
>@ls -1 "$(MAIL_DATA_ROOT)/certs" 2>/dev/null | sed 's/^/  cert file: /' || true

# One service's log (docker logs mailu-<svc>), the container resolved from the
# compose project (SERVICE defaults to admin).
mail-logs:
>@svc="$(SERVICE)"; svc=$${svc:-admin}; \
  ctr=$$($(MAIL_COMPOSE) ps -a --format '{{.Service}} {{.Name}}' 2>/dev/null | awk -v s="$$svc" '$$1==s{print $$2; exit}'); \
  [ -n "$$ctr" ] || { scripts/lib/mklog error "no service '$$svc' in the mail compose file — try: make mail-status"; exit 1; }; \
  docker logs "$$ctr" --tail 50 -f

# Escape hatch: anything the Mailu CLI or the image can run, inside mailu-admin.
mail-exec:
>@[ -n "$(CMD)" ] || { scripts/lib/mklog error "usage: make mail-exec CMD='<shell command>'  (e.g. CMD='flask mailu routes')"; exit 1; }
>@docker exec -i mailu-admin sh -c "$(CMD)"

mail-queue:
>@docker exec mailu-smtp postqueue -p 2>/dev/null || { scripts/lib/mklog error "postqueue unavailable — is mailu-smtp running? (make mail-status)"; exit 1; }

mail-queue-flush:
>@docker exec mailu-smtp postqueue -f && scripts/lib/mklog info "queue flush requested — postfix retries every message now"

# DKIM keys on disk (data/mailserver/dkim/<domain>.dkim.key). The public half
# is the DNS TXT record at "<selector>._domainkey.<domain>"; Mailu's admin UI
# shows it per domain ("DNS records").
mail-dkim:
>@n=0; \
  for k in "$(MAIL_DATA_ROOT)"/dkim/*.dkim.key; do \
    [ -e "$$k" ] || continue; n=$$((n+1)); \
    d=$$(basename "$$k" .dkim.key); \
    bits=$$(openssl rsa -in "$$k" -text -noout 2>/dev/null | sed -n '1s/.*(\([0-9]*\) bit.*/\1/p'); \
    scripts/lib/mklog info "$$d — $$(basename "$$k") $${bits:+($$bits-bit)} · selector 'dkim' · TXT dkim._domainkey.$$d"; \
  done; \
  [ "$$n" -gt 0 ] || { scripts/lib/mklog error "no DKIM keys in $(MAIL_DATA_ROOT)/dkim — add the domain (make mail-domain-add MAIL_DOMAIN=…), or rspamd never generated one"; exit 1; }

mail-domains:
>@$(MAIL_ADMIN) config-export -j 2>/dev/null \
  | jq -r '(.user // []) as $$u | (.domain // [])[] | .name as $$n | "\($$n) \([( $$u[] | select(.email | endswith("@" + $$n)) )] | length) mailbox(es)"' \
  | while IFS= read -r row; do scripts/lib/mklog info "$$row"; done

mail-domain-add:
>@[ -n "$(MAIL_DOMAIN)" ] || { scripts/lib/mklog error "usage: make mail-domain-add MAIL_DOMAIN=<domain>"; exit 1; }
>@$(MAIL_ADMIN) domain "$(MAIL_DOMAIN)" >/dev/null && scripts/lib/mklog info "domain $(MAIL_DOMAIN) added — publish its DKIM/TXT records (make mail-dkim) before sending as it"

# Per-domain caps: users, aliases, total mailbox bytes (0 = unlimited).
mail-limits:
>@[ -n "$(MAIL_DOMAIN)" ] && [ -n "$(USERS)" ] && [ -n "$(ALIASES)" ] && [ -n "$(QUOTA)" ] \
    || { scripts/lib/mklog error "usage: make mail-limits MAIL_DOMAIN=<domain> USERS=<n> ALIASES=<n> QUOTA=<2G|0>"; exit 1; }
>@bytes=$$(numfmt --from=iec "$(QUOTA)" 2>/dev/null || echo "$(QUOTA)"); \
  $(MAIL_ADMIN) setlimits "$(MAIL_DOMAIN)" "$(USERS)" "$(ALIASES)" "$$bytes" >/dev/null \
    && scripts/lib/mklog info "$(MAIL_DOMAIN) limits: users=$(USERS) aliases=$(ALIASES) quota=$(QUOTA)"

# USER takes the full address; the CLI wants localpart + domain separately.
mail-manager:
>@[ -n "$(MAIL_DOMAIN)" ] || { scripts/lib/mklog error "usage: make mail-manager MAIL_DOMAIN=<domain> USER=<addr@domain>"; exit 1; }
>@case "$(USER)" in \
    *@*) ;; \
    *) scripts/lib/mklog error "USER must be a full address (USER='<addr@domain>') — USER is never taken from the environment"; exit 1;; \
  esac
>@u="$(USER)"; $(MAIL_ADMIN) setmanager "$(MAIL_DOMAIN)" "$${u%@*}" >/dev/null \
    && scripts/lib/mklog info "$${u%@*} is now a manager of $(MAIL_DOMAIN)"

mail-aliases:
>@$(MAIL_ADMIN) config-export -j 2>/dev/null \
  | jq -r '(.alias // [])[] | "\(.email) → \((.destination // []) | if type==\"array\" then join(\", \") else . end)"' \
  | while IFS= read -r row; do scripts/lib/mklog info "$$row"; done
>@$(MAIL_ADMIN) config-export -j 2>/dev/null | jq -e '(.alias // []) | length > 0' >/dev/null 2>&1 \
  || scripts/lib/mklog warn "no aliases yet — make mail-alias-add FROM=… TO=…"

# Set (or replace) an alias target list. Mailu aliases are a single target
# string; comma-separate several: TO='a@x.example,b@y.example'.
mail-alias-add:
>@[ -n "$(FROM)" ] && [ -n "$(TO)" ] \
    || { scripts/lib/mklog error "usage: make mail-alias-add FROM=<addr> TO=<target[,target2]>"; exit 1; }
>@$(MAIL_ADMIN) alias "$${FROM%@*}" "$${FROM#*@}" "$(TO)" >/dev/null \
    && scripts/lib/mklog info "alias $(FROM) → $(TO)"

# The Mailu (instance) admin login — NOT a mailbox password (that is
# mail-password). The CLI shape is `admin <localpart> <domain> <password>`;
# the malformed `flask mailu password admin <domain> 'admin123'` that took the
# page down on 2026-10-19 was one argument too many and changed nothing.
mail-admin-password:
>@p="$(if $(filter command line,$(origin PWD)),$(PWD))"; gen=0; \
  [ -n "$$p" ] || { p=$$(openssl rand -base64 12 | tr -d '\n'); gen=1; }; \
  acct=$$(sed -n 's/^INITIAL_ADMIN_ACCOUNT=//p' $(MAIL_ENV) 2>/dev/null | head -1); acct=$${acct:-admin}; \
  adom=$$(sed -n 's/^INITIAL_ADMIN_DOMAIN=//p' $(MAIL_ENV) 2>/dev/null | head -1); adom=$${adom:-$(DOMAIN)}; \
  $(MAIL_ADMIN) admin -m update "$$acct" "$$adom" "$$p" >/dev/null \
    || { scripts/lib/mklog error "could not set the admin password for $$acct@$$adom"; exit 1; }; \
  if [ "$$gen" = 1 ]; then scripts/lib/mklog info "admin $$acct@$$adom password: $$p (printed once)"; \
  else scripts/lib/mklog info "admin $$acct@$$adom password updated"; fi; \
  mode=$$(sed -n 's/^INITIAL_ADMIN_MODE=//p' $(MAIL_ENV) 2>/dev/null | head -1); \
  if [ "$$mode" = update ]; then \
    scripts/lib/mklog warn "INITIAL_ADMIN_MODE=update — the admin container resets this from INITIAL_ADMIN_PW on its next start; put the new password in $(MAIL_ENV) too, or it reverts"; \
  fi

# Full registry as JSON on stdout. FILE=<path> writes it to the host;
# SECRETS=1 adds password hashes and the DKIM private keys (keep that file
# private — it is not backed up and must never be committed).
mail-config-export:
>@f="$(FILE)"; s="$(if $(filter command line,$(origin SECRETS)),-s)"; \
  if [ -n "$$f" ]; then \
    $(MAIL_ADMIN) config-export -j $$s > "$$f" \
      && scripts/lib/mklog info "registry written to $$f$$( [ -n "$$s" ] && echo ' (WITH secrets — do not commit, do not taildrop unencrypted)' )"; \
  else \
    $(MAIL_ADMIN) config-export -j $$s; \
  fi

# Apply a registry dump (domains/users/aliases) from a file. Export one first —
# this MERGES into the live registry and overwrites entries named in the file.
mail-config-import:
>@[ -n "$(FILE)" ] || { scripts/lib/mklog error "usage: make mail-config-import FILE=<registry.yaml|registry.json>"; exit 1; }
>@[ -r "$(FILE)" ] || { scripts/lib/mklog error "cannot read $(FILE)"; exit 1; }
>@docker exec -i mailu-admin flask mailu config-import - < "$(FILE)" >/dev/null \
    && scripts/lib/mklog info "registry imported from $(FILE) — verify with make mail-domains and make mail-list"

# ─────────────────────────────────────────────────────────────────────────────
# Uptime Kuma accounts (no CLI — scripts/modules/kuma-user.sh: bcryptjs hash in the
# container + host sqlite3 on kuma/data/kuma.db; plaintext never crosses)
# ─────────────────────────────────────────────────────────────────────────────
kuma-list-users:
>@bash scripts/modules/kuma-user.sh list

kuma-add-user:
>@[ -n "$(USER)" ] && [ -n "$(PASS)" ] || { scripts/lib/mklog error "usage: make kuma-add-user USER=<name> PASS=<password>"; exit 1; }
>@bash scripts/modules/kuma-user.sh add "$(USER)" "$(PASS)"

kuma-passwd:
>@[ -n "$(USER)" ] && [ -n "$(PASS)" ] || { scripts/lib/mklog error "usage: make kuma-passwd USER=<name> PASS=<newpassword>"; exit 1; }
>@bash scripts/modules/kuma-user.sh passwd "$(USER)" "$(PASS)"

kuma-del-user:
>@[ -n "$(USER)" ] || { scripts/lib/mklog error "usage: make kuma-del-user USER=<name>"; exit 1; }
>@bash scripts/modules/kuma-user.sh del "$(USER)"


# ─────────────────────────────────────────────────────────────────────────────
# Vaultwarden accounts (no CLI — scripts/modules/vaultwarden-user.sh recreates
# Bitwarden's client crypto and writes vault/data/db.sqlite3; the plaintext
# never leaves the process and is never written down)
# ─────────────────────────────────────────────────────────────────────────────
vaultwarden-list-users:
>@bash scripts/modules/vaultwarden-user.sh list

vaultwarden-add-user:
>@[ -n "$(EMAIL)" ] && [ -n "$(PASS)" ] || { scripts/lib/mklog error "usage: make vaultwarden-add-user EMAIL=<addr> PASS=<password>"; exit 1; }
>@bash scripts/modules/vaultwarden-user.sh add "$(EMAIL)" "$(PASS)"

vaultwarden-del-user:
>@[ -n "$(EMAIL)" ] || { scripts/lib/mklog error "usage: make vaultwarden-del-user EMAIL=<addr>"; exit 1; }
>@bash scripts/modules/vaultwarden-user.sh del "$(EMAIL)"

# ─────────────────────────────────────────────────────────────────────────────
# Blog accounts (WriteFreely CLI inside the container: `writefreely user …`;
# the first account is the instance admin — WriteFreely allows exactly one —
# and passes USER:PASS as one argument, so the password never lands in a file.
# ─────────────────────────────────────────────────────────────────────────────
writefreely-users:
>@sqlite3 $(DATA_DIR)/blog/data/writefreely.db "SELECT id, username, COALESCE(email,''), created FROM users ORDER BY id;"

writefreely-add-user:
>@[ -n "$(USER)" ] && [ -n "$(PASS)" ] || { scripts/lib/mklog error "usage: make writefreely-add-user USER=<name> PASS=<password> [ADMIN=1]"; exit 1; }
>@docker exec writefreely ./writefreely user create $(if $(filter 1,$(ADMIN)),--admin) "$(USER):$(PASS)"

writefreely-passwd:
>@[ -n "$(USER)" ] && [ -n "$(PASS)" ] || { scripts/lib/mklog error "usage: make writefreely-passwd USER=<name> PASS=<newpassword>"; exit 1; }
>@printf '%s\n' "$(PASS)" | docker exec -i writefreely ./writefreely user reset-pass "$(USER)"

writefreely-del-user:
>@[ -n "$(USER)" ] || { scripts/lib/mklog error "usage: make writefreely-del-user USER=<name>"; exit 1; }
>@docker exec writefreely ./writefreely user delete "$(USER)"

# ─────────────────────────────────────────────────────────────────────────────
# Photos accounts (Immich) — first-run admin is created in the web UI; the
# server image ships the `immich-admin` CLI for the maintenance actions that
# have no UI equivalent.
# ─────────────────────────────────────────────────────────────────────────────
immich-users:
>@docker exec immich-server immich-admin list-users

immich-admin-pass:
>@docker exec -it immich-server immich-admin reset-admin-password

immich-grant-admin:
>@[ -n "$(EMAIL)" ] || { scripts/lib/mklog error "usage: make immich-grant-admin EMAIL=<addr>"; exit 1; }
>@docker exec immich-server immich-admin grant-admin "$(EMAIL)"

# ─────────────────────────────────────────────────────────────────────────────
# Cloud accounts (oCIS) — the `ocis` CLI inside the container. The IDM password
# has no web-UI equivalent, so a reset is an interactive `ocis idm resetpassword`
# (it reads the new password from the terminal, never from argv).
# ─────────────────────────────────────────────────────────────────────────────
ocis-status:
>@docker ps -a --filter name='^ocis$$' --format '  {{.Names}}\t{{.Status}}'
>@printf '  capabilities: '; docker exec ocis curl -fsS -m 5 -o /dev/null -w '%{http_code}\n' http://127.0.0.1:9200/ocs/v1.php/cloud/capabilities || echo unreachable

# USER is the IDM account name (default admin); prompts twice for the password.
ocis-admin-pass:
>@docker exec -it -u 1000:1000 ocis ocis idm resetpassword -u $(or $(USER),admin)

ocis-logs:
>@docker logs ocis --tail $(or $(N),50) -f

# The WebDAV door into one account's files, i.e. what a WebDAV client is
# configured with. The paths are oCIS's own (no route here decides them), so the
# recipe proves the container and the DAV route answer and then prints the URL
# for the account named by USER=<name> (default admin).
ocis-webdav:
>@[ -n "$(DOMAIN)" ] || { scripts/lib/mklog error "no DOMAIN in $(CONF) — is the instance installed?"; exit 1; }
>@printf '  container\t'; docker ps -a --filter name='^ocis$$' --format '{{.Status}}'
>@printf '  dav\t'; curl -s -o /dev/null -m 8 -w '%{http_code}\n' -X PROPFIND -H 'Depth: 0' "https://cloud.$(DOMAIN)/remote.php/dav/files/" || true
>@printf '  url\thttps://cloud.$(DOMAIN)/remote.php/dav/files/%s/\n' '$(or $(USER),admin)'

# Converge the Cloudflare zone from data/wizard.state: the ONE rule set the
# installer uses (wizard.d/lib/cloudflare.sh cf_dns). Run it after enabling a
# module whose hostname was never created, after an IP change, or when a door
# answers by IP but not by name.
dns-sync:
>@bash scripts/ops/dns-sync.sh

# Change ONE door's exposure and make it true: the answer in data/instance.conf,
# the render, the edge restart, the zone record, the dnsmasq split-DNS answer,
# then a probe from both sides and `make smoke`. The door's own restart drops
# every door for a second; leaving tailnet-vpn asks for the literal word `yes`
# (CONFIRM=yes answers it for an unattended run, and the target says so when the
# change landed but the smoke suite failed elsewhere).
vhost-exposure:
>@bash scripts/ops/vhost-exposure.sh

# The exposure wiring, read-only (renders into a temp dir with a synthetic
# instance.conf): every vhost is a target, the dnsmasq skeleton answers each
# gated host, the gate renders only under tailnet-vpn, and it precedes the
# limiter. No data/, no network, no live value.
check-exposure:
>@bash scripts/stack/check-exposure.sh

# Every vhost, read-only: the hostnames it answers, the module it belongs to,
# whether that module is installed, the exposure recorded for it and what the
# RENDERED edge actually does (gate / open). TARGET=<substring> narrows the list.
# Exits 1 if a recorded answer and the rendered door disagree — a half-applied
# vhost-exposure.
vhost-list:
>@bash scripts/ops/vhost-list.sh "$(TARGET)"

# Generate the Matrix module's secrets and runtime config (idempotent):
# modules/matrix/.env values and $DATA_DIR/matrix/{synapse,element} configs.
# Re-running never rotates a key or rewrites an existing config.
matrix-gen:
>@bash scripts/modules/matrix-gen.sh

# Recreate MAS after a version change with a dump-first safety net, then
# Synapse. Requires CONFIRM=yes.
matrix-update:
>@bash scripts/modules/matrix-update.sh

# Generate the Kopia module's secrets (idempotent): modules/kopia/.env.
kopia-gen:
>@bash scripts/modules/kopia-gen.sh

# ─────────────────────────────────────────────────────────────────────────────
# Matrix accounts — module `chat` (modules/matrix/, ESS CE: Synapse + Element +
# Matrix Authentication Service).
# An account is a Matrix user id (@name:$DOMAIN). Every recipe delegates to
# scripts/modules/matrix-admin.sh, which talks to Synapse's own admin API as
# the admin bot created at install.
# ─────────────────────────────────────────────────────────────────────────────

MATRIX_ADMIN := $(REPO)/scripts/modules/matrix-admin.sh

# Creates the account WITH the server-admin flag; matrix-add creates a plain one.
matrix-add-admin:
>@bash $(MATRIX_ADMIN) add "$(USER)" "$(PASS)" admin

# PASS is generated and printed once when omitted.
matrix-users:
>@bash $(MATRIX_ADMIN) users

matrix-add:
>@bash $(MATRIX_ADMIN) add "$(USER)" "$(PASS)"

matrix-passwd:
>@bash $(MATRIX_ADMIN) passwd "$(USER)" "$(PASS)"

# ADMIN=true|false grants or revokes the server-admin flag on the account.
matrix-flag-admin:
>@bash $(MATRIX_ADMIN) admin "$(USER)" "$(ADMIN)"

# Deactivates the account (a Matrix account is never deleted outright).
matrix-del:
>@bash $(MATRIX_ADMIN) del "$(USER)"

matrix-status:
>@bash $(MATRIX_ADMIN) status

matrix-logs:
>@bash $(MATRIX_ADMIN) logs "$(or $(N),50)"

# DESTRUCTIVE: drop the Synapse + MAS databases, delete the signing key and
# re-create ONLY the admin account. The only supported way to change the
# homeserver name (user ids are @name:<name>, so a rename is a wipe).
matrix-reset:
>@CONFIRM=$(CONFIRM) bash $(REPO)/scripts/modules/matrix-identity.sh

# ─────────────────────────────────────────────────────────────────────────────
# Kopia backups — module `kopia` (modules/kopia/). A client only: no server, no
# UI, no listener. Snapshots go over SFTP to a repository on the external backup storage
# and are taken by kefocloud.timer; these recipes drive the same CLI by hand.
# ─────────────────────────────────────────────────────────────────────────────

KOPIA_ADMIN := $(REPO)/scripts/modules/kopia-admin.sh

kopia-status:
>@bash $(KOPIA_ADMIN) status

# One-time connect: pins the target's host key, creates the repository at
# KOPIA_SFTP_PATH on KOPIA_SFTP_HOST and sets retention. Idempotent.
kopia-init:
>@bash $(KOPIA_ADMIN) init

# SOURCE is a path inside the container; without it the module snapshots its own
# read-only bind mount, read live from the container (scripts/lib/kopia-env.sh).
kopia-snapshot:
>@bash $(KOPIA_ADMIN) snapshot "$(SOURCE)"

kopia-snapshots:
>@bash $(KOPIA_ADMIN) snapshots

# Repository size: blob counts and bytes per prefix (what the disk actually holds).
kopia-stats:
>@bash $(KOPIA_ADMIN) stats

# Maintenance: decides nothing, only reclaims. INFO is read-only; maint runs the
# incremental pass, FULL=1 re-packs and drops unreferenced blobs (slow on consumer-grade external storage).
kopia-maint-info:
>@bash $(KOPIA_ADMIN) maint-info

kopia-maint-owner:
>$(call guard_confirm,kopia-maint-owner)
>@bash $(KOPIA_ADMIN) maint-owner

kopia-maint:
>$(call guard_confirm,kopia-maint)
>@bash $(KOPIA_ADMIN) maint $(if $(FULL),full,)

# Destructive: one snapshot goes. expire lets retention decide the timing,
# delete removes it and its now-unreferenced data immediately.
kopia-expire:
>$(call guard_confirm,kopia-expire)
>@[ -n "$(SNAPSHOT)" ] || { scripts/lib/mklog error "usage: make kopia-expire SNAPSHOT=<id> CONFIRM=yes"; exit 1; }
>@bash $(KOPIA_ADMIN) expire "$(SNAPSHOT)"

kopia-delete:
>$(call guard_confirm,kopia-delete)
>@[ -n "$(SNAPSHOT)" ] || { scripts/lib/mklog error "usage: make kopia-delete SNAPSHOT=<id> CONFIRM=yes"; exit 1; }
>@bash $(KOPIA_ADMIN) delete "$(SNAPSHOT)"

# Anything the wrappers above do not cover: make kopia ARGS="blob list --prefix p"
kopia:
>@[ -n "$(ARGS)" ] || { scripts/lib/mklog error 'usage: make kopia ARGS="<kopia subcommand> [flags]"'; exit 1; }
>@bash $(KOPIA_ADMIN) cli $(ARGS)

# Restore one snapshot into an empty directory INSIDE the data mount (default
# <data>/restore), so the result is visible on the host; a non-empty target is
# refused. SNAPSHOT is the id from `make kopia-snapshots`.
kopia-restore:
>@[ -n "$(SNAPSHOT)" ] || { scripts/lib/mklog error "usage: make kopia-restore SNAPSHOT=<id>  [TO=/data/restore]"; exit 1; }
>@bash $(KOPIA_ADMIN) restore "$(SNAPSHOT)" "$(TO)"

# Which folders land in a snapshot is a POLICY on the source, not a flag on the
# snapshot command: the source is the whole read-only data mount, so a pattern is
# anchored at its root (IGNORE=/mail drops <data>/mail). Read-only; the two
# writers below re-print the policy so the new rule set is visible.
kopia-policy:
>@bash $(KOPIA_ADMIN) policy "$(SOURCE)"

kopia-ignore-add:
>@[ -n "$(IGNORE)" ] || { scripts/lib/mklog error "usage: make kopia-ignore-add IGNORE=/path  (path is relative to the source root)"; exit 1; }
>@bash $(KOPIA_ADMIN) ignore-add "$(IGNORE)" "$(SOURCE)"

kopia-ignore-rm:
>@[ -n "$(IGNORE)" ] || { scripts/lib/mklog error "usage: make kopia-ignore-rm IGNORE=/path"; exit 1; }
>@bash $(KOPIA_ADMIN) ignore-rm "$(IGNORE)" "$(SOURCE)"

# Re-reads a sample of the stored packs and checks their hashes — the check
# that proves the copy on external backup storage is restorable. PERCENT defaults to 5.
kopia-verify:
>@bash $(KOPIA_ADMIN) verify "$(PERCENT)"

kopia-logs:
>@bash $(KOPIA_ADMIN) logs "$(or $(N),50)"

# ─────────────────────────────────────────────────────────────────────────────
# config/ (live <-> repo)
# config/ holds tracked copies of every host-level config. install-config
# pushes them to live.
# ─────────────────────────────────────────────────────────────────────────────

# Shared body: push config/ → live (install-config). deploy inlines this
# body plus the secrets extraction so it never chains another make target.
define install_config_cmds
# Templates carry {{TOKENS}}; scripts carry no instance values at all. Render
# the tracked skeleton into data/rendered/ first, then install from THERE — the
# repo checkout is never a source of live config.
@bash $(REPO)/scripts/render/render-all.sh
@if ! command -v ttyd >/dev/null 2>&1; then \
    scripts/lib/mklog info "installing ttyd..."; \
    curl -fsSL -o /tmp/ttyd https://github.com/tsl0922/ttyd/releases/download/1.7.7/ttyd.x86_64; \
    chmod +x /tmp/ttyd; \
    sudo install -m 0755 /tmp/ttyd /usr/local/bin/ttyd; \
    rm -f /tmp/ttyd; \
  else \
    scripts/lib/mklog info "ttyd already installed at $$(command -v ttyd)"; \
  fi
sudo install -d -m 0700 $(DATA_DIR)/goose; if sudo test -s $(DATA_DIR)/goose/.env; then :; elif sudo test -s /etc/goose/goose.env; then scripts/lib/mklog info "goose env: migrating /etc/goose/goose.env -> $(DATA_DIR)/goose/.env"; sudo cp -p /etc/goose/goose.env $(DATA_DIR)/goose/.env; else echo "GOOSE_SERVER__SECRET_KEY=$$(openssl rand -hex 32)" | sudo tee $(DATA_DIR)/goose/.env >/dev/null; fi; sudo chown root:root $(DATA_DIR)/goose/.env; sudo chmod 0600 $(DATA_DIR)/goose/.env
sudo cp $(RENDER_DIR)/config/goose/goose.service /etc/systemd/system/goose.service
bash $(REPO)/scripts/info/goose-tokens.sh
sudo cp $(RENDER_DIR)/config/ssh/50-cloud-init.conf /etc/ssh/sshd_config.d/50-cloud-init.conf
# The tracked copy keeps a PLACEHOLDER tailnet address; the live IP is rendered
# in at deploy time so an instance-specific address never lands in a tracked
# file. The old plain `cp` here silently overwrote the live
# 10-tailnet.conf with the placeholder — dnsmasq then fail-looped on
# "Cannot assign requested address" and tailnet DNS died with it.
@TS_IP=$$(tailscale ip -4 2>/dev/null | head -n1); \
    [ -n "$$TS_IP" ] || { scripts/lib/mklog error "no tailscale IP — cannot render 10-tailnet.conf"; exit 1; }; \
    sed "s/100.64.0.1/$$TS_IP/g" $(RENDER_DIR)/config/dnsmasq/10-tailnet.conf | sudo tee /etc/dnsmasq.d/10-tailnet.conf >/dev/null
sudo mkdir -p /etc/systemd/system/dnsmasq.service.d
sudo cp $(RENDER_DIR)/config/dnsmasq/dnsmasq.service.conf /etc/systemd/system/dnsmasq.service.d/override.conf
sudo cp $(RENDER_DIR)/config/sysctl/99-kefo.conf /etc/sysctl.d/99-kefo.conf
sudo sysctl --system >/dev/null
@if ! diff -q /etc/docker/daemon.json $(REPO)/config/docker/daemon.json >/dev/null 2>&1; then \
    scripts/lib/mklog info "installing /etc/docker/daemon.json (Docker daemon restart required to take effect)"; \
    sudo mkdir -p /etc/docker; \
    sudo cp $(REPO)/config/docker/daemon.json /etc/docker/daemon.json; \
    scripts/lib/mklog info "run: sudo systemctl restart docker (containers stay up via live-restore)"; \
  else \
    scripts/lib/mklog info "docker daemon config already up to date"; \
  fi
sudo cp $(RENDER_DIR)/config/ttyd/ttyd.service /etc/systemd/system/ttyd.service
sudo cp $(RENDER_DIR)/config/bash/banner.sh /etc/kefo-banner.sh
sudo chmod 0644 /etc/kefo-banner.sh
@grep -qxF '. /etc/kefo-banner.sh' "$$HOME/.bashrc" || printf '%s\n' '. /etc/kefo-banner.sh' >> "$$HOME/.bashrc"
sudo cp $(RENDER_DIR)/config/fail2ban/jail.d/sshd.conf /etc/fail2ban/jail.d/sshd.conf
>@sudo install -d -m 0755 /etc/fail2ban/filter.d /etc/fail2ban/jail.d $(DATA_DIR)/logs/caddy
>@sudo cp $(RENDER_DIR)/config/fail2ban/filter.d/*.conf /etc/fail2ban/filter.d/
# A web-*.conf jail whose logpath does not exist kills the whole fail2ban
# service on start (it enables the jail, cannot open the file, exits 255) —
# taking the sshd jail down with it. Install only jails whose Caddy log the
# edge has actually created; remove a stale copy left by an earlier run.
>@for f in $(RENDER_DIR)/config/fail2ban/jail.d/web-*.conf; do \
    [ -f "$$f" ] || continue; \
    name=$$(basename "$$f"); \
    logpath=$$(sed -n 's/^logpath[[:space:]]*=[[:space:]]*//p' "$$f" | head -1); \
    if [ -n "$$logpath" ] && [ -e "$$logpath" ]; then \
      sudo cp "$$f" /etc/fail2ban/jail.d/; \
      scripts/lib/mklog info "fail2ban jail $$name installed ($$logpath present)"; \
    else \
      sudo rm -f "/etc/fail2ban/jail.d/$$name"; \
      scripts/lib/mklog warn "fail2ban jail $$name skipped: log source $${logpath:-<unset>} is absent"; \
    fi; \
  done
# A jail removed or RENAMED in config/ must leave the host too: the old
# web-element jail would otherwise keep watching element.log beside the new
# web-element-client one, the same offender banned twice and a stale name live
# in fail2ban's own configuration.
>@for f in /etc/fail2ban/jail.d/web-*.conf; do \
    [ -e "$$f" ] || continue; \
    name=$$(basename "$$f"); \
    [ -e "$(RENDER_DIR)/config/fail2ban/jail.d/$$name" ] && continue; \
    sudo rm -f "$$f"; \
    scripts/lib/mklog info "fail2ban jail $$name removed (no longer in config/)"; \
  done
# Logging: ONE namespace ({{LOG_DIR}}) for every log this project writes,
# bounded by ONE logrotate rule. Docker output is capped globally in
# config/docker/daemon.json (10m x3); no journald drop-in exists —
# caps — nothing here logs unboundedly, and nothing uses chronicle-style
# per-event logging.
sudo install -d -m 0755 $(DATA_DIR)/logs
sudo cp $(RENDER_DIR)/config/logrotate/instance /etc/logrotate.d/instance
sudo chmod 0644 /etc/logrotate.d/instance
sudo systemctl enable --now fail2ban
sudo ufw --force delete allow from 172.22.0.0/16 to any port 7681 proto tcp 2>/dev/null || true
sudo cp $(RENDER_DIR)/config/systemd/kefo-stack.service /etc/systemd/system/kefo-stack.service
sudo cp $(RENDER_DIR)/config/systemd/tmux-main.service /etc/systemd/system/tmux-main.service
sudo cp $(RENDER_DIR)/config/systemd/fail2ban-tailnet-sync.service /etc/systemd/system/fail2ban-tailnet-sync.service
sudo cp $(RENDER_DIR)/config/systemd/fail2ban-tailnet-sync.timer /etc/systemd/system/fail2ban-tailnet-sync.timer
sudo cp $(RENDER_DIR)/config/systemd/kefocloud.service /etc/systemd/system/kefocloud.service
sudo cp $(RENDER_DIR)/config/systemd/kefocloud.timer /etc/systemd/system/kefocloud.timer
sudo cp $(RENDER_DIR)/config/systemd/maintenance.service /etc/systemd/system/maintenance.service
sudo cp $(RENDER_DIR)/config/systemd/maintenance.timer /etc/systemd/system/maintenance.timer
sudo systemctl daemon-reload
sudo systemctl enable --now goose ttyd
sudo systemctl enable kefo-stack.service
@scripts/lib/mklog info "boot unit installed + enabled: kefo-stack.service (every deployed compose unit comes up on boot)"
sudo systemctl enable --now fail2ban-tailnet-sync.timer
@scripts/lib/mklog info "tailnet whitelist timer installed + enabled (bans that hit a tailnet endpoint are lifted within one interval)"
sudo systemctl enable --now kefocloud.timer
@scripts/lib/mklog info "kefocloud night window installed + enabled (23:40: snapshot when kopia is installed, branch prune when a GitHub credential works; both skip quietly)"
# The midnight maintenance window owns these jobs now: it calls each unit itself
# (scripts/ops/maintenance.sh), so their own timers are masked — masked, not just
# disabled, because a package upgrade can re-enable an apt timer. The two apt
# timers go first: left running, they would race the window for the apt lock.
sudo systemctl disable --now apt-daily.timer apt-daily-upgrade.timer 2>/dev/null || true
sudo systemctl mask apt-daily.timer apt-daily-upgrade.timer >/dev/null 2>&1 || true
sudo systemctl disable --now logrotate.timer dpkg-db-backup.timer man-db.timer \
  systemd-tmpfiles-clean.timer fstrim.timer e2scrub_all.timer 2>/dev/null || true
sudo systemctl mask logrotate.timer dpkg-db-backup.timer man-db.timer \
  systemd-tmpfiles-clean.timer fstrim.timer e2scrub_all.timer >/dev/null 2>&1 || true
# The two units this window replaced: disabled, then removed from the unit dir.
sudo systemctl disable --now kopia-snapshot.timer git-prune.timer 2>/dev/null || true
sudo rm -f /etc/systemd/system/kopia-snapshot.service /etc/systemd/system/kopia-snapshot.timer \
  /etc/systemd/system/git-prune.service /etc/systemd/system/git-prune.timer
sudo systemctl daemon-reload
sudo systemctl enable --now maintenance.timer
@scripts/lib/mklog info "maintenance window installed + enabled (00:00 local: upgrade, autoremove/clean, logrotate, dpkg backup, man-db, tmpfiles, docker prune, journal vacuum, Sunday TRIM + scrub, fail2ban pass)"
sudo systemctl enable --now tmux-main.service
@scripts/lib/mklog info "tmux 'main' session ensured + enabled (make tmux-open TAG=main to attach)"
sudo systemctl restart sshd dnsmasq
@scripts/lib/mklog info "host install-config complete: goose + ttyd + dnsmasq + fail2ban + sshd + cron installed"
endef

install-config:
>$(install_config_cmds)

# Full host restore: config/ → live paths. Same one-shot body as
# install-config (one implementation, so the two can never diverge); module
# data and secrets are restored separately from the kopia snapshots.
deploy: install-config

# ─────────────────────────────────────────────────────────────────────────────
# Per-file install (config/<file> → live path)
# One-file sync when install-config's blanket copy is more than needed.
# Each recipe just copies + applies any post-step (daemon-reload, restart,
# chmod). Run `systemctl daemon-reload` manually if you stack systemd
# units in one batch and want one reload at the end.
# ─────────────────────────────────────────────────────────────────────────────

.PHONY: install-goose install-ttyd install-ssh \
        install-dnsmasq-conf install-dnsmasq-override install-resolv \
        install-docker install-sysctl install-cron

install-goose:
>@echo "install-goose: goose.service"
>@sudo install -d -m 0700 $(DATA_DIR)/goose; if sudo test -s $(DATA_DIR)/goose/.env; then scripts/lib/mklog info "goose env already present: $(DATA_DIR)/goose/.env"; elif sudo test -s /etc/goose/goose.env; then scripts/lib/mklog info "goose env: migrating /etc/goose/goose.env -> $(DATA_DIR)/goose/.env"; sudo cp -p /etc/goose/goose.env $(DATA_DIR)/goose/.env; else echo "GOOSE_SERVER__SECRET_KEY=$$(openssl rand -hex 32)" | sudo tee $(DATA_DIR)/goose/.env >/dev/null; fi; sudo chown root:root $(DATA_DIR)/goose/.env; sudo chmod 0600 $(DATA_DIR)/goose/.env
>@sudo cp $(RENDER_DIR)/config/goose/goose.service /etc/systemd/system/goose.service
>@sudo systemctl daemon-reload
>@sudo systemctl restart goose

install-ttyd:
>@echo "install-ttyd: ttyd.service"
>@if grep -qs 'ttyd.service' /proc/self/cgroup; then \
    scripts/lib/mklog error "This shell runs inside ttyd (web terminal) — restarting ttyd now would kill this shell and anything under it (agent sessions, tmux). Run install-ttyd from SSH or a local terminal instead."; \
    exit 1; \
  fi
>@sudo cp $(RENDER_DIR)/config/ttyd/ttyd.service /etc/systemd/system/ttyd.service
>@sudo systemctl daemon-reload
>@sudo systemctl restart ttyd

install-ssh:
>@echo "install-ssh: 50-cloud-init.conf"
>@sudo cp $(RENDER_DIR)/config/ssh/50-cloud-init.conf /etc/ssh/sshd_config.d/50-cloud-init.conf
>@sudo sshd -t && sudo systemctl restart sshd

install-dnsmasq-conf:
>@echo "install-dnsmasq-conf: 10-tailnet.conf"
>@TS_IP=$$(tailscale ip -4 2>/dev/null | head -n1); \
    [ -n "$$TS_IP" ] || { scripts/lib/mklog error "no tailscale IP — cannot render 10-tailnet.conf"; exit 1; }; \
    sed "s/100.64.0.1/$$TS_IP/g" $(RENDER_DIR)/config/dnsmasq/10-tailnet.conf | sudo tee /etc/dnsmasq.d/10-tailnet.conf >/dev/null; \
    scripts/lib/mklog info "dnsmasq split-DNS rendered for $$TS_IP"
>@sudo systemctl restart dnsmasq

# Deliberately NOT part of install-config: this must run only once tailscaled is
# up and holding the split-DNS route for $(DOMAIN). Tailscale owns the CONTENT
# (its resolver 100.100.100.100 + the tailnet search domain), so the recipe
# forces it to write a fresh one and then makes the file immutable — the hosting
# provider's own /admin/resolvconf rewrites it with its DHCP resolvers at boot
# and in a daily pass (its BSD path locks the file with chflags schg for the same
# reason), and one rewrite takes MagicDNS, and every container created
# afterwards, with it. Locking tailscale's own content, rather than a tracked
# copy, is also why tailscaled stops retrying: its desired config is on disk.
install-resolv:
>@echo "install-resolv: lock /etc/resolv.conf at Tailscale's resolver (MagicDNS + the $(DOMAIN) split-DNS route)"
>@sudo test -f /etc/resolv.conf.pre-tailscale.bak || sudo cp -p /etc/resolv.conf /etc/resolv.conf.pre-tailscale.bak
>@sudo chattr -i /etc/resolv.conf 2>/dev/null || true
>@tailscale set --accept-dns=false >/dev/null 2>&1; tailscale set --accept-dns=true >/dev/null 2>&1
>@for i in $$(seq 1 10); do grep -q '^nameserver 100\.100\.100\.100' /etc/resolv.conf && break; sleep 1; done
>@grep -q '^nameserver 100\.100\.100\.100' /etc/resolv.conf || { scripts/lib/mklog error "tailscaled did not write /etc/resolv.conf — is tailscaled up ('tailscale status')?"; exit 1; }
>@sudo chmod 0644 /etc/resolv.conf
>@sudo chattr +i /etc/resolv.conf || scripts/lib/mklog error "chattr +i failed — the provider's /admin/resolvconf can rewrite /etc/resolv.conf at its next pass"
>@if getent hosts vault.$(DOMAIN) >/dev/null 2>&1; then scripts/lib/mklog info "split-DNS works: vault.$(DOMAIN) resolves to the tailnet"; else scripts/lib/mklog error "vault.$(DOMAIN) does not resolve — check 'tailscale dns status' (Split DNS Routes)"; fi

install-dnsmasq-override:
>@echo "install-dnsmasq-override: dnsmasq.service.d/override.conf"
>@sudo mkdir -p /etc/systemd/system/dnsmasq.service.d
>@sudo cp $(RENDER_DIR)/config/dnsmasq/dnsmasq.service.conf /etc/systemd/system/dnsmasq.service.d/override.conf
>@sudo systemctl daemon-reload
>@sudo systemctl restart dnsmasq

install-docker:
>@echo "install-docker: /etc/docker/daemon.json (Docker daemon restart required)"
>@sudo mkdir -p /etc/docker
>@sudo cp $(REPO)/config/docker/daemon.json /etc/docker/daemon.json
>@echo "Run: sudo systemctl restart docker  (containers stay up via live-restore)."

install-sysctl:
>@echo "install-sysctl: 99-kefo.conf"
>@sudo cp $(RENDER_DIR)/config/sysctl/99-kefo.conf /etc/sysctl.d/99-kefo.conf
>@sudo sysctl --system >/dev/null

install-cron:
>@echo "install-cron: nothing to install — no module needs a host cron job"

# ──────────────────────────────────────────────────────────────────────────────
# Backups
# ──────────────────────────────────────────────────────────────────────────────

.PHONY: backup

# One snapshot of every module's data, through Kopia — a client, no server.
# The repository lives on the external backup storage named by KOPIA_SFTP_* and holds every
# data dir plus the rendered config; kefocloud.timer runs the same command once a
# day (quietly skipping when it cannot), and retention, verification and restore
# are `make kopia-*`. Run by hand, this recipe is the loud one: it reports the
# failure and exits non-zero.
backup:
>@bash $(REPO)/scripts/modules/kopia-admin.sh snapshot "$(SOURCE)"

# Tmux sessions
# Persistent terminal sessions on the host — detach (Ctrl-b d) and the
# shell + whatever's running inside it stays alive; reattach from any
# terminal with `make tmux-open TAG=<n>` (or `tmux attach -t <n>`).
# ─────────────────────────────────────────────────────────────────────────────

.PHONY: tmux-new tmux-open tmux-kill tmux-list

tmux-new:
>@if [ -z "$(TAG)" ]; then \
    scripts/lib/mklog error "usage: make tmux-new TAG=<session>   (TAG is required)"; \
    exit 1; \
  fi
>@if tmux has-session -t "$(TAG)" 2>/dev/null; then \
    echo "Session '$(TAG)' already exists. Attach with: make tmux-open TAG=$(TAG)"; \
    exit 1; \
  fi
>@tmux new -s "$(TAG)" -d
>@echo "Created detached session '$(TAG)'. Attach with: make tmux-open TAG=$(TAG)"
>@echo "  (or: tmux attach -t $(TAG))"

tmux-open:
>@if [ -z "$(TAG)" ]; then \
    scripts/lib/mklog error "usage: make tmux-open TAG=<session>"; \
    exit 1; \
  fi
>@if ! tmux has-session -t "$(TAG)" 2>/dev/null; then \
    echo "Session '$(TAG)' does not exist. Create it with: make tmux-new TAG=$(TAG)"; \
    exit 1; \
  fi
>@tmux attach -t "$(TAG)"

tmux-kill:
>@if [ -z "$(TAG)" ]; then \
    scripts/lib/mklog error "usage: make tmux-kill TAG=<session>"; \
    exit 1; \
  fi
>@if ! tmux has-session -t "$(TAG)" 2>/dev/null; then \
    echo "Session '$(TAG)' does not exist."; \
    exit 1; \
  fi
>@tmux kill-session -t "$(TAG)"
>@echo "Killed session '$(TAG)'"

tmux-list:
>@tmux ls 2>/dev/null || echo "No tmux sessions."

# ─────────────────────────────────────────────────────────────────────────────
# Migration
# ─────────────────────────────────────────────────────────────────────────────

.PHONY: migrate

migrate:
>@awk '/^## Migration/{f=1} f&&/^## Commands/{exit} f' $(REPO)/docs/MANUAL.md

# ─────────────────────────────────────────────────────────────────────────────
# Git
# ─────────────────────────────────────────────────────────────────────────────

.PHONY: git-issue git-start git-branch git-switch git-del git-branches git-pr git-land git-pull git-add git-com git-push git-force-push git-audit pr-guard prose-audit git-split git-prune

# The branch + pull-request workflow. `main` is write-once: a
# change is made on a branch named temp-<N> (temp-1, temp-2, … derived from the
# branches that exist, never hardcoded) and merged through a pull request a
# human reviews on GitHub. scripts/hooks/pre-push refuses any push to main, so
# the refusal holds even when the recipe is bypassed. Every recipe delegates to
# scripts/ops/git-pr.sh, which is the only place the flow is written down.

# File an issue in the GitHub tracker BEFORE the branch that fixes it — the
# issue is the record, and `make git-pr ISSUE=<n>` links the pull request to it
# with `Closes #<n>`. TITLE is required. LABEL is a comma-separated list from
# the tracker's live label set: at least one label is required. BODY is a file
# holding the problem, then '**Fix:**' —
# without one the body is read from stdin. An existing title is left alone.
git-issue:
>@bash scripts/ops/git-pr.sh issue $(if $(TITLE),--title "$(TITLE)",) $(if $(LABEL),--labels "$(LABEL)",) $(if $(BODY),--body-file "$(BODY)",)
git-start:
>@bash scripts/ops/git-pr.sh start

# Create + switch to a branch off a freshly pulled BASE (default main). Bare
# `make git-branch` picks the next free temp-<N>, exactly like git-start;
# NAME=<branch> creates that name instead, for a branch that is not temp-<N>.
git-branch:
>@bash scripts/ops/git-pr.sh start $(if $(NAME),--name $(NAME),) $(if $(BASE),--base $(BASE),)

# Switch to an existing branch — local, or origin's (tracked on the way in).
# BRANCH is required. Refuses with a dirty tree rather than carrying changes
# across branches.
git-switch:
>@bash scripts/ops/git-pr.sh switch $(BRANCH)

# Delete a LOCAL branch. Never the base, never the current one, and never one
# whose commits are not in HEAD (that is an unmerged pull request) unless
# FORCE=1. The remote copy is removed by GitHub when the PR is merged.
git-del:
>@bash scripts/ops/git-pr.sh delete $(BRANCH) $(if $(FORCE),--force,)

# Every local branch with its distance from origin/BASE, origin-only branches,
# and the next free temp-<N>.
git-branches:
>@bash scripts/ops/git-pr.sh list

# Audit the branch, push it, then open the pull request with an
# authenticated gh (or print the compare URL and a PR body). ISSUE=<n> writes
# `Closes #<n>`, linking the issue to the PR; without one, the body uses the
# new-feature form (how it works / benefits / risks). BASE=<branch> opens the PR
# into that branch instead of main (a stacked change). The body ends with the
# PR's one `## Revert` recipe. A human reviews and merges — nothing
# here merges.
git-pr:
>@bash scripts/ops/git-pr.sh submit $(if $(ISSUE),--issue $(ISSUE),) $(if $(BASE),--base $(BASE),)


# After the pull request is MERGED: fast-forward the base branch onto
# origin/BASE and drop the local branch. Refuses when the PR is not merged yet.
git-land:
>@bash scripts/ops/git-pr.sh land $(if $(BASE),--base $(BASE),)

git-pull:
>cd $(REPO) && git pull --ff-only

# Commit-hygiene monitor (scripts/info/git-audit.sh). Walks a revision range and
# reports the one thing a commit cannot check about itself: a change wider
# than ten files, the same limit the pre-commit hook splits on). Default range: what a push would publish; RANGE=<a..b> audits anything (RANGE=origin/main
# = the whole published history). The pre-push hook runs it over every pushed
# range and refuses on a violation — that is the only way to catch a commit made
# in the GitHub web editor, which runs no local hook.
git-audit:
>@bash scripts/info/git-audit.sh $(RANGE)

# Pull-request shape (scripts/info/pr-guard.sh). Refuses a branch whose tree
# equals the base (the squash merge would change nothing) and one that renames
# a path the base changed (GitHub reads delete/modify, and the base's work is
# left behind). RANGE=<a..b> checks any pair; BASE=<ref> picks another target.
pr-guard:
>@bash scripts/info/pr-guard.sh $(RANGE)

# Prose monitor (scripts/info/prose-audit.sh). Comments and user-facing strings
# describe the CURRENT configuration only: no docs/ path, no size or duration
# measured on one host, no other machine or its live address, no plan or guess
# Whole tree, read-only; the pre-push hook and `make git-pr`
# both gate on it.
prose-audit:
>@bash scripts/info/prose-audit.sh

# The rewriter behind the two hooks (scripts/info/git-split.sh). It performs the
# fix `git-audit` only reports: split an oversized commit into one commit per
# chunk of ten files — a replay/rebase over the given range. Refuses to
# rewrite any published commit, and needs a clean worktree. RANGE defaults to what
# a push would publish (`make git-split RANGE=<a..b>`); `ARGS=--dry-run` reports
# only. The prepare-commit-msg hook calls it with --staged; the pre-push hook
# calls it over the pushed range.
git-split:
>@bash scripts/info/git-split.sh $(ARGS) $(RANGE)

git-add:
>cd $(REPO) && git add -A

git-com:
>@if [ -z "$(MSG)" ]; then \
    scripts/lib/mklog error "usage: make git-com MSG=\"...\"  (MSG is required)"; \
    exit 1; \
  fi
>cd $(REPO) && git commit -m "$(MSG)"

git-push:
>cd $(REPO) && git push

# Drop LOCAL branches whose pull request landed (upstream gone after a fetch):
# what the nightly kefocloud window runs (and this manual run is the loud one: a
# fetch that cannot reach the remote exits non-zero). DRYRUN=1 prints the plan and changes
# nothing. Never touches the base, the current branch, or the remote.
git-prune:
>@bash scripts/ops/git-prune.sh

# Force-push a branch whose history was rewritten (identity swap, linearization,
# path scrub). --force-with-lease ONLY: it refuses when the remote tip is not the
# one we last fetched, so it can never clobber a commit pushed from elsewhere.
# BRANCH is required and may list several branches. Before any rewrite keep the
# old tip in a refs/backup/* ref (that ref is the revert path).
# Revert of a rewrite pushed this way: git reset --hard <refs/backup/* tip>, then
# make git-force-push BRANCH=<branch>.
git-force-push:
>@[ -n "$(BRANCH)" ] || { scripts/lib/mklog error "usage: make git-force-push BRANCH=<branch> [BRANCH2 …]"; exit 1; }
>cd $(REPO) && git push --force-with-lease origin $(BRANCH)

# ─────────────────────────────────────────────────────────────────────────────
# Help (default goal) — scripts/info/help.sh renders both lists in the
# scripts/info/fetch.sh house style (aligned colored rows, colors off when
# piped). help = the common daily surface; help-more = the granular /
# technical recipes; each points at the other.
# ─────────────────────────────────────────────────────────────────────────────

.PHONY: goose-secret goose-tokens

# Token policy → the live goose settings store (config/goose/token-policy.yaml
# → ~/.config/goose/config.yaml). Idempotent, no restart needed: goose reads
# the store when a session starts, so running sessions are untouched.
goose-tokens:
>@bash $(REPO)/scripts/info/goose-tokens.sh

# Rotate the goose server secret (the .env is root:root 0600; the unit reads
# it through EnvironmentFile=, so a restart is part of the rotation).
goose-secret:
>@sudo $(REPO)/scripts/ops/goose-secret.sh

.DEFAULT_GOAL := help
.PHONY: help help-more

help:
>@bash scripts/info/help.sh core

help-more:
>@bash scripts/info/help.sh more
# ─────────────────────────────────────────────────────────────────────────────
# taildrop helpers
# ─────────────────────────────────────────────────────────────────────────────
.PHONY: taildrop-file taildrop-folder

# Same device argument as the taildrop helpers (TAILDROP, defined at the top).
# make taildrop-file FILE=path TAILDROP=<device>    (sudo tailscale file cp)
# make taildrop-folder DIR=path TAILDROP=<device>
taildrop-file:
>@[ -n "$(FILE)" ] || { scripts/lib/mklog error "usage: make taildrop-file FILE=<path> TAILDROP=<device>"; exit 1; }
>@[ -n "$(TAILDROP)" ] || { scripts/lib/mklog error "usage: make taildrop-file FILE=<path> TAILDROP=<device>"; exit 1; }
>@sudo tailscale file cp "$(FILE)" "$(TAILDROP):"

taildrop-folder:
>@[ -n "$(DIR)" ] || { scripts/lib/mklog error "usage: make taildrop-folder DIR=<folder> TAILDROP=<device>"; exit 1; }
>@[ -n "$(TAILDROP)" ] || { scripts/lib/mklog error "usage: make taildrop-folder DIR=<folder> TAILDROP=<device>"; exit 1; }
>@sudo tailscale file cp -r "$(DIR)" "$(TAILDROP):"

# ─────────────────────────────────────────────────────────────────────────────
# Goose recipes — reusable read-only agent tasks (recipes/*.yaml).
# Every recipe inspects and reports; it never mutates the host. The operator
# applies changes after review. `make goose-recipes` lists them. The recipe
# path is the repo-local recipes/ dir so the recipes stay versioned with the
# scripts and docs they operate on.
# ─────────────────────────────────────────────────────────────────────────────

GOOSE_RECIPE_PATH ?= $(REPO)/recipes

.PHONY: goose-recipes goose-audit goose-review goose-troubleshoot \
	goose-check-backups goose-check-network goose-validate-installer \
	goose-audit-docs goose-deploy-plan

goose-recipes:
>@GOOSE_RECIPE_PATH=$(GOOSE_RECIPE_PATH) goose recipe list

goose-audit:
>@GOOSE_RECIPE_PATH=$(GOOSE_RECIPE_PATH) goose run --recipe audit-server $(if $(FOCUS),--params focus_area=$(FOCUS),) --params GITHUB_USER=$(GITHUB_USER)

goose-review:
>@[ -n "$(MODULE)" ] || { scripts/lib/mklog error "usage: make goose-review MODULE=<$(MODULES)>"; exit 1; }
>@GOOSE_RECIPE_PATH=$(GOOSE_RECIPE_PATH) goose run --recipe review-module --params module=$(MODULE) --params GITHUB_USER=$(GITHUB_USER)

goose-troubleshoot:
>@[ -n "$(SERVICE)" ] || { scripts/lib/mklog error "usage: make goose-troubleshoot SERVICE=<hostname|container|recipe>"; exit 1; }
>@GOOSE_RECIPE_PATH=$(GOOSE_RECIPE_PATH) goose run --recipe troubleshoot-service --params service=$(SERVICE) --params GITHUB_USER=$(GITHUB_USER)

goose-check-backups:
>@GOOSE_RECIPE_PATH=$(GOOSE_RECIPE_PATH) goose run --recipe check-backups $(if $(FOCUS),--params focus=$(FOCUS),) --params GITHUB_USER=$(GITHUB_USER)

goose-check-network:
>@GOOSE_RECIPE_PATH=$(GOOSE_RECIPE_PATH) goose run --recipe check-networking $(if $(FOCUS),--params focus=$(FOCUS),) --params GITHUB_USER=$(GITHUB_USER)

goose-validate-installer:
>@GOOSE_RECIPE_PATH=$(GOOSE_RECIPE_PATH) goose run --recipe validate-installer $(if $(TARGET),--params target=$(TARGET),) --params GITHUB_USER=$(GITHUB_USER)

goose-audit-docs:
>@GOOSE_RECIPE_PATH=$(GOOSE_RECIPE_PATH) goose run --recipe audit-docs $(if $(SCOPE),--params scope=$(SCOPE),) --params GITHUB_USER=$(GITHUB_USER)

goose-deploy-plan:
>@[ -n "$(CHANGE)" ] || { scripts/lib/mklog error "usage: make goose-deploy-plan CHANGE='<what to change>'"; exit 1; }
>@GOOSE_RECIPE_PATH=$(GOOSE_RECIPE_PATH) goose run --recipe deployment-plan --params change=$(CHANGE) --params GITHUB_USER=$(GITHUB_USER)
