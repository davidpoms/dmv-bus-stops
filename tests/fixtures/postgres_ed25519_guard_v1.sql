-- Synthetic, rollback-only native verification and ACL qualification.
\set ON_ERROR_STOP on
BEGIN;
CREATE ROLE dmv_ed25519_fixture_verifier NOLOGIN;
CREATE ROLE dmv_ed25519_fixture_owner NOLOGIN;
CREATE SCHEMA ed25519_fixture AUTHORIZATION dmv_ed25519_fixture_owner;
REVOKE ALL ON SCHEMA pgsodium FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION pgsodium.crypto_sign_verify_detached(bytea, bytea, bytea) FROM PUBLIC;
GRANT USAGE ON SCHEMA pgsodium TO dmv_ed25519_fixture_owner;
GRANT EXECUTE ON FUNCTION pgsodium.crypto_sign_verify_detached(bytea, bytea, bytea)
    TO dmv_ed25519_fixture_owner;

-- Parsed SQL bodies track the native function as an explicit dependency.
CREATE FUNCTION ed25519_fixture.native_dependency(signature bytea, payload bytea, key bytea)
RETURNS boolean LANGUAGE sql
RETURN pgsodium.crypto_sign_verify_detached(signature, payload, key);
REVOKE ALL ON FUNCTION ed25519_fixture.native_dependency(bytea, bytea, bytea) FROM PUBLIC;
ALTER FUNCTION ed25519_fixture.native_dependency(bytea, bytea, bytea)
    OWNER TO dmv_ed25519_fixture_owner;

DO $restrict$
BEGIN
    DROP EXTENSION pgsodium RESTRICT;
    RAISE EXCEPTION 'ed25519_extension_drop_bypassed_dependency';
EXCEPTION WHEN dependent_objects_still_exist THEN
    NULL;
END
$restrict$;

CREATE FUNCTION ed25519_fixture.verify(signature bytea, payload bytea)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp AS $guard$
BEGIN
    IF octet_length(signature) IS DISTINCT FROM 64
       OR payload IS NULL OR octet_length(payload) > 16384 THEN
        RETURN false;
    END IF;
    RETURN ed25519_fixture.native_dependency(
        signature, payload,
        decode('d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a', 'hex')
    ) IS TRUE;
END
$guard$;
REVOKE ALL ON FUNCTION ed25519_fixture.verify(bytea, bytea) FROM PUBLIC;
ALTER FUNCTION ed25519_fixture.verify(bytea, bytea) OWNER TO dmv_ed25519_fixture_owner;
GRANT USAGE ON SCHEMA ed25519_fixture TO dmv_ed25519_fixture_verifier;
GRANT EXECUTE ON FUNCTION ed25519_fixture.verify(bytea, bytea) TO dmv_ed25519_fixture_verifier;
SET LOCAL ROLE dmv_ed25519_fixture_verifier;

DO $check$
DECLARE
    signature bytea := decode(
        'e5564300c360ac729086e2cc806e828a84877f1eb8e5d974d873e06522490155'
        '5fb8821590a33bacc61e39701cf9b46bd25bf5f0595bbe24655141438e7a100b', 'hex');
    message bytea := decode('', 'hex');
BEGIN
    IF pg_has_role(current_user, 'dmv_ed25519_fixture_owner', 'SET')
       OR has_schema_privilege(current_user, 'pgsodium', 'CREATE')
       OR has_function_privilege(current_user,
            'pgsodium.crypto_sign_verify_detached(bytea,bytea,bytea)', 'EXECUTE')
       OR has_function_privilege(current_user,
            'ed25519_fixture.native_dependency(bytea,bytea,bytea)', 'EXECUTE') THEN
        RAISE EXCEPTION 'ed25519_fixture_excess_privilege';
    END IF;
    IF ed25519_fixture.verify(signature, message) IS DISTINCT FROM true
       OR ed25519_fixture.verify(set_byte(signature, 0, 0), message) IS DISTINCT FROM false
       OR ed25519_fixture.verify(substring(signature FOR 63), message) IS DISTINCT FROM false
       OR ed25519_fixture.verify(signature || message || decode('00', 'hex'), message) IS DISTINCT FROM false
       OR ed25519_fixture.verify(NULL, message) IS DISTINCT FROM false
       OR ed25519_fixture.verify(signature, NULL) IS DISTINCT FROM false
       OR ed25519_fixture.verify(signature, decode(repeat('00', 16385), 'hex')) IS DISTINCT FROM false THEN
        RAISE EXCEPTION 'ed25519_guard_fixture_failed';
    END IF;
    BEGIN
        PERFORM pgsodium.crypto_sign_verify_detached(signature, message, decode(repeat('00', 32), 'hex'));
        RAISE EXCEPTION 'ed25519_raw_verifier_was_callable';
    EXCEPTION WHEN insufficient_privilege THEN
        NULL;
    END;
END
$check$;
ROLLBACK;
\echo PASS ED25519_SYNTHETIC_GUARD_AND_ACL
