-- The vehicle and odometer helpers are private to the view owner.
CREATE OR REPLACE VIEW atrium_mobile.vehicle WITH (security_barrier = true) AS
WITH vehicle AS (
    -- Refuse to combine readings of different enabled cars.
    SELECT min(c.id) AS id, min(c.efficiency) AS efficiency
    FROM public.cars c JOIN public.car_settings cs ON cs.id = c.settings_id
    WHERE cs.enabled HAVING count(*) = 1
)
SELECT v.*, s.unit_of_length, s.unit_of_temperature, s.unit_of_pressure, s.preferred_range
FROM vehicle v LEFT JOIN (SELECT unit_of_length, unit_of_temperature, unit_of_pressure, preferred_range
                          FROM public.settings LIMIT 1) s ON true;

CREATE OR REPLACE VIEW atrium_mobile.archive_scope WITH (security_barrier = true) AS
SELECT encode(sha256(int8send(id::bigint)), 'hex') AS scope FROM atrium_mobile.vehicle WHERE id > 0;

-- This private helper must inline for timestamp index seeks at missing trip endpoints.
CREATE OR REPLACE VIEW atrium_mobile.odometer_readings AS
SELECT date, odometer FROM public.positions
WHERE car_id = (SELECT id FROM atrium_mobile.vehicle) AND odometer BETWEEN 0 AND 100000000
  AND date > timestamp '1970-01-01' AND date <= (now() AT TIME ZONE 'UTC');

CREATE OR REPLACE VIEW atrium_mobile.odometer_bounds WITH (security_barrier = true) AS
WITH readings AS NOT MATERIALIZED (SELECT * FROM atrium_mobile.odometer_readings)
SELECT a.date AS first_at, a.odometer AS first_km, b.date AS latest_at, b.odometer AS latest_km
FROM (SELECT * FROM readings ORDER BY date LIMIT 1) a
CROSS JOIN (SELECT * FROM readings ORDER BY date DESC LIMIT 1) b
WHERE b.odometer >= a.odometer
  AND NOT EXISTS (SELECT FROM readings WHERE date = a.date AND odometer <> a.odometer)
  AND NOT EXISTS (SELECT FROM readings WHERE date = b.date AND odometer <> b.odometer);

-- Typed, location-free input for activity pages, reports and the original snapshot.
CREATE OR REPLACE VIEW atrium_mobile.archive WITH (security_barrier = true) AS
WITH readings AS NOT MATERIALIZED (SELECT * FROM atrium_mobile.odometer_readings), trips AS (
    SELECT d.id, d.start_date, d.end_date, d.distance, d.speed_max, d.ascent, d.descent, d.outside_temp_avg,
           CASE WHEN v.efficiency > 0 AND d.distance > 0 AND r.finish >= 0 AND r.initial - r.finish >= 0.1
                THEN (r.initial - r.finish) * v.efficiency END AS energy
    FROM public.drives d JOIN atrium_mobile.vehicle v ON d.car_id = v.id
    CROSS JOIN LATERAL (
        SELECT CASE v.preferred_range WHEN 'ideal' THEN d.start_ideal_range_km WHEN 'rated' THEN d.start_rated_range_km END AS initial,
               CASE v.preferred_range WHEN 'ideal' THEN d.end_ideal_range_km WHEN 'rated' THEN d.end_rated_range_km END AS finish
    ) r
    WHERE d.end_date >= d.start_date AND d.end_date <= now() AT TIME ZONE 'UTC'
), bounded_trips AS (
    SELECT t.id, t.start_date, t.end_date, t.distance FROM trips t
    JOIN atrium_mobile.odometer_bounds b ON t.start_date >= b.first_at AND t.end_date <= b.latest_at
), endpoints AS (
    -- Interpolate each endpoint independently, only for trips without a measured distance.
    SELECT t.id, e.finish, a.date AS earlier, b.date AS later,
           CASE WHEN a.date = b.date THEN a.odometer
                ELSE a.odometer + (b.odometer - a.odometer) *
                    (extract(epoch FROM e.at_time - a.date) / extract(epoch FROM b.date - a.date)) END AS km
    FROM bounded_trips t
    CROSS JOIN LATERAL (VALUES (false, t.start_date), (true, t.end_date)) e(finish, at_time)
    CROSS JOIN LATERAL (SELECT * FROM readings WHERE date <= e.at_time ORDER BY date DESC LIMIT 1) a
    CROSS JOIN LATERAL (SELECT * FROM readings WHERE date >= e.at_time ORDER BY date LIMIT 1) b
    WHERE t.distance IS NULL AND t.end_date > t.start_date AND b.odometer >= a.odometer
), estimates AS MATERIALIZED (
    SELECT a.id, b.km - a.km AS estimated_km
    FROM endpoints a JOIN endpoints b ON a.id = b.id AND NOT a.finish AND b.finish
    WHERE b.km >= a.km AND NOT EXISTS (
        -- Don't bridge an odometer reset or contradictory readings at the same instant.
        SELECT FROM (
            SELECT date, odometer, lag(date) OVER w AS previous_at, lag(odometer) OVER w AS previous
            FROM readings WHERE date BETWEEN a.earlier AND b.later
            WINDOW w AS (ORDER BY date)
        ) r WHERE odometer < previous OR (date = previous_at AND odometer <> previous)
    )
)
SELECT 'trip'::text AS kind, t.id, t.start_date, t.end_date, t.distance, e.estimated_km, t.energy,
       t.speed_max, t.ascent, t.descent, t.outside_temp_avg,
       NULL AS charge_energy_added, NULL AS charge_energy_used, NULL AS cost,
       NULL AS start_battery_level, NULL AS end_battery_level, NULL AS finish
