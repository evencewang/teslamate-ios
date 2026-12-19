-- Optional, one-time enrollment. No cost permissions are granted to the snapshot reader.
BEGIN;
SET LOCAL lock_timeout = '2s';
CREATE ROLE drive_cost_owner NOLOGIN;
CREATE ROLE drive_cost_writer NOLOGIN CONNECTION LIMIT 2;
ALTER ROLE drive_cost_writer SET statement_timeout = '4s';
ALTER ROLE drive_cost_writer SET search_path = pg_catalog;
GRANT USAGE ON SCHEMA public TO drive_cost_owner;
GRANT SELECT (id, settings_id) ON public.cars TO drive_cost_owner;
GRANT SELECT (id, enabled) ON public.car_settings TO drive_cost_owner;
GRANT SELECT (id, car_id, start_date, end_date, cost), UPDATE (cost)
    ON public.charging_processes TO drive_cost_owner;
CREATE SCHEMA atrium_cost AUTHORIZATION drive_cost_owner;
SET LOCAL ROLE drive_cost_owner;
CREATE FUNCTION atrium_cost.save(charge_id integer, start_micros bigint, previous_cents bigint, total_cents integer)
RETURNS boolean
LANGUAGE sql SECURITY DEFINER SET search_path = pg_catalog, pg_temp
BEGIN ATOMIC
    WITH saved AS (
        UPDATE public.charging_processes AS p
        SET cost = total_cents::numeric / 100
        WHERE p.id = charge_id AND charge_id > 0 AND total_cents BETWEEN 0 AND 999999
          AND p.end_date >= p.start_date AND p.end_date <= now() AT TIME ZONE 'UTC'
          AND extract(epoch FROM p.start_date) * 1000000 = start_micros
          AND p.cost * 100 IS NOT DISTINCT FROM previous_cents
          AND p.car_id = (
              SELECT min(c.id) FROM public.cars c JOIN public.car_settings s ON s.id = c.settings_id
              WHERE s.enabled HAVING count(*) = 1
          )
        RETURNING cost
    )
    SELECT EXISTS (SELECT FROM saved WHERE cost * 100 = total_cents);
END;
REVOKE ALL ON FUNCTION atrium_cost.save(integer, bigint, bigint, integer) FROM PUBLIC;
GRANT USAGE ON SCHEMA atrium_cost TO drive_cost_writer;
GRANT EXECUTE ON FUNCTION atrium_cost.save(integer, bigint, bigint, integer) TO drive_cost_writer;
RESET ROLE;
DO $guard$
BEGIN
    IF has_schema_privilege('drive_cost_writer', 'private', 'USAGE')
       OR has_schema_privilege('drive_cost_writer', 'public', 'CREATE')
       OR has_function_privilege('drive_reader', 'atrium_cost.save(integer,bigint,bigint,integer)', 'EXECUTE')
       OR has_any_column_privilege('drive_reader', 'public.charging_processes', 'UPDATE')
       OR EXISTS (
           SELECT FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
           WHERE n.nspname IN ('public', 'private', 'atrium_mobile') AND c.relkind IN ('r', 'v', 'm', 'p', 'f')
             AND (has_any_column_privilege('drive_cost_writer', c.oid, 'SELECT,INSERT,UPDATE,REFERENCES')
                  OR has_table_privilege('drive_cost_writer', c.oid, 'DELETE,TRUNCATE,TRIGGER'))
       ) THEN
        RAISE EXCEPTION 'Unexpected inherited cost permissions. Review PUBLIC grants before installing.';
    END IF;
END $guard$;
COMMIT;
