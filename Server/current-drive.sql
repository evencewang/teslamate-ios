-- Only the snapshot view can expose this projection. Position and drive IDs stay in the query.
CREATE OR REPLACE VIEW atrium_mobile.drive_progress WITH (security_barrier = true) AS
WITH latest AS (
    SELECT v.id AS car_id, v.efficiency, d.opens, d.drive_id, d.logged,
           p.drive_id AS observed_drive, p.date, p.speed, statement_timestamp() AT TIME ZONE 'UTC' AS as_of
    FROM atrium_mobile.vehicle v
    CROSS JOIN LATERAL (
        SELECT count(*) AS opens, min(id) AS drive_id, min(start_date) AS logged
        FROM (SELECT id, start_date FROM public.drives WHERE car_id = v.id AND end_date IS NULL LIMIT 2) open_rows
    ) d
    LEFT JOIN LATERAL (
        -- Check the latest car observation before restricting to this drive. A newer orphan invalidates it.
        SELECT drive_id, date, speed FROM public.positions
        WHERE d.opens = 1 AND car_id = v.id ORDER BY date DESC, id DESC LIMIT 1
    ) p ON true
), classified AS MATERIALIZED (
    SELECT l.*, CASE
        WHEN opens = 0 THEN NULL
        WHEN opens > 1 THEN 'ambiguous'
        WHEN logged IS NULL OR NOT isfinite(logged) OR logged > as_of THEN 'unknown'
        WHEN EXISTS (SELECT FROM public.charging_processes WHERE car_id = l.car_id AND end_date IS NULL) THEN 'ambiguous'
        WHEN drive_id IS NULL OR observed_drive IS DISTINCT FROM drive_id
            OR date IS NULL OR NOT isfinite(date) OR date > as_of THEN 'unknown'
        WHEN date <= as_of - interval '60 seconds' THEN 'stale'
        WHEN EXISTS (SELECT FROM public.states WHERE car_id = l.car_id AND end_date IS NULL
                     AND state IN ('offline','asleep') AND start_date >= l.date) THEN 'ambiguous'
        ELSE 'active' END AS status
    FROM latest l
)
SELECT CASE
    WHEN c.status IS NULL THEN NULL
    WHEN c.status = 'stale' THEN json_build_object('status', c.status,
        'ageSeconds', floor(extract(epoch FROM c.as_of - c.date)))
    WHEN c.status <> 'active' THEN json_build_object('status', c.status)
    ELSE (
        -- A streamed point can precede the provisional start or have no range reading.
        WITH points AS MATERIALIZED (
            SELECT id, date, odometer, battery_level, rated_battery_range_km AS rated,
                   CASE WHEN speed BETWEEN 0 AND 500 THEN speed END AS speed, power
            FROM public.positions WHERE car_id = c.car_id AND drive_id = c.drive_id LIMIT 100001
        ), span AS (
            SELECT count(*) AS samples, min(date) AS since, CASE WHEN bool_and(isfinite(date)) AND count(*) <= 100000
                THEN extract(epoch FROM max(date) - min(date)) END AS seconds
            FROM points
        ), ordered AS (
            SELECT odometer, date, lag(odometer) OVER w AS previous, lag(date) OVER w AS previous_date
            FROM points WHERE odometer IS NOT NULL AND (SELECT seconds FROM span) > 0
            WINDOW w AS (ORDER BY date, id)
        ), endpoints AS (
            SELECT s.*, CASE WHEN seconds > 0 AND NOT EXISTS (
                SELECT FROM ordered WHERE odometer < 0 OR odometer >= 'Infinity' OR odometer < previous
                    OR (date = previous_date AND odometer <> previous)
            ) THEN (SELECT odometer::numeric FROM points ORDER BY date DESC, id DESC LIMIT 1)
                 - (SELECT odometer::numeric FROM points ORDER BY date, id LIMIT 1) END AS km
            FROM span s
        ), soc AS (
            SELECT * FROM points WHERE battery_level BETWEEN 0 AND 100
        ), rated AS (
            SELECT * FROM points WHERE odometer IS NOT NULL AND rated BETWEEN 0 AND 9999.99
        ), measured AS (
            SELECT e.samples, e.seconds, e.since, CASE WHEN e.km * 3600 <= 500 * e.seconds THEN e.km END AS km,
                   CASE WHEN z.date > a.date THEN a.battery_level - z.battery_level END AS drop,
                   CASE WHEN t.date > f.date THEN t.odometer::numeric - f.odometer::numeric END AS rated_km,
                   f.rated - t.rated AS rated_drop
            FROM endpoints e
            LEFT JOIN (SELECT * FROM soc ORDER BY date, id LIMIT 1) a ON e.seconds > 0
            LEFT JOIN (SELECT * FROM soc ORDER BY date DESC, id DESC LIMIT 1) z ON e.seconds > 0
            LEFT JOIN (SELECT * FROM rated ORDER BY date, id LIMIT 1) f ON e.km IS NOT NULL
            LEFT JOIN (SELECT * FROM rated ORDER BY date DESC, id DESC LIMIT 1) t ON e.km IS NOT NULL
        ), estimate AS (
            SELECT m.*, CASE WHEN rated_km >= 1 AND 10 * rated_km >= 9 * km AND rated_drop >= 0.1
                AND c.efficiency > 0 AND c.efficiency < 'Infinity'
                THEN rated_drop * c.efficiency::numeric END AS energy
            FROM measured m
        ), intervals AS (
            -- Use the same observation windows as MCP 2.5. Keep exact microseconds for every evidence gate.
            SELECT p.id, p.date, p.speed, p.power, lead(p.speed) OVER w AS next_speed,
                   (extract(epoch FROM lead(p.date) OVER w - p.date) * 1000000)::bigint AS us,
                   date_bin('1 second', p.date, e.since) AS bin
            FROM points p CROSS JOIN estimate e
            WHERE e.km >= 0.5 AND e.seconds >= 60
            WINDOW w AS (ORDER BY p.date, p.id)
        ), steps AS (
            SELECT *, us BETWEEN 1 AND 2000000 AND speed IS NOT NULL AND next_speed IS NOT NULL AS valid,
                   us > 0 AND speed IS NOT NULL AND next_speed IS NOT NULL AND greatest(speed,next_speed) >= 5 AS moving
            FROM intervals
        ), anchors AS (
            SELECT *, NOT valid OR NOT lag(valid,1,false) OVER w OR bin <> lag(bin) OVER w OR us >= 1000000
                OR (us >= 500000 AND (lag(us) OVER w >= 500000 OR NOT lead(valid,1,false) OVER w)) AS anchor
            FROM steps WINDOW w AS (ORDER BY date,id)
        ), paired AS (
            SELECT *, CASE WHEN anchor AND valid
                THEN (extract(epoch FROM lead(date) OVER w - date) * 1000000)::bigint END AS span_us,
                lead(speed) OVER w AS target
            FROM anchors WINDOW w AS (PARTITION BY anchor ORDER BY date,id)
        ), rates AS (
            SELECT *, CASE WHEN span_us BETWEEN 500000 AND 2000000 AND target IS NOT NULL
                THEN (target::int - speed) / (3.6 * (span_us::float8 / 1000000)) END AS a,
                valid AND power IS NOT NULL AS powered
            FROM paired
        ), events AS (
            SELECT *, CASE WHEN a > 3 THEN 1 WHEN a < -3.5 THEN -1 ELSE 0 END AS event,
                   a IS NOT NULL AND greatest(speed,target) >= 5 AS in_motion
            FROM rates
        ), covered AS (
            -- A short bin edge can split one run. Missing readings, duplicates and gaps reset it.
            SELECT *, CASE WHEN lag(span_us) OVER w < 500000 THEN lag(event,2,0) OVER w
                           ELSE lag(event,1,0) OVER w END AS prior_event,
                   max(date + span_us * interval '1 microsecond') FILTER (WHERE in_motion)
                       OVER (ORDER BY date,id) AS covered_until
            FROM events WINDOW w AS (PARTITION BY anchor ORDER BY date,id)
        ), motion AS (
            SELECT sum(us) FILTER (WHERE moving) AS moving_us,
                   sum(us) FILTER (WHERE powered) AS power_us,
                   sum(us) FILTER (WHERE powered AND moving) AS power_moving_us,
                   count(*) FILTER (WHERE powered AND moving) AS power_intervals,
                   sum(greatest(power,0)*us) FILTER (WHERE powered) AS drawn,
                   sum(greatest(-power::bigint,0)*us) FILTER (WHERE powered) AS recovered,
                   sum(span_us) FILTER (WHERE a IS NOT NULL) AS accel_us,
                   sum(us) FILTER (WHERE moving AND date < covered_until) AS accel_moving_us,
                   count(*) FILTER (WHERE in_motion) AS accel_intervals,
                   count(*) FILTER (WHERE in_motion AND a>0) AS positive,
                   count(*) FILTER (WHERE in_motion AND a<0) AS negative,
                   sum(a*span_us) FILTER (WHERE in_motion AND a>0) / sum(span_us) FILTER (WHERE in_motion AND a>0) AS avg_a,
                   sum(-a*span_us) FILTER (WHERE in_motion AND a<0) / sum(span_us) FILTER (WHERE in_motion AND a<0) AS avg_b,
                   max(a) FILTER (WHERE in_motion AND a>0) AS peak_a,
                   max(-a) FILTER (WHERE in_motion AND a<0) AS peak_b,
                   percentile_cont(0.95) WITHIN GROUP (ORDER BY a) FILTER (WHERE in_motion AND a>0) AS p95_a,
                   percentile_cont(0.95) WITHIN GROUP (ORDER BY -a) FILTER (WHERE in_motion AND a<0) AS p95_b,
                   count(*) FILTER (WHERE event=1 AND prior_event<>1) AS accelerations,
                   count(*) FILTER (WHERE event=-1 AND prior_event<>-1) AS brakes
            FROM covered
        ), qualified AS (
            SELECT e.*, m.*, seconds * 1000000 AS total_us,
                   power_intervals >= 30 AND power_moving_us >= 30000000 AND 10*power_us >= 9*seconds*1000000
                       AND 10*power_moving_us >= 9*moving_us AS regen_ok,
                   accel_intervals >= 30 AND accel_moving_us >= 30000000 AND 10*accel_us >= 9*seconds*1000000
                       AND 10*accel_moving_us >= 9*moving_us AS accel_ok
            FROM estimate e CROSS JOIN motion m
        ), result AS (
            SELECT *, coalesce(energy, CASE WHEN regen_ok THEN
                    round(drawn / 3600000000, 6) - round(recovered / 3600000000, 6) END) AS net,
                CASE WHEN energy IS NOT NULL THEN rated_km WHEN regen_ok AND power_us = total_us THEN km END AS energy_km
            FROM qualified
        )
        SELECT CASE WHEN samples <= 100000 AND seconds IS NULL THEN json_build_object('status', 'unknown')
            ELSE json_strip_nulls(json_build_object(
                'status', 'active', 'ageSeconds', floor(extract(epoch FROM c.as_of - c.date)),
                'speedKmH', CASE WHEN c.speed BETWEEN 0 AND 500 THEN c.speed END,
                'elapsedSeconds', floor(seconds), 'distanceKm', round(km, 3), 'batteryDrop', drop,
                'energySource', CASE WHEN energy IS NOT NULL THEN 'rated' WHEN regen_ok THEN 'power' END,
                'energyDistanceKm', round(energy_km, 3), 'energyKWh', round(net, 3),
                'consumptionWhKm', CASE WHEN energy_km >= 1 THEN round(1000 * net / energy_km, 1) END,
                'regen', CASE WHEN regen_ok THEN json_build_object(
                    'energyKWh', round(recovered / 3600000000, 6), 'dischargeKWh', round(drawn / 3600000000, 6),
                    'sharePercent', CASE WHEN drawn >= 360000000 THEN round(100*recovered / drawn, 2) END,
                    'coveragePercent', floor(10000*power_us / total_us) / 100) END,
                'accelerationCoverage', CASE WHEN accel_ok THEN floor(10000*accel_us / total_us) / 100 END,
                'acceleration', CASE WHEN accel_ok THEN json_build_object(
                    'hardEvents', accelerations, 'meanMps2', CASE WHEN positive>=5 THEN round(avg_a::numeric,2) END,
                    'peakMps2', CASE WHEN positive>=5 THEN round(peak_a::numeric,2) END,
                    'p95Mps2', CASE WHEN positive>=20 THEN round(p95_a::numeric,2) END) END,
                'braking', CASE WHEN accel_ok THEN json_build_object(
                    'hardEvents', brakes, 'meanMps2', CASE WHEN negative>=5 THEN round(avg_b::numeric,2) END,
                    'peakMps2', CASE WHEN negative>=5 THEN round(peak_b::numeric,2) END,
                    'p95Mps2', CASE WHEN negative>=20 THEN round(p95_b::numeric,2) END) END
            )) END
        FROM result
    )
END AS progress
FROM classified c;
