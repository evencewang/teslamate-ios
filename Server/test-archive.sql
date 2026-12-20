-- Only in the disposable cluster created by test-postgres.sh.
BEGIN;
SET LOCAL timezone TO 'America/Toronto';
INSERT INTO settings VALUES ('km', 'C', 'bar', 'rated');
INSERT INTO cars VALUES (1, 1, 'synthetic', 0.15), (2, 2, 'disabled', 0.15);
INSERT INTO car_settings VALUES (1, true), (2, false);
DO $$
DECLARE s json;
BEGIN
    SELECT payload INTO STRICT s FROM atrium_mobile.archive_pages;
    ASSERT s->>'scope' ~ '^[0-9a-f]{64}$' AND s->>'scope' = (SELECT scope FROM atrium_mobile.archive_scope);
    ASSERT s->>'offset' = '0' AND s->>'total' = '0' AND json_typeof(s->'next') = 'null';
    ASSERT json_array_length(s->'trips') = 0 AND json_array_length(s->'charges') = 0;
    UPDATE car_settings SET enabled = NOT enabled;
    ASSERT (SELECT payload->>'version' FROM atrium_mobile.archive_pages) <> s->>'version';
    ASSERT (SELECT scope FROM atrium_mobile.archive_scope) <> s->>'scope';
    UPDATE car_settings SET enabled = true;
    ASSERT NOT EXISTS (SELECT FROM atrium_mobile.archive_scope);
    ASSERT NOT EXISTS (SELECT FROM atrium_mobile.snapshot CROSS JOIN atrium_mobile.archive_scope);
    UPDATE car_settings SET enabled = false;
    ASSERT NOT EXISTS (SELECT FROM atrium_mobile.archive_scope);
    ASSERT NOT EXISTS (SELECT FROM atrium_mobile.archive_pages);
    UPDATE car_settings SET enabled = true WHERE id = 1;
    ASSERT (SELECT scope FROM atrium_mobile.archive_scope) = s->>'scope';
END $$;

-- Identical starts, including IDs shared between tables and a page boundary.
INSERT INTO drives SELECT n, 1, '2021-01-01 00:00:00.123456', '2021-01-01 00:01:30', 15.273,
    102, 140, -110, 8, 240, 220, 250, 220 FROM generate_series(1, 256) n;
INSERT INTO charging_processes SELECT n, 1, '2021-01-01 00:00:00.123456', '2021-01-01 01:00:00',
    32.49, 40, 80, 35.67, CASE WHEN n = 1 THEN NULL ELSE 0 END, 21, 390, 365 FROM generate_series(1, 256) n;
INSERT INTO drives (id, car_id, start_date, end_date) VALUES
    (257, 1, '2021-01-01', NULL), (258, 1, '2022-01-01', '2021-01-01'),
    (259, 1, '2021-01-01', '2999-01-01'), (260, 2, '2021-01-01', '2021-01-02');
