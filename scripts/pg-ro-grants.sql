-- SELECT on the tables and sequences that already exist, for every read-only role <schema>_ro
-- (make pg-ro-grants). New objects get it from the default privileges in config/postgres/cluster.yaml;
-- these grants are data: a database created before the role, or a restore taken without privileges,
-- needs them once. Idempotent; run as the superuser in the apps' database.
DO $$
DECLARE
  s text;
BEGIN
  FOR s IN
    SELECT n.nspname FROM pg_namespace n JOIN pg_roles r ON r.rolname = n.nspname || '_ro' ORDER BY 1
  LOOP
    EXECUTE format('GRANT SELECT ON ALL TABLES IN SCHEMA %I TO %I', s, s || '_ro');
    EXECUTE format('GRANT SELECT ON ALL SEQUENCES IN SCHEMA %I TO %I', s, s || '_ro');
    RAISE NOTICE 'granted SELECT in schema % to %', s, s || '_ro';
  END LOOP;
END $$;
