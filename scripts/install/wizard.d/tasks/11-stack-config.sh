# wizard.d/tasks/11-stack-config.sh — `Stack Config`: runtime dirs, data/instance.conf, module .env seeding.

prep_dirs() {
  # All external (untracked) state lives under $DATA = $REPO/data, matching
  # the compose bind mounts; the repo tree itself stays clean (.gitignore has /data/).
  mkdir -p $ROOT/data/vault/data \
               $ROOT/data/kuma/data \
               $ROOT/data/homarr/appdata \
               $ROOT/data/mailserver/data \
               $ROOT/data/mailserver/mail \
               $ROOT/data/mailserver/filter \
               $ROOT/data/mailserver/dkim \
               $ROOT/data/mailserver/redis \
               $ROOT/data/mailserver/certs \
               $ROOT/data/mailserver/overrides/nginx \
               $ROOT/data/mailserver/overrides/dovecot \
               $ROOT/data/mailserver/overrides/postfix \
               $ROOT/data/mailserver/overrides/rspamd \
               $ROOT/data/mailserver/roundcube \
               $ROOT/data/matrix/synapse \
               $ROOT/data/matrix/element \
               $ROOT/data/matrix/mas \
               $ROOT/data/matrix/mas/keys \
               $ROOT/data/matrix/pgdata \
               $ROOT/data/matrix/mas-pgdata \
               $ROOT/data/kopia/config \
               $ROOT/data/kopia/ssh \
               $ROOT/data/ocis/data \
               $ROOT/data/ocis/config \
               $ROOT/data/photos/library \
               $ROOT/data/photos/cache \
               $ROOT/data/photos/pgdata \
               $ROOT/data/blog/data \
               $ROOT/data/download \
               $ROOT/data/logs/caddy \
               $ROOT/data/pages/www
  # The web root is INSTANCE DATA (the repo ships no pages): pages live only in
  # $ROOT/data/pages/www, edited in place by the operator; `make render` never
  # touches them. Created 0755 read-only-writable by the edge (the container
  # mounts it ro).
  # Recursive chowns only when the ownership is actually wrong: on an installed
  # instance these trees can hold hundreds of thousands of files, and a re-run
  # that walks them all just to find nothing to change is pure cost. The check is
  # per top-level dir and falls back to "fix it" whenever stat cannot tell.
  need_chown() { [ "$(stat -c '%u' "$1" 2>/dev/null || echo x)" != "$2" ]; }
  # A chown that prints would print UNDER the live checklist, uncounted, and one
  # stray line shifts the animator's relative moves by a row — the failed row is
  # then painted over by an [EXEC] frame (2026-10-28). Log it instead; a real
  # ownership problem is surfaced by the verification at the end of this
  # function, which fails the task.
  chown_tree() { sudo chown -R "$2" "$1" >>"$LOG" 2>&1; }
  need_chown $ROOT/data/vault/data 1000      && chown_tree $ROOT/data/vault/data 1000:1000
  # Synapse runs as uid 991 inside its image and writes the media store, the
  # signing key and its own state there; the Element config is read-only for
  # the edge and stays root-owned.
  need_chown $ROOT/data/matrix/synapse 991   && chown_tree $ROOT/data/matrix/synapse 991:991
  # oCIS runs as uid 1000 (the compose file's `user:`), and its tree is the
  # largest thing on the box: the guard is per top-level dir, so a converged
  # install never walks it.
  need_chown $ROOT/data/ocis/data 1000       && chown_tree $ROOT/data/ocis/data 1000:1000
  need_chown $ROOT/data/ocis/config 1000     && chown_tree $ROOT/data/ocis/config 1000:1000
  # Mailu's front/postfix/rspamd run as root, so filter/dkim/certs/overrides
  # stay root-owned. The mail store is NOT one of them: dovecot.conf sets
  # mail_uid/mail_gid = mail, so the imap/lmtp children run as uid 8 (gid 12)
  # and a root:root 0700 /mail makes every folder LIST fail — "Permission
  # denied (euid=8(mail) ... /mail, dir owned by 0:0 mode=0700)" — while login
  # still succeeds and Roundcube renders an empty mailbox / 500.
  # mailserver/data is NOT root-owned either: that mount is the SQLite
  # config store mailu-admin opens AS uid 100:1000
  # (gunicorn runs as `mailu` after /start.py drops privileges). A root:root
  # 0700 there makes every DB route 500 ("unable to open database file") while
  # the container still reports healthy — 2026-10-19 and again 2026-10-29,
  # because this loop used to chown it back to root. `make mail-doctor`
  # reproduces it, `make mail-fix-perms` repairs it. Roundcube remains uid 33.
  # mailserver/redis is the EXCEPTION and must NOT be root-owned: redis:alpine
  # re-execs redis-server as its `redis` user (uid 999/gid 1000) via su-exec, so
  # a root:root 0700 mount makes every BGSAVE fail ("Failed opening the temp RDB
  # file ... Permission denied"). Redis then enters MISCONF and
  # stop-writes-on-bgsave-error rejects every write, which surfaces as every
  # mail login failing.
  for d in filter dkim certs overrides; do
    need_chown "$ROOT/data/mailserver/$d" 0 && chown_tree "$ROOT/data/mailserver/$d" root:root
  done
  need_chown "$ROOT/data/mailserver/mail" 8 && chown_tree "$ROOT/data/mailserver/mail" 8:12
  need_chown "$ROOT/data/mailserver/data" 100 && chown_tree "$ROOT/data/mailserver/data" 100:1000
  need_chown "$ROOT/data/mailserver/redis" 999 && chown_tree "$ROOT/data/mailserver/redis" 999:1000
  need_chown $ROOT/data/mailserver/roundcube 33 && chown_tree $ROOT/data/mailserver/roundcube 33:33
  # root-owned: the kopia client config/ssh key, the public drop folder and the
  # instance web roots (read-only from the edge container).
  # Each PostgreSQL data dir stays root-owned — the postgres entrypoint chowns
  # it to its own uid on first boot.
  for d in kopia download photos blog; do
    need_chown "$ROOT/data/$d" 0 && chown_tree "$ROOT/data/$d" root:root
  done
  # The web root is data/pages/www (one tree per vhost, created above), NOT
  # data/www: the old path never existed, so this chown printed "cannot access
  # .../data/www" to the console and the failure was ignored.
  need_chown "$ROOT/data/pages/www" 0 && chown_tree "$ROOT/data/pages/www" root:root
  # The container-side id above is what the IMAGE runs as, not a guess. One
  # exception, measured rather than assumed: DMS's image creates /var/log/mail
  # owned by its `syslog` user (uid 113), and the daemons it runs write there as
  # `docker` — so forcing that dir to 5000 breaks mail logging. Every other
  # mount is the compose user. A `chown` to an id that does not exist, or an
  # image that changed its runtime user, leaves a mount the app cannot write —
  # which surfaces much later as an opaque app error (Vaultwarden "unable to
  # open database file", Synapse failing to write its media store) on a stack
  # whose containers all report healthy.
  prep_dirs_verify || fail prep_dirs "$PREP_DIR_ERR"
}

