#!/bin/sh
set -eu

: "${IONOS_CREDENTIALS:?IONOS_CREDENTIALS is required}"
: "${IONOS_DOMAINS:?IONOS_DOMAINS is required}"
: "${IONOS_PROPAGATION:?IONOS_PROPAGATION is required}"
: "${IONOS_EMAIL:?IONOS_EMAIL is required}"

IONOS_KEY_TYPE="${IONOS_KEY_TYPE:-ecdsa}"
IONOS_ELLIPTIC_CURVE="${IONOS_ELLIPTIC_CURVE:-secp384r1}"
IONOS_RSA_KEY_SIZE="${IONOS_RSA_KEY_SIZE:-4096}"

case "${IONOS_KEY_TYPE}" in
    ecdsa|rsa) ;;
    *)
        echo "Invalid IONOS_KEY_TYPE: ${IONOS_KEY_TYPE} (expected ecdsa or rsa)" >&2
        exit 1
        ;;
esac

case "${IONOS_ELLIPTIC_CURVE}" in
    secp256r1|secp384r1|secp521r1) ;;
    *)
        echo "Invalid IONOS_ELLIPTIC_CURVE: ${IONOS_ELLIPTIC_CURVE} (expected secp256r1, secp384r1, or secp521r1)" >&2
        exit 1
        ;;
esac

case "${IONOS_RSA_KEY_SIZE}" in
    2048|3072|4096) ;;
    *)
        echo "Invalid IONOS_RSA_KEY_SIZE: ${IONOS_RSA_KEY_SIZE} (expected 2048, 3072, or 4096)" >&2
        exit 1
        ;;
esac

if [ ! -r "${IONOS_CREDENTIALS}" ]; then
    echo "IONOS credentials file is not readable: ${IONOS_CREDENTIALS}" >&2
    exit 1
fi

set -- \
    /usr/local/bin/certbot certonly \
    --config-dir "${CERTBOT_CONFIG_DIR}" \
    --logs-dir "${CERTBOT_LOGS_DIR}" \
    --work-dir "${CERTBOT_WORK_DIR}" \
    --authenticator dns-ionos \
    --dns-ionos-credentials "${IONOS_CREDENTIALS}" \
    --dns-ionos-propagation-seconds "${IONOS_PROPAGATION}" \
    --non-interactive \
    --keep-until-expiring \
    --expand \
    --agree-tos \
    --email "${IONOS_EMAIL}" \
    --key-type "${IONOS_KEY_TYPE}"

if [ "${IONOS_KEY_TYPE}" = "ecdsa" ]; then
    set -- "$@" --elliptic-curve "${IONOS_ELLIPTIC_CURVE}"
    requested_key_desc="ecdsa/${IONOS_ELLIPTIC_CURVE}"
else
    set -- "$@" --rsa-key-size "${IONOS_RSA_KEY_SIZE}"
    requested_key_desc="rsa/${IONOS_RSA_KEY_SIZE}"
fi

domain_count=0
first_domain=""
old_ifs=${IFS}
IFS=,
set -f
for domain in ${IONOS_DOMAINS}; do
    case "${domain}" in
        ""|-*|*[!A-Za-z0-9._*-]*)
            echo "Invalid domain in IONOS_DOMAINS: ${domain}" >&2
            exit 1
            ;;
    esac

    if [ -z "${first_domain}" ]; then
        first_domain=${domain#\*.}
    fi
    set -- "$@" -d "${domain}"
    domain_count=$((domain_count + 1))
done
set +f
IFS=${old_ifs}

if [ "${domain_count}" -eq 0 ]; then
    echo "IONOS_DOMAINS does not contain a domain" >&2
    exit 1
fi

# IONOS_ARGS is retained for backwards compatibility. It is parsed as
# whitespace-separated arguments; shell evaluation and pathname expansion are
# intentionally disabled.
has_custom_cert_name=0
lineage_name="${first_domain}"
if [ -n "${IONOS_ARGS:-}" ]; then
    set -f
    # shellcheck disable=SC2086
    set -- "$@" ${IONOS_ARGS}
    set +f

    expect_cert_name=0
    set -f
    # shellcheck disable=SC2086
    for arg in ${IONOS_ARGS}; do
        if [ "${expect_cert_name}" -eq 1 ]; then
            lineage_name="${arg}"
            expect_cert_name=0
            continue
        fi
        case "${arg}" in
            --cert-name)
                has_custom_cert_name=1
                expect_cert_name=1
                ;;
            --cert-name=*)
                has_custom_cert_name=1
                lineage_name="${arg#--cert-name=}"
                ;;
        esac
    done
    set +f
    if [ "${expect_cert_name}" -eq 1 ]; then
        has_custom_cert_name=1
        lineage_name=""
    fi
fi

# Certbot keeps the existing key algorithm across routine renewals even when
# --key-type / --elliptic-curve / --rsa-key-size change. Compare the live cert
# and force a one-time renewal when it does not match the requested parameters.
cert_file=""
if [ -n "${lineage_name}" ]; then
    cert_file="${CERTBOT_LIVE_DIR}/${lineage_name}/cert.pem"
fi
if [ -n "${cert_file}" ] && [ -r "${cert_file}" ] && { [ "${has_custom_cert_name}" -eq 0 ] || [ -n "${lineage_name}" ]; }; then
    check_rc=0
    python - "${cert_file}" "${IONOS_KEY_TYPE}" "${IONOS_ELLIPTIC_CURVE}" "${IONOS_RSA_KEY_SIZE}" <<'PY' || check_rc=$?
import sys
from cryptography import x509
from cryptography.hazmat.primitives.asymmetric import ec, rsa

cert_path, want_type, want_curve, want_rsa_bits = sys.argv[1:5]
with open(cert_path, "rb") as fh:
    cert = x509.load_pem_x509_certificate(fh.read())
pub = cert.public_key()
if want_type == "ecdsa":
    ok = isinstance(pub, ec.EllipticCurvePublicKey) and pub.curve.name == want_curve
else:
    ok = isinstance(pub, rsa.RSAPublicKey) and pub.key_size == int(want_rsa_bits)
sys.exit(0 if ok else 2)
PY
    if [ "${check_rc}" -eq 2 ]; then
        echo "Existing certificate for ${lineage_name} does not match requested key parameters (${requested_key_desc}); forcing one-time renewal" >&2
        set -- "$@" --force-renewal --new-key
        if [ "${has_custom_cert_name}" -eq 0 ]; then
            set -- "$@" --cert-name "${lineage_name}"
        fi
    elif [ "${check_rc}" -ne 0 ]; then
        echo "Warning: unable to inspect existing certificate ${cert_file} (exit ${check_rc}); skipping automatic key-type renewal" >&2
    fi
fi

exec "$@"
