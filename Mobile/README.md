# Optional Atrium sign-in

Default builds continue to use Cloudflare Access. Both Go projects import this small verifier. Keep the Mobile directory beside Server and Commands. Build with Docker Compose 2.17 or later and a builder that supports additional contexts. An operator can also use a private source-only build context with only the two files listed in the mobile copy step.

## Requirements

This integration is for a single approved owner and their enrolled iPhone. It requires an independent trusted account issuer. The public app does not include an account database, any issuer key material or production hostnames. Keep the original Cloudflare sign-in for setup and recovery.

- The original host and all existing paths stay behind Cloudflare Access. Use a separate HTTPS mobile host with only the snapshot, optional controls, exact English dashboard and numeric GPX reads routed to Drive. Preserve the Host header, disable caching and keep request details out of logs. Never route the mobile hostname directly to the TeslaMate dashboard.
- Enable the mobile Compose override on the reader and command service only for a configured deployment. Set `DRIVE_LOGIN_HOST` and `DRIVE_MOBILE_HOST` to distinct trusted hostnames. Set `DRIVE_LOGIN_PUBLIC_KEY` to the pinned Ed25519 public key in standard Base64. Never install a signing key in either service.
- For commands, separately provision `secrets/mobile-owner` with the exact existing Cloudflare owner subject on the command server, with the same protection as the other command files. Validate it against the existing Tesla grant. Both routes share the owner, phone approval key, command host and existing confirmation rules.
- Set the three iPhone build settings `DRIVE_HOST`, `DRIVE_LOGIN_HOST` and `DRIVE_MOBILE_HOST` before signing. A hostname typed into the connection screen cannot select a password destination.

## Session contract

The iPhone sends login, renewal and sign-out requests only to the configured HTTPS login origin at `/mobile/v1/account`. A one-use challenge binds each request to its purpose, the two hosts and a separate device public key. Initial login additionally needs the approved phone's user-presence signature and the owner's Atrium credentials.

Each successful login or renewal issues a five-minute EdDSA token. The verifier requires a single audience equal to the HTTPS mobile origin, an issuer equal to the HTTPS login origin, the dedicated subject `drive-owner`, and valid issue and expiration times. Bearer tokens stay in memory. The Keychain stores a device-bound Secure Enclave key reference for renewal. Passwords and media sessions are never saved by Drive.

A rejected bearer can trigger one renewed GET. The app never automatically repeats a command, cost edit or paid analysis. Disabling the owner or revoking the device at the issuer stops renewals. Allow up to five minutes for already-issued bearer tokens to expire. Offline disconnect removes the local key reference immediately but may not reach the issuer. A downloaded offline archive is protected by its own key and clears upon confirmed access loss, local expiry or disconnect.

To turn off this integration, remove the two dedicated routes and mobile overrides. Keep the original site behind Cloudflare Access. Sign out locally and reconnect to the original hostname. Existing Tesla authorization remains on the command server.
