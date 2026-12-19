CREATE OR REPLACE VIEW atrium_mobile.snapshot WITH (security_barrier = true) AS
WITH vehicle AS (
    -- Never combine the readings of two cars.
    SELECT min(c.id) AS id FROM public.cars c
    JOIN public.car_settings cs ON cs.id = c.settings_id
    WHERE cs.enabled HAVING count(*) = 1
), last_reading AS (
    (SELECT date, battery_level, rated_battery_range_km FROM public.positions
     WHERE car_id = (SELECT id FROM vehicle) AND battery_level BETWEEN 0 AND 100
     ORDER BY date DESC NULLS LAST LIMIT 1)
    UNION ALL
    (SELECT c.date, c.battery_level, c.rated_battery_range_km FROM public.charges c
     JOIN public.charging_processes p ON p.id = c.charging_process_id
     WHERE p.car_id = (SELECT id FROM vehicle) AND c.battery_level BETWEEN 0 AND 100
     ORDER BY c.date DESC NULLS LAST LIMIT 1)
    ORDER BY date DESC NULLS LAST LIMIT 1
), active_charge AS (
    SELECT p.start_date, c.charger_power, c.charge_energy_added FROM public.charging_processes p
    LEFT JOIN LATERAL (
        SELECT charger_power, charge_energy_added FROM public.charges
        WHERE charging_process_id = p.id ORDER BY date DESC LIMIT 1
    ) c ON true
    WHERE p.car_id = (SELECT id FROM vehicle) AND p.end_date IS NULL
    ORDER BY p.start_date DESC LIMIT 1
), days AS (
    -- TeslaMate's timestamps are UTC without time zone. Group completed sessions by local end date.
    SELECT current_date - n AS day
    FROM generate_series(0, 6) n
), totals AS (
    SELECT day,
      (SELECT CASE WHEN count(*) = count(distance) THEN coalesce(sum(distance), 0) END
       FROM public.drives WHERE car_id = (SELECT id FROM vehicle)
       AND (end_date AT TIME ZONE 'UTC')::date = day) AS km,
      (SELECT CASE WHEN count(*) = count(charge_energy_added) THEN coalesce(sum(charge_energy_added), 0) END
       FROM public.charging_processes WHERE car_id = (SELECT id FROM vehicle)
       AND (end_date AT TIME ZONE 'UTC')::date = day) AS kwh
    FROM days
)
SELECT json_build_object(
    'zone', current_setting('TimeZone'),
    'unit', coalesce((SELECT unit_of_length::text FROM public.settings LIMIT 1), 'km'),
    'state', CASE WHEN ac.start_date IS NOT NULL THEN 'charging'
                  WHEN EXISTS (SELECT FROM public.drives WHERE car_id = v.id AND end_date IS NULL) THEN 'driving'
                  ELSE coalesce((SELECT state::text FROM public.states WHERE car_id = v.id AND end_date IS NULL
                                 ORDER BY start_date DESC LIMIT 1), 'unknown') END,
    'recordedAt', extract(epoch FROM r.date), 'battery', r.battery_level,
    'rangeKm', r.rated_battery_range_km, 'powerKW', ac.charger_power, 'addedKWh', ac.charge_energy_added,
    'week', (SELECT json_agg(json_build_object('day', extract(epoch FROM day::timestamptz),
                      'km', km, 'kWh', kwh) ORDER BY day) FROM totals),
    'trips', coalesce((SELECT json_agg(json_build_object('start', extract(epoch FROM start_date),
                 'minutes', round(extract(epoch FROM end_date - start_date) / 60), 'km', distance)
                 ORDER BY start_date DESC)
             FROM (SELECT start_date, end_date, distance FROM public.drives
                   WHERE car_id = v.id AND end_date >= start_date ORDER BY start_date DESC LIMIT 12) t), '[]'::json),
    'charges', coalesce((SELECT json_agg(json_build_object('start', extract(epoch FROM start_date),
                 'minutes', round(extract(epoch FROM end_date - start_date) / 60), 'kWh', charge_energy_added,
                 'from', start_battery_level, 'to', end_battery_level) ORDER BY start_date DESC)
             FROM (SELECT start_date, end_date, charge_energy_added, start_battery_level, end_battery_level
                   FROM public.charging_processes WHERE car_id = v.id AND end_date >= start_date
                   ORDER BY start_date DESC LIMIT 12) t), '[]'::json)
) AS payload
FROM vehicle v LEFT JOIN last_reading r ON true LEFT JOIN active_charge ac ON true;
