-- Run against an existing Atrium Drive installation. Keep the reader, credentials and view grants.
BEGIN;
SET LOCAL lock_timeout = '2s';
DO $guard$
BEGIN
    IF (SELECT rolcanlogin OR rolsuper FROM pg_roles WHERE rolname = 'drive_view_owner')
       OR (SELECT relowner <> 'drive_view_owner'::regrole FROM pg_class WHERE oid = 'atrium_mobile.snapshot'::regclass)
       OR has_schema_privilege('drive_reader', 'private', 'USAGE')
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
        RAISE EXCEPTION 'Unexpected owner or inherited privileges. Review roles before upgrading.';
    END IF;
END $guard$;
GRANT SELECT (efficiency) ON public.cars TO drive_view_owner;
GRANT SELECT (preferred_range, unit_of_temperature, unit_of_pressure) ON public.settings TO drive_view_owner;
GRANT SELECT (id, drive_id, power, ideal_battery_range_km, est_battery_range_km, inside_temp, outside_temp, odometer, speed,
              tpms_pressure_fl, tpms_pressure_fr, tpms_pressure_rl, tpms_pressure_rr)
    ON public.positions TO drive_view_owner;
GRANT SELECT (id, start_ideal_range_km, end_ideal_range_km, start_rated_range_km, end_rated_range_km,
              speed_max, ascent, descent, outside_temp_avg) ON public.drives TO drive_view_owner;
GRANT SELECT (charge_energy_used, cost, outside_temp_avg, end_ideal_range_km, end_rated_range_km)
    ON public.charging_processes TO drive_view_owner;
SET LOCAL ROLE drive_view_owner;
\ir snapshot.sql
GRANT SELECT ON atrium_mobile.archive_scope, atrium_mobile.archive, atrium_mobile.archive_pages TO drive_reader;
COMMIT;
