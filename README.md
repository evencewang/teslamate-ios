# Atrium Drive

An iPhone dashboard for [TeslaMate](https://docs.teslamate.org/). See battery level, range and charging status at a glance. The app never wakes the car or sends vehicle commands. It’s read-only by default. An optional cost editor can save a completed charge’s price to TeslaMate.

Choose **Try demo** to explore all four tabs with synthetic data.

<p>
  <img src="Screenshots/Overview.png" width="23%" alt="Overview with demo battery, range and vehicle readings" />
  <img src="Screenshots/Trips.png" width="23%" alt="Demo trip distances and recent drives" />
  <img src="Screenshots/Charges.png" width="23%" alt="Demo charging sessions and energy added" />
  <img src="Screenshots/Trends.png" width="23%" alt="Monthly trends from synthetic data" />
</p>

## Choose a data source

| Source | What you see | Request on refresh |
| --- | --- | --- |
| **Standard** | Overview from TeslaMate’s dashboard, including lock status, cable connection, charge limit, expected finish and software version when available | `GET /?locale=en` |
| **History add-on** | Overview from saved readings, including sample times and tire pressures, plus Trips, Charges and Trends | `GET /mobile/v1/snapshot` |

Both sources support one enabled car. Each refresh reads only the selected source. Standard works with TeslaMate 4.5’s English dashboard. A change to the page markup may require an app update.

Standard needs no extra server software. For history, follow the [add-on setup or upgrade guide](Server/README.md). Other clients can use the same endpoint independently of the app.

## Explore the readings

- **Overview** shows battery, range, charging power and vehicle details such as mileage, temperatures and speed when available. **Checked** is the last successful refresh. **Recorded** is the battery sample time. The add-on flags samples older than 30 minutes. Tire pressures come from the last full vehicle sample, which can be older still. Check the timestamp above the vehicle details.
- **Trips** shows distance by day and up to 40 completed drives. Tap a drive for speed, elevation change, estimated energy use and a route map.
- **Charges** shows energy added by day and up to 40 completed sessions. Tap a session for battery levels, estimated grid energy, efficiency and recorded cost.
- **Trends** compares 12 calendar months and shows all-time totals. Switch distance or energy added to seven days, then tap a bar or choose a date to see its value. The add-on groups completed sessions by end date in the server’s time zone.

Standard shows usable charge when TeslaMate reports a cold-weather reduction. The add-on shows total charge and rated range.

In **Settings → Display units**, choose km or mi, °C or °F, and bar or psi independently. Each setting defaults to TeslaMate’s preference. These choices affect only this device.

### Odometer

Compare the first and latest recorded readings in **Overview**. **Gap** is the odometer increase minus the measured distance of completed trips within that span. It can include driving while logging was unavailable or a trip still in progress.

For a missing trip distance the add-on estimates the odometer at each endpoint by interpolating between known readings. It skips unbounded intervals, resets and conflicting samples. Estimates appear separately and never replace a recorded distance or change the database.

### Energy and cost

Trip energy is estimated from the drop in TeslaMate’s preferred range and the car’s efficiency factor. **Est. full range** uses sessions that ended with at least 50% battery to estimate range at 100%. It cannot diagnose battery health.

**Known cost** sums only priced sessions. Check **Priced charges** for coverage. TeslaMate stores numbers without a currency code. The app does no currency conversion.

If your prices are in Canadian dollars, an administrator can [enable CAD cost editing for one account](Server/README.md#optional-cad-cost-editing). In **Charges**, open a completed session and choose **Add cost** or **Edit cost**. Enter the total in CAD. The app shows CAD/kWh using positive grid energy, falling back to battery energy when needed. With no usable energy reading, only the total is shown.

**Save** updates only that charge’s total in TeslaMate. Grafana reads the same price on refresh. Its Charges dashboard uses the larger energy figure if a session reports less grid energy than battery energy, so the two rates may differ in that case. A changed price requires a refresh before another edit. Demo edits stay in memory until you leave the demo. [See an example charge](Screenshots/Cost.png).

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

## Maps

Maps of your car require a valid Cloudflare Access session, including on private networks. Tap **Vehicle location** in Overview to see the last recorded position. The car may have moved since that reading. Opening a drive loads the route inline. Tap the map to expand it. [See a demo route](Screenshots/Route.png).

Opening a map makes a separate request to TeslaMate on the same protected host. The position comes from `GET /?locale=en` and routes use `GET /drive/<id>/gpx`. The history snapshot contains no GPS coordinates. The app keeps map points in memory only while the map is open.

MapLibre Native displays vector tiles from [OpenFreeMap](https://openfreemap.org/quick_start/) with data from [© OpenStreetMap contributors](https://www.openstreetmap.org/copyright) and [OpenMapTiles](https://openmaptiles.org/). No Google API key or billing account is required.

When you open a drive or the vehicle location map, OpenFreeMap receives tile requests for the area in view, including your IP address. The app draws the route locally and never sends GPX records or Access credentials to the tile service. Map tiles may be cached. See [OpenFreeMap’s privacy policy](https://openfreemap.org/privacy/).

## Privacy

The sign-in window uses a temporary browser session. The device-only Keychain holds the connection settings, expiring Access session and a small summary for offline use. Trip and charging history, trends and detailed vehicle readings stay in memory. **Disconnect** clears the saved connection, session and summary.

TeslaMate’s dashboard HTML can include a VIN and precise location. The app ignores the VIN and reads the location only when you open the map. The add-on excludes both fields at the server. Neither mode requires Tesla credentials, database passwords or service tokens on the phone.

Use Demo for screenshots and bug reports. Keep server addresses, authentication details, raw responses and real travel history private.

## License

[Atrium Drive uses the MIT license](LICENSE). [MapLibre Native uses the BSD 2-Clause license](Drive/MapLibre-LICENSE.txt).
