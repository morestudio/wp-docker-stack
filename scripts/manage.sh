#!/usr/bin/env bash
# WordPress Docker stack manager
#
#   ./scripts/manage.sh                    interactive menu
#   ./scripts/manage.sh <command> [args]   run one command (scripts, cron)
#   ./scripts/manage.sh help               list commands
#
# Environment (local | dev | prod), first match wins:
#   -e <env> flag  >  ENVIRONMENT variable  >  ENVIRONMENT=<env> in .env
#
# Written for bash 3.2 so it also runs on macOS's built-in bash.

set -o pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)" || exit 1
cd "$ROOT" || exit 1
SELF="./scripts/manage.sh"

# name|label|args|description   (name "-" = menu section)
COMMANDS=(
    "-|Overview||"
    "status|Status||Show containers and health"
    "logs|Logs|[service...]|Follow logs (Ctrl-C to stop)"
    "-|Services||"
    "start|Start||Start all services"
    "stop|Stop||Stop all services (site goes down)"
    "restart|Restart|[service...]|Restart services (default: wordpress)"
    "reload|Reload||Reload PHP-FPM and Nginx config, no downtime"
    "rebuild|Rebuild||Pull images, rebuild, recreate changed containers"
    "pull|Update||git pull, then rebuild"
    "-|WordPress||"
    "wp|WP-CLI|<command>|Run a WP-CLI command"
    "shell|Shell||Open a shell in the WordPress container"
    "cache-clear|Clear cache||Empty the Nginx page cache (e.g. at campaign start)"
    "-|Database||"
    "db-backup|Backup||Save a gzipped database backup to backups/"
    "db-restore|Restore|<file>|Restore a backup (current database is backed up first)"
)

if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
    BOLD=$'\033[1m' DIM=$'\033[2m' INV=$'\033[7m' RESET=$'\033[0m'
    RED=$'\033[31m' GREEN=$'\033[32m' YELLOW=$'\033[33m' CYAN=$'\033[36m'
else
    BOLD="" DIM="" INV="" RESET="" RED="" GREEN="" YELLOW="" CYAN=""
fi

say()  { printf '%s\n' "$*"; }
info() { say "${CYAN}$*${RESET}"; }
ok()   { say "${GREEN}✓ $*${RESET}"; }
fail() { say "${RED}✗ $*${RESET}" >&2; return 1; }

# ---------------------------------------------------------------------------
# Environment
# ---------------------------------------------------------------------------
is_env() { case $1 in local|dev|prod) return 0 ;; *) return 1 ;; esac; }

# Read ENVIRONMENT from .env without sourcing it (values may contain $ or spaces)
env_from_file() {
    [ -f .env ] || return 0
    sed -n 's/^ENVIRONMENT=//p' .env | tail -n 1 | tr -d "\"' \r"
}

save_env() {
    local tmp
    if grep -q '^ENVIRONMENT=' .env 2>/dev/null; then
        tmp=$(mktemp) || return 1
        # Write through cat to keep the file's owner and permissions
        sed "s/^ENVIRONMENT=.*/ENVIRONMENT=$1/" .env > "$tmp" && cat "$tmp" > .env
        rm -f "$tmp"
    else
        printf '\n# Default environment for scripts/manage.sh\nENVIRONMENT=%s\n' "$1" >> .env
    fi
}

# Shown in front of CLI hints when the environment isn't the .env default
set_env_hint() {
    if [ "$ENVIRONMENT" = "$(env_from_file)" ]; then ENV_HINT=""; else ENV_HINT="-e $ENVIRONMENT "; fi
}

dc() { docker compose -f docker-compose.yml -f "docker-compose.$ENVIRONMENT.yml" "$@"; }

services_wp_first() {
    echo wordpress
    dc config --services 2>/dev/null | grep -vx wordpress
}

# ---------------------------------------------------------------------------
# Commands
# ---------------------------------------------------------------------------
cmd_status()  { dc ps; }
cmd_logs()    { dc logs -f --tail=200 "$@"; }
cmd_start()   { dc up -d; }
cmd_stop()    { dc down; }
cmd_restart() { dc restart "${@:-wordpress}"; }

cmd_reload() {
    local out
    # SIGUSR2 = graceful PHP-FPM reload (compose prints it as "Killed", so hide that on success)
    out=$(dc kill -s USR2 wordpress 2>&1) || { say "$out"; fail "PHP-FPM reload failed"; return; }
    ok "PHP-FPM reloaded (in-flight requests finish first)"
    # nginx keeps its old config if the new one is invalid
    dc exec nginx nginx -s reload 2>/dev/null || { dc exec nginx nginx -t; fail "Nginx reload failed"; return; }
    ok "Nginx reloaded"
}

