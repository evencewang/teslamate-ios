-- Only in the disposable cluster created by test-postgres.sh.
\ir cost.sql
BEGIN;
INSERT INTO cars VALUES (1, 1, 'synthetic', 0.2), (2, 2, 'inactive', 0.2);
INSERT INTO car_settings VALUES (1, true), (2, false);
INSERT INTO charging_processes (id, car_id, start_date, end_date, charge_energy_added) VALUES
    (1, 1, '2024-01-01 00:00:00.123456', '2024-01-01 00:30:00', 15),
    (2, 1, '2024-01-01 00:00:00.123456', NULL, 5),
    (3, 2, '2024-01-01 00:00:00.123456', '2024-01-01 00:30:00', 10);
SET LOCAL ROLE drive_cost_writer;
DO $$
DECLARE t constant bigint := 1704067200123456;
BEGIN
    ASSERT NOT has_any_column_privilege('public.charging_processes', 'SELECT,UPDATE,INSERT');
    ASSERT NOT has_table_privilege('public.charging_processes', 'DELETE');
    ASSERT NOT has_schema_privilege('private', 'USAGE');
    ASSERT NOT has_schema_privilege('atrium_mobile', 'USAGE');
    ASSERT NOT has_function_privilege('drive_reader', 'atrium_cost.save(integer,bigint,bigint,integer)', 'EXECUTE');
    ASSERT NOT has_column_privilege('drive_cost_owner', 'public.charging_processes', 'end_date', 'UPDATE');
    ASSERT NOT atrium_cost.save(2, t, NULL, 500);
    ASSERT NOT atrium_cost.save(3, t, NULL, 500);
    ASSERT NOT atrium_cost.save(1, t + 1, NULL, 500);
    ASSERT NOT atrium_cost.save(1, t, NULL, -1);
    ASSERT NOT atrium_cost.save(1, t, NULL, 1000000);
    ASSERT NOT atrium_cost.save(1, t, 0, 500);
    ASSERT atrium_cost.save(1, t, NULL, 0);
    ASSERT NOT atrium_cost.save(1, t, NULL, 1029);
    ASSERT atrium_cost.save(1, t, 0, 1029);
    ASSERT NOT atrium_cost.save(1, t, 0, 2059);
END $$;
RESET ROLE;
DO $$ BEGIN
    ASSERT (SELECT cost = 10.29 AND charge_energy_added = 15 FROM charging_processes WHERE id = 1);
    ASSERT (SELECT count(cost) FROM charging_processes) = 1;
    ASSERT (SELECT (payload->'totals'->>'cost')::numeric FROM atrium_mobile.snapshot) = 10.29;
END $$;
UPDATE car_settings SET enabled = true;
DO $$ BEGIN ASSERT NOT atrium_cost.save(1, 1704067200123456, 1029, 5); END $$;
ROLLBACK;
