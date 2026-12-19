# Optional history add-on

Atrium Drive can read a standard TeslaMate dashboard without this service. The add-on includes the time of the last battery reading, seven days of distance and energy added, the last 12 completed trips and the last 12 completed charging sessions. You can also use this endpoint independently of the iPhone app.

The only request is `GET /mobile/v1/snapshot` with no query or body. It reads one PostgreSQL view. It never contacts Tesla. The response excludes vehicle identifiers, coordinates and addresses. Times and distances still reveal activity, so restrict access and keep response bodies out of logs.

## Reading the endpoint without the app

Any client authenticated to the same Access application can read the JSON snapshot. The URL accepts no parameters. The service rejects missing or invalid assertions, and returns an empty 503 response if it cannot get an unambiguous snapshot. Treat it as private, including on the local network.

| Fields | Meaning |
| --- | --- |
| `state`, `battery`, `rangeKm`, `recordedAt` | Vehicle state, charge percentage, rated range in kilometers and when the battery was sampled |
| `powerKW`, `addedKWh` | Charging power and energy added in the active session, when available |
| `unit`, `zone` | Preferred distance display unit (`km` or `mi`) and server time zone. Distances in JSON are always kilometers. |
| `week[]` | Seven local days ending today, oldest first. Each `day` starts at local midnight. `km` and `kWh` count completed sessions by end date. |
| `trips[]`, `charges[]` | Up to 12 of each, newest first. Each has `start` and `minutes`. Trips include `km`. Charges include `kWh` and battery percentages `from` and `to`. |

Timestamps are Unix seconds and may include fractions. Missing measurements are `null`. A daily zero means no recorded distance or energy. The service cannot tell whether a car was plugged in between recorded charge sessions.

## Before you start

