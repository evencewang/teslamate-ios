# Optional vehicle controls

Keep [Mobile](../Mobile/README.md) beside this directory when building. Atrium login is optional. The standard Cloudflare path works without mobile login settings.

For one owner, one enabled TeslaMate car and Tesla’s North American Fleet API. Start with the [history add-on](../Server/README.md). Standard mode, read-only history and [optional CAD cost editing](../Server/README.md#optional-cad-cost-editing) work without this service. Controls need no cost writer.

- **`car.example.org`** stays behind Cloudflare Access. The app sends control requests here. The separate command container has no database connection or published port.
- **`controls.example.org`** is a dedicated public HTTPS domain for the virtual key and sign-in callback. It has no route to the command container.
- **One trusted iPhone** approves account changes and vehicle actions. Cloudflare Access identifies the owner at the edge. The server also requires a fresh signature from the enrolled phone. A dashboard session alone cannot enroll a key or authorize an action.
- All readings come from TeslaMate. Opening Controls checks local authorization and refreshes the protected TeslaMate snapshot. The [optional status feed](../Server/README.md#optional-vehicle-status) is independent of the command service. There are no Fleet GETs, background Fleet jobs, automatic wakes or automatic command retries.

Replace both example hosts throughout. Keep request bodies, callback queries, headers, secrets and state out of logs, shell history, source control and shared backups.

## Enable manual Wake on builds 8–11

Update the files in the existing private `Commands` project and run `docker compose -p atrium-drive-commands up -d --build --no-deps drive-commands` there while idle. Preserve the existing environment, secrets, state and network. Install build 12 or later on the enrolled iPhone. No new scopes, pairing, reader changes or tunnel routes are needed. The app hides Wake until the linked service advertises support.

## Upgrade from builds 1–7

1. Before changing files, run `docker compose -p atrium-drive-commands stop drive-commands` in the old command project. Leave the reader, cost editor and TeslaMate running. If previously linked, revoke the old grant at Tesla and retire its token file securely while the service is stopped. Remove any old virtual key in the car before pairing again.
2. Keep the existing Tesla application, callback and vehicle signing key. Install build 8 or later and update the command project. In the private command environment, replace `EDGE_NETWORK` with the new dedicated `COMMAND_NETWORK` and add `CF_CONTROL_HOST` as shown below. Keep the existing owner and car settings.
3. Follow [network isolation](#4-isolate-the-command-network) and [iPhone enrollment](#5-enroll-the-iphone). Skip reader and tunnel steps already in place. Review the new deployment before authorizing Tesla again.

If a check fails or you roll back the iPhone, leave commands stopped. Never restore a service that accepts the dashboard session alone. History and charge costs work independently.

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

In `Commands` create a private `.env` (mode `0600`) using the reader’s Access team and application audience. Set `CF_CONTROL_HOST` to the protected TeslaMate API hostname the iPhone uses, in lowercase without a scheme, port or path. The public callback uses the exact registered redirect.

```dotenv
CF_ACCESS_TEAM=your-team
CF_ACCESS_AUD=your-application-audience
CF_CONTROL_HOST=car.example.org
COMMAND_NETWORK=drive_commands_private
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
```

For a new installation, opt in the reader using the validated ID. Restart only the reader to apply its new PostgreSQL session setting. The snapshot now advertises `controlsCarID` for the matching car so the owner can set up the phone while the command service is offline. This flag controls visibility only.

```bash
[[ $car_id =~ ^[1-9][0-9]*$ ]]
tm_admin -c "ALTER ROLE drive_reader IN DATABASE teslamate SET atrium_mobile.controls_car_id = '$car_id'"
(cd ../Server && docker compose -p atrium-drive restart drive)
```

## 4. Isolate the command network

Create a dedicated [external Docker bridge](https://docs.docker.com/reference/compose-file/networks/#external) once. Only the tunnel connector and command service may join it. It needs outbound HTTPS for identity verification and Tesla. Keep the command service off the reader, database and shared edge networks. Publish no ports.

```bash
docker network create --driver bridge drive_commands_private >/dev/null
```

Merge the following into the tunnel connector’s permanent Compose configuration, keeping its existing networks and settings. Adapt the example service and edge names to your deployment. Use the same bridge name as `COMMAND_NETWORK`. Keep the original edge as the default route with [gateway priority](https://docs.docker.com/reference/compose-file/container-spec/#gw_priority).

```yaml
services:
  cloudflared:
    networks:
      edge: { gw_priority: 0 }
      commands: { gw_priority: -1 }
networks:
  commands: { external: true, name: drive_commands_private }
```

For a single running connector in the TeslaMate project, validate the merged file and [attach the bridge in place](https://docs.docker.com/reference/cli/docker/network/connect/) without restarting the stack. Skip the attachment if already connected. If gateway priority is unsupported, update Docker and Compose before proceeding.

```bash
(cd "$TM_DIR" && docker compose config --quiet)
connector=$(cd "$TM_DIR" && docker compose ps -q cloudflared)
test -n "$connector"
docker network connect --gw-priority=-1 drive_commands_private "$connector"
docker compose -p atrium-drive-commands config --quiet
```

Confirm the tunnel is healthy and existing dashboard reads still work. Leave the command service stopped until the owner’s phone key is pinned.

## 5. Enroll the iPhone

On the intended iPhone, open **History add-on → Overview → Controls → Set up this iPhone**. Authenticate to sign and verify a local challenge. The app exports only the public key. The phone keeps the private key in its Secure Enclave. The server verifies signatures against the pinned public key. It cannot independently attest to the phone’s hardware.

On the trusted paired Mac, verify the device and signed app installation. Set `device` and `bundle` to their verified identifiers in a private Bash session. Use Xcode’s device tools to copy this single file from the app container. Never enroll a key delivered by the dashboard, a URL or a network request.

```bash
set +x
set -euo pipefail
umask 077
export_dir=$(mktemp -d)
xcrun devicectl device copy from --quiet --device "$device" \
  --domain-type appDataContainer --domain-identifier "$bundle" \
  --source 'Library/Application Support/drive-approval.pub' \
  --destination "$export_dir/approval.pub"
python3 - "$export_dir/approval.pub" <<'PY'
import base64, hashlib, pathlib, sys
encoded = pathlib.Path(sys.argv[1]).read_bytes()
point = base64.b64decode(encoded, validate=True)
if len(point) != 65 or point[0] != 4 or base64.b64encode(point) != encoded:
    sys.exit("Invalid phone key")
print(hashlib.sha256(point).hexdigest()[:12].upper())
PY
```

Compare those 12 hexadecimal digits with the phone’s fingerprint. If the service is still offline, reopen Controls and choose **Show iPhone fingerprint**. If they differ, stop. Transfer `$export_dir/approval.pub` unchanged using a trusted administrative channel to a private location outside the repository on the server. Verify the file matches the Mac copy byte for byte. The 65-byte uncompressed P-256 point uses standard padded Base64, exactly 88 ASCII bytes with no newline.

Back in `Commands` on the server, set `incoming` to the verified file’s path. Stop if a grant or approval key already exists. Follow the recovery procedure below for key changes.

```bash
sudo test ! -e state/token.json
sudo test ! -L state/token.json
sudo test ! -e secrets/approval.pub
sudo test ! -L secrets/approval.pub
sudo install -o 65532 -g 65532 -m 0400 "$incoming" secrets/approval.pub
sudo cmp "$incoming" secrets/approval.pub
docker compose -p atrium-drive-commands config --quiet
docker compose -p atrium-drive-commands up -d --build drive-commands
docker compose -p atrium-drive-commands ps drive-commands
```

Run one instance. Confirm the dedicated bridge has exactly the trusted connector and the command service. Both secret and state directories must be mode `0700`, owned by UID 65532. Secret files are mode `0400` in the read-only `/run/secrets` mount.

The rotating refresh grant in `/state/token.json` (mode `0600`) is bound to a server-side digest of the Access subject, Tesla client ID, redirect URI, configured car ID, VIN and enrolled phone key ID. Changing any of these invalidates the binding. Access tokens stay in memory. Encrypt the volume and any backups.

## 6. Route and enable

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

Confirm a signed-out request to `https://car.example.org/mobile/v1/controls` reaches Access login or is denied. Confirm the phone recognizes its enrolled key. Verify ordinary readings and any configured cost editor still work before linking Tesla.

## 7. Connect and operate

On iPhone, select **History add-on**, refresh and open **Overview → Controls → Connect Tesla**. The Worker returns the code and state to the active iPhone session. The protected service exchanges the code. Sign-in state expires after ten minutes and is consumed on the first exchange attempt, even on timeout. Start sign-in again if it expires.

A new link can open **Virtual key**. If you have already added the key, tap **Done**. Otherwise, choose **Open Tesla app**, verify the car and domain, then follow Tesla’s prompts. Reopen it from **Controls → ••• → Virtual key**. The app offers recovery if Tesla explicitly rejects a key.

The service’s `requiresPairing` hint means it has not confirmed a command since linking or restarting. The app ignores that hint on routine status checks. Closing the sheet or opening Tesla does not establish pairing. No test command is required.

Starting sign-in, completing it, sending any vehicle command and disconnecting each require fresh owner authentication and a separately signed challenge. Each approval is bound to the owner, host, car and specific operation, including the selected action and value. It is valid once for 30 seconds, including time spent refreshing the token. Only one action can run at a time.

The command service rejects duplicate or incorrectly capitalized request fields. A status check accepts only the operation and car. An explicit vehicle error without a specific fault leaves the command unconfirmed.

The server allows up to 25 seconds per request, including up to 10 seconds for vehicle communication. A timeout can leave the outcome unknown. Check the car before repeating any unconfirmed action, especially the rear trunk toggle.

- **Wake vehicle** — Confirm and authenticate to send one [`wake_up` request](https://developer.tesla.com/docs/fleet-api/endpoints/vehicle-endpoints) for the configured car. This uses the existing `vehicle_cmds` permission. A cloud wake cannot verify a virtual key. The running service holds further wakes for 60 seconds after acceptance or an uncertain outcome. The app checks TeslaMate for updated readings. Climate and other commands need separate approval.
- **Billing or throttling** — Set a [Tesla spending limit and alerts](https://developer.tesla.com/docs/fleet-api/billing-and-limits). For HTTP 402 check billing and payment status. For 429 wait for the displayed cooldown, which defaults to 60 seconds when Tesla supplies no usable reset time. Readings continue independently.
- **Fast charging** — Tesla’s [Fleet commands](https://developer.tesla.com/docs/fleet-api/endpoints/vehicle-commands) do not expose immediate battery preconditioning for fast charging. On [supported vehicles](https://service.tesla.com/docs/Public/diy/modely/en_us/GUID-9C2F6258-81FB-484C-B16A-AF4238EDF028.html), use **Charging → Precondition for Fast Charging** in the Tesla app. Cabin climate serves a different purpose.

## Disconnect or change cars

**Controls → ••• → Disconnect Tesla** clears this server’s tokens. For full revocation, also revoke the application in your Tesla account and remove the virtual key under **Locks** in the vehicle. If sign-in expires, disconnect and reconnect. TeslaMate stays connected.

**Disconnect Tesla before changing phones, the pinned key, the enabled car, configured ID or VIN, Access identity, protected hostname, Tesla client ID or redirect URI.** Keep the original configuration until disconnection succeeds. To retire controls, [stop the optional status subscriber](../Server/README.md#optional-vehicle-status) if enabled, remove the controls route and disable the opt-in.

```bash
docker compose -p atrium-drive-commands stop drive-commands
tm_admin -c 'ALTER ROLE drive_reader IN DATABASE teslamate RESET atrium_mobile.controls_car_id'
(cd ../Server && docker compose -p atrium-drive restart drive)
```

If the phone is lost or the owner cannot disconnect, stop commands immediately, revoke the grant at Tesla and remove the virtual key in the vehicle. Securely retire the old token state while the service is stopped. For a replacement phone, retire the old approval key only after the grant is gone, then repeat trusted Mac enrollment. Verify the single enabled car’s ID and VIN together and repeat authorization and pairing. Never carry an old grant over to a new key, owner or vehicle.
