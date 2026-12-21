#!/usr/bin/env bash
#
# Trust Deck Services
# Copyright 2026 Armin Müller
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

#
# Creates the empty database "keycloak" and, if it does not exist yet, its owner
# DATABASE_KEYCLOAK_USER. Keycloak creates its tables on the first start and imports
# the realm from src/main/resources/keycloak-realm/.
# The PostgreSQL container runs this script once, when its data directory is empty.
#
set -euo pipefail

keycloak_user="${DATABASE_KEYCLOAK_USER:-${POSTGRES_USER}}"

if [ "${keycloak_user}" != "${POSTGRES_USER}" ] && [ -z "${DATABASE_KEYCLOAK_PASSWORD:-}" ]; then
	echo "DATABASE_KEYCLOAK_PASSWORD is not set; cannot create the database user '${keycloak_user}'." >&2
	exit 1
fi

psql -v ON_ERROR_STOP=1 --username "${POSTGRES_USER}" --dbname postgres \
	-v keycloak_user="${keycloak_user}" \
	-v keycloak_password="${DATABASE_KEYCLOAK_PASSWORD:-}" <<'EOSQL'
SELECT format('CREATE ROLE %I LOGIN PASSWORD %L', :'keycloak_user', :'keycloak_password')
WHERE NOT EXISTS (SELECT FROM pg_roles WHERE rolname = :'keycloak_user') \gexec
CREATE DATABASE keycloak OWNER :"keycloak_user" ENCODING 'UTF8';
EOSQL
