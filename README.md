# WordPress Docker Stack

A comprehensive Docker-based WordPress development and deployment environment using WordPress, Docker, PHP-FPM 8.3, MySQL 8.4, Nginx, Redis, and Traefik v3.

## Stack Features

- **WordPress**: Latest version with PHP-FPM 8.3
- **MySQL 8.4**: Database server
- **Nginx**: Web server
- **Redis**: Object caching
- **Traefik**: Reverse proxy with SSL/TLS support (dev/prod)
- **WP-CLI**: Command-line interface for WordPress management
- **OPcache**: PHP optimization with fine-tuned settings

## Enhanced WP-CLI Integration

This stack features a comprehensive WP-CLI integration that streamlines WordPress management:

- WordPress core installation and updates via WP-CLI
- Automated site configuration and initial setup
- Customizable default theme installation
- Built-in Redis cache plugin integration
- Optimized permalink structure setup
- Removal of unnecessary default plugins/themes
- Database backup and restore functionality

## PHP Performance Optimizations

The stack includes optimized PHP configurations for maximum WordPress performance:

- **OPcache**: Bytecode caching to speed up PHP execution
- **PHP-FPM Pool**: Optimized process manager settings for better resource usage
- **Custom PHP Settings**: Tailored PHP configurations for WordPress workloads
- **File Caching**: Secondary caching layer for OPcache
- **Redis Object Cache**: Integration with WordPress object caching

These optimizations significantly improve WordPress performance, especially under heavy load.

## Bot Traffic Control

Nginx classifies requests by User-Agent (`config/nginx/default.conf`):

| Class | Examples | Handling |
|---|---|---|
| good | Googlebot, Bingbot, facebookexternalhit, Twitterbot, OAI-SearchBot | Page cache + separate `bots` PHP-FPM pool |
| blocked | GPTBot, ClaudeBot, CCBot, Bytespider, AhrefsBot, SemrushBot | 403 (robots.txt still served; Disallow rules added by `mu-plugins/bot-robots.php`) |
| other | unknown bots, curl, python-requests | Separate `bots` PHP-FPM pool, not cached |
| humans | everyone else | Main PHP-FPM pool, page cache when anonymous |

- The `bots` pool (`config/php/bots.conf`, port 9001) is capped by `PHP_FPM_BOT_MAX_CHILDREN` (default 5), so crawler bursts can't use up the workers customers need. Only GET/HEAD requests are routed there.
- PHP requests are rate-limited per client IP (10 r/s guests, 30 r/s logged-in and cacheable pages); excess gets `429`.
- Page cache (5 min) covers anonymous visitors on home, category and content pages. Product pages, cart, checkout, account, wp-admin/AJAX/REST, query strings (except `utm_*`, `fbclid`, `gclid`…) and visitors with login/cart/wishlist cookies are never cached. Cookies set on cached page views are dropped. Clear it with `./scripts/manage.sh cache-clear`; add site-specific exclusions in `config/nginx/cache-exclude.map` (git-ignored; copy `cache-exclude.map.example`, then `./scripts/manage.sh reload`).
- Check cache status with the `X-Cache` response header (`HIT` / `MISS` / `BYPASS`). Access logs include `bot=` and `cache=` fields.

## Directory Structure

```
.
├── backups/                  # Database backups
├── config/                   # Configuration files
│   ├── nginx/                # Nginx configuration
│   │   └── default.conf      # Default Nginx config
│   └── php/                  # PHP configuration files
│       ├── www.conf          # PHP-FPM pool configuration
│       ├── opcache.ini       # OPcache settings
│       ├── bots.conf         # PHP-FPM pool for bot traffic
│       └── z99-custom.ini    # PHP overrides (loaded last)
├── letsencrypt/              # Let's Encrypt certificates (created on first run)
├── scripts/                  # Management scripts
│   └── manage.sh             # Main management script
├── wordpress/                # WordPress source code
│   ├── Dockerfile            # WordPress container definition
│   ├── docker-entrypoint.sh  # Container initialization script
│   ├── wp-cli.yml            # WP-CLI configuration
│   ├── themes/                # WordPress themes
│   ├── plugins/               # WordPress plugins
│   └── wp-cli-packages/       # WP-CLI packages
├── .env                      # Environment variables (copy from .env.example)
├── .env.example              # Example environment variables
├── docker-compose.yml        # Base Docker Compose configuration
├── docker-compose.local.yml  # Local environment configuration
├── docker-compose.dev.yml    # Development environment configuration
└── docker-compose.prod.yml   # Production environment configuration
```

