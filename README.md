# Atrium Drive

An iPhone dashboard for [TeslaMate](https://docs.teslamate.org/). See battery level, range and charging status at a glance. Standard mode and the history add-on are read-only by default. All vehicle readings come from TeslaMate.

Choose **Try demo** to explore all four tabs with synthetic data. Demo controls simulate actions locally. The car and cabin illustrations are fixed artwork. Use the status labels for the last reported readings. The demo title and red Performance trim are illustrative.

<p>
  <img src="Screenshots/Overview.png" width="23%" alt="Overview with demo battery, range and last-known lock and window readings" />
  <img src="Screenshots/Controls.png" width="23%" alt="Last-known sleep, lock and window status above simulated controls" />
  <img src="Screenshots/Climate.png" width="23%" alt="Cabin and outside temperatures with a proposed climate target" />
  <img src="Screenshots/Cost.png" width="23%" alt="A sample charging session with a CAD price" />
</p>

## Choose a data source

| Source | What you see | Request on refresh |
| --- | --- | --- |
| **Standard** | Overview from TeslaMate’s dashboard, including lock status, cable connection, charge limit, expected finish and software version when available | `GET /?locale=en` |
| **History add-on** | Overview from saved readings, including sample times and tire pressures, plus Trips, Charges and Trends | `GET /mobile/v1/snapshot` |

Both sources support one enabled car. Each refresh reads only the selected source. Standard works with TeslaMate 4.5’s English dashboard. A change to the page markup may require an app update.

Standard needs no extra server software. For history, follow the [add-on setup or upgrade guide](Server/README.md). Other clients can use the same endpoint independently of the app. With history installed, you can enable [CAD cost editing](Server/README.md#optional-cad-cost-editing) and [vehicle controls](Commands/README.md) independently.

## Explore the readings

- **Overview** shows battery, range and charging power. Tap the clock for the exact sample time (**Recorded**) and last successful refresh (**Checked**). The add-on flags readings older than 30 minutes. The [tire diagram](Screenshots/Tires.png) uses the last full vehicle sample, which can be older. Expand **Vehicle details** for more readings. Tap **Driven** or **Energy added** to open the last seven days. The optional lifetime reader links the odometer gap to trips without a measured distance.
- **[Trips](Screenshots/Trips.png)** shows drives completed in the chosen period. Each clock marks a completion time. Tap a drive for speed, elevation change, estimated energy use and a route map.
- **[Charges](Screenshots/Charges.png)** shows energy added, known cost and matching sessions. Each ring shows the battery level before and after charging. Tap a session for estimated grid energy, efficiency and recorded cost.
- **[Trends](Screenshots/Trends.png)** shows seven days or twelve months at a time. With lifetime access, use the arrows to page back, open the trips and charges behind each metric, compare dates, review personal records and see consumption by outside temperature or trip length. Those patterns describe recorded drives and cannot establish why consumption changed.

Standard shows usable charge when TeslaMate reports a cold-weather reduction. The add-on shows total charge and rated range.

In **Settings → Display units**, choose km or mi, °C or °F, and bar or psi independently. Each setting defaults to TeslaMate’s preference. These choices affect only this device.

### Drive in progress

With [owner-only drive progress](Server/README.md#optional-drive-in-progress), **Overview** and unfiltered **Trips** for a period including today show the current drive. Distance, elapsed time and speed reflect the last matching TeslaMate reading. Battery change, estimated net energy and consumption appear as measurements become available. Tap the recovery or acceleration row for motion details. A measured zero is shown only when the readings support it.

The foreground app checks the protected reader about every 12 seconds during an active trip and every 45 seconds otherwise while these screens are visible. After 60 seconds without a fresh observation, the card hides measurements and shows the age. Stopping at a light can still give a fresh zero speed. No command, wake-up or Fleet API request is involved.

The card stays out of completed totals, reports, AI requests and offline storage. When TeslaMate closes a drive, the app refreshes the completed list. A very short drive can be discarded and final totals may differ.

### Lifetime history

Enable [owner-only lifetime access](Server/README.md#lifetime-history) for the full set of recorded sessions. **Trips** and **Charges** start at the last seven days. Tap the calendar for Today, Yesterday, This month, Lifetime, one day or an inclusive From/Through range. No calendar events are accessed. Sessions count once, on the day they **end** in TeslaMate’s reporting time zone. Tap a bar to narrow the list and use the back link to restore the previous range.

Sort by date, duration, distance, energy, consumption, speed, elevation or temperature as applicable. Charges include battery percentages, grid energy, pricing and efficiency. Choose a minimum, maximum or quick filter separately. Missing values sort last. Change the sort without losing the filter. Charts and totals use the same matches as the list. A recent-only server shows a limited list and cannot provide lifetime filters.

**Offline access** is optional. After loading Trips, Charges or Trends, open Settings and enable **Keep history on this iPhone**. This requires a saved sign-in with an expiry date. The app shows when the last complete copy was checked. Switching sources, disconnecting or losing authorization clears the copy. The app checks for changes during refresh and discards unfinished downloads. No route is saved with the archive.

### Reports

Open **Trends → Consumption reports** for the last completed week (Monday through Sunday), month or year. Use the arrows to browse earlier periods. Driving energy and consumption use the same drives with both measurements. For complete periods, the energy change is split into the effect of distance at the previous rate and the effect of consumption at the new distance. The report marks partial periods and shows sample counts. Zero-cost charges count as priced. Weighted grid prices and charging efficiency use separate matched samples.

With the [optional TeslaMate MCP reporting engine](Server/README.md#optional-shared-reporting-engine), the owner sees the same **Driving**, **Comparison** and **Charging** sections each time. The last section depends on the period.

| Report | Activity chart | Additional evidence |
| --- | --- | --- |
| Weekly | Distance by day | Hard acceleration and braking rates, energy recovered, motion and power coverage |
| Monthly | Distance by week | Fast and other charging sessions, unknown types and evidence of battery heating |
| Annual | Distance by month | Estimated usable capacity and, when supported, the difference from the observed peak |

Tap a chart interval to see its sessions. When there is no measured trip distance, the chart uses charging energy if available. Charts use the phone’s matching history. **TeslaMate MCP**, **Local history** and **Demo data** identify the source of the figures. A connection problem leaves local totals and links available. A missing reading stays unavailable. The weekly and monthly extra sections count sessions by start time. Heating alone cannot establish intent to precondition. Capacity estimates are sensitive to the set of charges recorded.

Enable report notifications individually in Settings. These are scheduled iPhone reminders. Tapping one opens its report without putting readings on the lock screen. The phone must have notification permission and the app must still be provisioned. Generic reminders continue during sign-in expiry. A tapped report waits for matching history after sign-in. A device-only Keychain marker associates reminders with the active vehicle without granting access. Disconnecting, switching sources or a confirmed loss of archive access clears the schedule. If the reporting zone changes, enable the reminders again.

Suggested checks link to filtered readings. With [optional Bedrock support](Server/README.md#optional-report-prioritization), tap **Analyze with Bedrock** near the top of a completed report. The takeaway and driving comparison appear alongside the figures. MCP adds a charging note and a period-specific interpretation. **View analysis** reopens the current answer. A price edit refreshes the totals and clears the current answer. The app never requests a new analysis on save.

**Trends → Saved reports** lists each [saved version](Server/README.md#saved-reports) newest first, with the period, a preview and the time it was generated. Open a version to read its original text, figures and checks, even after correcting a price. Viewing the library requires an owner connection and makes no AI request. Versions stay on the reader through app and reader updates. They are separate from optional offline history. Demo previews last only for the demo session.

To use updated figures, open a saved report, tap **Regenerate** and confirm. A successful run saves a separate version. Use the arrows in **Consumption reports** to analyze an earlier completed week, month or year with recorded activity. Reports generated before the library was enabled have no saved text. On readers without the library, analysis remains limited to the most recent completed period and only the current session holds the result.

Analyzing or regenerating can send totals for two periods, including distance, energy, charging, cost and coverage, to Bedrock Global. With the shared engine it also sends the report frequency and available aggregate driving, charging or capacity evidence. Opening a report makes no AI request. Processing may occur worldwide. The server omits dates, routes, vehicle identifiers and metrics based on a single reading. While any charges in a period are unpriced, only the price coverage counts go to the model for that period’s cost analysis. The phone still displays known costs. **Prioritize checks** is the older counts-only option. It ranks links and offers local explanations. Both require an explicit tap and may incur inference charges. The original report and checks work locally, including when AI is unavailable. Neither option runs vehicle actions.

### Odometer

Compare the first and latest recorded readings in **Overview**. **Gap** is the odometer increase minus the measured distance of completed trips within that span. It can include driving while logging was unavailable or a trip still in progress.

For a missing trip distance the add-on estimates the odometer at each endpoint by interpolating between known readings. It skips unbounded intervals, resets and conflicting samples. Estimates appear separately and never replace a recorded distance or change the database.

### Energy and cost

Trip energy is estimated from the drop in TeslaMate’s preferred range and the car’s efficiency factor. **Est. full range** uses sessions that ended with at least 50% battery to estimate range at 100%. It cannot diagnose battery health.

**Known cost** sums only priced sessions. Check **Priced charges** for coverage. TeslaMate stores numbers without a currency code. The app does no currency conversion. Older charges outside the recent dashboard set are view-only. A total with fractions of a cent also stays view-only so an edit cannot overwrite a more precise price.

If your prices are in Canadian dollars, an administrator can [enable CAD cost editing for one account](Server/README.md#optional-cad-cost-editing). In **Charges**, open a completed session and choose **Add cost** or **Edit cost**. Enter the total in CAD. The app shows CAD/kWh using positive grid energy, falling back to battery energy when needed. With no usable energy reading, only the total is shown.

**Save** updates only that charge’s total in TeslaMate. Grafana reads the same price on refresh. Its Charges dashboard uses the larger energy figure if a session reports less grid energy than battery energy, so the two rates may differ in that case. A changed price requires a refresh before another edit. Demo edits stay in memory until you leave the demo. [See an example charge](Screenshots/Cost.png).

## Last known vehicle status

With [the optional TeslaMate status feed](Server/README.md#optional-vehicle-status), **Overview** shows locks and windows. **Controls** shows whether the car was awake, asleep, falling asleep, updating or offline. Open doors and trunks are flagged separately. Standard mode uses the dashboard’s explicit lock and open-window icons. A missing window icon leaves the reading unknown.

**Open** includes vented windows. TeslaMate can identify the affected windows but does not report the size of the opening. **Closed** requires the combined reading and all four individual readings to agree. An unknown value never means closed or locked.

**Checked** is the last successful refresh. TeslaMate retains individual readings and the car may have changed since then. **No recent signal** means the app has no recent logger heartbeat. Refreshing checks only TeslaMate, even if the car is asleep. While Controls is open, the app checks about once a minute and briefly after a command. Command acceptance alone never changes the displayed readings.

## Optional vehicle controls

The [separate command service](Commands/README.md) supports one owner and one car in Tesla’s North American Fleet API region. Before connecting Tesla, open **Overview → Controls → Set up this iPhone**. Approve the local key, then use the [trusted Mac enrollment steps](Commands/README.md#5-enroll-the-iphone). Tap **Check approval** after setup. Choose **Connect Tesla** and authorize the app. If the car already has the virtual key, tap **Done**. Otherwise, choose **Open Tesla app** and verify the car and domain before accepting.

**Controls → ••• → Virtual key** opens the same instructions later. The app offers help after a new connection or a key rejection. Opening Controls never sends a test command or checks pairing through Tesla.

With controls enabled, the five shortcuts below the car open **Trunks**, **[Climate](Screenshots/Climate.png)**, **Locks**, **Windows** and **Charging**. Opening a panel sends no command. **Controls** shows all actions together, including the windows, lights and horn. You can still reach **[Last trip](Screenshots/Trip.png)**, **Last charge** and **Location** from Overview.

The sliders propose a cabin temperature or charge limit. Tap **Set** to review the exact value. Every live action requires confirmation and fresh Face ID, Touch ID or passcode approval. The server checks your iPhone’s signature for that action. Linking and disconnecting also require approval.

Closing a panel after sending a command leaves a short series of TeslaMate refreshes running while the app is in the foreground. These refreshes never contact Fleet or repeat a command. If no matching reading arrives, check the car before repeating the action. An uncertain delivery still requires acknowledgement after signing back in on the same phone during that app session. If linking or disconnecting was interrupted, **Check connection** reads the server’s local status.

If the car is asleep, tap **Wake vehicle**, confirm **Wake** and authenticate. The button also appears after a command reports the car is asleep or unreachable. When the last reading says awake, look in **Controls → •••**. Allow [up to a minute to reconnect](https://developer.tesla.com/docs/fleet-api/getting-started/best-practices). Wait for a fresh TeslaMate reading, then start climate or repeat the intended action yourself.

[Tesla bills wakes separately](https://developer.tesla.com/docs/fleet-api/billing-and-limits). Opening or refreshing the app never wakes the car. Atrium Drive collects no background Fleet data and never retries a command automatically. If confirmation times out, check the vehicle before trying again.

## Run on iPhone or in Simulator

1. Open `Drive.xcodeproj` in Xcode with Swift 6 support. The app targets iOS 17 or later. Let Swift Package Manager resolve MapLibre Native for iOS.
2. Select the **Drive** scheme and an iPhone simulator. For a physical iPhone, select your development team and a unique bundle identifier under **Signing & Capabilities** on the app target.
3. Press **⌘R** to build and run. Use **⌘U** on a simulator to run the tests with synthetic data.

## Connect

[See the connection screen](Screenshots/Connect.png)

1. Keep TeslaMate behind access controls. Never expose an unprotected dashboard to the public internet.
2. Enter the server hostname, such as `cars.example.com`, and choose your source. The app uses HTTPS on port 443. HTTP, IP addresses, custom ports and subpaths are unsupported.
3. For Cloudflare Access, sign in with the one-time PIN sent to your email. Standard mode also works over a private connection such as a VPN if the HTTPS dashboard opens without a login prompt. HTTP Basic authentication and third-party sign-in redirects are unsupported.

You can switch sources in **Settings → Connection**. The new source takes effect only after it returns a valid reading. If the add-on lacks the odometer comparison or monthly activity, [upgrade the existing view](Server/README.md#upgrade-an-existing-installation).

### Sign in with Atrium

On a configured iPhone, open **Settings → Sign in with Atrium**, enter your Atrium credentials and approve the enrolled phone once. Drive renews access during normal use. The issuer can require a fresh login after 180 days of inactivity or when account access changes. Vehicle actions still need separate approval. **Settings → Disconnect TeslaMate** signs out locally. See [mobile access](Mobile/README.md) for setup and recovery.

## Maps

Maps of your car require a valid Cloudflare Access or configured Atrium session, including on private networks. Tap **Vehicle location** in Overview to see the last recorded position. The car may have moved since that reading. Opening a drive loads the route inline. Tap the map to expand it. [See a demo route](Screenshots/Route.png).

Opening a map makes a separate request to TeslaMate on the same protected host. The position comes from `GET /?locale=en` and routes use `GET /drive/<id>/gpx`. The history snapshot contains no GPS coordinates. The app keeps map points in memory only while the map is open.

MapLibre Native displays vector tiles from [OpenFreeMap](https://openfreemap.org/quick_start/) with data from [© OpenStreetMap contributors](https://www.openstreetmap.org/copyright) and [OpenMapTiles](https://openmaptiles.org/). No Google API key or billing account is required.

When you open a drive or the vehicle location map, OpenFreeMap receives tile requests for the area in view, including your IP address. The app draws the route locally and never sends GPX records or Access credentials to the tile service. Map tiles may be cached. See [OpenFreeMap’s privacy policy](https://openfreemap.org/privacy/).

## Privacy

Cloudflare sign-in uses a temporary browser session. The device-only Keychain holds the connection settings, expiring Access session and a small summary for offline use. History stays in memory by default. The optional offline copy contains times and session metrics. It is encrypted with a device-only Keychain key, protected while locked and excluded from device backups. Detailed vehicle status and maps stay out of the file. **Settings → Disconnect TeslaMate** clears the saved connection, session, summary, offline history and report notifications.

TeslaMate’s dashboard HTML can include a VIN and precise location. The app ignores the VIN and reads the location only when you open the map. The history snapshot excludes both fields. Neither data source needs Tesla credentials, database passwords or service tokens on the phone.

For controls, the optional command server keeps the configured VIN, Tesla tokens and vehicle signing key. The iPhone keeps a separate device-bound approval key. Only its public key is exported to your trusted Mac. A dashboard session alone cannot authorize controls. Before changing cars, use **Controls → ••• → Disconnect Tesla** and follow the [server instructions](Commands/README.md#disconnect-or-change-cars). Disconnecting the dashboard alone leaves the server authorization in place.

Use Demo for screenshots and bug reports. Keep server addresses, authentication details, raw responses and real travel history private.

## License

[Atrium Drive uses the MIT license](LICENSE). [MapLibre Native uses the BSD 2-Clause license](Drive/MapLibre-LICENSE.txt).
