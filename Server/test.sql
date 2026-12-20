-- Run only in a disposable empty cluster (see test-postgres.sh).
CREATE TABLE cars (id int, settings_id int, vin text, efficiency double precision);
CREATE TABLE car_settings (id int, enabled boolean);
CREATE TABLE settings (unit_of_length text, unit_of_temperature text, unit_of_pressure text, preferred_range text);
CREATE TABLE states (car_id int, state text, start_date timestamp, end_date timestamp);
CREATE TABLE positions (car_id int, date timestamp, battery_level int, rated_battery_range_km numeric,
    ideal_battery_range_km numeric, est_battery_range_km numeric, inside_temp numeric, outside_temp numeric,
    odometer double precision, speed int, tpms_pressure_fl numeric, tpms_pressure_fr numeric,
    tpms_pressure_rl numeric, tpms_pressure_rr numeric, latitude numeric, longitude numeric);
CREATE TABLE drives (id int, car_id int, start_date timestamp, end_date timestamp, distance double precision,
    speed_max int, ascent int, descent int, outside_temp_avg numeric, start_rated_range_km numeric,
    end_rated_range_km numeric, start_ideal_range_km numeric, end_ideal_range_km numeric);
CREATE TABLE charging_processes (id int, car_id int, start_date timestamp, end_date timestamp,
    charge_energy_added numeric, start_battery_level int, end_battery_level int, charge_energy_used numeric,
    cost numeric, outside_temp_avg numeric, end_ideal_range_km numeric, end_rated_range_km numeric);
CREATE TABLE charges (charging_process_id int, date timestamp, battery_level int,
    rated_battery_range_km numeric, charger_power int, charge_energy_added numeric);
CREATE SCHEMA private;
CREATE TABLE private.tokens (value text);
REVOKE CREATE ON SCHEMA public FROM PUBLIC;
\ir setup.sql
-- Simulate the original column grants, then verify an upgrade and a second run.
REVOKE SELECT (efficiency) ON cars FROM drive_view_owner;
REVOKE SELECT (id, ascent) ON drives FROM drive_view_owner;
REVOKE SELECT (tpms_pressure_rr, odometer) ON positions FROM drive_view_owner;
REVOKE SELECT (cost, charge_energy_used) ON charging_processes FROM drive_view_owner;
REVOKE SELECT (preferred_range) ON settings FROM drive_view_owner;
\ir upgrade.sql
\ir upgrade.sql

BEGIN;
SET LOCAL timezone TO 'America/Toronto';
INSERT INTO cars VALUES (1, 1, 'synthetic', 0.15), (2, 2, 'disabled', 0.25);
INSERT INTO car_settings VALUES (1, true), (2, false);
INSERT INTO settings VALUES ('mi', 'F', 'psi', 'rated');
DO $$
DECLARE s json;
BEGIN
    SELECT payload INTO STRICT s FROM atrium_mobile.snapshot;
    ASSERT s->>'vehicle' IS NULL AND s->>'odometer' IS NULL AND s->'totals'->>'since' IS NULL;
    ASSERT s->>'controlsCarID' IS NULL;
    ASSERT s->'totals'->>'priced' = '0' AND s->'totals'->>'cost' IS NULL;
    ASSERT json_array_length(s->'week') = 7 AND json_array_length(s->'months') = 12;
    ASSERT json_array_length(s->'charges') = 0 AND json_array_length(s->'earlierTrips') = 0;
    ASSERT (s->'months'->0->>'month')::numeric = extract(epoch FROM date_trunc('month', now()) - interval '11 months');
    ASSERT (s->'months'->11->>'month')::numeric = extract(epoch FROM date_trunc('month', now()));