- Use a Linux host with Docker Compose v2, Bash, OpenSSL and a readable CA bundle at `/etc/ssl/certs/ca-certificates.crt`. The examples assume rootful Docker.
- Use TeslaMate 4.5 with PostgreSQL 18 and exactly one enabled car. The examples assume the Compose service `database`, database and admin role `teslamate`, local admin access inside the container and SCRAM password authentication over TCP. Adjust the names together if yours differ.
- Have two existing private Docker networks. One reaches PostgreSQL on port 5432. The other reaches the Cloudflare Tunnel connector and allows outbound HTTPS to fetch Cloudflare’s signing keys. The default database connection uses no TLS and is intended for an isolated network on the same host.
- Keep the entire HTTPS hostname behind a Cloudflare Access self-hosted application with a restrictive allow policy, email one-time PIN and [tunnel JWT validation](https://developers.cloudflare.com/cloudflare-one/networks/connectors/cloudflare-tunnel/configure-tunnels/origin-parameters/#access). The app supports this sign-in flow. The service checks the same issuer and application audience again.

## 1. Create the reader once

Run these commands from this repository’s `Server` directory in a private Bash session. Replace the directory below with the existing TeslaMate Compose directory. Keep the two projects separate. Stop on any error.

```bash
set +x
set -euo pipefail
umask 077
TM_DIR=/path/to/teslamate
tm_psql() (
  cd "$TM_DIR" || exit 1
  docker compose exec -T database psql -X -v ON_ERROR_STOP=1 "$@"
)
tm_admin() { tm_psql -U teslamate -d teslamate "$@"; }

sed -e '/^\\ir snapshot\.sql$/r snapshot.sql' \
    -e '/^\\ir snapshot\.sql$/d' setup.sql | tm_admin
```

This expands the include on the host. The transaction creates a non-login view owner with selected column grants and a separate reader with access to the view. Existing roles or a conflicting schema cause setup to stop.

Generate a server-only password. The two copies go directly into [psql’s password prompts](https://www.postgresql.org/docs/18/app-psql.html) through standard input. Keep `-T` in the helper and leave tracing off.

```bash
(set -o noclobber; openssl rand -hex 32 > drive-password)
cat drive-password drive-password | tm_admin -c '\password drive_reader'
tm_admin -c 'ALTER ROLE drive_reader LOGIN'
```

Check the new login over TCP. This prints only a pass flag. Continue only if it prints `t`. If the role inherits extra permissions through `PUBLIC`, resolve that before exposing the endpoint.

```bash
tm_psql -h database -U drive_reader -d teslamate -W -qAt -c "
  SELECT current_setting('transaction_read_only') = 'on'
    AND NOT has_schema_privilege('private', 'USAGE')
    AND NOT has_any_column_privilege('public.positions', 'SELECT')
    AND NOT has_any_column_privilege('public.cars', 'SELECT')
    AND NOT has_table_privilege('atrium_mobile.snapshot', 'INSERT,UPDATE,DELETE')
    AND count(*) = 1 AND bool_and(json_array_length(payload->'week') = 7)
  FROM atrium_mobile.snapshot" < drive-password | grep -x t

chmod 0400 drive-password
sudo chown 65532:65532 drive-password
```

## 2. Start the service

Create a private `.env` here with your actual values. Use just the team slug from `<team>.cloudflareaccess.com` and the Access application’s **AUD** tag. Use an IANA time zone for `PGTZ`. Weekly totals use the local day each session finished.

```dotenv
CF_ACCESS_TEAM=your-team
CF_ACCESS_AUD=your-application-audience
PGTZ=UTC
PGHOST=database
PGDATABASE=teslamate
DB_NETWORK=your-database-network
EDGE_NETWORK=your-tunnel-network
```

```bash
chmod 0600 .env
docker compose -p atrium-drive up -d --build drive
docker compose -p atrium-drive ps drive
```

The container runs as UID 65532 and reads the password from a read-only mount. Keep both local files out of source control. Leave port 8080 unpublished. The service needs no Tesla credentials or Cloudflare service token.

## 3. Route and verify

Add this rule to the existing tunnel **before** the general TeslaMate route. Replace the example hostname, team and audience. Keep all other routes and the Access policy intact. For a remotely managed tunnel, set the equivalent hostname, path, service and Access validation in its published route settings.

```yaml
- hostname: cars.example.com
  path: ^/mobile/v1/snapshot$
  service: http://drive:8080
  originRequest:
    access:
      required: true
      teamName: your-team
      audTag: [your-application-audience]
```

Check without credentials. This discards the response and does not follow sign-in redirects.

```bash
curl -q -sS -o /dev/null -w '%{http_code}\n' https://cars.example.com/mobile/v1/snapshot
```

Expect a redirect to Access or a denial (401 or 403). Remove the route immediately if an anonymous request succeeds.

In Atrium Drive, connect to the HTTPS hostname, select the history add-on and sign in. Confirm that the weekly chart appears. A 503 can mean zero or multiple enabled cars, a database connection failure or a query timeout. Avoid sharing cookies, session codes, screenshots or raw JSON while troubleshooting.

## Local tests

Run `go test ./...` for the HTTP and identity checks. With PostgreSQL server tools on your path, `sh test-postgres.sh` creates a temporary cluster using a private Unix socket, exercises the view and grants on fictional records, and removes the cluster. Run it as a non-root user. Never run `test.sql` against TeslaMate.

## Upgrades and restores

The view depends on TeslaMate columns. Before an upgrade that changes them, remove the add-on, upgrade TeslaMate, then check compatibility before reinstalling.

A full `pg_dump` includes the view and its grants. PostgreSQL roles live at the cluster level, so a database-only dump omits their definitions. **On a fresh replacement cluster**, create the following roles as an administrator before restoring a trusted full dump that includes the add-on. Skip this step if you already restored cluster roles. Stop if a name belongs to an unrelated role.

```sql
BEGIN;
CREATE ROLE drive_view_owner NOLOGIN;
CREATE ROLE drive_reader NOLOGIN CONNECTION LIMIT 3;
ALTER ROLE drive_reader SET default_transaction_read_only = on;
ALTER ROLE drive_reader SET statement_timeout = '4s';
ALTER ROLE drive_reader SET search_path = pg_catalog;
COMMIT;
```

Restore the dump with ownership and grants intact. Verify the view and its privileges before enabling the reader. Follow the password and TCP checks in step 1 with a fresh secret. Skip `setup.sql` because the dump restored the schema. Keep the old secret file separate until recovery is verified.

## Remove the add-on

Switch back to the standard dashboard and remove only the new tunnel rule. From `Server`, use the same shell helpers as above. These commands assume the roles and schema are dedicated to this add-on. They leave the TeslaMate tables intact.

```bash
docker compose -p atrium-drive down
tm_admin <<'SQL'
BEGIN;
SET LOCAL lock_timeout = '2s';
DROP VIEW atrium_mobile.snapshot;
DROP SCHEMA atrium_mobile;
DROP ROLE drive_reader;
REVOKE SELECT ON public.cars, public.car_settings, public.settings, public.states,
  public.positions, public.drives, public.charging_processes, public.charges FROM drive_view_owner;
REVOKE USAGE ON SCHEMA public FROM drive_view_owner;
DROP ROLE drive_view_owner;
COMMIT;
SQL
```

After the transaction succeeds, remove the add-on’s `drive-password` and `.env` from this directory. Leave the original TeslaMate configuration and networks in place.
