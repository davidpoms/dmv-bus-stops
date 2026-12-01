\set ON_ERROR_STOP on
BEGIN READ ONLY;
SET LOCAL search_path = pg_catalog, pg_temp;
SET LOCAL statement_timeout = '5s';

DO $vectors$
DECLARE
    signature bytea := decode(
        'e5564300c360ac729086e2cc806e828a84877f1eb8e5d974d873e06522490155'
        '5fb8821590a33bacc61e39701cf9b46bd25bf5f0595bbe24655141438e7a100b', 'hex');
    public_key bytea := decode('d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a', 'hex');
    wrong_key bytea := decode('3d4017c3e843895a92b70aa74d1b7ebc9c982ccf2ec4968cc0cd55f12af4660c', 'hex');
    message bytea := decode('', 'hex');
BEGIN
    PERFORM 1
    FROM pg_extension e
    JOIN pg_namespace n ON n.oid = e.extnamespace
    JOIN pg_proc p ON p.pronamespace = n.oid
    JOIN pg_language l ON l.oid = p.prolang
    JOIN pg_depend d ON d.classid = 'pg_proc'::regclass AND d.objid = p.oid
        AND d.refclassid = 'pg_extension'::regclass AND d.refobjid = e.oid AND d.deptype = 'e'
    WHERE e.extname = 'pgsodium' AND e.extversion = '3.1.8'
      AND n.nspname = 'pgsodium'
      AND p.oid = to_regprocedure('pgsodium.crypto_sign_verify_detached(bytea,bytea,bytea)')
      AND p.probin = '$libdir/pgsodium' AND p.prosrc = 'pgsodium_crypto_sign_verify_detached'
      AND l.lanname = 'c' AND p.prorettype = 'boolean'::regtype AND NOT p.prosecdef;
    IF NOT FOUND THEN RAISE EXCEPTION 'ed25519_unexpected_version_or_native_entry'; END IF;

    IF pgsodium.crypto_sign_verify_detached(signature, message, wrong_key) IS DISTINCT FROM false
       OR pgsodium.crypto_sign_verify_detached(set_byte(signature, 0, 0), message, public_key)
          IS DISTINCT FROM false THEN
        RAISE EXCEPTION 'ed25519_wrong_key_or_tampered_signature_accepted';
    END IF;
    -- 3.1.8 upstream checks the public-key length, but its C source lacks a
    -- detached-signature length check. Test malformed signature lengths at the
    -- successor SQL boundary before invoking this native function.
    BEGIN
        PERFORM pgsodium.crypto_sign_verify_detached(signature, message, substring(public_key FOR 31));
        RAISE EXCEPTION 'ed25519_short_public_key_accepted';
    EXCEPTION WHEN data_exception THEN
        NULL;
    END;
END
$vectors$;
\ir postgres_issuance_ed25519_preflight_v1.sql
ROLLBACK;
\echo PASS POSTGRES_ED25519_3_1_8_VECTORS
