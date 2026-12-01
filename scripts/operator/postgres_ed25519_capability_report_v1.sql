\set ON_ERROR_STOP on
BEGIN READ ONLY;
SET LOCAL search_path = pg_catalog, pg_temp;
SET LOCAL statement_timeout = '5s';

SELECT current_setting('server_version_num') AS server_version_num;
SELECT name, default_version, installed_version
FROM pg_catalog.pg_available_extensions
WHERE name IN ('pgsodium', 'pgcrypto', 'pg_tle')
ORDER BY name;

SELECT e.extversion, n.nspname AS function_schema,
       pg_catalog.pg_get_userbyid(e.extowner) AS extension_owner,
       pg_catalog.pg_get_userbyid(n.nspowner) AS schema_owner,
       pg_catalog.pg_get_userbyid(p.proowner) AS function_owner,
       l.lanname, p.prosecdef AS security_definer,
       pg_catalog.has_schema_privilege(n.oid, 'USAGE') AS caller_schema_usage,
       pg_catalog.has_function_privilege(p.oid, 'EXECUTE') AS caller_function_execute
FROM pg_catalog.pg_proc p
JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
JOIN pg_catalog.pg_language l ON l.oid = p.prolang
JOIN pg_catalog.pg_depend d ON d.classid = 'pg_catalog.pg_proc'::regclass
    AND d.objid = p.oid AND d.deptype = 'e'
    AND d.refclassid = 'pg_catalog.pg_extension'::regclass
JOIN pg_catalog.pg_extension e ON e.oid = d.refobjid
WHERE e.extname = 'pgsodium'
  AND p.oid = pg_catalog.to_regprocedure('pgsodium.crypto_sign_verify_detached(bytea,bytea,bytea)');

\ir postgres_issuance_ed25519_preflight_v1.sql
ROLLBACK;