## Setup Instructions

1. **Copy environment variables file**:
   ```bash
   cp .env.example .env
   ```

2. **Edit environment variables**:
   Open `.env` in your editor and customize as needed.
   On a Linux server, set `WWW_UID` and `WWW_GID` to the output of `id -u` and `id -g` (as the user who runs `git pull`). Then both git and WordPress (plugin/theme installs from wp-admin) can write to `wp-content`.

3. **Start the environment**:
   ```bash
   ./scripts/manage.sh              # pick local, dev or prod, then Start
   ./scripts/manage.sh -e local start   # or without the menu
   ```

## Local Development Configuration

When running in the local development environment, non-standard ports are used to avoid conflicts:

| Service   | Standard Port | Local Port | URL/Connection String                   |
|-----------|---------------|------------|----------------------------------------|
| WordPress | 80            | 8080       | http://localhost:8080                   |
| MySQL     | 3306          | 33060      | mysql://localhost:33060                 |
| Redis     | 6379          | 63790      | redis://localhost:63790                 |

These non-standard ports help prevent conflicts with other services you might be running on your development machine.

## Usage

Run the script without arguments for an interactive menu (↑/↓ or `j`/`k`, Enter, `q` to quit):

```bash
./scripts/manage.sh
```

The first run asks for the environment and offers to save it to `.env` (`ENVIRONMENT=prod`), so you never type it again. Each menu item shows its matching command, which you can also run directly (scripts, cron):

```bash
./scripts/manage.sh status
./scripts/manage.sh restart nginx
./scripts/manage.sh -e prod db-backup   # override the environment for one command
./scripts/manage.sh help                # list all commands
```

| Command | Description |
|---|---|
| `status` | Show containers and health |
| `logs [service...]` | Follow logs (Ctrl-C to stop) |
| `start` / `stop` | Start / stop all services |
| `restart [service...]` | Restart services (default: `wordpress`) |
| `reload` | Reload PHP-FPM and Nginx config, no downtime |
| `rebuild` | Pull images, rebuild, recreate changed containers |
| `pull` | `git pull`, then rebuild |
| `wp <command>` | Run a WP-CLI command |
| `shell` | Open a shell in the WordPress container |
| `cache-clear` | Empty the Nginx page cache (e.g. at campaign start) |
| `db-backup` | Save a gzipped database backup to `backups/` |
| `db-restore <file>` | Restore a backup (the current database is backed up first) |

Environment precedence: `-e` flag > `ENVIRONMENT` variable > `ENVIRONMENT=` in `.env`.

## WP-CLI Usage

The stack includes WP-CLI for managing WordPress from the command line:

```bash
# List installed plugins
./scripts/manage.sh wp plugin list

# Update all plugins
./scripts/manage.sh wp plugin update --all

# Install a theme
./scripts/manage.sh wp theme install twentytwentytwo

# Create a new user
./scripts/manage.sh wp user create john john@example.com --role=author

# Export/import content
./scripts/manage.sh wp export > export.xml
./scripts/manage.sh wp import export.xml --authors=create

# Update WordPress core
./scripts/manage.sh wp core update
./scripts/manage.sh wp core update-db

# Manage media
./scripts/manage.sh wp media regenerate --yes
```

## Database Management

Backup and restore use the database in `wp-config.php`, whether it's the bundled `mysql` service or an external server. The `wordpress` container must be running.

```bash
# Create a database backup (backups/backup-YYYYMMDD-HHMMSS.sql.gz, readable by owner only)
./scripts/manage.sh db-backup

# Restore a .sql or .sql.gz backup (the current database is backed up first)
./scripts/manage.sh db-restore backups/backup-20260101-120000.sql.gz
```

## Development Workflow

1. Clone the repository
2. Start the local environment
3. Develop in the `wordpress` directory (themes, plugins, etc.)
4. Git commit your changes
5. Deploy to dev/prod using the management script

## Security Considerations

- Sensitive configuration is separated from source code
- Production environment uses SSL/TLS encryption
- Nginx configuration blocks access to sensitive files
- Environment variables store passwords and secrets
- WordPress security keys are auto-generated 