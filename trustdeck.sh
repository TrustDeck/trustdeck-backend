#!/usr/bin/env bash
# Trust Deck Services
# Copyright 2025-2026 Armin Müller
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
# http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

set -euo pipefail

# Get absolute path of the directory where this script is in
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENV_FILE="$ROOT_DIR/trustdeck.env"
DEV_COMPOSE="$ROOT_DIR/docker/docker-compose.dev.yml"
PROD_COMPOSE="$ROOT_DIR/docker/docker-compose.prod.yml"
APP_COMPOSE="$ROOT_DIR/docker/docker-compose.app.yml"

# Container_names (same as in the compose files)
POSTGRES_CONTAINER="trustdeck-postgresql"
KEYCLOAK_CONTAINER="trustdeck-keycloak"

# Helper for printing how to use
usage() {
  cat <<EOF
Usage: $0 <dev|prod> <start|stop>

  dev   - Run PostgreSQL and Keycloak in Docker, backend via Maven
  prod  - Run PostgreSQL, Keycloak, and backend in Docker

Examples:
  $0 dev start
  $0 dev stop
  $0 prod start
  $0 prod stop
EOF
  exit 1
}

# Decide whether to prefix commands with sudo for Docker.
# If your user is not in the docker group, run "sudo -v" before this script so sudo can prompt once.
if docker info >/dev/null 2>&1; then
  SUDO_DOCKER=""
elif command -v sudo >/dev/null 2>&1; then
  SUDO_DOCKER="sudo"
else
  echo "Cannot talk to Docker and sudo is not available."
  echo "   - Is the Docker daemon running?"
  echo "   - Do you need to be in the 'docker' group or use sudo?"
  exit 1
fi

# Export trustdeck.env for local checks that need DATABASE_* variables.
load_env_for_local_checks() {
  if [[ ! -f "$ENV_FILE" ]]; then
    echo "Environment file not found: $ENV_FILE"
    exit 1
  fi

  set -a
  # shellcheck disable=SC1090
  . "$ENV_FILE"
  set +a
}

ensure_trustdeck_network() {
  if ! $SUDO_DOCKER docker network inspect trustdeck >/dev/null 2>&1; then
    echo "Creating external Docker network 'trustdeck' ..."
    $SUDO_DOCKER docker network create trustdeck >/dev/null
  fi
}

# Method for checking docker container health status
wait_for_healthy() {
  local container="$1"
  local retries="${2:-60}"
  local delay="${3:-5}"

  echo "Waiting for container '$container' to become healthy ..."

  for i in $(seq 1 "$retries"); do
    # Read health status (or 'unknown' if no healthcheck / container not ready)
    local status
    status="$($SUDO_DOCKER docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}unknown{{end}}' "$container" 2>/dev/null || echo "unknown")"

    if [[ "$status" == "healthy" ]]; then
      echo "$container is healthy."
      return 0
    elif [[ "$status" == "unhealthy" ]]; then
      echo "$container is UNHEALTHY. Aborting."
      $SUDO_DOCKER docker logs --tail=100 "$container" || true
      return 1
    fi

    echo "  [$i/$retries] $container status: $status (retrying in ${delay}s...)"
    sleep "$delay"
  done

  echo "Timed out waiting for $container to become healthy."
  $SUDO_DOCKER docker logs --tail=100 "$container" || true
  return 1
}

# Percent-encodes a value for use as one segment of a URL path.
urlencode() {
  local value="$1" encoded="" char i
  for ((i = 0; i < ${#value}; i++)); do
    char="${value:i:1}"
    case "$char" in
      [a-zA-Z0-9.~_-]) encoded+="$char" ;;
      *) printf -v char '%%%02X' "'$char"; encoded+="$char" ;;
    esac
  done
  printf '%s' "$encoded"
}

# Checks that the realm named in KEYCLOAK_REALM_NAME exists. The backend accepts only tokens of
# this realm, so a missing realm is an error. Uses Keycloak's public discovery endpoint, which
# needs no admin login.
check_keycloak_realm() {
  local server="$1"
  local realm="${KEYCLOAK_REALM_NAME:-}"
  local status mentioned

  if [[ -z "$realm" ]]; then
    echo "ERROR: KEYCLOAK_REALM_NAME is not set in $ENV_FILE."
    return 1
  fi

  status="$($SUDO_DOCKER docker exec "$KEYCLOAK_CONTAINER" curl -s -o /dev/null -w '%{http_code}' \
    "$server/realms/$(urlencode "$realm")/.well-known/openid-configuration" 2>/dev/null || true)"

  case "$status" in
    200)
      echo "The Keycloak realm '$realm' exists."
      ;;
    404)
      echo "ERROR: The Keycloak realm '$realm' (KEYCLOAK_REALM_NAME in trustdeck.env) does not exist."
      mentioned="$($SUDO_DOCKER docker logs "$KEYCLOAK_CONTAINER" 2>&1 \
        | grep -oE "Realm '[^']+' (imported|already exists)|File name / realm name mismatch.*" | sort -u | paste -sd ';' - || true)"
      if [[ -n "$mentioned" ]]; then
        echo "       Keycloak's log says: ${mentioned//;/; }"
      fi
      echo "       Keycloak creates this realm on every start if it is missing. Check the Keycloak log for errors"
      echo "       (${SUDO_DOCKER:+$SUDO_DOCKER }docker logs $KEYCLOAK_CONTAINER). If TrustDeck should use an existing realm,"
      echo "       set KEYCLOAK_REALM_NAME to its name."
      return 1
      ;;
    *)
      echo "ERROR: Could not check the Keycloak realm '$realm' at $server (HTTP status: ${status:-none})."
      echo "       Check the Keycloak log (${SUDO_DOCKER:+$SUDO_DOCKER }docker logs $KEYCLOAK_CONTAINER)."
      return 1
      ;;
  esac
}

