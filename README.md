# Atrium Drive

A read-only iPhone dashboard for [TeslaMate](https://docs.teslamate.org/). See battery level, range and charging status at a glance. Refreshing reads your server’s existing data. The app never wakes the car or sends vehicle commands.

Choose **Try demo** to explore the app with synthetic data.

<p>
  <img src="Screenshots/Connect.png" width="30%" alt="Server setup with Standard selected" />
  <img src="Screenshots/Trips.png" width="30%" alt="Synthetic battery, range, seven-day distance and recent trips in light mode" />
  <img src="Screenshots/Charges.png" width="30%" alt="Synthetic energy trend and charging sessions in dark mode" />
</p>

## Choose a data source

| Source | What you see | Request on refresh |
| --- | --- | --- |
| **Standard** | Battery, available range, vehicle state, charging details and when the app last checked | `GET /?locale=en` |
| **History add-on** | The dashboard plus the battery sample time, seven days of distance and energy added, and up to 12 recent trips and 12 charges | `GET /mobile/v1/snapshot` |

Each refresh uses only the selected source. **Standard** reads the English dashboard markup from TeslaMate 4.5 for one car. A change to that markup may require an app update. **Checked** tells you when the request succeeded. Only the add-on provides **Recorded**, the time TeslaMate sampled the battery. If cold weather reduces usable capacity, Standard shows the dashboard’s usable percentage and the add-on shows total charge. The add-on uses rated range and groups completed sessions by their end date in the server’s configured time zone.

The app works without installing anything alongside TeslaMate. For history, follow the [optional server setup](Server/README.md). You can also use that endpoint independently of the app.

## Run on iPhone or in Simulator

1. Open `Drive.xcodeproj` in Xcode with Swift 6 support. The app targets iOS 17 or later and has no external Swift packages.
2. Select the **Drive** scheme and an iPhone simulator. For a physical iPhone, select your development team and a unique bundle identifier under **Signing & Capabilities** on the app target.
3. Press **⌘R** to build and run. Use **⌘U** on a simulator to run the tests with synthetic data.

## Connect

1. Keep TeslaMate behind access controls. Never expose an unprotected dashboard to the public internet.
2. Enter the server hostname, such as `cars.example.com`, and choose your source. The app uses HTTPS on port 443. HTTP, IP addresses, custom ports and subpaths are unsupported.
3. For Cloudflare Access, sign in with the one-time PIN sent to your email. Standard mode also works over a private connection such as a VPN if the HTTPS dashboard opens without a login prompt. HTTP Basic authentication and third-party sign-in redirects are unsupported.

You can switch sources in **Connection**. The new source takes effect only after it returns a valid reading.

## Privacy

The sign-in window uses a temporary browser session. The app keeps the connection settings, expiring Access session and last successful summary in the device-only Keychain. Trip and charging history stay in memory. **Disconnect** clears the saved connection and summary.

Standard dashboard HTML can contain a VIN or precise location. The app processes it in memory and never displays or saves those fields. The add-on excludes them at the server. Neither mode requires Tesla credentials, database passwords or service tokens on the phone.

Use Demo for screenshots and bug reports. Keep server addresses, authentication details, raw responses and real travel history private.

## License

[MIT](LICENSE)
