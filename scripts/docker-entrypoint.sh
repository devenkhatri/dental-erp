#!/bin/sh
set -eu

# DentalERP container entrypoint.
#
# Automates startup configuration, Prisma database migrations, and optional
# database seeding before launching the Next.js standalone server
# (`node server.js`). Non-server commands (such as Docker Compose's one-shot
# `migrate` service or interactive shells) pass straight through.

is_truthy() {
  case "${1:-}" in
    1 | true | TRUE | yes | YES | on | ON) return 0 ;;
    *) return 1 ;;
  esac
}

if [ "${1:-}" = "node" ] && { [ "${2:-}" = "server.js" ] || [ "${2:-}" = "/app/server.js" ]; }; then
  export HOSTNAME="${HOSTNAME:-0.0.0.0}"
  export PORT="${PORT:-3000}"

  # On Vercel, VERCEL_PROJECT_PRODUCTION_URL / VERCEL_URL are injected without
  # a scheme. Default NEXTAUTH_URL when unset so Better Auth and generated
  # links resolve to the deployment URL instead of falling back to localhost.
  if [ -z "${NEXTAUTH_URL:-}" ]; then
    if [ "${VERCEL_ENV:-}" = "production" ] && [ -n "${VERCEL_PROJECT_PRODUCTION_URL:-}" ]; then
      export NEXTAUTH_URL="https://${VERCEL_PROJECT_PRODUCTION_URL}"
    elif [ -n "${VERCEL_URL:-}" ]; then
      export NEXTAUTH_URL="https://${VERCEL_URL}"
    fi
  fi

  # Ensure local upload directory exists when using the local storage driver.
  if [ "${STORAGE_DRIVER:-local}" = "local" ]; then
    upload_path="${UPLOAD_DIR:-/app/uploads}"
    mkdir -p "$upload_path" 2>/dev/null || true
    if [ -n "${VERCEL:-}" ]; then
      echo "[entrypoint] Warning: STORAGE_DRIVER=local on Vercel uses ephemeral storage; set STORAGE_DRIVER=s3 for persistent uploads." >&2
    fi
  fi

  if is_truthy "${RUN_MIGRATIONS:-false}" || is_truthy "${RUN_SEED:-false}"; then
    if [ -z "${DATABASE_URL:-}" ]; then
      echo "[entrypoint] Error: DATABASE_URL must be set when RUN_MIGRATIONS or RUN_SEED is enabled." >&2
      exit 1
    fi
    node -e '
      try {
        const u = new URL(process.env.DATABASE_URL);
        const params = Object.fromEntries(
          ["sslaccept", "sslcert", "sslmode", "ssl", "connection_limit"]
            .filter((k) => u.searchParams.has(k))
            .map((k) => [k, u.searchParams.get(k)])
        );
        console.log("[entrypoint] Database target:", JSON.stringify({
          protocol: u.protocol,
          host: u.host,
          database: u.pathname.replace(/^\//, ""),
          params,
          hasUrlFragment: Boolean(u.hash),
        }));
        if (u.hash) {
          console.error("[entrypoint] Warning: DATABASE_URL contains an unencoded # fragment, which truncates query parameters like ?sslaccept=strict. URL-encode # as %23 in your password.");
        }
      } catch (err) {
        console.error("[entrypoint] Warning: DATABASE_URL could not be parsed as a URL:", err.message);
      }
    ' || true
  fi

  if is_truthy "${RUN_MIGRATIONS:-false}"; then
    max_attempts="${DB_MIGRATE_RETRIES:-3}"
    retry_delay="${DB_MIGRATE_RETRY_DELAY:-2}"
    case "$max_attempts" in
      '' | *[!0-9]* | 0) max_attempts=3 ;;
    esac
    case "$retry_delay" in
      '' | *[!0-9]*) retry_delay=2 ;;
    esac

    echo "[entrypoint] Applying Prisma database migrations..."
    attempt=1
    until node node_modules/prisma/build/index.js migrate deploy; do
      if [ "$attempt" -ge "$max_attempts" ]; then
        echo "[entrypoint] Error: Prisma migrations failed after ${attempt} attempt(s)." >&2
        exit 1
      fi
      echo "[entrypoint] Migration attempt ${attempt}/${max_attempts} failed; retrying in ${retry_delay}s..." >&2
      attempt=$((attempt + 1))
      sleep "$retry_delay"
    done
    echo "[entrypoint] Database migrations applied."
  fi

  if is_truthy "${RUN_SEED:-false}"; then
    echo "[entrypoint] Seeding database..."
    node node_modules/prisma/build/index.js db seed
    echo "[entrypoint] Database seed completed."
  fi
fi

exec "$@"