# Checks that the client KEYCLOAK_CLIENT_ID exists in the realm and gives it the client scope
# "kc-admin-api". Since Keycloak 26.8.2, the admin API only accepts tokens carrying its audience,
# which this scope adds; without it, the user search in the permission management fails with 401.
# Logs in as the bootstrap admin from trustdeck.env. If that is not possible (for example, because
# the temporary admin was replaced), both checks are skipped with a warning. A missing client is an
# error; a failure to configure the optional client scope is only a warning. Changes nothing if the
# scope is already assigned.
ensure_admin_api_scope() {
  local server="$1"
  local realm="$KEYCLOAK_REALM_NAME"
  local client="${KEYCLOAK_CLIENT_ID:-trustdeck}"
  local config="/tmp/kcadm-trustdeck.config"
  local output client_id scope_id result=0

  if [[ -z "${KEYCLOAK_BOOTSTRAP_ADMIN_USERNAME:-}" || -z "${KEYCLOAK_BOOTSTRAP_ADMIN_PASSWORD:-}" ]]; then
    echo "WARNING: The Keycloak admin credentials are not set; skipping the check of the client '$client'."
    return 0
  fi

  # kcadm reads the password from KC_CLI_PASSWORD, so it does not appear in the process list
  kcadm() {
    KC_CLI_PASSWORD="$KEYCLOAK_BOOTSTRAP_ADMIN_PASSWORD" $SUDO_DOCKER docker exec -e KC_CLI_PASSWORD "$KEYCLOAK_CONTAINER" \
      /opt/keycloak/bin/kcadm.sh "$@" --config "$config"
  }

  echo "Checking the client '$client' and its client scope 'kc-admin-api' in the realm '$realm' ..."
  if ! kcadm config credentials --server "$server" --realm master --user "$KEYCLOAK_BOOTSTRAP_ADMIN_USERNAME" >/dev/null 2>&1; then
    echo "WARNING: Could not log in to Keycloak as '$KEYCLOAK_BOOTSTRAP_ADMIN_USERNAME', so the client '$client' was not checked."
    echo "         This is expected once the temporary administrator has been replaced. If the user search fails"
    echo "         with 401, add the client scope 'kc-admin-api' to the client '$client' as a default scope."
    return 0
  fi

  # Every kcadm call below is checked, so that a failure ends with a message instead of stopping the script.
  if ! output="$(kcadm get clients -r "$realm" -q clientId="$client" --fields id,clientId --format csv --noquotes 2>&1)"; then
    echo "ERROR: Could not read the clients of the realm '$realm': $output"
    result=1
  elif ! client_id="$(awk -F, -v c="$client" '$2 == c {print $1}' <<<"$output")" || [[ -z "$client_id" ]]; then
    echo "ERROR: The client '$client' (KEYCLOAK_CLIENT_ID in trustdeck.env) does not exist in the realm '$realm'."
    echo "       Create it in the Keycloak admin console, or set KEYCLOAK_CLIENT_ID to the client TrustDeck uses."
    result=1
  elif ! output="$(kcadm get client-scopes -r "$realm" --fields id,name --format csv --noquotes 2>&1)"; then
    echo "WARNING: Could not read the client scopes of the realm '$realm': $output"
  elif ! scope_id="$(awk -F, '$2 == "kc-admin-api" {print $1}' <<<"$output")" || [[ -z "$scope_id" ]]; then
    echo "The client scope 'kc-admin-api' does not exist in this Keycloak version; nothing to do."
  elif ! output="$(kcadm get "clients/$client_id/default-client-scopes" -r "$realm" --fields name --format csv --noquotes 2>&1)"; then
    echo "WARNING: Could not read the client scopes of the client '$client': $output"
  elif grep -qx "kc-admin-api" <<<"$output"; then
    echo "The client '$client' already has the client scope 'kc-admin-api'."
  elif output="$(kcadm update "clients/$client_id/default-client-scopes/$scope_id" -r "$realm" 2>&1)"; then
    echo "Added the client scope 'kc-admin-api' to the client '$client'."
  else
    echo "WARNING: Could not add the client scope 'kc-admin-api' to the client '$client': $output"
    echo "         Add it in the Keycloak admin console as a default scope."
  fi

  $SUDO_DOCKER docker exec "$KEYCLOAK_CONTAINER" rm -f "$config" >/dev/null 2>&1 || true
  return "$result"
}