cmd_rebuild() {
    # Old containers keep serving while images pull/build; only changed ones are recreated
    dc pull && dc build --pull && dc up -d
}

cmd_pull() {
    local blocked
    # A half-applied pull is messy to recover from, so check write access first (GNU find)
    blocked=$(find wordpress/wp-content -type d ! -writable -print -quit 2>/dev/null)
    if [ -n "$blocked" ]; then
        fail "No write access to $blocked, so git pull would stop half-way. Set WWW_UID/WWW_GID in .env (see .env.example), then fix ownership: sudo chown -R \"\$USER:\" wordpress/wp-content"
        return
    fi
    git pull --ff-only origin main && cmd_rebuild
}

cmd_wp() {
    [ $# -gt 0 ] || { fail "Usage: $SELF wp <command>   e.g. $SELF wp plugin list"; return; }
    dc exec -u www-data wordpress wp "$@"
}

cmd_shell() { dc exec wordpress bash; }

cmd_cache_clear() {
    # Safe while serving: nginx treats a deleted cache file as a miss and refetches it
    dc exec -T nginx sh -c 'rm -rf /var/cache/nginx/wp/*' || { fail "Could not clear the page cache"; return; }
    ok "Page cache cleared"
}

# Runs a MariaDB client in the WordPress container, connected to the database in wp-config.php.
# That is the one the site really uses, whether it's the bundled mysql service or an external host.
DB_CLIENT='
    get() { wp config get "$1" --type=constant; }
    host=$(get DB_HOST) && user=$(get DB_USER) && name=$(get DB_NAME) && MYSQL_PWD=$(get DB_PASSWORD) || exit
    export MYSQL_PWD
    case $host in
        *:*) set -- "$@" --host="${host%:*}" --port="${host##*:}" ;;
        *)   set -- "$@" --host="$host" ;;
    esac
    echo "Database: $name on $host" >&2
    exec "$@" --user="$user" "$name"
'

# db_client <program> [options]
db_client() { dc exec -T -u www-data wordpress sh -c "$DB_CLIENT" sh "$@"; }

cmd_db_backup() (
    umask 077   # backups contain customer data
    mkdir -p backups || exit
    file="backups/backup-$(date +%Y%m%d-%H%M%S).sql.gz"
    info "Creating $file"
    # sed drops MariaDB's "sandbox mode" first line, which MySQL's own client can't restore
    if db_client mariadb-dump --single-transaction --quick --no-tablespaces \
        | LC_ALL=C sed '1{/sandbox mode/d;}' | gzip > "$file"; then
        ok "Backup created: $file ($(du -h "$file" | awk '{print $1}'))"
    else
        rm -f "$file"
        fail "Backup failed"
    fi
)

cmd_db_restore() {
    local file=$1
    [ -n "$file" ] || { fail "Usage: $SELF db-restore <file>   e.g. $SELF db-restore backups/backup-20260101-120000.sql.gz"; return; }
    [ -f "$file" ] || { fail "File not found: $file"; return; }
    info "Backing up the current database first"
    cmd_db_backup || { fail "Restore cancelled"; return; }
    info "Restoring $file"
    case $file in
        *.gz) gzip -dc -- "$file" ;;
        *)    cat -- "$file" ;;
    esac | db_client mariadb \
        || { fail "Restore failed. The backup made just before is listed above."; return; }
    # Drop objects cached from the old database (no-op without an object cache)
    dc exec -T -u www-data wordpress wp cache flush >/dev/null 2>&1
    ok "Database restored from $file"
}

dispatch() {
    local name=$1
    shift
    case $name in
        status|logs|start|stop|restart|reload|rebuild|pull|wp|shell) "cmd_$name" "$@" ;;
        cache-clear) cmd_cache_clear ;;
        db-backup)  cmd_db_backup ;;
        db-restore) cmd_db_restore "$@" ;;
        *) fail "Unknown command: $name"; usage >&2; return 1 ;;
    esac
}

usage() {
    local item name label args desc
    say "Usage: $SELF [-e local|dev|prod] [command] [args]"
    say "Run without a command for the interactive menu."
    say ""
    say "Commands:"
    for item in "${COMMANDS[@]}"; do
        IFS='|' read -r name label args desc <<< "$item"
        [ "$name" = "-" ] && continue
        printf '  %-24s %s\n' "$name $args" "$desc"
    done
    say ""
    say "Environment: -e flag, ENVIRONMENT variable, or ENVIRONMENT=<env> in .env"
}