# The ownership verdict for the dirs prep_dirs above just chowned — the only
# proof the chowns worked. Split out of prep_dirs so the tag's re-check can ask
# the question without re-walking the trees.
prep_dirs_verify() {
  local d want got
  for spec in "vault/data 1000" "matrix/synapse 991" \
              "ocis/data 1000" "ocis/config 1000" \
              "mailserver/data 100" "mailserver/mail 8" "mailserver/dkim 0" \
              "mailserver/redis 999" "mailserver/roundcube 33" \
              "photos 0" "blog 0" \
              "pages/www 0"; do
    set -- $spec; d="$DATA/$1"; want="$2"
    got=$(stat -c '%u' "$d" 2>/dev/null || echo "")
    [ "$got" = "$want" ] || { PREP_DIR_ERR="$d is owned by uid ${got:-?} — its container runs as uid $want (see prep_dirs in this script)"; return 1; }
  done
  return 0
}

# Write data/instance.conf ONLY (no render). Split out because the file must
# exist complete before the FIRST template renders — see wizard.sh's call after
# ask_inputs: the Host Services row (make install-config) renders the vhosts and
# the dnsmasq conf, and both carry {{IF <VHOST>_EXPOSURE=…}} gates that a file
# without the answers cannot resolve (2026-11-15).
write_instance_conf_file() {
  # data/instance.conf is the ONE place this instance's values live: templates
  # are rendered from it (make render) and scripts read it (scripts/lib/instance.sh).
  # Values we do not own here (SERVER_IP, EMAIL, TIMEZONE) are PRESERVED from an
  # existing file — re-running the installer must never wipe them.
  local f="$DATA/instance.conf" keep="" have_kopia="" old_exp="" _v _k _val
  mkdir -p "$DATA"
  [ -f "$f" ] && keep=$(grep -E '^(SERVER_IP|EMAIL|TIMEZONE|KOPIA_SFTP_[A-Z]+)=' "$f" || true)
  # The recorded exposure answers, captured BEFORE the rewrite below truncates
  # the file: a repair that did not re-ask (every door already valid) must keep
  # what the operator chose, not fall back to a default.
  [ -f "$f" ] && old_exp=$(grep -E '^[A-Z0-9_]+_EXPOSURE=' "$f" || true)
  grep -q '^KOPIA_SFTP_HOST=' <<<"$keep" && have_kopia=1
  {
    echo "# data/instance.conf — the values for THIS host (untracked, mode 0600)."
    echo "# Written by the installer. Edit by hand and run 'make render' to apply."
    printf 'DOMAIN=%s\n' "$DOMAIN"
    printf 'HOSTNAME=%s\n' "${NODE_NAME:-$(hostname -s)}"
    printf 'OPERATOR=%s\n' "root"
    # Written only when it is real: a placeholder here would render
    # {{GITHUB_USER}} into vhosts as 'exampleuser' instead of staying loud.
    [ -n "${GITHUB_USER:-}" ] && [ "$GITHUB_USER" != "exampleuser" ] \
      && printf 'GITHUB_USER=%s\n' "$GITHUB_USER"
    printf 'REPO_NAME=%s\n' "${REPO_NAME:-$(basename "$REPO")}"
    printf 'REPO_DIR=%s\n' "$REPO"
    printf 'DATA_DIR=%s\n' "$DATA"
    printf 'LOG_DIR=%s\n' "$LOG_DIR"
    # The backup target is only meaningful with the module on, and a re-run must
    # never overwrite it with newer-but-empty prompt answers: an existing value
    # in `keep` wins.
    if [ -z "$have_kopia" ] && mod_on kopia && [ -n "${KOPIA_SFTP_HOST:-}" ]; then
      printf 'KOPIA_SFTP_HOST=%s\n' "$KOPIA_SFTP_HOST"
      printf 'KOPIA_SFTP_PORT=%s\n' "${KOPIA_SFTP_PORT:-22}"
      printf 'KOPIA_SFTP_USER=%s\n' "$KOPIA_SFTP_USER"
      printf 'KOPIA_SFTP_PATH=%s\n' "$KOPIA_SFTP_PATH"
    fi
    [ -n "$keep" ] && printf '%s\n' "$keep"
    # One exposure answer per Caddy vhost FILE, so no template branch is ever
    # driven by a missing key (scripts/lib/exposure.sh reads these). A vhost of
    # a module this run does not install gets `tailnet-vpn`: there is no route
    # to publish, cf_dns deletes its A record, and the gate stays — never an
    # invented public door. The two fixed doors are recorded here too: ttyd is
    # always tailnet-vpn, the core www/apex pages always cloudflare-dns.
    for _v in $(exposure_all); do
      _k="$(exposure_key "$_v")_EXPOSURE"
      _val="${!_k:-}"
      # Prompt answer first, then the answer already on disk, then the default.
      exposure_valid "$_val" || _val="$(sed -n "s/^$_k=//p" <<<"$old_exp" | tail -n1)"
      exposure_valid "$_val" || {
        case "$_v" in
          www) _val=cloudflare-dns ;;
          *)   _val=tailnet-vpn ;;
        esac
      }
      printf '%s=%s\n' "$_k" "$_val"
    done
  } > "$f"
  chmod 600 "$f"
  detail "  instance.conf written ($f) — every template renders from it"
}