FROM trips t LEFT JOIN estimates e USING (id)
UNION ALL
SELECT 'charge', p.id, p.start_date, p.end_date, NULL, NULL, NULL,
       NULL, NULL, NULL, p.outside_temp_avg,
       p.charge_energy_added, p.charge_energy_used, p.cost, p.start_battery_level, p.end_battery_level,
       CASE v.preferred_range WHEN 'ideal' THEN p.end_ideal_range_km WHEN 'rated' THEN p.end_rated_range_km END
FROM public.charging_processes p JOIN atrium_mobile.vehicle v ON p.car_id = v.id
WHERE p.end_date >= p.start_date AND p.end_date <= now() AT TIME ZONE 'UTC';

CREATE OR REPLACE VIEW atrium_mobile.archive_pages WITH (security_barrier = true) AS
WITH ranked AS MATERIALIZED (
    SELECT a.*, row_number() OVER (ORDER BY start_date DESC, kind COLLATE "C", id DESC) AS n
    FROM atrium_mobile.archive a
), stamp AS (
    -- Hash every projected row in the same database snapshot as the requested page.
    SELECT count(*) AS total,
           sha256(coalesce(string_agg(sha256(record_send(r)), ''::bytea ORDER BY n), ''::bytea)) AS digest
    FROM ranked r
)
SELECT page_offset, json_build_object(
    'zone', current_setting('TimeZone'), 'scope', scope,
    'version', encode(sha256(decode(scope, 'hex') || convert_to(current_setting('TimeZone'), 'UTF8') || digest), 'hex'),
    'offset', page_offset, 'total', total, 'next', CASE WHEN page_offset + 256 < total THEN page_offset + 256 END,
    'trips', coalesce(p.trips, '[]'::json), 'charges', coalesce(p.charges, '[]'::json)
) AS payload
FROM stamp CROSS JOIN atrium_mobile.archive_scope
CROSS JOIN LATERAL generate_series(0, greatest(0, total - 1), 256) page_offset
CROSS JOIN LATERAL (
    SELECT json_agg(json_build_object(
               'id', id, 'start', extract(epoch FROM start_date),
               'seconds', extract(epoch FROM end_date - start_date),
               'minutes', round(extract(epoch FROM end_date - start_date) / 60),
               'km', distance, 'estimatedKm', estimated_km, 'energyKWh', energy,
               'maxSpeedKmH', speed_max, 'ascentM', ascent, 'descentM', abs(descent),
               'outsideC', outside_temp_avg) ORDER BY n) FILTER (WHERE kind = 'trip') AS trips,
           json_agg(json_build_object(
               'id', id, 'start', extract(epoch FROM start_date),
               'seconds', extract(epoch FROM end_date - start_date),
               'minutes', round(extract(epoch FROM end_date - start_date) / 60),
               'kWh', charge_energy_added, 'usedKWh', charge_energy_used, 'cost', cost,
               'from', start_battery_level, 'to', end_battery_level, 'endRangeKm', finish,
               'outsideC', outside_temp_avg) ORDER BY n) FILTER (WHERE kind = 'charge') AS charges
    FROM ranked WHERE n > page_offset AND n <= page_offset + 256
) p;