END $$;
INSERT INTO states VALUES (1, 'asleep', now() AT TIME ZONE 'UTC', NULL);
INSERT INTO positions VALUES
    (1, (now() AT TIME ZONE 'UTC') - interval '2 hours', 48, 199, 205, 182, 22, 5, 970.54, 48, 2.9, 3, 2.8, 2.7),
    (2, now() AT TIME ZONE 'UTC', 99, 450, 462, 451, 25, 5, 502.30, 100, 3, 3, 3, 3);
INSERT INTO positions (car_id, date, speed) VALUES (1, now() AT TIME ZONE 'UTC', 60);
INSERT INTO drives VALUES
    (9, 1, (now() AT TIME ZONE 'UTC') - interval '15 min', now() AT TIME ZONE 'UTC', 12.5, 82, 15, -8, 6, 220, 205, 250, 230);
INSERT INTO charging_processes VALUES
    (1, 1, (now() AT TIME ZONE 'UTC') - interval '90 min', now() AT TIME ZONE 'UTC', 8.2, 35, 50, 9.1, 0, 7, 240, 200),
    (2, 1, (now() AT TIME ZONE 'UTC') - interval '20 min', NULL, NULL, 48, NULL, NULL, NULL, NULL, NULL, NULL);
INSERT INTO charges VALUES (2, now() AT TIME ZONE 'UTC', 62, 240, 11, 7.4);
SET LOCAL ROLE drive_reader;
SET LOCAL atrium_mobile.controls_car_id = '2';
DO $$ BEGIN ASSERT (SELECT payload->>'controlsCarID' FROM atrium_mobile.snapshot) IS NULL; END $$;
SET LOCAL atrium_mobile.controls_car_id = '1';
DO $$
DECLARE s json;
BEGIN
    SELECT payload INTO STRICT s FROM atrium_mobile.snapshot;
    ASSERT s->>'state' = 'charging' AND s->>'battery' = '62' AND s->>'powerKW' = '11';
    ASSERT s->>'controlsCarID' = '1';
    ASSERT (s->'week'->6->>'km')::numeric = 12.5 AND (s->'week'->6->>'kWh')::numeric = 8.2;
    ASSERT s->>'zone' = 'America/Toronto' AND s->>'unit' = 'mi';
    ASSERT (s->'vehicle'->>'odometerKm')::numeric = 970.54 AND s->'vehicle'->>'speedKmH' IS NULL;
    ASSERT s->'odometer'->>'firstKm' = s->'odometer'->>'latestKm' AND s->'odometer'->>'missingTrips' = '0';
    ASSERT s->'vehicle'->>'temperatureUnit' = 'F' AND s->'vehicle'->>'insideC' = '22';
    ASSERT s->'vehicle'->>'pressureUnit' = 'psi' AND s->'vehicle'->>'rearRightBar' = '2.7';
    ASSERT json_array_length(s->'charges') = 1 AND json_array_length(s->'trips') = 1;
    ASSERT s->'trips'->0->>'id' = '9' AND s->'trips'->0->>'descentM' = '8';
    ASSERT (s->'trips'->0->>'seconds')::numeric = 900 AND s->'trips'->0->>'estimatedKm' IS NULL;
    ASSERT (s->'trips'->0->>'energyKWh')::numeric = 2.25 AND (s->'months'->11->>'consumptionWhKm')::numeric = 180;
    ASSERT (s->'months'->11->>'projectedRangeKm')::numeric = 400;
    ASSERT s->'charges'->0->>'usedKWh' = '9.1' AND (s->'totals'->>'cost')::numeric = 0;
    ASSERT s->'charges'->0->>'id' = '1' AND (s->'charges'->0->>'seconds')::numeric = 5400;
    ASSERT NOT has_any_column_privilege('drive_reader', 'public.positions', 'SELECT');
    ASSERT NOT has_any_column_privilege('drive_reader', 'public.cars', 'SELECT');
    ASSERT NOT has_table_privilege('drive_reader', 'atrium_mobile.snapshot', 'INSERT,UPDATE,DELETE');
    ASSERT NOT has_schema_privilege('drive_reader', 'private', 'USAGE');
    ASSERT NOT has_column_privilege('drive_view_owner', 'public.cars', 'vin', 'SELECT');
    ASSERT NOT has_column_privilege('drive_view_owner', 'public.positions', 'latitude', 'SELECT');
    ASSERT NOT has_column_privilege('drive_view_owner', 'public.positions', 'longitude', 'SELECT');
