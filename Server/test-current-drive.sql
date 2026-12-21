-- Only in the disposable cluster created by test-postgres.sh.
BEGIN;
SET LOCAL timezone TO 'Asia/Kathmandu';
INSERT INTO cars VALUES (1, 1, 'synthetic', 0.2), (2, 2, 'disabled', 0.1);
INSERT INTO car_settings VALUES (1, true), (2, false);
INSERT INTO settings VALUES ('km', 'C', 'bar', 'ideal');
SET LOCAL ROLE drive_reader;
DO $$
BEGIN
    ASSERT NOT has_any_column_privilege('public.positions', 'SELECT');
    ASSERT NOT has_any_column_privilege('atrium_mobile.drive_progress', 'SELECT');
    ASSERT has_column_privilege('drive_view_owner', 'public.positions', 'id', 'SELECT');
    ASSERT has_column_privilege('drive_view_owner', 'public.positions', 'drive_id', 'SELECT');
    ASSERT has_column_privilege('drive_view_owner', 'public.positions', 'power', 'SELECT');
    ASSERT (SELECT current_drive IS NULL FROM atrium_mobile.snapshot);
END $$;
RESET ROLE;

DO $$
DECLARE
    t timestamp := (statement_timestamp() AT TIME ZONE 'UTC') - interval '5 seconds';
    p jsonb;
    body jsonb;
    plan jsonb;
BEGIN
    INSERT INTO drives (id, car_id, start_date) VALUES (10, 1, t - interval '119 seconds'), (20, 2, t);
    ASSERT (SELECT current_drive::jsonb FROM atrium_mobile.snapshot) = '{"status":"unknown"}'::jsonb;
    -- First observation predates the provisional start. The stopped final reading is a sparse stream sample.
    INSERT INTO positions (id, car_id, drive_id, date, speed, odometer, battery_level, rated_battery_range_km) VALUES
        (1, 1, 10, t - interval '120 seconds', 40, 1000, 75, 300),
        (2, 1, 10, t - interval '2 seconds', 38, 1001.18, 73, 298.5),
        (3, 1, 10, t, 0, 1001.2, NULL, NULL),
        (4, 2, 10, t + interval '1 second', 90, 1200, 80, 400);
    SET LOCAL ROLE drive_reader;
    SELECT payload::jsonb, current_drive::jsonb INTO STRICT body, p FROM atrium_mobile.snapshot;
    ASSERT NOT body ? 'currentDrive' AND jsonb_array_length(body->'trips') = 0;
    ASSERT (SELECT count(*) FROM atrium_mobile.archive) = 0;
    ASSERT p = '{"status":"active","ageSeconds":5,"elapsedSeconds":120,"speedKmH":0,
        "distanceKm":1.2,"batteryDrop":2,"energySource":"rated","energyDistanceKm":1.18,
        "energyKWh":0.3,"consumptionWhKm":254.2}'::jsonb;
    EXECUTE 'EXPLAIN (ANALYZE, FORMAT JSON) SELECT current_drive FROM atrium_mobile.snapshot' INTO plan;
    ASSERT NOT jsonb_path_exists(plan, '$.** ? (@."Subplan Name" == "CTE response" && @."Actual Loops" > 0)');
    RESET ROLE;

    UPDATE positions SET odometer = 1001.08 WHERE id = 2;
    ASSERT (SELECT current_drive->>'energySource' FROM atrium_mobile.snapshot) = 'rated';
    UPDATE positions SET odometer = 1001.079999, battery_level = 77 WHERE id = 2;
    SELECT current_drive::jsonb INTO STRICT p FROM atrium_mobile.snapshot;
    ASSERT p->>'batteryDrop' = '-2' AND NOT p ? 'energyKWh' AND NOT p ? 'consumptionWhKm';
    UPDATE positions SET odometer = 999 WHERE id = 2;
    ASSERT NOT (SELECT current_drive::jsonb ? 'distanceKm' FROM atrium_mobile.snapshot);
    UPDATE positions SET odometer = 1001.18, battery_level = NULL WHERE id = 2;
    UPDATE positions SET odometer = NULL, speed = 501 WHERE id = 3;
    ASSERT (SELECT current_drive::jsonb FROM atrium_mobile.snapshot)
        = '{"status":"active","ageSeconds":5,"elapsedSeconds":120}'::jsonb;
    UPDATE positions SET odometer = 1100 WHERE id = 3;
    ASSERT NOT (SELECT current_drive::jsonb ? 'distanceKm' FROM atrium_mobile.snapshot);
    UPDATE positions SET odometer = 1001.2 WHERE id = 3;
    INSERT INTO positions (id, car_id, date, odometer, speed) VALUES (5, 1, t, 1001.3, 42);
    ASSERT (SELECT current_drive::jsonb FROM atrium_mobile.snapshot) = '{"status":"unknown"}'::jsonb;
    UPDATE positions SET drive_id = 10 WHERE id = 5;
    SELECT current_drive::jsonb INTO STRICT p FROM atrium_mobile.snapshot;
    ASSERT p->>'speedKmH' = '42' AND NOT p ? 'distanceKm' AND NOT p ? 'energySource';
    UPDATE positions SET date = t + interval '6 seconds' WHERE id = 5;
    ASSERT (SELECT current_drive::jsonb FROM atrium_mobile.snapshot) = '{"status":"unknown"}'::jsonb;
    DELETE FROM positions WHERE id = 5;

    INSERT INTO states VALUES (1, 'asleep', t, NULL);
    ASSERT (SELECT current_drive::jsonb FROM atrium_mobile.snapshot) = '{"status":"ambiguous"}'::jsonb;
    DELETE FROM states;
    INSERT INTO charging_processes (id, car_id, start_date) VALUES (1, 1, t);
    ASSERT (SELECT current_drive::jsonb FROM atrium_mobile.snapshot) = '{"status":"ambiguous"}'::jsonb;
    DELETE FROM charging_processes;
    INSERT INTO drives (id, car_id, start_date) VALUES (11, 1, t);
    ASSERT (SELECT current_drive::jsonb FROM atrium_mobile.snapshot) = '{"status":"ambiguous"}'::jsonb;
    DELETE FROM drives WHERE id = 11;
    UPDATE positions SET date = date - interval '54.999 seconds';
    ASSERT (SELECT current_drive->>'status' FROM atrium_mobile.snapshot) = 'active';
    UPDATE positions SET date = date - interval '0.001 seconds';
    ASSERT (SELECT current_drive::jsonb FROM atrium_mobile.snapshot) = '{"status":"stale","ageSeconds":60}'::jsonb;
    -- Closing the drive moves it into completed history even if the latest position still points to it.
    UPDATE drives SET end_date = t WHERE id = 10;
    ASSERT (SELECT current_drive IS NULL AND json_array_length(payload->'trips') = 1 FROM atrium_mobile.snapshot);
    ASSERT (SELECT count(*) FROM atrium_mobile.archive) = 1;
    UPDATE car_settings SET enabled = true;
    ASSERT NOT EXISTS (SELECT FROM atrium_mobile.drive_progress);
    ASSERT NOT EXISTS (SELECT FROM atrium_mobile.snapshot);