\ir current-drive.sql

CREATE OR REPLACE VIEW atrium_mobile.snapshot WITH (security_barrier = true) AS
WITH vehicle AS (SELECT * FROM atrium_mobile.vehicle), last_reading AS (
    (SELECT date, battery_level, rated_battery_range_km FROM public.positions
     WHERE car_id = (SELECT id FROM vehicle) AND date IS NOT NULL AND battery_level BETWEEN 0 AND 100
     ORDER BY date DESC LIMIT 1)
    UNION ALL
    (SELECT c.date, c.battery_level, c.rated_battery_range_km FROM public.charges c
     JOIN public.charging_processes p ON p.id = c.charging_process_id
     WHERE p.car_id = (SELECT id FROM vehicle) AND c.date IS NOT NULL AND c.battery_level BETWEEN 0 AND 100
     ORDER BY c.date DESC LIMIT 1)
    ORDER BY date DESC LIMIT 1
), last_sample AS (
    -- TeslaMate's streaming rows omit the full vehicle measurements.
    SELECT date, CASE WHEN odometer BETWEEN 0 AND 100000000 THEN odometer END AS odometer,
           est_battery_range_km, inside_temp, outside_temp, speed,
           tpms_pressure_fl, tpms_pressure_fr, tpms_pressure_rl, tpms_pressure_rr
    FROM public.positions
    WHERE car_id = (SELECT id FROM vehicle) AND date IS NOT NULL AND ideal_battery_range_km IS NOT NULL
    ORDER BY date DESC LIMIT 1
), active_charge AS (
    SELECT p.start_date, c.charger_power, c.charge_energy_added FROM public.charging_processes p
    LEFT JOIN LATERAL (
        SELECT charger_power, charge_energy_added FROM public.charges
        WHERE charging_process_id = p.id ORDER BY date DESC LIMIT 1
    ) c ON true
    WHERE p.car_id = (SELECT id FROM vehicle) AND p.end_date IS NULL
    ORDER BY p.start_date DESC LIMIT 1
), current_car AS (
    SELECT v.id, ac.charger_power, ac.charge_energy_added, ad.start_date AS driving_since,
           v.unit_of_length, v.unit_of_temperature, v.unit_of_pressure,
           CASE WHEN ac.start_date IS NOT NULL THEN 'charging'
                WHEN ad.start_date IS NOT NULL THEN 'driving'
                ELSE coalesce((SELECT state::text FROM public.states WHERE car_id = v.id AND end_date IS NULL
                               ORDER BY start_date DESC LIMIT 1), 'unknown') END AS state
    FROM vehicle v LEFT JOIN active_charge ac ON true
    LEFT JOIN LATERAL (
        SELECT start_date FROM public.drives WHERE car_id = v.id AND end_date IS NULL
        ORDER BY start_date DESC LIMIT 1
    ) ad ON true
), history AS (
    -- TeslaMate stores timestamps as UTC without time zone. Bucket by local completion.
    SELECT a.*, (end_date AT TIME ZONE 'UTC')::date AS day,
           date_trunc('month', end_date AT TIME ZONE 'UTC')::date AS month
    FROM atrium_mobile.archive a
), trips AS (
    SELECT * FROM history WHERE kind = 'trip'
), sessions AS (
    SELECT * FROM history WHERE kind = 'charge'
), mileage AS (
    SELECT json_build_object('firstAt', extract(epoch FROM first_at), 'firstKm', round(first_km::numeric, 2),
               'latestAt', extract(epoch FROM latest_at), 'latestKm', round(latest_km::numeric, 2),
               'loggedKm', round(coalesce(sum(distance), 0)::numeric, 2),
               'missingTrips', count(t.id) - count(distance), 'estimatedTrips', count(estimated_km),
               'estimatedKm', round(coalesce(sum(estimated_km), 0)::numeric, 2)) AS item
    FROM atrium_mobile.odometer_bounds b LEFT JOIN trips t ON t.start_date >= b.first_at AND t.end_date <= b.latest_at
    GROUP BY first_at, first_km, latest_at, latest_km
), trip_stats AS (
    SELECT day, month, min(start_date) AS since, count(*) AS trips,
           CASE WHEN count(*) = count(distance) THEN round(sum(distance)::numeric, 2) END AS km,
           round((1000 * sum(energy) / nullif(sum(distance) FILTER (WHERE energy IS NOT NULL), 0))::numeric, 2) AS consumption
    FROM trips GROUP BY GROUPING SETS ((day), (month), ())
), charge_stats AS (
    SELECT day, month, min(start_date) AS since, count(*) AS charges,
           CASE WHEN count(*) = count(charge_energy_added) THEN round(sum(charge_energy_added), 2) END AS added,
           CASE WHEN count(*) = count(charge_energy_used) THEN round(sum(charge_energy_used), 2) END AS used,
           round(sum(cost), 2) AS cost, count(cost) AS priced,
           round(100 * sum(finish) FILTER (WHERE end_battery_level BETWEEN 50 AND 100 AND finish > 0)
                 / nullif(sum(end_battery_level) FILTER (WHERE end_battery_level BETWEEN 50 AND 100 AND finish > 0), 0), 2) AS projected
    FROM sessions GROUP BY GROUPING SETS ((day), (month), ())
), periods AS (
    SELECT current_date - n AS day, NULL::date AS month FROM generate_series(0, 6) n
    UNION ALL
    SELECT NULL, (date_trunc('month', now()) - n * interval '1 month')::date FROM generate_series(0, 11) n
    UNION ALL
    SELECT NULL, NULL
), stats AS (
    SELECT p.day, p.month, least(t.since, c.since) AS since,
           coalesce(t.trips, 0) AS trips, coalesce(c.charges, 0) AS charges,
           CASE WHEN coalesce(t.trips, 0) = 0 THEN 0 ELSE t.km END AS km,
           CASE WHEN coalesce(c.charges, 0) = 0 THEN 0 ELSE c.added END AS added,
           CASE WHEN coalesce(c.charges, 0) = 0 THEN 0 ELSE c.used END AS used,
           c.cost, coalesce(c.priced, 0) AS priced, t.consumption, c.projected
    FROM periods p
    LEFT JOIN trip_stats t ON t.day IS NOT DISTINCT FROM p.day AND t.month IS NOT DISTINCT FROM p.month
    LEFT JOIN charge_stats c ON c.day IS NOT DISTINCT FROM p.day AND c.month IS NOT DISTINCT FROM p.month
), recent_trips AS (
    SELECT row_number() OVER (ORDER BY start_date DESC, id DESC) AS n,
           json_build_object('id', id, 'start', extract(epoch FROM start_date),
               'seconds', extract(epoch FROM end_date - start_date),
               'minutes', round(extract(epoch FROM end_date - start_date) / 60),
               'km', round(distance::numeric, 2), 'estimatedKm', round(estimated_km::numeric, 2),
               'energyKWh', round(energy::numeric, 2),
               'maxSpeedKmH', speed_max, 'ascentM', ascent, 'descentM', abs(descent),
               'outsideC', outside_temp_avg) AS item
    FROM trips ORDER BY start_date DESC, id DESC LIMIT 40
), recent_charges AS (
    SELECT row_number() OVER (ORDER BY start_date DESC, id DESC) AS n,
           json_build_object('id', id, 'start', extract(epoch FROM start_date),
               'seconds', extract(epoch FROM end_date - start_date),
               'minutes', round(extract(epoch FROM end_date - start_date) / 60),
               'kWh', charge_energy_added, 'usedKWh', charge_energy_used, 'cost', cost,
               'from', start_battery_level, 'to', end_battery_level, 'outsideC', outside_temp_avg) AS item
    FROM sessions ORDER BY start_date DESC, id DESC LIMIT 40
), response AS MATERIALIZED (
    SELECT json_build_object(
        'zone', current_setting('TimeZone'), 'unit', coalesce(v.unit_of_length::text, 'km'), 'state', v.state,
        'controlsCarID', CASE WHEN current_setting('atrium_mobile.controls_car_id', true) = v.id::text THEN v.id END,
        'recordedAt', extract(epoch FROM r.date), 'battery', r.battery_level,
        'rangeKm', r.rated_battery_range_km, 'powerKW', v.charger_power, 'addedKWh', v.charge_energy_added,
        'odometer', (SELECT item FROM mileage),
        'vehicle', CASE WHEN s.date IS NOT NULL THEN json_build_object(
            'sampledAt', extract(epoch FROM s.date), 'odometerKm', round(s.odometer::numeric, 2),
            'estimatedRangeKm', s.est_battery_range_km, 'insideC', s.inside_temp, 'outsideC', s.outside_temp,
            'temperatureUnit', v.unit_of_temperature, 'speedKmH',
                CASE WHEN v.state = 'driving' AND s.date >= v.driving_since THEN s.speed END,
            'pressureUnit', v.unit_of_pressure, 'frontLeftBar', s.tpms_pressure_fl, 'frontRightBar', s.tpms_pressure_fr,
            'rearLeftBar', s.tpms_pressure_rl, 'rearRightBar', s.tpms_pressure_rr) END,
        'week', (SELECT json_agg(json_build_object('day', extract(epoch FROM day::timestamptz),
            'km', km, 'kWh', added) ORDER BY day) FROM stats WHERE day IS NOT NULL),
        'months', (SELECT json_agg(json_build_object('month', extract(epoch FROM month::timestamptz),
            'trips', trips, 'charges', charges, 'km', km, 'addedKWh', added, 'usedKWh', used,
            'cost', cost, 'priced', priced, 'consumptionWhKm', consumption, 'projectedRangeKm', projected)
            ORDER BY month) FROM stats WHERE month IS NOT NULL),
        'totals', (SELECT json_build_object('since', extract(epoch FROM coalesce(since,
                (SELECT min(start_date) FROM public.states WHERE car_id = v.id))),
            'trips', trips, 'charges', charges, 'km', km, 'addedKWh', added, 'cost', cost, 'priced', priced)
            FROM stats WHERE day IS NULL AND month IS NULL),
        'trips', coalesce((SELECT json_agg(item ORDER BY n) FROM recent_trips WHERE n <= 12), '[]'::json),
        'charges', coalesce((SELECT json_agg(item ORDER BY n) FROM recent_charges WHERE n <= 12), '[]'::json),
        'earlierTrips', coalesce((SELECT json_agg(item ORDER BY n) FROM recent_trips WHERE n > 12), '[]'::json),
        'earlierCharges', coalesce((SELECT json_agg(item ORDER BY n) FROM recent_charges WHERE n > 12), '[]'::json)
    ) AS payload
    FROM current_car v LEFT JOIN last_reading r ON true LEFT JOIN last_sample s ON true
)
-- Selecting progress alone must skip completed-history aggregation. Keep the original payload independent.
SELECT (SELECT CASE WHEN octet_length(payload::text) > 32768
            THEN (payload::jsonb - 'earlierTrips' - 'earlierCharges')::json ELSE payload END
        FROM response) AS payload,
       (SELECT progress FROM atrium_mobile.drive_progress) AS current_drive
FROM vehicle;

-- Catch inherited and default grants on both fresh installs and upgrades.
DO $guard$
BEGIN
    IF has_schema_privilege('drive_reader', 'atrium_mobile', 'CREATE') OR EXISTS (
        SELECT FROM pg_class c
        WHERE c.relnamespace = 'atrium_mobile'::regnamespace AND c.relkind IN ('r', 'v', 'm', 'p', 'f')
          AND (has_any_column_privilege('drive_reader', c.oid, 'INSERT,UPDATE,REFERENCES,SELECT WITH GRANT OPTION')
               OR has_table_privilege('drive_reader', c.oid, 'DELETE,TRUNCATE,TRIGGER,MAINTAIN')
               OR (c.relname NOT IN ('snapshot', 'archive', 'archive_pages', 'archive_scope')
                   AND has_any_column_privilege('drive_reader', c.oid, 'SELECT')))
    ) THEN
        RAISE EXCEPTION 'Unexpected mobile reader privileges. Review inherited and default grants.';
    END IF;
END $guard$;