END $$;
RESET ROLE;
DELETE FROM charging_processes WHERE end_date IS NULL;
INSERT INTO drives (id, car_id, start_date) VALUES (10, 1, now() AT TIME ZONE 'UTC');
UPDATE settings SET preferred_range = 'ideal';
INSERT INTO charging_processes VALUES
    (3, 1, now() AT TIME ZONE 'UTC', now() AT TIME ZONE 'UTC', 13, 58, 80, 14, 3.25, 7, 360, 310),
    (4, 1, now() AT TIME ZONE 'UTC', now() AT TIME ZONE 'UTC', 3, 20, 30, NULL, NULL, 7, 100, 90);
DO $$
DECLARE s json;
BEGIN
    SELECT payload INTO STRICT s FROM atrium_mobile.snapshot;
    ASSERT s->>'state' = 'driving' AND s->'vehicle'->>'speedKmH' IS NULL;
    ASSERT (s->'months'->11->>'consumptionWhKm')::numeric = 240;
    ASSERT (s->'months'->11->>'projectedRangeKm')::numeric = 461.54;
    ASSERT s->'months'->11->>'priced' = '2' AND s->'months'->11->>'usedKWh' IS NULL;
    ASSERT s->'totals'->>'charges' = '3' AND (s->'totals'->>'cost')::numeric = 3.25;
END $$;
SAVEPOINT new_drive;
INSERT INTO positions (car_id, date, ideal_battery_range_km, speed) VALUES (1, now() AT TIME ZONE 'UTC', 250, 61);
DO $$ BEGIN ASSERT (SELECT payload->'vehicle'->>'speedKmH' FROM atrium_mobile.snapshot) = '61'; END $$;
ROLLBACK TO new_drive;
SAVEPOINT gaps;
DO $$
DECLARE at_utc timestamp := now() AT TIME ZONE 'UTC';
        s json;