# Checks the Keycloak configuration TrustDeck needs and stops the start with an explanation if
# the realm or the client is missing. PostgreSQL and Keycloak keep running.
check_keycloak() {
  local server="$1"
  if ! check_keycloak_realm "$server" || ! ensure_admin_api_scope "$server"; then
    echo "The start was stopped because the Keycloak configuration is incomplete. PostgreSQL and Keycloak"
    echo "are still running. Fix the problem above and run this command again."
    exit 1
  fi
}

wait_for_host_port() {
  local host="$1"
  local port="$2"
  local retries="${3:-60}"
  local delay="${4:-2}"

  echo "Waiting until ${host}:${port} accepts TCP connections from the host ..."

  for i in $(seq 1 "$retries"); do
    if (echo >"/dev/tcp/${host}/${port}") >/dev/null 2>&1; then
      echo "${host}:${port} is reachable from the host."
      return 0
    fi

    echo "  [$i/$retries] ${host}:${port} not reachable yet (retrying in ${delay}s...)"
    sleep "$delay"
  done

  echo "Timed out waiting for ${host}:${port}."
  echo "Check that docker-compose.prod.yml publishes PostgreSQL, for example:"
  echo '  ports:'
  echo '    - "127.0.0.1:5432:5432"'
  return 1
}

wait_for_trustdeck_db_schema() {
  local retries="${1:-90}"
  local delay="${2:-2}"

  echo "Waiting until the trustdeck database is reachable and the public schema is initialized ..."

  for i in $(seq 1 "$retries"); do
    local state
    state="$($SUDO_DOCKER docker exec "$POSTGRES_CONTAINER" \
      psql -v ON_ERROR_STOP=1 \
        -U "${DATABASE_TRUSTDECK_USER}" \
        -d trustdeck \
        -tAc "select case when count(*) > 0 then 'ready' else 'not_ready' end from information_schema.tables where table_schema = 'public';" \
      2>/dev/null | tr -d '[:space:]' || true)"

    if [[ "$state" == "ready" ]]; then
      echo "trustdeck database is reachable and schema is initialized."
      return 0
    fi

    echo "  [$i/$retries] trustdeck DB state: ${state:-not_ready} (retrying in ${delay}s...)"
    sleep "$delay"
  done

  echo "Timed out waiting for the trustdeck database schema."
  $SUDO_DOCKER docker logs --tail=100 "$POSTGRES_CONTAINER" || true
  return 1
}

start_postgres_for_codegen() {
  echo "Starting PostgreSQL first for jOOQ code generation ..."

  ensure_trustdeck_network

  $SUDO_DOCKER docker compose \
    --project-name "trustdeck" \
    --env-file "$ENV_FILE" \
    -f "$PROD_COMPOSE" \
    up -d --build "$POSTGRES_CONTAINER"

  wait_for_healthy "$POSTGRES_CONTAINER"

  # The Maven/jOOQ configuration connects to jdbc:postgresql://localhost:5432/trustdeck.
  # Therefore we must verify the host-side port, not only Docker-internal connectivity.
  wait_for_host_port "127.0.0.1" "5432"

  # Docker health only checks pg_isready. This additionally verifies the initialized trustdeck schema.
  wait_for_trustdeck_db_schema
}

# Method for building the backend jar that Dockerfile_TrustDeck copies into the image
validate_keycloak_themes() {
  local validator="$ROOT_DIR/src/main/resources/scripts/validateKeycloakThemes.sh"
  local themes_root="$ROOT_DIR/src/main/resources/keycloak-themes"

  if [[ ! -x "$validator" ]]; then
    echo "Keycloak theme validator is missing or not executable: $validator" >&2
    exit 1
  fi

  echo "Validating repository-provided Keycloak themes ..."
  "$validator" "$themes_root"
}