# ---------------------------------------------------------------------------
# Interactive menu
# ---------------------------------------------------------------------------
MENU=("${COMMANDS[@]}" "-|||" "env|Environment||Switch between local, dev and prod" "quit|Quit||")

cls()         { printf '\033[H\033[2J'; }
cursor_hide() { printf '\033[?25l'; }
cursor_show() { printf '\033[?25h'; }

env_badge() {
    case $ENVIRONMENT in
        prod)  printf '%s' "${RED}${BOLD}prod${RESET}" ;;
        dev)   printf '%s' "${YELLOW}dev${RESET}" ;;
        local) printf '%s' "${GREEN}local${RESET}" ;;
        *)     printf '%s' "${DIM}not set${RESET}" ;;
    esac
}

refresh_status() {
    local svc state health color out=""
    STATUS_LINE=""
    is_env "$ENVIRONMENT" || return 0
    while IFS='|' read -r svc state health; do
        [ -n "$svc" ] || continue
        case $state:$health in
            running:healthy|running:) color=$GREEN; health="" ;;
            running:*)                color=$YELLOW ;;
            *)                        color=$RED; health=$state ;;
        esac
        out="$out${color}●${RESET} $svc${health:+ ($health)}   "
    done < <(dc ps -a --format '{{.Service}}|{{.State}}|{{.Health}}' 2>/dev/null)
    STATUS_LINE=${out:-"${DIM}Not running${RESET}"}
}

header() {
    cls
    say "  ${BOLD}WordPress Stack${RESET}  ·  $(env_badge)"
    [ -n "$STATUS_LINE" ] && say "  $STATUS_LINE"
    [ -f .env ] || say "  ${YELLOW}No .env file. Run: cp .env.example .env${RESET}"
    say ""
}

read_key() {
    local k rest=""
    IFS= read -rsn1 k || { KEY=quit; return; }
    if [ "$k" = $'\033' ]; then
        IFS= read -rsn2 -t 1 rest
        k=$k$rest
    fi
    case $k in
        $'\033[A'|$'\033OA'|k) KEY=up ;;
        $'\033[B'|$'\033OB'|j) KEY=down ;;
        "")                    KEY=enter ;;
        q|Q|$'\033')           KEY=quit ;;
        *)                     KEY=other ;;
    esac
}

confirm() {
    local answer
    cursor_show
    printf '  %s [y/N] ' "${YELLOW}$1${RESET}"
    IFS= read -r answer
    cursor_hide
    case $answer in y|Y|yes|Yes|YES) return 0 ;; *) return 1 ;; esac
}

pause() {
    [ -n "$1" ] && { header; say "  $1"; }
    printf '\n  %s' "${DIM}Press any key to return to the menu${RESET}"
    IFS= read -rsn1 _
}

# pick <title> <item>...  -> sets PICKED; returns 1 if cancelled
pick() {
    local title=$1 sel=0 i
    shift
    local n=$# items=("$@")
    [ "$n" -gt 0 ] || return 1
    while :; do
        header
        say "  ${BOLD}$title${RESET}"
        say ""
        for i in "${!items[@]}"; do
            if [ "$i" -eq "$sel" ]; then say "  ${INV}▸ ${items[$i]} ${RESET}"; else say "    ${items[$i]}"; fi
        done
        say ""
        say "  ${DIM}↑/↓ move · Enter select · q back${RESET}"
        read_key
        case $KEY in
            up)    sel=$(( (sel + n - 1) % n )) ;;
            down)  sel=$(( (sel + 1) % n )) ;;
            enter) PICKED=${items[$sel]}; return 0 ;;
            quit)  return 1 ;;
        esac
    done
}

choose_env() {
    pick "Choose environment" local dev prod || return 1
    ENVIRONMENT=$PICKED
    if [ "$(env_from_file)" != "$ENVIRONMENT" ]; then
        header
        confirm "Save '$ENVIRONMENT' as the default in .env?" && save_env "$ENVIRONMENT"
    fi
    set_env_hint
    refresh_status
}

draw_menu() {
    local sel=$1 i name label args desc hint=""
    header
    for i in "${!MENU[@]}"; do
        IFS='|' read -r name label args desc <<< "${MENU[$i]}"
        if [ "$name" = "-" ]; then
            [ "$i" -gt 0 ] && say ""
            [ -n "$label" ] && say "  ${DIM}${label}${RESET}"
        elif [ "$i" -eq "$sel" ]; then
            say "  ${INV}▸ $(printf '%-12s' "$label")${RESET} $desc"
            [ "$name" = env ] || [ "$name" = quit ] || hint="$SELF $ENV_HINT$name${args:+ $args}"
        else
            say "    $(printf '%-12s' "$label") ${DIM}$desc${RESET}"
        fi
    done
    say ""
    say "  ${DIM}↑/↓ move · Enter run · q quit${RESET}"
    [ -n "$hint" ] && say "  ${DIM}CLI: $hint${RESET}"
}

