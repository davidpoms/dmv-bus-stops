#!/usr/bin/env bash
set -euo pipefail
umask 077

[[ "$(uname -s)" == Linux && "$(uname -m)" == x86_64 && "$EUID" != 0 ]]
for program in curl sha256sum tar unzip make gcc bison flex perl; do
    command -v "$program" >/dev/null
done

operator="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
work="$(mktemp -d)"
prefix="$work/install"
socket_dir="$work/socket"
mkdir -p "$socket_dir"
cleanup() {
    if [[ -f "$work/db/postmaster.pid" ]]; then
        "$prefix/bin/pg_ctl" -D "$work/db" -m fast -w stop
    fi
}
trap cleanup EXIT
cd "$work"

fetch() {
    local name="$1" url="$2" digest="$3"
    curl --fail --silent --show-error --location --proto '=https' --max-time 120 -o "$name" "$url"
    printf '%s  %s\n' "$digest" "$name" | sha256sum --strict -c -
}
fetch postgresql-17.12.tar.bz2 https://ftp.postgresql.org/pub/source/v17.12/postgresql-17.12.tar.bz2 \
    9cf136a703d8ee2f83465c43be4e9e8e7930c82b0bfba13be7e2537be769ac55
fetch libsodium-1.0.22.tar.gz https://download.libsodium.org/libsodium/releases/libsodium-1.0.22.tar.gz \
    adbdd8f16149e81ac6078a03aca6fc03b592b89ef7b5ed83841c086191be3349
fetch pgsodium-3.1.8.zip https://api.pgxn.org/dist/pgsodium/3.1.8/pgsodium-3.1.8.zip \
    1060070a83c9160445393c7612bc1179f769f8578e4ca08231e545247819a79a
tar -xf postgresql-17.12.tar.bz2
tar -xf libsodium-1.0.22.tar.gz
unzip -q pgsodium-3.1.8.zip
jobs="${DMV_CI_BUILD_JOBS:-2}"
(
    cd libsodium-1.0.22
    ./configure --prefix="$prefix" --libdir="$prefix/lib"
    make -j "$jobs"
    make check
    make install
)
(
    cd postgresql-17.12
    ./configure --prefix="$prefix" --without-icu --without-readline --without-zlib
    make -j "$jobs"
    make install
)
export LD_LIBRARY_PATH="$prefix/lib"
make -C pgsodium-3.1.8 -j "$jobs" PG_CONFIG="$prefix/bin/pg_config" \
    CPPFLAGS="-I$prefix/include" LDFLAGS="-L$prefix/lib"
make -C pgsodium-3.1.8 PG_CONFIG="$prefix/bin/pg_config" install
native="$("$prefix/bin/pg_config" --pkglibdir)/pgsodium.so"
ldd "$native"
sha256sum "$native"

"$prefix/bin/initdb" -D "$work/db" --auth-local=peer --auth-host=reject --no-locale --encoding=UTF8
"$prefix/bin/pg_ctl" -D "$work/db" -l "$work/postgres.log" \
    -o "-c listen_addresses='' -c unix_socket_directories=$socket_dir" -w start
psql() {
    "$prefix/bin/psql" -X -w -h "$socket_dir" -d postgres -v ON_ERROR_STOP=1 "$@"
}
psql -c "CREATE EXTENSION pgsodium VERSION '3.1.8'"
psql -f "$operator/postgres_ed25519_capability_report_v1.sql"
psql -f "$operator/postgres_ed25519_vectors_v1.sql"
psql -f "$operator/../../tests/fixtures/postgres_ed25519_guard_v1.sql"
psql -c 'DROP EXTENSION pgsodium RESTRICT'
if psql -f "$operator/postgres_ed25519_vectors_v1.sql" >"$work/removed.log" 2>&1; then
    echo 'Vectors unexpectedly passed after extension removal' >&2
    exit 1
fi
grep -F 'ed25519_unexpected_version_or_native_entry' "$work/removed.log"
printf 'PASS LOCAL_ED25519_NATIVE_EXTENSION_AND_REMOVAL\n'
