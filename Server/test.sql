-- Run only in a disposable empty cluster (see test-postgres.sh).
CREATE TABLE cars (id int, settings_id int, vin text);
CREATE TABLE car_settings (id int, enabled boolean);
CREATE TABLE settings (unit_of_length text);
CREATE TABLE states (car_id int, state text, start_date timestamp, end_date timestamp);
CREATE TABLE positions (car_id int, date timestamp, battery_level int, rated_battery_range_km numeric, latitude numeric);
CREATE TABLE drives (car_id int, start_date timestamp, end_date timestamp, distance double precision);
CREATE TABLE charging_processes (id int, car_id int, start_date timestamp, end_date timestamp,
    charge_energy_added numeric, start_battery_level int, end_battery_level int);
CREATE TABLE charges (charging_process_id int, date timestamp, battery_level int,
    rated_battery_range_km numeric, charger_power int, charge_energy_added numeric);
CREATE SCHEMA private;
CREATE TABLE private.tokens (value text);
REVOKE CREATE ON SCHEMA public FROM PUBLIC;
\ir setup.sql
INSERT INTO cars VALUES (1, 1, 'synthetic'), (2, 2, 'disabled');
INSERT INTO car_settings VALUES (1, true), (2, false);
INSERT INTO settings VALUES ('mi');
INSERT INTO states VALUES (1, 'asleep', now() AT TIME ZONE 'UTC', NULL);
SET timezone TO 'America/Toronto';
DO $$
DECLARE s json;
BEGIN
    SELECT payload INTO STRICT s FROM atrium_mobile.snapshot;
    ASSERT s->>'state' = 'asleep' AND s->>'battery' IS NULL;
    ASSERT json_array_length(s->'week') = 7 AND json_array_length(s->'charges') = 0;
END $$;
INSERT INTO positions VALUES (1, (now() AT TIME ZONE 'UTC') - interval '2 hours', 48, 199, 0),
    (2, now() AT TIME ZONE 'UTC', 99, 450, 0);
INSERT INTO drives SELECT 1, (now() AT TIME ZONE 'UTC') - interval '15 min', now() AT TIME ZONE 'UTC', 12.5;
INSERT INTO charging_processes VALUES
    (1, 1, (now() AT TIME ZONE 'UTC') - interval '90 min', now() AT TIME ZONE 'UTC', 8.2, 35, 48),
    (2, 1, (now() AT TIME ZONE 'UTC') - interval '20 min', NULL, NULL, 48, NULL);
INSERT INTO charges VALUES (2, now() AT TIME ZONE 'UTC', 62, 240, 11, 7.4);
SET ROLE drive_reader;
DO $$
DECLARE s json;
BEGIN
    SELECT payload INTO STRICT s FROM atrium_mobile.snapshot;
    ASSERT s->>'state' = 'charging' AND s->>'battery' = '62' AND s->>'powerKW' = '11';
    ASSERT s->'week'->6->>'km' = '12.5' AND s->'week'->6->>'kWh' = '8.2';
    ASSERT s->>'zone' = 'America/Toronto' AND s->>'unit' = 'mi';
    ASSERT json_array_length(s->'charges') = 1 AND json_array_length(s->'trips') = 1;
    ASSERT NOT has_any_column_privilege('drive_reader', 'public.positions', 'SELECT');
    ASSERT NOT has_any_column_privilege('drive_reader', 'public.cars', 'SELECT');
    ASSERT NOT has_table_privilege('drive_reader', 'atrium_mobile.snapshot', 'INSERT,UPDATE,DELETE');
    ASSERT NOT has_schema_privilege('drive_reader', 'private', 'USAGE');
    ASSERT NOT has_column_privilege('drive_view_owner', 'public.cars', 'vin', 'SELECT');
    ASSERT NOT has_column_privilege('drive_view_owner', 'public.positions', 'latitude', 'SELECT');
END $$;
RESET ROLE;
UPDATE car_settings SET enabled = true;
DO $$ BEGIN ASSERT NOT EXISTS(SELECT FROM atrium_mobile.snapshot); END $$;