END $$;

UPDATE car_settings SET enabled = false WHERE id = 2;
DO $$
DECLARE
    t timestamp := statement_timestamp() AT TIME ZONE 'UTC';
    p jsonb;
BEGIN
    INSERT INTO drives (id, car_id, start_date) VALUES (30, 1, t + interval '1 second');
    INSERT INTO positions (id, car_id, drive_id, date, speed, odometer, battery_level, rated_battery_range_km)
        VALUES (6, 1, 30, t, 0, 2000, 40, 180);
    ASSERT (SELECT current_drive::jsonb FROM atrium_mobile.snapshot) = '{"status":"unknown"}'::jsonb;
    UPDATE drives SET start_date = t WHERE id = 30;
    ASSERT (SELECT current_drive::jsonb FROM atrium_mobile.snapshot)
        = '{"status":"active","ageSeconds":0,"elapsedSeconds":0,"speedKmH":0}'::jsonb;
    INSERT INTO positions (id, car_id, drive_id, date, odometer, battery_level, rated_battery_range_km)
        VALUES (7, 1, 30, t - interval '60 seconds', 1999.000001, 40, 180.1);
    SELECT current_drive::jsonb INTO STRICT p FROM atrium_mobile.snapshot;
    ASSERT p->>'batteryDrop' = '0' AND NOT p ? 'energyKWh';
    UPDATE positions SET odometer = 1999 WHERE id = 7;
    SELECT current_drive::jsonb INTO STRICT p FROM atrium_mobile.snapshot;
    ASSERT (p->>'energyKWh')::numeric = 0.02 AND (p->>'consumptionWhKm')::numeric = 20;
    UPDATE positions SET rated_battery_range_km = 180.09 WHERE id = 7;
    ASSERT NOT (SELECT current_drive::jsonb ? 'energyKWh' FROM atrium_mobile.snapshot);
    UPDATE positions SET odometer = 'NaN' WHERE id = 7;
    ASSERT NOT (SELECT current_drive::jsonb ? 'distanceKm' FROM atrium_mobile.snapshot);
    DELETE FROM positions WHERE id IN (6,7);
END $$;

-- Ten 3-second ramps in each direction at three samples per second.
DO $$
DECLARE
    t timestamp := statement_timestamp() AT TIME ZONE 'UTC' - interval '60 seconds';
    p jsonb;
