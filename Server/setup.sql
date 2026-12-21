-- One-time enrollment. Neither role owns telemetry or has access to the private schema.
BEGIN;
SET LOCAL lock_timeout = '2s';
CREATE ROLE drive_view_owner NOLOGIN;
CREATE ROLE drive_reader NOLOGIN CONNECTION LIMIT 3;
ALTER ROLE drive_reader SET default_transaction_read_only = on;
ALTER ROLE drive_reader SET statement_timeout = '4s';
ALTER ROLE drive_reader SET search_path = pg_catalog;
GRANT USAGE ON SCHEMA public TO drive_view_owner;
GRANT SELECT (id, settings_id) ON public.cars TO drive_view_owner;
GRANT SELECT (id, enabled) ON public.car_settings TO drive_view_owner;
GRANT SELECT (unit_of_length) ON public.settings TO drive_view_owner;
GRANT SELECT (car_id, state, start_date, end_date) ON public.states TO drive_view_owner;
GRANT SELECT (car_id, date, battery_level, rated_battery_range_km) ON public.positions TO drive_view_owner;
GRANT SELECT (car_id, start_date, end_date, distance) ON public.drives TO drive_view_owner;
GRANT SELECT (id, car_id, start_date, end_date, charge_energy_added, start_battery_level, end_battery_level)
    ON public.charging_processes TO drive_view_owner;
GRANT SELECT (charging_process_id, date, battery_level, rated_battery_range_km, charger_power, charge_energy_added)
    ON public.charges TO drive_view_owner;
GRANT SELECT (efficiency) ON public.cars TO drive_view_owner;
GRANT SELECT (preferred_range, unit_of_temperature, unit_of_pressure) ON public.settings TO drive_view_owner;
GRANT SELECT (id, drive_id, power, ideal_battery_range_km, est_battery_range_km, inside_temp, outside_temp, odometer, speed,
              tpms_pressure_fl, tpms_pressure_fr, tpms_pressure_rl, tpms_pressure_rr)
    ON public.positions TO drive_view_owner;
GRANT SELECT (id, start_ideal_range_km, end_ideal_range_km, start_rated_range_km, end_rated_range_km,
              speed_max, ascent, descent, outside_temp_avg) ON public.drives TO drive_view_owner;
GRANT SELECT (charge_energy_used, cost, outside_temp_avg, end_ideal_range_km, end_rated_range_km)
    ON public.charging_processes TO drive_view_owner;
CREATE SCHEMA atrium_mobile AUTHORIZATION drive_view_owner;
SET LOCAL ROLE drive_view_owner;
\ir snapshot.sql
GRANT USAGE ON SCHEMA atrium_mobile TO drive_reader;
GRANT SELECT ON atrium_mobile.snapshot, atrium_mobile.archive_scope, atrium_mobile.archive, atrium_mobile.archive_pages TO drive_reader;
RESET ROLE;
-- A PUBLIC grant on an older installation would also apply to the new reader.
DO $guard$
BEGIN
    IF has_schema_privilege('drive_reader', 'private', 'USAGE')
       OR has_schema_privilege('drive_reader', 'public', 'CREATE')
       OR has_column_privilege('drive_view_owner', 'public.cars', 'vin', 'SELECT')
       OR has_column_privilege('drive_view_owner', 'public.positions', 'latitude', 'SELECT')
       OR has_column_privilege('drive_view_owner', 'public.positions', 'longitude', 'SELECT')
       OR EXISTS (
           SELECT FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
           WHERE n.nspname IN ('public', 'private') AND c.relkind IN ('r', 'v', 'm', 'p', 'f')
             AND (has_any_column_privilege('drive_reader', c.oid, 'SELECT,INSERT,UPDATE,REFERENCES')
                  OR has_table_privilege('drive_reader', c.oid, 'DELETE,TRUNCATE,TRIGGER'))
       ) THEN
        RAISE EXCEPTION 'Unexpected inherited privileges. Review PUBLIC grants before installing.';
    END IF;
END $guard$;
COMMIT;