run_cmd() {
    local name=$1 rc
    shift
    cls
    cursor_show
    say "${DIM}\$ $SELF $ENV_HINT$name${*:+ $*}${RESET}"
    say ""
    trap ':' INT                # Ctrl-C stops the command, not the menu
    dispatch "$name" "$@"
    rc=$?
    trap 'exit 130' INT
    case $name in
        logs|shell) ;;          # the user left on purpose; go straight back
        *)
            say ""
            if [ $rc -eq 0 ]; then ok "Done"; else say "${RED}✗ Failed (exit $rc)${RESET}"; fi
            pause ;;
    esac
    cursor_hide
}

run_item() {
    local name=$1 line files
    case $name in
        quit) cls; exit 0 ;;
        env)  choose_env; return ;;
        restart)
            # shellcheck disable=SC2046  # one menu item per service name
            pick "Restart which service?" $(services_wp_first) || return
            set -- "$PICKED" ;;
        logs)
            # shellcheck disable=SC2046  # one menu item per service name
            pick "Follow logs for which service?" all $(services_wp_first) || return
            if [ "$PICKED" = all ]; then set --; else set -- "$PICKED"; fi ;;
        stop)
            header
            confirm "Stop all $ENVIRONMENT services? The site will be down." || return
            set -- ;;
        wp)
            header
            say "  ${BOLD}WP-CLI${RESET}  ${DIM}e.g. plugin list · cache flush · user list --role=administrator${RESET}"
            say "  ${DIM}Leave empty to go back.${RESET}"
            say ""
            cursor_show
            IFS= read -e -r -p "  wp " line
            cursor_hide
            [ -n "$line" ] || return
            # Split like a shell would, so quoted arguments work (it's your own input)
            eval "set -- $line" || { pause "Could not parse: $line"; return; }
            ;;
        db-restore)
            files=$(ls -t backups/*.sql.gz backups/*.sql 2>/dev/null | head -n 15)
            [ -n "$files" ] || { pause "No backups found in backups/"; return; }
            pick "Restore which backup? (newest first)" $files || return
            header
            confirm "Replace the $ENVIRONMENT database with $PICKED? The current one is backed up first." || return
            set -- "$PICKED" ;;
        *) set -- ;;
    esac
    run_cmd "$name" "$@"
}

tui() {
    local sel=1 n=${#MENU[@]} step name
    trap 'cursor_show; stty echo 2>/dev/null' EXIT
    trap 'exit 130' INT
    cursor_hide
    is_env "$ENVIRONMENT" || choose_env || { cls; exit 0; }
    refresh_status
    while :; do
        draw_menu "$sel"
        read_key
        case $KEY in
            up)    step=-1 ;;
            down)  step=1 ;;
            enter) name=${MENU[$sel]%%|*}; run_item "$name"; refresh_status; continue ;;
            quit)  cls; exit 0 ;;
            *)     continue ;;
        esac
        sel=$(( (sel + step + n) % n ))
        while [ "${MENU[$sel]%%|*}" = "-" ]; do sel=$(( (sel + step + n) % n )); done
    done
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
while [ $# -gt 0 ]; do
    case $1 in
        -e|--env)       ENVIRONMENT=${2:-}; shift; shift ;;
        --env=*)        ENVIRONMENT=${1#*=}; shift ;;
        -h|--help|help) usage; exit 0 ;;
        *)              break ;;
    esac
done
[ -n "${ENVIRONMENT:-}" ] || ENVIRONMENT=$(env_from_file)
set_env_hint

if [ $# -eq 0 ]; then
    if [ -t 0 ] && [ -t 1 ]; then
        is_env "$ENVIRONMENT" || ENVIRONMENT=""
        tui
    fi
    usage
    exit 1
fi

if [ -z "$ENVIRONMENT" ]; then
    fail "Environment not set. Add ENVIRONMENT=prod (or local/dev) to .env, or run: $SELF -e prod $*"
    exit 1
fi
is_env "$ENVIRONMENT" || { fail "Invalid environment '$ENVIRONMENT'. Use local, dev or prod."; exit 1; }

dispatch "$@"
