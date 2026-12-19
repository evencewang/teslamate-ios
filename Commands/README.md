# Optional vehicle controls

For one owner, one enabled TeslaMate car and Tesla’s North American Fleet API. Start with the [history add-on](../Server/README.md). Standard mode, read-only history and [optional CAD cost editing](../Server/README.md#optional-cad-cost-editing) work without this service. Controls need no cost writer.

- **`car.example.org`** stays behind Cloudflare Access. The app sends control requests here. The separate command container has no database connection or published port.
- **`controls.example.org`** is a dedicated public HTTPS domain for the virtual key and sign-in callback. It has no route to the command container.
- All readings come from TeslaMate. Opening Controls checks local authorization only. There are no Fleet GETs, wake requests, background jobs or automatic retries.

Replace both example hosts throughout. Keep request bodies, callback queries, headers, secrets and state out of logs, shell history, source control and shared backups.

## 1. Prepare the host and public key

Use the [server shell helpers](../Server/README.md#prepare-the-shell) in a private Bash session on the Linux host. For an existing reader, first [upgrade the snapshot view](../Server/README.md#upgrade-an-existing-installation) with this release’s `upgrade.sql` and `snapshot.sql`. Change from `Server` to `Commands` in the same shell.

For a **new installation** generate one [P-256 key pair](https://developer.tesla.com/docs/fleet-api/virtual-keys/developer-guide). Preserve the original pair on upgrades.

```bash
cd ../Commands
set +x
set -euo pipefail
umask 077
mkdir -m 0700 secrets state
test ! -e Callback/public-key.pem
openssl ecparam -name prime256v1 -genkey -noout -out secrets/private-key.pem
openssl ec -in secrets/private-key.pem -pubout -out Callback/public-key.pem
```

Deploy only [the Worker](Callback/worker.mjs) and `Callback/public-key.pem` from the `Callback` directory. Use a separate workstation for deployment if preferred. Save this [Wrangler configuration](https://developers.cloudflare.com/workers/wrangler/configuration/) as `Callback/wrangler.jsonc`.

```json
{
  "name": "drive-callback",
  "main": "worker.mjs",
  "compatibility_date": "2026-01-01",
  "workers_dev": false,
  "preview_urls": false,
  "observability": { "enabled": false },
  "routes": [{ "pattern": "controls.example.org", "custom_domain": true }],
  "rules": [{ "type": "Text", "globs": ["**/public-key.pem"], "fallthrough": true }]
}
```

From `Commands` run the synthetic tests, deploy with an authenticated Wrangler CLI and check the public key byte for byte. Keep this key publicly available without login or redirects. Disable any separate URL logging on this host.

```bash
node --test Callback/test.mjs
(cd Callback && wrangler deploy)
curl -qfsS https://controls.example.org/.well-known/appspecific/com.tesla.3p.public-key.pem |
  cmp - Callback/public-key.pem
curl -qfsS -o /dev/null https://controls.example.org/oauth/tesla/callback
```

## 2. Register with Tesla

Create an application in the [Tesla developer portal](https://developer.tesla.com/). Choose **Authorization Code and Machine-to-Machine**.

| Field | Value |
| --- | --- |
| Allowed Origin | `https://controls.example.org` |
| Allowed Redirect URI | `https://controls.example.org/oauth/tesla/callback` |
| Allowed Returned URL | Leave empty |
| API permissions | Vehicle Commands and Vehicle Charging Management |

The [owner sign-in](https://developer.tesla.com/docs/fleet-api/authentication/third-party-tokens) requests `openid offline_access vehicle_cmds vehicle_charging_cmds`. Tesla’s [charging permission](https://developer.tesla.com/docs/fleet-api/authentication/overview) also permits access to charging history. This service never uses that read access.

Use a trusted server-side client to obtain a short-lived [partner token](https://developer.tesla.com/docs/fleet-api/authentication/partner-tokens) with the client credentials grant and audience `https://fleet-api.prd.na.vn.cloud.tesla.com`. [Register the partner account](https://developer.tesla.com/docs/fleet-api/endpoints/partner-endpoints) once with that bearer token using `POST https://fleet-api.prd.na.vn.cloud.tesla.com/api/1/partner_accounts` and JSON `{"domain":"controls.example.org"}`. Check for success and discard the token. No owner sign-in or vehicle action is needed for registration.

## 3. Bind one owner and car

In `Commands` create a private `.env` (mode `0600`) using the reader’s existing team slug, application audience and external tunnel network. Use the exact redirect registered above.

```dotenv
CF_ACCESS_TEAM=your-team
CF_ACCESS_AUD=your-application-audience
EDGE_NETWORK=teslamate_edge
FLEET_REDIRECT_URI=https://controls.example.org/oauth/tesla/callback
```

Enter the approved Access email and Tesla application credentials at the hidden prompts. The query reads the numeric ID and VIN together without printing either. It stops setup unless exactly one car is enabled and both values are valid.

```bash
chmod 0600 .env
IFS= read -rs -p 'Owner Access email: ' owner
printf '\n'
[[ $owner =~ ^[^@[:space:]]+@[^@[:space:]]+$ ]]
digest=$(printf '%s' "$owner" | LC_ALL=C tr '[:upper:]' '[:lower:]' | openssl dgst -sha256 -r)
printf '\nCF_CONTROL_EMAIL_SHA256=%s\n' "${digest%% *}" >> .env
unset owner digest
for field in client-id client-secret; do
  IFS= read -rs -p "Tesla $field: " credential
  printf '\n'
  test -n "$credential"
  printf '%s\n' "$credential" > "secrets/$field"
  unset credential
done
IFS='|' read -r car_id vin < <(tm_admin -qAt -F '|' -c '
  SELECT min(c.id), min(c.vin)
  FROM public.cars c JOIN public.car_settings cs ON cs.id = c.settings_id
  WHERE cs.enabled HAVING count(*) = 1')
[[ $car_id =~ ^[1-9][0-9]*$ && $vin =~ ^[A-HJ-NPR-Z0-9]{17}$ ]]
printf '%s\n' "$car_id" > secrets/car-id
printf '%s\n' "$vin" > secrets/vehicle
unset vin
chmod 0400 secrets/*
sudo chown -R 65532:65532 secrets state
docker compose -p atrium-drive-commands up -d --build
docker compose -p atrium-drive-commands ps drive-commands
```

Run one instance. Both directories must be mode `0700`, owned by UID 65532. `/run/secrets` is read-only. `/state/token.json` (mode `0600`) holds the rotating refresh token and a server-only digest of the Access user ID, Tesla client ID, redirect URI, configured car ID and VIN. Changing any of these invalidates the binding. Access tokens stay in memory.

## 4. Route and enable

Add this exact tunnel rule **before** the general TeslaMate route. Keep the existing Access policy with no bypass. The service also verifies the [Access application JWT](https://developers.cloudflare.com/cloudflare-one/access-controls/applications/http-apps/authorization-cookie/application-token/) and matches the approved email digest.

```yaml
- hostname: car.example.org
  path: ^/mobile/v1/controls$
  service: http://drive-commands:8080
  originRequest:
    access:
      required: true
      teamName: your-team
      audTag: [your-application-audience]
```

Confirm a signed-out request to `https://car.example.org/mobile/v1/controls` reaches Access login or is denied. In the same shell, opt in the reader using the ID validated above. Reconnect the reader so PostgreSQL applies the new session setting.

```bash
[[ $car_id =~ ^[1-9][0-9]*$ ]]
tm_admin -c "ALTER ROLE drive_reader IN DATABASE teslamate SET atrium_mobile.controls_car_id = '$car_id'"
(cd ../Server && docker compose -p atrium-drive restart drive)
```

The snapshot advertises `controlsCarID` only for the matching enabled car. This flag controls visibility. Authorization is enforced separately on every command request.

## 5. Connect and operate

On iPhone, select **History add-on**, refresh and open **Overview → Controls → Connect Tesla**. The Worker returns the code and state to the active iPhone session. The protected service exchanges the code. Sign-in state expires after ten minutes and is consumed on the first exchange attempt, even on timeout. Start sign-in again if it expires.

Tap **Pair virtual key** and verify the car and domain in the Tesla app before accepting. A pairing reminder may reappear after a restart because the service never polls Tesla. No test command is required.

Confirm each action individually. Unlock, trunk, frunk and window actions also require device authentication. Only one action can run at a time. Once prepared, the authorization applies to that owner, action and value exactly once and expires after 30 seconds, including time spent refreshing the token.

The server allows up to 25 seconds per request, including up to 10 seconds for vehicle communication. A timeout can leave the outcome unknown. Check the car before repeating any unconfirmed action, especially the rear trunk toggle.

- **Billing or throttling** — Set a [Tesla spending limit and alerts](https://developer.tesla.com/docs/fleet-api/billing-and-limits). For HTTP 402 check billing and payment status. For 429 wait for the displayed cooldown, which defaults to 60 seconds when Tesla supplies no usable reset time. Readings continue independently.
- **Fast charging** — Tesla’s [Fleet commands](https://developer.tesla.com/docs/fleet-api/endpoints/vehicle-commands) do not expose immediate battery preconditioning for fast charging. On [supported vehicles](https://service.tesla.com/docs/Public/diy/modely/en_us/GUID-9C2F6258-81FB-484C-B16A-AF4238EDF028.html), use **Charging → Precondition for Fast Charging** in the Tesla app. Cabin climate serves a different purpose.

## Disconnect or change cars

**Disconnect Tesla** clears this server’s tokens. For full revocation, also revoke the application in your Tesla account and remove the virtual key under **Locks** in the vehicle. If sign-in expires, disconnect and reconnect. TeslaMate stays connected.

**Disconnect Tesla before changing the enabled car, configured ID or VIN, Access identity, Tesla client ID or redirect URI.** Keep the original configuration until disconnection succeeds. Then remove the controls route and disable the opt-in.

```bash
docker compose -p atrium-drive-commands stop drive-commands
tm_admin -c 'ALTER ROLE drive_reader IN DATABASE teslamate RESET atrium_mobile.controls_car_id'
(cd ../Server && docker compose -p atrium-drive restart drive)
```

If the original owner cannot disconnect, revoke access at Tesla and retire the old state securely while the service is stopped. Rebind from the single enabled car with fresh state, verify the ID and VIN together, and repeat authorization and pairing. Never reuse an old token file after a vehicle or owner change.