write_instance_conf() {
  write_instance_conf_file
  # compose gets the same values through the marked block in each .env
  bash "$REPO/scripts/render/render-all.sh" >>"$LOG" 2>&1 || fail render
}

seed_stack() {
  cd "$REPO" || exit 1
  # The repo already carries the canonical naming (modules/caddy,
  # container $DOMAIN, vhosts/<host>.caddy, user root) — no domain
  # renames apply. Each module's credentials and secrets are seeded ONLY when
  # that module is on: a module the operator turned off gets no admin creds, no
  # SMTP sender and no stack secrets minted for it (the goose secret, which the
  # host service always needs, is core).
  if mod_on chat; then
    # Secrets + Synapse's homeserver.yaml + Element's runtime config. The
    # script seeds per key and never rewrites an existing file, so a re-run
    # leaves a working deployment alone.
    detail "  matrix secrets + configs via matrix-gen"
    make matrix-gen >>"$LOG" 2>&1 || fail matrix_gen
  fi
  if mod_on kopia; then
    detail "  kopia secrets via kopia-gen"
    make kopia-gen >>"$LOG" 2>&1 || fail kopia_gen
  fi
  if mod_on mail; then
    # Mailu configuration (gitignored modules/mailserver/.env, read as env_file
    # by every Mailu container). Secrets are minted once and reused on a
    # re-run; the initial admin is created by the admin container itself.
    local menv=modules/mailserver/.env
    [ -f "$menv" ] || { umask 077; : >"$menv"; }
    chmod 600 "$menv"
    mseed() {
      local key="$1" val="$2"
      if grep -q "^$key=" "$menv"; then
        grep -q "^$key=." "$menv" || sed -i "s|^$key=$|$key=$val|" "$menv"
      else
        echo "$key=$val" >>"$menv"
      fi
    }
    mseed MAILU_VERSION 2.0
    mseed TLS_FLAVOR mail
    mseed SUBNET 172.22.0.0/16
    mseed POSTMASTER postmaster
    mseed WEBMAIL none
    mseed MESSAGE_SIZE_LIMIT 52428800
    mseed INITIAL_ADMIN_ACCOUNT admin
    mseed INITIAL_ADMIN_DOMAIN "$DOMAIN"
    mseed INITIAL_ADMIN_MODE ifmissing
    # Installs seeded before this fix carry `update`; force the safe mode so a
    # repair converges instead of reverting the admin password on every start.
    sed -i 's/^INITIAL_ADMIN_MODE=.*/INITIAL_ADMIN_MODE=ifmissing/' "$menv"
    if ! grep -q '^SECRET_KEY=.' "$menv"; then
      mseed SECRET_KEY "$(openssl rand -hex 16)"
    fi
    if ! grep -q '^INITIAL_ADMIN_PW=.' "$menv"; then
      mseed INITIAL_ADMIN_PW "$(openssl rand -base64 18 | tr -d '/+=' | head -c 20)"
    fi
    detail "  mail platform secrets (Mailu) seeded in $menv"
  fi
  if mod_on ocis; then
    # ownCloud's compose reads its settings from modules/ocis/.env. Seeded PER
    # KEY: `make render` creates the file first (instance block), so an
    # existence guard would skip the URL and oCIS would boot with its default
    # https://localhost:9200 origin — every generated link then points at the
    # wrong host. The IDM admin password is minted once and kept: it is the
    # ONLY copy (the oCIS config stores a hash once the IDM is initialised).
    local oenv=modules/ocis/.env
    [ -f "$oenv" ] || { umask 077; : >"$oenv"; }
    chmod 600 "$oenv"
    oseed() {
      local key="$1" val="$2"
      if grep -q "^$key=" "$oenv"; then
        grep -q "^$key=." "$oenv" || sed -i "s|^$key=$|$key=$val|" "$oenv"
      else
        echo "$key=$val" >>"$oenv"
      fi
    }
    oseed OCIS_URL "https://cloud.$DOMAIN"
    oseed PROXY_TLS false
    oseed PROXY_HTTP_ADDR 0.0.0.0:9200
    oseed OCIS_INSECURE false
    # Classic WebDAV clients (Windows Explorer, macOS Finder, davfs2, rclone)
    # speak Basic only, and oCIS leaves it off unless this is set: without it
    # their PROPFIND gets a Bearer-only 401 forever.
    oseed PROXY_ENABLE_BASIC_AUTH true
    # The IDP's guest identity backend and its guest-client login path are the
    # only two ways an account without an IDM entry can obtain a token; both are
    # off, explicitly, so an upstream default change cannot open them.
    oseed IDP_ALLOW_CLIENT_GUESTS false
    oseed IDM_CREATE_DEMO_USERS false
    oseed OCIS_LOG_LEVEL info
    if ! grep -q '^IDM_ADMIN_PASSWORD=.' "$oenv"; then
      oseed IDM_ADMIN_PASSWORD "$(openssl rand -base64 18 | tr -d '/+=' | head -c 20)"
    fi
    detail "  ownCloud (oCIS) settings seeded in $oenv"
  fi
  # The goose server secret lives in the INSTANCE tree (root:root 0600) and is
  # read by the unit through EnvironmentFile= — never a tracked file, and never
  # a repo directory: $DATA is untracked instance state, so the secret cannot be
  # confused with (or committed as) config.
  detail "  goose service secret -> $DATA/goose/.env"
  if [ ! -s "$DATA/goose/.env" ]; then
    sudo install -d -m 0700 "$DATA/goose"
    if sudo test -s /etc/goose/goose.env; then
      # pre-2026-10-27 location: adopt the existing secret, never rotate it
      sudo cp -p /etc/goose/goose.env "$DATA/goose/.env"
    else
      printf 'GOOSE_SERVER__SECRET_KEY=%s\n' "$(openssl rand -hex 32)" | sudo tee "$DATA/goose/.env" >/dev/null
    fi
    sudo chown root:"root" "$DATA/goose/.env"
    sudo chmod 0600 "$DATA/goose/.env"
  fi
  if mod_on vault; then
    # Vaultwarden SMTP sender (vaultwarden@$DOMAIN) — SMTP vars for the
    # compose interpolation; the mailbox itself is created after the
    # mailserver container is up (see vaultwarden_setup). Idempotent PER KEY —
    # never "write the file only if it is absent": `make render` already creates
    # modules/vaultwarden/.env (instance values, appended under the
    # '# >>> instance values' banner), so a file-existence guard skipped this
    # whole block, compose interpolated every SMTP_* to empty, vaultwarden
    # crash-looped on "SMTP_SECURITY is invalid" and vaultwarden_setup hit an
    # unbound $SMTP_PASSWORD (2026-09-25).
    local vwenv=modules/vaultwarden/.env
    [ -f "$vwenv" ] || { umask 077; : >"$vwenv"; }
    chmod 600 "$vwenv"
    # Present-but-empty is repaired the same way a missing key is: compose
    # interpolates an empty SMTP_* as "", Vaultwarden rejects "" (SMTP_SECURITY,
    # SMTP_HOST) and crash-loops — the file existing is not evidence the key is
    # usable.
    vwset() {
      local key="$1" val="$2"
      if grep -q "^$key=" "$vwenv"; then
        grep -q "^$key=." "$vwenv" || sed -i "s|^$key=$|$key=$val|" "$vwenv"
      else
        echo "$key=$val" >>"$vwenv"
      fi
    }
    # starttls is the only value Vaultwarden accepts for this variable besides
    # force_tls/off — it must never be left empty.
    vwset SMTP_HOST "mail.$DOMAIN"
    vwset SMTP_PORT 587
    vwset SMTP_SECURITY starttls
    vwset SMTP_USERNAME "vaultwarden@$DOMAIN"
    vwset SMTP_PASSWORD "$(openssl rand -hex 16)"
    vwset SMTP_FROM "vaultwarden@$DOMAIN"
    vwset SMTP_FROM_NAME Vaultwarden
    vwset SMTP_AUTH_MECHANISM Login
    # Default vault account (the one the success block prints). Vaultwarden has
    # no user CLI and signups are closed (SIGNUPS_ALLOWED=false), so the account
    # is seeded straight into its SQLite DB by scripts/modules/vaultwarden-user.sh
    # — the same "no CLI, write the DB" pattern as Uptime Kuma. Stored PER KEY
    # (like NEXTCLOUD_ADMIN_*) so a re-run prints the SAME password, never a
    # freshly generated value that was never written.
    vwset VAULTWARDEN_ADMIN_USER "admin@$DOMAIN"
    if ! grep -q '^VAULTWARDEN_ADMIN_PASSWORD=.' "$vwenv"; then
      vwset VAULTWARDEN_ADMIN_PASSWORD "$(openssl rand -base64 18 | tr -d '/+=' | head -c 20)"
    fi
    VAULTWARDEN_ADMIN_USER=$(sed -n 's/^VAULTWARDEN_ADMIN_USER=//p' "$vwenv" | tail -1)
    VAULTWARDEN_ADMIN_PASSWORD=$(sed -n 's/^VAULTWARDEN_ADMIN_PASSWORD=//p' "$vwenv" | tail -1)
  fi
  if mod_on photos; then
    # Immich brings its OWN PostgreSQL (pgvecto-rs/vectorchord) — it never
    # shares a database with another module. Credentials are minted once and
    # reused; compose interpolates them from this file.
    local penv=modules/immich/.env
    [ -f "$penv" ] || { umask 077; : >"$penv"; }
    chmod 600 "$penv"
    pseed() {
      local key="$1" val="$2"
      if grep -q "^$key=" "$penv"; then
        grep -q "^$key=." "$penv" || sed -i "s|^$key=$|$key=$val|" "$penv"
      else
        echo "$key=$val" >> "$penv"
      fi
    }
    pseed DB_USERNAME immich
    pseed DB_DATABASE_NAME immich
    if ! grep -q '^DB_PASSWORD=.' "$penv"; then
      pseed DB_PASSWORD "$(openssl rand -hex 24)"
    fi
    detail "  Immich database credentials seeded in $penv"
  fi
  if mod_on home; then
    # Homarr encrypts the secrets it stores in its SQLite DB with
    # SECRET_ENCRYPTION_KEY (64 hex chars) and exits at boot without one.
    # Minted once and kept: rotating it makes every stored integration secret
    # unreadable.
    local henv=modules/homarr/.env
    [ -f "$henv" ] || { umask 077; : >"$henv"; }
    chmod 600 "$henv"
    if ! grep -q '^SECRET_ENCRYPTION_KEY=.' "$henv"; then
      echo "SECRET_ENCRYPTION_KEY=$(openssl rand -hex 32)" >> "$henv"
    fi
    detail "  Homarr encryption key seeded in $henv"
  fi
}


# ── Phase 2 (stack) — one function per checklist task, in checklist order ──

# Stack Config: render templates, mint secrets, prep dirs and instance.conf.
task_stackcfg() {
  task_start
  cd "$REPO" || exit 1
  docker_net
  caddy_data
  prep_dirs
  write_instance_conf
  seed_stack
  task_end
}