BEGIN
    UPDATE drives SET start_date = t + interval '1 second' WHERE id = 30;
    INSERT INTO positions (id, car_id, drive_id, date, speed, power, odometer)
        SELECT 100+i, 1, 30, t + (i/3.0) * interval '1 second', 18+6*(9-abs(i%18-9)),
               CASE WHEN i%18<9 THEN 18 ELSE -9 END, 1000 + i/150.0 FROM generate_series(0,180) i;
    SELECT current_drive::jsonb INTO STRICT p FROM atrium_mobile.snapshot;
    ASSERT p->'regen' = '{"energyKWh":0.075,"dischargeKWh":0.15,"sharePercent":50,"coveragePercent":100}'::jsonb;
    ASSERT p->'acceleration' = '{"meanMps2":5,"peakMps2":5,"p95Mps2":5,"hardEvents":10}'::jsonb
        AND p->'braking'=p->'acceleration' AND p->>'energySource'='power' AND (p->>'consumptionWhKm')::numeric=62.5;
    -- Test eligibility before rounding to metres or seconds.
    UPDATE positions SET odometer=1000+(id-100)*0.499999/180 WHERE drive_id=30;
    SELECT current_drive::jsonb INTO STRICT p FROM atrium_mobile.snapshot;
    ASSERT (p->>'distanceKm')::numeric=0.5 AND NOT p ?| ARRAY['regen','acceleration','braking'];
    UPDATE positions SET odometer=1000+(id-100)/150.0, date=t+(id-100)*interval '100 milliseconds' WHERE drive_id=30;
    SELECT current_drive::jsonb INTO STRICT p FROM atrium_mobile.snapshot;
    ASSERT NOT p ?| ARRAY['regen','acceleration','braking','energySource'];
    DELETE FROM positions WHERE drive_id=30;

    INSERT INTO positions (id,car_id,drive_id,date,speed,power,odometer)
        SELECT 100+i,1,30,t+i*interval '1 second',40,CASE WHEN i>=6 THEN 6 END,1000+i/60.0 FROM generate_series(0,60) i;
    SELECT current_drive::jsonb INTO STRICT p FROM atrium_mobile.snapshot;
    ASSERT p->'regen' = '{"energyKWh":0,"dischargeKWh":0.09,"coveragePercent":90}'::jsonb
        AND p->>'energySource'='power' AND NOT p ?| ARRAY['consumptionWhKm','energyDistanceKm']
        AND p->'acceleration' = '{"hardEvents":0}'::jsonb;
    UPDATE positions SET date=date + interval '1 microsecond' WHERE id=106;
    SELECT current_drive::jsonb INTO STRICT p FROM atrium_mobile.snapshot;
    ASSERT NOT p ?| ARRAY['regen','energySource'] AND p ? 'acceleration';

    UPDATE positions SET date=t+(id-100)*interval '1 second',speed=CASE WHEN id<140 THEN 40 ELSE 0 END,
           power=CASE WHEN id>=105 THEN 6 END WHERE drive_id=30;
    SELECT current_drive::jsonb INTO STRICT p FROM atrium_mobile.snapshot;
    ASSERT NOT p ? 'regen' AND p ? 'braking'; -- Good elapsed coverage, only 87.5% of moving time.
    UPDATE positions SET speed=40,power=-12 WHERE drive_id=30;
    SELECT current_drive::jsonb INTO STRICT p FROM atrium_mobile.snapshot;
    ASSERT (p->>'energyKWh')::numeric=-0.2 AND (p->>'consumptionWhKm')::numeric=-200
        AND NOT (p->'regen') ? 'sharePercent';
    UPDATE positions SET rated_battery_range_km=CASE WHEN id=100 THEN 180 ELSE 179 END WHERE drive_id=30;
    ASSERT (SELECT current_drive->>'energySource' FROM atrium_mobile.snapshot)='rated';
    DELETE FROM positions WHERE drive_id=30;
END $$;

-- Count the first observation beyond the work limit. Never display a truncated drive as complete.
SET LOCAL statement_timeout = '4s';
DO $$
DECLARE
    t timestamp := statement_timestamp() AT TIME ZONE 'UTC';
    p jsonb;
BEGIN
    UPDATE drives SET start_date = t - interval '30000 seconds' WHERE id = 30;
    INSERT INTO positions (id, car_id, drive_id, date, speed, odometer)
        SELECT 100+i, 1, 30, t - i * interval '300 milliseconds', 60, 3000-i/200.0
        FROM generate_series(0,100000) i;
    ASSERT (SELECT current_drive::jsonb FROM atrium_mobile.snapshot)
        = '{"status":"active","ageSeconds":0,"speedKmH":60}'::jsonb;
    DELETE FROM positions WHERE id = 100100;
    SELECT current_drive::jsonb INTO STRICT p FROM atrium_mobile.snapshot;
    ASSERT p->>'elapsedSeconds' = '29999' AND (p->>'distanceKm')::numeric = 499.995;
END $$;
ROLLBACK;