INSERT INTO charging_processes (id, car_id, start_date, end_date) SELECT id, car_id, start_date, end_date FROM drives WHERE id > 256;
SET LOCAL ROLE drive_reader;
SET LOCAL search_path = pg_catalog;
DO $$
DECLARE first_page json; last_page json; owner_snapshot json; owner_scope text;
BEGIN
    ASSERT NOT has_table_privilege('atrium_mobile.vehicle', 'SELECT');
    ASSERT NOT has_table_privilege('atrium_mobile.odometer_readings', 'SELECT');
    ASSERT NOT has_table_privilege('atrium_mobile.odometer_bounds', 'SELECT');
    ASSERT NOT has_table_privilege('atrium_mobile.archive', 'INSERT,UPDATE,DELETE');
    ASSERT NOT has_table_privilege('atrium_mobile.archive_pages', 'INSERT,UPDATE,DELETE');
    ASSERT NOT has_table_privilege('atrium_mobile.archive_scope', 'INSERT,UPDATE,DELETE');
    ASSERT (SELECT count(*) FROM pg_attribute WHERE attrelid = 'atrium_mobile.archive_scope'::regclass AND attnum > 0) = 1;
    SELECT payload, scope INTO STRICT owner_snapshot, owner_scope
        FROM atrium_mobile.snapshot CROSS JOIN atrium_mobile.archive_scope;
    ASSERT NOT (owner_snapshot::jsonb ? 'scope') AND owner_scope ~ '^[0-9a-f]{64}$';
    ASSERT (SELECT count(*) FROM atrium_mobile.archive) = 512;
    SELECT payload INTO STRICT first_page FROM atrium_mobile.archive_pages WHERE page_offset = 0;
    SELECT payload INTO STRICT last_page FROM atrium_mobile.archive_pages WHERE page_offset = 256;
    ASSERT first_page->>'zone' = 'America/Toronto' AND first_page->>'version' ~ '^[0-9a-f]{64}$';
    ASSERT first_page->>'version' = last_page->>'version';
    ASSERT first_page->>'scope' = owner_scope AND last_page->>'scope' = owner_scope;
    ASSERT first_page->>'total' = '512' AND last_page->>'total' = '512';
    ASSERT first_page->>'next' = '256' AND last_page->>'offset' = '256' AND json_typeof(last_page->'next') = 'null';
    ASSERT NOT EXISTS (SELECT FROM atrium_mobile.archive_pages WHERE page_offset = 512);
    ASSERT octet_length(first_page::text) <= 131072 AND octet_length(last_page::text) <= 131072;
    ASSERT first_page::text !~* 'vin|latitude|longitude|synthetic|carid|status|battery_level';
    ASSERT json_array_length(first_page->'charges') = 256 AND json_array_length(first_page->'trips') = 0;
    ASSERT json_array_length(last_page->'trips') = 256 AND json_array_length(last_page->'charges') = 0;
    ASSERT first_page->'charges'->0->>'id' = '256' AND first_page->'charges'->255->>'id' = '1';
    ASSERT first_page->'charges'->0->>'cost' = '0' AND first_page->'charges'->255->>'cost' IS NULL;
    ASSERT first_page->'charges'->0->>'endRangeKm' = '365' AND first_page->'charges'->0->>'usedKWh' = '35.67';
    ASSERT last_page->'trips'->0->>'id' = '256' AND last_page->'trips'->255->>'id' = '1';
    ASSERT (last_page->'trips'->0->>'seconds')::numeric = 89.876544 AND (last_page->'trips'->0->>'energyKWh')::numeric = 3;
    ASSERT (last_page->'trips'->0->>'start')::numeric = 1609459200.123456;
    SET LOCAL timezone TO 'UTC';
    ASSERT (SELECT payload->>'version' FROM atrium_mobile.archive_pages WHERE page_offset = 0) <> first_page->>'version';
    ASSERT (SELECT payload->>'scope' FROM atrium_mobile.archive_pages WHERE page_offset = 0) = owner_scope;
END $$;
RESET ROLE;
SET LOCAL search_path = public;
DO $$
DECLARE stamp text; vehicle_scope text; tail json;
BEGIN
    SELECT payload->>'version', payload->>'scope' INTO STRICT stamp, vehicle_scope FROM atrium_mobile.archive_pages WHERE page_offset = 256;
    UPDATE charging_processes SET cost = 7.99 WHERE id = 1;
    ASSERT (SELECT payload->>'version' FROM atrium_mobile.archive_pages WHERE page_offset = 256) <> stamp;
    INSERT INTO drives (id, car_id, start_date, end_date) VALUES (261, 1, '2018-01-01', '2018-01-02');
    ASSERT (SELECT payload->>'next' FROM atrium_mobile.archive_pages WHERE page_offset = 256) = '512';
    SELECT payload INTO STRICT tail FROM atrium_mobile.archive_pages WHERE page_offset = 512;
    ASSERT tail->>'scope' = vehicle_scope;
    ASSERT tail->>'total' = '513' AND json_typeof(tail->'next') = 'null';
    ASSERT json_array_length(tail->'trips') = 1 AND tail->'trips'->0->>'id' = '261';
END $$;
ROLLBACK;
