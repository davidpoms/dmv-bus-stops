-- Read-only prerequisite for an in-database issuance entry point.
DO $$
DECLARE available oid;
DECLARE message bytea := decode('', 'hex');
DECLARE public_key bytea := decode(
    'd75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a', 'hex');
DECLARE signature bytea := decode(
    'e5564300c360ac729086e2cc806e828a84877f1eb8e5d974d873e06522490155'
    '5fb8821590a33bacc61e39701cf9b46bd25bf5f0595bbe24655141438e7a100b', 'hex');
DECLARE valid boolean;
DECLARE tampered boolean;
BEGIN
    SELECT p.oid INTO available
    FROM pg_catalog.pg_proc p
    JOIN pg_catalog.pg_depend d ON d.classid = 'pg_catalog.pg_proc'::regclass
        AND d.objid = p.oid AND d.deptype = 'e'
        AND d.refclassid = 'pg_catalog.pg_extension'::regclass
    JOIN pg_catalog.pg_extension e ON e.oid = d.refobjid
    JOIN pg_catalog.pg_language l ON l.oid = p.prolang
    WHERE e.extname = 'pgsodium' AND l.lanname = 'c'
      AND p.oid = pg_catalog.to_regprocedure('pgsodium.crypto_sign_verify_detached(bytea,bytea,bytea)')
      AND p.prorettype = 'pg_catalog.bool'::regtype;
    IF available IS NULL THEN
        RAISE EXCEPTION 'issuance_ed25519_extension_unavailable';
    END IF;
    -- RFC 8032 test 1, followed by the same signature over a different message.
    EXECUTE 'SELECT pgsodium.crypto_sign_verify_detached($1,$2,$3),
                    pgsodium.crypto_sign_verify_detached($1,$2 || pg_catalog.decode(''00'', ''hex''),$3)'
        INTO valid, tampered USING signature, message, public_key;
    IF valid IS DISTINCT FROM true OR tampered IS DISTINCT FROM false THEN
        RAISE EXCEPTION 'issuance_ed25519_known_vector_failed';
    END IF;
END
$$;