BEGIN
    INSERT INTO positions (car_id, date, odometer) VALUES
        (1, at_utc - interval '5 hours', -1),
        (2, at_utc - interval '4 hours', 11),
        (1, at_utc - interval '90 min', 1000.54),
        (1, at_utc - interval '60 min', 1015.54),
        (1, at_utc, 1035.54),
        (1, at_utc + interval '1 hour', 1100);
    INSERT INTO drives (id, car_id, start_date, end_date) VALUES
        (61, 1, at_utc - interval '3 hours', at_utc - interval '119 min'),
        (62, 1, at_utc - interval '100 min', at_utc - interval '80 min'),
        (63, 1, at_utc - interval '60 min', at_utc - interval '45 min');
    SELECT payload INTO STRICT s FROM atrium_mobile.snapshot;
    ASSERT (s->'odometer'->>'firstAt')::numeric = extract(epoch FROM at_utc - interval '2 hours');
    ASSERT (s->'odometer'->>'latestAt')::numeric = extract(epoch FROM at_utc);
    ASSERT (s->'odometer'->>'firstKm')::numeric = 970.54 AND (s->'odometer'->>'latestKm')::numeric = 1035.54;
    ASSERT (s->'odometer'->>'loggedKm')::numeric = 12.5 AND s->'odometer'->>'missingTrips' = '2';
    ASSERT s->'odometer'->>'estimatedTrips' = '2' AND (s->'odometer'->>'estimatedKm')::numeric = 20;
    ASSERT s->'trips'->1->>'km' IS NULL AND (s->'trips'->1->>'estimatedKm')::numeric = 5;
    ASSERT (s->'trips'->2->>'estimatedKm')::numeric = 15 AND s->'trips'->3->>'estimatedKm' IS NULL;
    ASSERT (SELECT estimated_km FROM atrium_mobile.archive WHERE kind = 'trip' AND id = 62) = 15;
    ASSERT s->'totals'->>'km' IS NULL;
    INSERT INTO positions (car_id, date, odometer) VALUES (1, at_utc - interval '90 min', 1001);
    ASSERT (SELECT payload->'trips'->2->>'estimatedKm' FROM atrium_mobile.snapshot) IS NULL;
    DELETE FROM positions WHERE odometer = 1001;
    INSERT INTO positions (car_id, date, odometer) VALUES
        (1, at_utc - interval '91 min', 20), (1, at_utc - interval '89 min', 1004);
    SELECT payload INTO STRICT s FROM atrium_mobile.snapshot;
    ASSERT s->'trips'->2->>'estimatedKm' IS NULL AND s->'odometer'->>'estimatedTrips' = '1';
    INSERT INTO positions (car_id, date, odometer) VALUES (1, at_utc, 1036);
    ASSERT (SELECT payload->>'odometer' FROM atrium_mobile.snapshot) IS NULL;
    UPDATE positions SET odometer = 20 WHERE car_id = 1 AND date = at_utc;
    ASSERT (SELECT payload->>'odometer' FROM atrium_mobile.snapshot) IS NULL;
    UPDATE drives SET start_date = at_utc - interval '89.75 seconds' WHERE id = 9;
    UPDATE charging_processes SET start_date = at_utc - interval '15.5 seconds' WHERE id = 1;
    SELECT payload INTO STRICT s FROM atrium_mobile.snapshot;
    ASSERT (s->'trips'->0->>'seconds')::numeric = 89.75 AND s->'trips'->0->>'minutes' = '1';
    ASSERT (s->'charges'->2->>'seconds')::numeric = 15.5 AND s->'charges'->2->>'minutes' = '0';
END $$;
ROLLBACK TO gaps;
INSERT INTO drives SELECT n, 1, (now() AT TIME ZONE 'UTC') - n * interval '1 day',
    (now() AT TIME ZONE 'UTC') - n * interval '1 day' + interval '20 min', 15.27, 102, 140, 110, 8, 240, 220, 240, 220
    FROM generate_series(11, 60) n;
INSERT INTO charging_processes SELECT n, 1, (now() AT TIME ZONE 'UTC') - n * interval '1 day',
    (now() AT TIME ZONE 'UTC') - n * interval '1 day' + interval '1 hour', 32.49, 40, 80, 35.67, 10.83, 21, 390, 365
    FROM generate_series(11, 60) n;
DO $$
DECLARE s json;
BEGIN
    SELECT payload INTO STRICT s FROM atrium_mobile.snapshot;
    RAISE NOTICE 'Synthetic snapshot with full history: % bytes', octet_length(s::text);
    ASSERT octet_length(s::text) <= 32768;
    ASSERT json_array_length(s->'trips') = 12 AND json_array_length(s->'earlierTrips') = 28;
    ASSERT json_array_length(s->'charges') = 12 AND json_array_length(s->'earlierCharges') = 28;
    ASSERT s->'trips'->11->>'id' = '21' AND s->'earlierTrips'->0->>'id' = '22';
    ASSERT s->'totals'->>'trips' = '51' AND s->'totals'->>'charges' = '53';
    ASSERT (s->'totals'->>'since')::numeric = extract(epoch FROM (now() AT TIME ZONE 'UTC') - interval '60 days');
END $$;
UPDATE car_settings SET enabled = true;
DO $$ BEGIN
    ASSERT NOT EXISTS (SELECT FROM atrium_mobile.snapshot);
    ASSERT NOT EXISTS (SELECT FROM atrium_mobile.archive);
    ASSERT NOT EXISTS (SELECT FROM atrium_mobile.archive_pages);
END $$;
ROLLBACK;