build_backend_jar() {
  echo "Building latest TrustDeck backend JAR with Maven ..."

  if ! command -v mvn >/dev/null 2>&1; then
    echo "Maven (mvn) is required to build the backend JAR but was not found."
    echo "Install Maven first, or build the JAR on another machine and copy target/trustdeck*.jar here."
    exit 1
  fi

  # mvn clean removes any stale target/ JAR, so Docker can only copy the freshly built artifact.
  mvn -f "$ROOT_DIR/pom.xml" clean package -DskipTests

  local jar_count
  jar_count="$(find "$ROOT_DIR/target" -maxdepth 1 -type f -name 'trustdeck*.jar' | wc -l | tr -d ' ')"
  if [[ "$jar_count" -ne 1 ]]; then
    echo "Expected exactly one target/trustdeck*.jar after the Maven build, found $jar_count."
    find "$ROOT_DIR/target" -maxdepth 1 -type f -name 'trustdeck*.jar' -print || true
    exit 1
  fi

  echo "Using backend JAR:"
  find "$ROOT_DIR/target" -maxdepth 1 -type f -name 'trustdeck*.jar' -print -exec ls -lh {} \;
}

# Method that encapsulates the development startup commands
start_dev() {
  echo "Starting Keycloak and PostgreSQL in dev mode ..."

  # Export all variables from trustdeck.env to current shell
  load_env_for_local_checks

  validate_keycloak_themes

  $SUDO_DOCKER docker compose --project-name "trustdeck-dev" --env-file "$ENV_FILE" -f "$DEV_COMPOSE" up -d --build

  # Wait for DB + Keycloak to be ready
  wait_for_healthy "$POSTGRES_CONTAINER"
  wait_for_healthy "$KEYCLOAK_CONTAINER"
  check_keycloak "http://localhost:8080"

  echo "Running backend via Maven ..."

  mvn clean compile -f "$ROOT_DIR/pom.xml" -Dlog4j2.contextSelector=org.apache.logging.log4j.core.async.AsyncLoggerContextSelector org.springframework.boot:spring-boot-maven-plugin:run -Dorg.jooq.no-logo=true -Dorg.jooq.no-tips=true
}

# Method that encapsulates the development stop commands
stop_dev() {
  echo "Stopping dev containers (PostgreSQL and Keycloak) ..."
  $SUDO_DOCKER docker compose --project-name trustdeck --env-file "$ENV_FILE" -f "$DEV_COMPOSE" down

  echo "Dev stack stopped."
}

# Method that encapsulates the production startup commands
start_prod() {
  echo "Building and starting full production stack (PostgreSQL, Keycloak, TrustDeck backend) ..."
  
  # Export all variables from trustdeck.env to current shell
  load_env_for_local_checks

  validate_keycloak_themes

  # jOOQ code generation in pom.xml connects to localhost:5432/trustdeck,
  # so PostgreSQL must be running and initialized before Maven builds the JAR.
  start_postgres_for_codegen
  build_backend_jar

  echo "Starting Keycloak ..."
  $SUDO_DOCKER docker compose \
    --project-name "trustdeck" \
    --env-file "$ENV_FILE" \
    -f "$PROD_COMPOSE" \
    up -d --build "$KEYCLOAK_CONTAINER"

  wait_for_healthy "$KEYCLOAK_CONTAINER"
  check_keycloak "http://localhost:8081${KEYCLOAK_RELATIVE_PATH:-}"

  echo "Building/recreating TrustDeck backend container with the freshly generated JAR ..."
  $SUDO_DOCKER docker compose \
    --project-name "trustdeck" \
    --env-file "$ENV_FILE" \
    -f "$PROD_COMPOSE" \
    -f "$APP_COMPOSE" \
    up -d --build --force-recreate trustdeck-backend

  echo "Production stack is up (containers running in background)."
}

# Method that encapsulates the production stop commands
stop_prod() {
  echo "Stopping production stack ..."
  $SUDO_DOCKER docker compose \
    --project-name "trustdeck" \
    --env-file "$ENV_FILE" \
    -f "$PROD_COMPOSE" \
    -f "$APP_COMPOSE" \
    down

  echo "Production stack stopped."
}

# --- Main script ---
# Get command line args
MODE="${1:-}"
ACTION="${2:-}"

if [[ -z "$MODE" || -z "$ACTION" ]]; then
  usage
fi

# Decide on what to do or print "how to use"
case "$MODE" in
  dev)
    case "$ACTION" in
      start) start_dev ;;
      stop)  stop_dev ;;
      *) usage ;;
    esac
    ;;
  prod)
    case "$ACTION" in
      start) start_prod ;;
      stop)  stop_prod ;;
      *) usage ;;
    esac
    ;;
  *)
    usage
    ;;
esac

