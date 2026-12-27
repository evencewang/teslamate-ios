# Optional history add-on

Keep [Mobile](../Mobile/README.md) beside this directory when building. Atrium login is optional. The standard Cloudflare path works without mobile login settings.

Atrium Drive’s Standard mode works without this service. The add-on supplies vehicle readings, seven daily and 12 monthly summaries, all-time totals and up to 40 recent trips and 40 recent charges. Owner-only lifetime history is optional. Other clients can use the endpoint independently of the iPhone app.

**Read-only by default.** The service accepts `GET /mobile/v1/snapshot` with no query or body. It reads limited PostgreSQL views and never contacts Tesla. The response excludes VINs, vehicle names, coordinates and addresses. Session IDs, times, costs and distances still reveal activity. Restrict access and keep request and response bodies out of logs.

[Optional vehicle status](#optional-vehicle-status) adds owner-only lock, window and other last-known readings from TeslaMate’s private MQTT broker. It makes no Fleet requests.

[Optional CAD cost editing](#optional-cad-cost-editing) lets one approved Cloudflare Access user set the total for a completed charge. Grafana reads the same TeslaMate field. The reader stays read-only.

[Optional vehicle controls](../Commands/README.md) run in a separate service with no database connection. They require owner authorization and virtual key pairing on iPhone. History and CAD cost editing work independently of controls and need no Fleet API setup.

**Maps use existing TeslaMate routes.** Opening a drive loads its track inline from `GET /drive/<id>/gpx`. Tapping **Vehicle location** requests the last position from `GET /?locale=en`. Both actions require an Access session. Keep these routes pointed at TeslaMate behind the same policy. The add-on gets no GPS column grants. See [map privacy](../README.md#maps) for how the app handles coordinates and OpenFreeMap tile requests.

## Reading the endpoint without the app

Any client authenticated to the same Access application can read the JSON snapshot. The URL accepts no parameters. The service rejects missing or invalid assertions, and returns an empty 503 response if it cannot get an unambiguous snapshot. Treat it as private, including on the local network.

| Fields | Meaning |
| --- | --- |
| `state`, `battery`, `rangeKm`, `recordedAt` | Vehicle state, charge percentage, rated range in kilometers and when the battery was sampled |
| `powerKW`, `addedKWh` | Charging power and energy added in the active session, when available |
| `unit`, `zone` | Preferred distance display unit (`km` or `mi`) and server time zone. Distances in JSON are always kilometers. |
| `controlsCarID` | Numeric TeslaMate car ID when the reader’s controls setting matches the sole enabled car. Otherwise `null` or absent. This advertises controls to the app and grants no permissions. |
| `status` | Optional owner-only projection for the same car. Contains state, locks, aggregate and individual window flags, door and trunk flags, cabin climate, plug connection and optional logger heartbeat. Missing fields are unknown. |
| `vehicle` | Last full sample time (`sampledAt`), odometer, estimated range, temperatures, speed while driving and four tire pressures, where available. Values use km, km/h, °C and bar. `temperatureUnit` and `pressureUnit` specify display preferences. |
| `odometer` | First and latest valid readings (`firstAt`, `firstKm`, `latestAt`, `latestKm`), measured trip distance (`loggedKm`), trips missing a distance (`missingTrips`) and the subset that could be estimated (`estimatedTrips`, `estimatedKm`). Includes streaming readings. |
| `week[]` | Seven local days ending today, oldest first. Each `day` starts at local midnight. `km` and `kWh` count completed sessions by end date. |
| `months[]` | Twelve calendar months through the current month, oldest first. Includes counts, distance, energy added to the battery, estimated grid energy, known cost, estimated consumption and projected range. |
| `totals` | All completed trips and charges, distance, energy added, known cost, priced session count and start of available history. |
| `trips[]`, `charges[]` | Up to 12 of each, newest first by start time. Both include `id`, `start`, exact duration in `seconds`, rounded `minutes` and average outside temperature when available. Trips include measured `km` or optional `estimatedKm`, estimated energy, top speed, ascent and descent. Charges include battery percentages, energy added, estimated grid energy and cost. |
| `earlierTrips[]`, `earlierCharges[]` | Up to 28 older entries of each kind. Append these to the corresponding first 12. The view omits both extensions if needed to fit the 32 KiB response limit. Older clients can keep using just the first 12. |

Timestamps are Unix seconds and may include fractions. Days and months use local completion dates. Aggregates cover all qualifying activity, even when the detail lists are shorter. Missing measurements are `null`. Zero distance or energy can mean no recorded activity. The optional plug signal covers only the last reported connection and cannot reconstruct time plugged in between charging sessions.

- **Vehicle readings** can predate the battery reading. Use `vehicle.sampledAt` for pressures and other vehicle details, and `recordedAt` for the battery.
- **Odometer gap** is `latestKm - firstKm - loggedKm`. Only completed trips entirely between the two readings count toward `loggedKm`. For missing distances the view linearly interpolates the odometer at each trip endpoint between known readings. It skips resets, conflicting readings and unbounded intervals. Estimates remain separate from measured totals and never change the trip records.
- **Energy and consumption** are estimates. Trip energy uses the drop in preferred range (ideal or rated) times the car’s efficiency factor. Monthly `consumptionWhKm` divides estimated energy by distance only for trips with usable energy estimates.
- **Projected full range** uses completed charges ending between 50% and 100% with a positive preferred range. The view divides the sum of ending ranges by the sum of ending percentages and multiplies by 100. This projection cannot measure battery health.
- **Known cost** sums recorded amounts, including zero. Compare `priced` with `charges` for coverage. If no charges have prices, cost is `null`. The service neither infers nor converts currencies.

## Before you start

- Use a Linux host with Docker Compose v2, Bash, OpenSSL and a readable CA bundle at `/etc/ssl/certs/ca-certificates.crt`. The examples assume rootful Docker.
- Use TeslaMate 4.5 with PostgreSQL 18 and exactly one enabled car. The examples assume the Compose service `database`, database and admin role `teslamate`, local admin access inside the container and SCRAM password authentication over TCP. Adjust the names together if yours differ.
- Have two existing private Docker networks. One reaches PostgreSQL on port 5432. The other reaches the Cloudflare Tunnel connector and allows outbound HTTPS to fetch Cloudflare’s signing keys. The default database connection uses no TLS and is intended for an isolated network on the same host.
- Keep the entire HTTPS hostname behind a Cloudflare Access self-hosted application with a restrictive allow policy, email one-time PIN and [tunnel JWT validation](https://developers.cloudflare.com/cloudflare-one/networks/connectors/cloudflare-tunnel/configure-tunnels/origin-parameters/#access). The app supports this sign-in flow. The service checks the same issuer and application audience again.

## Prepare the shell

Run these commands from this repository’s `Server` directory in a private Bash session. Replace the directory below with the existing TeslaMate Compose directory. Keep the two projects separate. Use SQL files from the same release. Stop on any error.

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
tm_apply_view() {
  test -r snapshot.sql
  test -s snapshot.sql
  test -r current-drive.sql
  test -s current-drive.sql
  test "$(grep -Fxc '\ir current-drive.sql' snapshot.sql)" = 1
  test "$(grep -Fxc '\ir snapshot.sql' "$1")" = 1
  sed -e '/^\\ir snapshot\.sql$/r snapshot.sql' \
      -e '/^\\ir snapshot\.sql$/d' "$1" |
    sed -e '/^\\ir current-drive\.sql$/r current-drive.sql' \
        -e '/^\\ir current-drive\.sql$/d' | tm_admin
}
```

The helper expands `snapshot.sql` and its nested `current-drive.sql` include on the host. Choose **one** path below. For a new installation, [create the reader](#1-create-the-reader-once).

## Upgrade an existing installation

Check that you have a private, restorable backup first. Keep your current `.env`, `drive-password`, running service and Access configuration. Use the [shell helpers](#prepare-the-shell) to apply the updated view and verify the response as the reader. The check prints only a pass flag.

```bash
tm_apply_view upgrade.sql
tm_admin -qAt -c "
  BEGIN READ ONLY;
  SET LOCAL ROLE drive_reader;
  SELECT count(*) = 1 AND bool_and(
    json_array_length(payload->'week') = 7
    AND json_array_length(payload->'months') = 12
    AND payload::jsonb ? 'odometer'
    AND json_typeof(payload->'totals') = 'object'
    AND octet_length(payload::text) <= 32768)
  FROM atrium_mobile.snapshot;
  COMMIT;" | grep -x t
```

The upgrade checks ownership and inherited privileges. The non-login view owner reads only specific columns. The reader gets SELECT on the snapshot, archive, archive_scope and archive_pages projections. Protect the database credential for the full history even when the HTTP feature is disabled. If the check prints `t`, refresh **Trends** and look for **12 months**. Skip the new installation steps. If a check fails, inspect the role grants and car count before proceeding.

To add **Save**, follow [optional CAD cost editing](#optional-cad-cost-editing). It requires the new view and a rebuilt service. If the writer is already installed, keep its credentials and run only the two-file Compose rebuild below.

## Lifetime history

Use the current SQL and rebuild the service. Keep existing status, cost and networking overrides. The archive is off by default. Add `DRIVE_ARCHIVE=1` and `DRIVE_ARCHIVE_OWNER` in the server's private `.env`. Use the 64 lowercase hex characters from SHA-256 of the exact approved Access email lowercased without a newline. The same approved email digest used for optional cost editing or status works. Neither feature is required. A missing or malformed owner disables the archive.

Rebuild only the reader with your existing Compose project and overrides. For example, when they are selected by `COMPOSE_FILE`, run `docker compose up -d --build --no-deps drive`. Keep the exact tunnel path unchanged. The dashboard GET still works for existing clients. The owner also receives `X-Drive-Archive: 1` and an opaque `X-Drive-Scope` indicating the sole enabled car. This marker is for matching responses and grants no access.

Request the **same** path with an authenticated GET and `X-Drive-Archive: 0`, then send the returned integer `next` as that header until null. Each response is limited to 128 KiB, with up to 256 completed sessions ordered by start date descending across both lists. Check the offset, total, reporting zone, scope and revision on every page. Discard changed, duplicate, oversize or partial results. Pagination and aggregate calculations never substitute the 40 recent items. The format includes the existing trip and charge fields, exact elapsed seconds, and optional preferred end range in km. The version covers every projected session and is recomputed per page. Benchmark large histories against the reader timeout. The iPhone also rejects archives whose raw decoded rows alone would exceed a 128 MiB memory budget.

Archive access does not expand write permissions. Use `DRIVE_ARCHIVE=0` and recreate the reader to disable access. Confirm the normal dashboard still works and that sending an archive header no longer yields a page.

## Optional drive in progress

After upgrading the views, enable owner-only lifetime history. Set `DRIVE_PROGRESS_CAR_ID` in the reader’s private environment to the positive TeslaMate car ID approved for this owner. Rebuild and recreate only the reader with the current Compose file list. Leave the setting empty to disable the feature. No MQTT subscription, MCP credential, Fleet connection or AI service is needed.

The non-login view owner uses three extra position columns (`id`, `drive_id` and `power`) to order and match samples and calculate energy. The reader has no direct access to positions or the private helper view. The public dashboard body and the four reader views keep their existing uses. Only the pinned archive owner receives the `X-Drive-Progress: 1` capability when the enabled car matches the configured ID.

A separate bodyless GET to the same protected snapshot path sends `X-Drive-Progress: 1` and the current `X-Drive-Scope`. Use no other Drive headers. The service verifies the owner, configured car and current SQL scope. It returns a bounded, uncached JSON object with `currentDrive` set to null or a projection of at most one drive. The object contains no route, identifiers, destination, sample rows or absolute timestamps. Stale responses contain only status and age. Conflicting or unsupported sessions return status alone. Keep even these responses private.

- Only a single open drive with a matching latest car observation less than 60 seconds old is active. Charging conflicts and later sleep or offline transitions suppress progress. Streaming points can precede the provisional start and can lack full vehicle measurements. Time and the odometer delta stop at the last sample. Missing endpoints, rollback, conflicting readings and implausible distance suppress dependent measurements. Over 100,000 samples, only status, age and available speed are returned.
- A rated-range decrease of at least 0.1 km times vehicle efficiency provides a net estimate when the range readings cover at least 1 km and 90% of the distance. Otherwise qualifying observed power provides net energy. Power-based consumption per distance requires complete time coverage and at least 1 km. Battery change is measured in percentage points.
- Recovery and acceleration each need 60 seconds elapsed, 0.5 km verified distance, 30 usable moving intervals and 30 moving seconds. Each also needs at least 90% coverage of both total and moving time before rounding. Motion uses speed pairs reaching at least 5 km/h. Recovery integrates earlier power over valid speed pairs up to two seconds apart, including stops. Recovery share requires 0.10 kWh of discharge and can exceed 100%.
- Acceleration uses observations spaced roughly one second apart, with intervals of 0.5–2 seconds. Consecutive rates above 3 m/s² or below −3.5 m/s² count as one hard event per run. Each direction needs five qualifying intervals for average and peak and twenty for the 95th percentile. These provisional figures describe recorded samples. They are excluded from completed trip totals and reports.

## Optional shared reporting engine

An existing owner-only history installation can use TeslaMate MCP with the single-car `reports` grant and the `consumption-v1` contract. This is independent of Bedrock. Standard mode, local reporting and the original archive API continue to work without MCP.

1. Enable an authenticated HTTPS MCP server supporting the bound `reports` scope (version 2.3.0 or compatible). Confirm its database reader remains read-only. Issue a separate short-lived key with **only** `reports` for the same car as the archive. Check that discovery lists only `consumption_report`. Keep ordinary history, operations, live and location credentials separate.
2. On the add-on host, install this key as `mcp-report-key` alongside the Compose file. Use mode 0400 owned by UID 65532. Keep it out of configuration values, logs, builds and iOS. Configure `MCP_REPORT_HOST` as the trusted DNS name with no scheme, port or path, and `MCP_REPORT_CAR_ID` as the approved numeric TeslaMate ID.
3. Add [compose.reports.yaml](compose.reports.yaml) to the existing Compose file list, rebuild the reader and recreate only `drive`. The additional secret mount is read-only. The reader makes a fixed TLS request to `/mcp` on the configured host, with no redirects, generic query proxy or credential forwarding from iOS. It verifies the car against the owner archive before making that request.
4. A protected owner snapshot advertises `X-Drive-Consumption: 1`. Use the same bodyless GET with the archive’s `X-Drive-Scope` and `X-Drive-Revision`, `X-Drive-Consumption` set to `week`, `month` or `year`, and `X-Drive-Start` set to the first instant of a completed calendar period in Unix seconds. The server calculates the end and previous period in the reporting zone. It checks the revision before and after fetching the report. A stale revision gets 409. A failed bridge returns 503. Check the app’s source label, a historical period and an anonymous denial before relying on the connection.
5. Rotate the key before expiry, replace the secret file and recreate the reader so it sees the new file. For rollback, remove the reports override, recreate the reader with the previous list, revoke the associated verifier and remove the bearer. Keep the original archive permissions.

The server requests `includeHighlights` for a single fixed period. It decodes only the expected aggregate fields, including explicit missing measurements, before returning them. The app checks the time window, counts and rounded values against the same archive. Driving and charging totals use end times. Supplemental motion and charger-type readings use start times. The annual capacity estimate uses qualifying charges ending in the year. A missing optional section leaves the period totals intact.

## Optional report prioritization

Off by default. Skip this for local report suggestions. Requires a pinned archive owner, an administrator-chosen model supporting [structured output with Bedrock Converse](https://docs.aws.amazon.com/bedrock/latest/userguide/structured-output.html), and a **dedicated** key limited to that model. Review [AWS key lifetime and handling](https://docs.aws.amazon.com/bedrock/latest/userguide/api-keys.html) and region policies. Cross-region profiles may process requests outside the source region. Keep the key out of shell history, build context, logs, iOS and source control. Provision a read-only `bedrock-key` file readable by UID 65532, select `BEDROCK_REGION` and `BEDROCK_MODEL` server-side, then include `compose.advice.yaml` alongside the existing overrides. Rotate the secret and restart the reader before expiration.

For [Claude Sonnet 5.5](https://docs.aws.amazon.com/bedrock/latest/userguide/model-card-anthropic-claude-sonnet-5-5.html) Global, use `BEDROCK_MODEL=global.anthropic.claude-sonnet-5-5` and a supported source region. Global inference permits processing worldwide. Restrict invocation to the profile and its [required foundation model resources](https://docs.aws.amazon.com/bedrock/latest/userguide/global-cross-region-inference.html). For this model, the tool-free request uses `between_tools` to reserve the output budget for the structured response.

An owner GET includes `X-Drive-Advice: 1` when this optional service is configured. The older mode sends seven counts and eligible check names to the model and returns only task identifiers. A bodyless POST to the existing snapshot path carries `X-Drive-Report` set to `week`, `month` or `year` plus the current `X-Drive-Scope`. Browser-origin requests and non-owners are refused.

For **written analysis**, also set `DRIVE_ANALYSIS=1` with `BEDROCK_MODEL=global.anthropic.claude-sonnet-5-5`. Rebuild the reader with the current Compose override and all existing network overrides. This requires the lifetime views and no additional database grants. The owner GET adds `X-Drive-Analysis: 1`. The client requests text by including **both** of these headers on the POST.

- `X-Drive-Analysis` carries the selected completed period’s start as integer Unix seconds.
- `X-Drive-Revision` carries the archive version. The reader checks the period, scope and revision before inference. A mismatch returns 409.

Written analysis uses numeric totals, coverage flags, derived changes and eligible check names. The two windows follow the reporting zone and session completion times. Changes require full comparable driving data. The service withholds single-measurement subtotals and overlapping figures that could expose one reading by subtraction. Until a period has prices for every charge, it sends price coverage counts and omits cost and price per kWh. No dates, record identifiers, routes, account information, arbitrary prompts or authentication headers enter the model input. The app renders all numbers. Only built-in check identifiers can link to filtered records. Existing clients retain their counts-only or two-paragraph response.

With MCP enabled, add `X-Drive-Consumption: 1` to a written POST to request four distinct, validated fields (`summary`, `detail`, `charging` and `focus`) alongside the verified report. This also adds the cadence and a small set of anonymous aggregate measurements to the model request. Weekly rates require at least two contributing drives and 80% time coverage for the corresponding signal. Monthly heater counts require two fast charges with evidence. Annual capacity comparisons require supported estimates. No raw tool results reach the model. Insufficient evidence yields a coverage note. The service checks the archive again after inference. An unavailable MCP engine blocks paid requests until it recovers.

All model requests require a deliberate owner tap and may incur charges. The app rechecks the archive on an analysis tap and never invokes Bedrock on save. An ordinary POST reuses the last answer for identical inputs. By default both modes share one attempt per report frequency per hour per process, including failed attempts.

Optionally set `DRIVE_ANALYSIS_REFRESH=1` alongside written analysis and recreate the reader. This advertises `X-Drive-Reanalyze: 1` to the owner and enables **Regenerate**. Only that action sends the same header on a written POST to bypass the cache. All modes share five provider attempts per rolling hour for each of week, month and year. A correction to the same figures grants at most one additional attempt across app versions. Once all five are used, a written analysis can still run when the database confirms changed figures or coverage for the same car and period, including the comparison period. A different archive revision alone or a temporary loss of optional telemetry never qualifies. Each new change can incur an additional charge. Failed attempts also count. The last successful answer survives a failed rerun of unchanged data. The in-memory budget and cache reset on process restart. The optional library survives restarts.

The service returns `Retry-After` when the budget is exhausted or another analysis is running. Use provider-side quotas and alerts too. Initial schema compilation may exceed the interactive timeout. The local report remains available. Set `DRIVE_ANALYSIS=0` and recreate the reader to disable the written feature.

## Saved reports

This optional library stores versions of written MCP reports for the pinned owner and car. It requires lifetime history and the [MCP reporting engine](#optional-shared-reporting-engine). Enable written analysis and manual refresh as above for generation and regeneration. No new database privileges, public routes or Fleet requests are needed.

1. On the add-on host, create a private, empty `report-library` directory beside the Compose files. Use encrypted storage and a dedicated directory per deployment. Run `install -d -m 0700 -o 65532 -g 65532 report-library` as the host administrator. Protect backups to the same standard.
2. Append [compose.library.yaml](compose.library.yaml) to the current Compose file list and rebuild and recreate only the single `drive` reader. This explicitly enables `DRIVE_SAVED_REPORTS=1`. The directory is the only writable bind mount for the reader. Keep the root filesystem read-only and the secret mounts unchanged.
3. Verify that the owner snapshot advertises `X-Drive-Saved: 1` and an anonymous request is denied. To list versions, send a bodyless GET to the existing snapshot endpoint with the owner session, `X-Drive-Scope` and `X-Drive-Saved: first`. The response contains `items` and `more`. Each item has a string `id` and the original `result`. Send the last ID in place of `first` for the next page of up to twelve older items. The reader checks the current car scope without contacting MCP or Bedrock.
4. Set `X-Drive-Consumption: saved` on a written analysis POST to require storage. This mode accepts any nonempty completed calendar period. Other readers accept the latest completed period only. An ordinary analysis reuses an exact saved match when available. Regeneration requests a new answer. All dates of a frequency share its hourly allowance. The reader verifies the report again before publishing a version, then returns its ID in `X-Drive-Saved`. A 507 means storage could not be confirmed. Check the library before retrying a paid request.

Versions contain validated prose, recommended checks, period boundaries and aggregate figures. The reader saves no raw sessions, routes, account names or provider credentials in these files. Files are private to UID 65532 and remain until the host administrator removes them. Keep the directory outside source control and image builds. A server owner or car change selects a separate library. Existing in-memory results cannot be recovered after a restart. To disable access, remove the library override and recreate the reader. Preserve the directory if the owner wants to restore it later.

## 1. Create the reader once

```bash
tm_apply_view setup.sql
```

The transaction creates a non-login view owner with selected column grants and a separate reader with access to the view. Existing roles or a conflicting schema cause setup to stop.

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
    AND count(*) = 1 AND bool_and(json_array_length(payload->'week') = 7
      AND json_array_length(payload->'months') = 12)
  FROM atrium_mobile.snapshot" < drive-password | grep -x t

chmod 0400 drive-password
sudo chown 65532:65532 drive-password
```

## 2. Start the service

Create a private `.env` here with your actual values. Use just the team slug from `<team>.cloudflareaccess.com` and the Access application’s **AUD** tag. Use an IANA time zone for `PGTZ`. Daily and monthly totals use the local date each session finished.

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

In Atrium Drive, select **History add-on**, connect to the HTTPS hostname and sign in. Confirm that **Trends** offers **12 months** for distance. A 503 can mean zero or multiple enabled cars, a database connection failure or a query timeout. Avoid sharing cookies, session codes, screenshots or raw JSON while troubleshooting.

## Optional vehicle status

This opt-in uses the [TeslaMate MQTT topics](https://docs.teslamate.org/docs/integrations/mqtt/) for the [single car already bound to the reader](../Commands/README.md#3-bind-one-owner-and-car). It requires the matching `controlsCarID` in the snapshot. No changes to database grants, Fleet scopes, tunnel routes or command credentials are needed.

Use this example only with the default unnamespaced TeslaMate topics, a private internal Docker network, and a broker named `mosquitto` with no published ports. The stock private broker can allow anonymous clients. The script only subscribes to exact topics for the selected ID. It cannot enforce permissions at the broker. If using broker ACLs, permit only those subscriptions and deny publishing. Do not weaken existing broker authentication to use this example.

The subscriber has no database, edge or command network access. It writes one small projection to a private memory-backed volume. The reader mounts that volume read-only and stays off MQTT. The subscriber image is pinned. Keep the script readable by UID 65532. Keep all runtime settings in your private `.env` (mode `0600`).

From `Server`, set `STATUS_CAR_ID` to the same positive numeric TeslaMate ID as the bound car, `CF_STATUS_EMAIL_SHA256` to the approved Access email digest using the [hidden prompt method](#authorize-one-account) with the status variable name, and `MQTT_NETWORK` if the network differs from `teslamate_mqtt`. The cost writer is optional. Keep its file in the command only if already enabled.

```bash
chmod 0444 status.sh
files=(-f compose.yaml)
# If CAD editing is already enabled, also run the next line before adding status.
# files+=(-f compose.cost.yaml)
files+=(-f compose.status.yaml)
docker compose -p atrium-drive "${files[@]}" config --quiet
docker compose -p atrium-drive "${files[@]}" up -d --build drive-status drive
docker compose -p atrium-drive "${files[@]}" ps
```

Keep the same file list for later updates. In History mode, verify that **Locks** or **Windows** shows a reported value on the owner’s phone once TeslaMate has readings. The **Last known** label alone also appears when both values are unknown. A wrong ID, unavailable file, different Access identity or oversized response leaves status out. Never log the response. The subscriber uses retained values, so the car may have changed since a reading. `feedAt` is the last observed non-retained healthy logger signal, throttled to 15 seconds and omitted after ten minutes. It does not date any individual vehicle reading.

To disable status or change vehicles, run `docker compose -p atrium-drive "${files[@]}" rm -sf drive-status` with the same file list. Recreate `drive` without `compose.status.yaml`, retaining the cost file if used. Remove the status variables before reconfiguring the owner or car.

## Optional CAD cost editing

Skip this section for read-only history. Enable it only if your TeslaMate prices are in CAD. Saving changes `charging_processes.cost` for one completed session of the sole enabled car. Grafana picks up that total on refresh. The app calculates CAD/kWh from positive grid energy, falling back to battery energy. It saves only the total.

### Enroll the writer

Start with working history, a verified backup and the [shell helpers](#prepare-the-shell). Run this once. The non-login owner of the [security-definer function](https://www.postgresql.org/docs/18/sql-createfunction.html#SQL-CREATEFUNCTION-SECURITY) can update only the cost column. The separate login can execute the function and has no direct access to TeslaMate tables.

```bash
tm_admin < cost.sql
```

Generate a separate password. This permission check leaves all charge records untouched. Continue only if it prints `t`.

```bash
(set -o noclobber; openssl rand -hex 32 > cost-password)
cat cost-password cost-password | tm_admin -c '\password drive_cost_writer'
tm_admin -c 'ALTER ROLE drive_cost_writer LOGIN'
tm_psql -h database -U drive_cost_writer -d teslamate -W -qAt -c "
  SELECT has_function_privilege('atrium_cost.save(integer,bigint,bigint,integer)', 'EXECUTE')
    AND NOT has_any_column_privilege('public.charging_processes', 'SELECT,INSERT,UPDATE')
    AND NOT has_table_privilege('public.charging_processes', 'DELETE')
    AND NOT has_schema_privilege('private', 'USAGE')
    AND NOT has_schema_privilege('atrium_mobile', 'USAGE')" < cost-password | grep -x t
chmod 0400 cost-password
sudo chown 65532:65532 cost-password
```

### Authorize one account

Choose the exact email already allowed by Access. The service compares its SHA-256 digest with the lowercased email in the verified [Access application token](https://developers.cloudflare.com/cloudflare-one/access-controls/applications/http-apps/authorization-cookie/application-token/). The prompt keeps the email out of shell history. Hash the address without a trailing newline and keep the digest private.

```bash
test -s .env
test "$(grep -Ec '^[[:space:]]*(export[[:space:]]+)?CF_COST_EMAIL_SHA256[[:space:]]*=' .env || true)" = 0
IFS= read -rs -p 'Approved Access email: ' cost_email
printf '\n'
[[ $cost_email =~ ^[^@[:space:]]+@[^@[:space:]]+$ ]]
digest=$(printf '%s' "$cost_email" | LC_ALL=C tr '[:upper:]' '[:lower:]' | openssl dgst -sha256 -r)
unset cost_email
printf '\nCF_COST_EMAIL_SHA256=%s\n' "${digest%% *}" >> .env
unset digest
```

Rebuild with both Compose files. Use both files on subsequent updates while editing is enabled. The existing tunnel rule and Access policy stay in place.

```bash
unset CF_COST_EMAIL_SHA256
docker compose -p atrium-drive -f compose.yaml -f compose.cost.yaml up -d --build drive
docker compose -p atrium-drive -f compose.yaml -f compose.cost.yaml ps drive
```

Refresh as the approved user and open a completed charge. Check for **Add cost** or **Edit cost**. Cancel without saving. Other allowed readers should see no edit action. Test writes only with fictional records in the [local tests](#local-tests).

### Save contract

Only the approved user receives `X-Drive-Cost: CAD` on a successful GET. After explicit confirmation, a native client can send `PATCH /mobile/v1/snapshot` with the same Access session, `Content-Type: application/json` and `X-Drive-Cost: CAD`. Requests with `Origin` or `Sec-Fetch-Site` headers are rejected. Send one JSON object of at most 512 bytes with these four fields. Supply each field exactly once with the spelling and capitalization shown.

| Field | Value |
| --- | --- |
| `chargeID` | Positive `id` of the completed charge |
| `startMicros` | Charge `start` in integer Unix microseconds, preserving all six fractional digits |
| `previousCents` | Previous total in integer cents, or JSON `null` for an unpriced charge. Zero means free. |
| `totalCents` | New CAD total in integer cents from 0 to 999999 inclusive |

A 204 confirms the save. A 409 means the session or previous price no longer matches. Refresh before editing again. If the connection drops or the service returns 503, read the current value before retrying. A 405 means editing is disabled. A 401 or 403 can indicate an expired session or a different account.

## Local tests

Run `go test ./...` for the HTTP, identity and status checks. Run `sh test-status.sh` for synthetic MQTT messages without a broker. With PostgreSQL server tools on your path, `sh test-postgres.sh` creates a temporary cluster using a private Unix socket, exercises the view, grants and cost updates on fictional records, and removes the cluster. Run it as a non-root user. Never run `test.sql`, `test-archive.sql` or `test-cost.sql` against TeslaMate.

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

If the dump includes `atrium_cost`, also recreate its roles before restoring, unless you already restored cluster roles.

```sql
BEGIN;
CREATE ROLE drive_cost_owner NOLOGIN;
CREATE ROLE drive_cost_writer NOLOGIN CONNECTION LIMIT 2;
ALTER ROLE drive_cost_writer SET statement_timeout = '4s';
ALTER ROLE drive_cost_writer SET search_path = pg_catalog;
COMMIT;
```

Restore the dump with ownership and grants intact. Verify the restored view, optional function and their privileges. [Upgrade an older view](#upgrade-an-existing-installation) if needed. Follow the password and TCP checks in step 1 with a fresh secret. For a restored writer, repeat the [writer password and TCP checks](#enroll-the-writer) with a separate new secret and verify the approved identity before restarting. Skip `setup.sql` and `cost.sql` for schemas the dump restored. Keep old secrets separate until recovery is verified.

## Disable cost editing

Recreate the service with only the base Compose file. Remove the dedicated writer roles and function. Saved prices stay in TeslaMate.

```bash
docker compose -p atrium-drive -f compose.yaml up -d --force-recreate drive
tm_admin <<'COST_SQL'
BEGIN;
SET LOCAL lock_timeout = '2s';
DROP FUNCTION atrium_cost.save(integer, bigint, bigint, integer);
DROP SCHEMA atrium_cost;
DROP ROLE drive_cost_writer;
REVOKE SELECT ON public.cars, public.car_settings, public.charging_processes FROM drive_cost_owner;
REVOKE UPDATE (cost) ON public.charging_processes FROM drive_cost_owner;
REVOKE USAGE ON SCHEMA public FROM drive_cost_owner;
DROP ROLE drive_cost_owner;
COMMIT;
COST_SQL
```

After success remove `cost-password` and the `CF_COST_EMAIL_SHA256` line in `.env`. Recheck read-only history.

## Remove the add-on

If installed, [disconnect and disable controls](../Commands/README.md#disconnect-or-change-cars) and [disable cost editing](#disable-cost-editing) first. Switch back to the standard dashboard and remove the snapshot tunnel rule. From `Server`, use the same shell helpers as above. These commands assume the roles and schema are dedicated to this add-on. They leave the TeslaMate tables intact.

```bash
docker compose -p atrium-drive down
tm_admin <<'SQL'
BEGIN;
SET LOCAL lock_timeout = '2s';
DROP VIEW atrium_mobile.snapshot;
DROP VIEW IF EXISTS atrium_mobile.drive_progress;
DROP VIEW IF EXISTS atrium_mobile.archive_pages;
DROP VIEW IF EXISTS atrium_mobile.archive_scope;
DROP VIEW IF EXISTS atrium_mobile.archive;
DROP VIEW IF EXISTS atrium_mobile.odometer_bounds;
DROP VIEW IF EXISTS atrium_mobile.odometer_readings;
DROP VIEW IF EXISTS atrium_mobile.vehicle;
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
