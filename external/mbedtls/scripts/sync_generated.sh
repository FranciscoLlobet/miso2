#!/usr/bin/env bash
# Regenerate upstream Mbed TLS 4.x / TF-PSA-Crypto auto-generated sources into
# external/mbedtls/generated/ so `zig build` remains self-contained without
# requiring Perl, Python, Jinja2, or jsonschema at build time.
#
# Re-run this script whenever the `external/mbedtls/mbedtls` submodule is updated.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PKG_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
MBEDTLS_DIR="${PKG_DIR}/mbedtls"
TF_PSA_DIR="${MBEDTLS_DIR}/tf-psa-crypto"
GEN_MBEDTLS="${PKG_DIR}/generated/mbedtls"
GEN_TF_PSA="${PKG_DIR}/generated/tf-psa-crypto"

mkdir -p "${GEN_MBEDTLS}" "${GEN_TF_PSA}"

(
    cd "${MBEDTLS_DIR}"
    perl scripts/generate_errors.pl \
        tf-psa-crypto/drivers/builtin/include/mbedtls \
        include/mbedtls \
        scripts/data_files \
        "${GEN_MBEDTLS}/error.c"
    perl scripts/generate_features.pl \
        include/mbedtls \
        scripts/data_files \
        "${GEN_MBEDTLS}/version_features.c"
    python3 framework/scripts/generate_ssl_debug_helpers.py \
        --mbedtls-root . \
        "${GEN_MBEDTLS}"
    python3 scripts/generate_config_checks.py "${GEN_MBEDTLS}"
)

(
    cd "${TF_PSA_DIR}"
    python3 scripts/generate_config_checks.py "${GEN_TF_PSA}"
    uv run --with jinja2 --with jsonschema \
        python3 scripts/generate_driver_wrappers.py "${GEN_TF_PSA}"
)

echo "Regenerated Mbed TLS and TF-PSA-Crypto files in ${PKG_DIR}/generated"
