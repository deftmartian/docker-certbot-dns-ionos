#!/bin/sh
set -eu

image=${1:-docker-certbot-dns-ionos:test}
container_runtime=${CONTAINER_RUNTIME:-docker}
expected_uid=${EXPECTED_UID:-1000}
expected_gid=${EXPECTED_GID:-${expected_uid}}
container_name="certbot-ionos-smoke-${SMOKE_ID:-$$}"
test_dir=$(mktemp -d)
certbot_dir="${test_dir}/certbot"
secrets_dir="${test_dir}/secrets"

cleanup() {
    "${container_runtime}" rm -f "${container_name}" >/dev/null 2>&1 || true

    restore_uid=$(id -u)
    restore_gid=$(id -g)
    if [ "${container_runtime}" = "podman" ] && \
        [ "$(podman info --format '{{.Host.Security.Rootless}}')" = "true" ]; then
        restore_uid=0
        restore_gid=0
    fi

    "${container_runtime}" run --rm \
        --entrypoint chown \
        --volume "${test_dir}:/cleanup:Z" \
        "${image}" \
        -R "${restore_uid}:${restore_gid}" /cleanup >/dev/null 2>&1 || true
    rm -rf "${test_dir}"
}
trap cleanup EXIT INT TERM

mkdir -p "${certbot_dir}" "${secrets_dir}"
cat > "${secrets_dir}/ionos.ini" <<'EOF'
dns_ionos_prefix = smoke-test
dns_ionos_secret = smoke-test
dns_ionos_endpoint = https://api.hosting.ionos.com
EOF
# This is fake test data. Production credentials should instead be mode 0600
# and owned by the configured certbot UID.
chmod 0755 "${secrets_dir}"
chmod 0644 "${secrets_dir}/ionos.ini"

"${container_runtime}" run --detach \
    --name "${container_name}" \
    --env IONOS_CREDENTIALS=/certbot/etc/letsencrypt/.secrets/ionos.ini \
    --env 'IONOS_CRONTAB=0 0 1 1 *' \
    --env IONOS_DOMAINS=smoke-test.example \
    --env IONOS_PROPAGATION=60 \
    --env IONOS_EMAIL=smoke-test@example.com \
    --env USER_UID="${expected_uid}" \
    --env USER_GID="${expected_gid}" \
    --volume "${certbot_dir}:/certbot:Z" \
    --volume "${secrets_dir}:/certbot/etc/letsencrypt/.secrets:ro,Z" \
    "${image}" >/dev/null

sleep 2

if [ "$("${container_runtime}" inspect --format '{{.State.Running}}' "${container_name}")" != "true" ]; then
    echo "container stopped during startup" >&2
    "${container_runtime}" logs "${container_name}" >&2
    exit 1
fi

# The entrypoint prepares the mounted directories as root and then execs the scheduler as USER_UID,
# which can take more than the fixed sleep on a busy runner. Poll PID 1 for up to 30 seconds.
actual_uid=""
for _ in $(seq 1 30); do
    # The awk expression runs inside the container; its $2 is not a shell variable.
    # shellcheck disable=SC2016
    actual_uid=$("${container_runtime}" exec "${container_name}" \
        awk '/^Uid:/{print $2}' /proc/1/status)
    [ "${actual_uid}" = "${expected_uid}" ] && break
    sleep 1
done
if [ "${actual_uid}" != "${expected_uid}" ]; then
    echo "scheduler runs as UID ${actual_uid}; expected ${expected_uid}" >&2
    exit 1
fi

# shellcheck disable=SC2016
actual_gid=$("${container_runtime}" exec "${container_name}" \
    awk '/^Gid:/{print $2}' /proc/1/status)
if [ "${actual_gid}" != "${expected_gid}" ]; then
    echo "scheduler runs as GID ${actual_gid}; expected ${expected_gid}" >&2
    exit 1
fi

image_version=$("${container_runtime}" exec "${container_name}" printenv IMAGE_VERSION)
label_version=$("${container_runtime}" inspect --format \
    '{{ index .Config.Labels "org.opencontainers.image.version" }}' "${container_name}")
if [ "${label_version}" != "${image_version}" ]; then
    echo "image label version ${label_version} does not match runtime version ${image_version}" >&2
    exit 1
fi

if ! "${container_runtime}" exec "${container_name}" python -c \
    'import importlib.metadata, os; from packaging.version import Version; assert Version(importlib.metadata.version("certbot-dns-ionos")) == Version(os.environ["IONOS_VERSION"])'; then
    echo "installed certbot-dns-ionos version does not match IONOS_VERSION" >&2
    exit 1
fi

if ! "${container_runtime}" exec "${container_name}" python -c \
    'import importlib.metadata, os; from packaging.version import Version; assert Version(importlib.metadata.version("cryptography")) == Version(os.environ["CRYPTOGRAPHY_VERSION"])'; then
    echo "installed cryptography version does not match CRYPTOGRAPHY_VERSION" >&2
    exit 1
fi

if ! "${container_runtime}" exec "${container_name}" python -c \
    'import certifi; parts = tuple(int(part) for part in certifi.__version__.split(".")[:3]); assert parts >= (2026, 10, 19), certifi.__version__'; then
    echo "installed certifi is older than 2026.10.19" >&2
    exit 1
fi

ionos_version=$("${container_runtime}" exec "${container_name}" printenv IONOS_VERSION)
if ! "${container_runtime}" logs "${container_name}" 2>&1 | grep -Fq \
    "docker-certbot-dns-ionos ${image_version} started (certbot-dns-ionos ${ionos_version})"; then
    echo "startup log does not identify both image and plugin versions" >&2
    exit 1
fi

cron_lines=$("${container_runtime}" exec "${container_name}" \
    sh -c 'wc -l < /tmp/crontabs/certbot')
if [ "${cron_lines}" -ne 1 ]; then
    echo "expected one cron entry before restart; found ${cron_lines}" >&2
    exit 1
fi

"${container_runtime}" restart "${container_name}" >/dev/null
sleep 2

cron_lines=$("${container_runtime}" exec "${container_name}" \
    sh -c 'wc -l < /tmp/crontabs/certbot')
if [ "${cron_lines}" -ne 1 ]; then
    echo "expected one cron entry after restart; found ${cron_lines}" >&2
    exit 1
fi

if ! "${container_runtime}" exec --user "${expected_uid}:${expected_gid}" \
    "${container_name}" sh -c "ps | grep -q '[s]upercronic'"; then
    echo "supercronic is not visible to the image healthcheck" >&2
    "${container_runtime}" exec "${container_name}" ps >&2 || true
    "${container_runtime}" logs "${container_name}" >&2
    exit 1
fi

if "${container_runtime}" exec --user "${expected_uid}:${expected_gid}" \
    "${container_name}" sh -c \
    'command -v uv >/dev/null 2>&1 || command -v uvx >/dev/null 2>&1 || command -v pip >/dev/null 2>&1 || command -v pip3 >/dev/null 2>&1'; then
    echo "unused uv or pip tooling is present in the runtime image" >&2
    exit 1
fi

if "${container_runtime}" exec --user "${expected_uid}:${expected_gid}" \
    --env IONOS_KEY_TYPE=dsa \
    "${container_name}" /certbot_script.sh >/dev/null 2>&1; then
    echo "certbot_script.sh accepted invalid IONOS_KEY_TYPE=dsa" >&2
    exit 1
fi

if "${container_runtime}" exec --user "${expected_uid}:${expected_gid}" \
    --env IONOS_ELLIPTIC_CURVE=secp192r1 \
    "${container_name}" /certbot_script.sh >/dev/null 2>&1; then
    echo "certbot_script.sh accepted invalid IONOS_ELLIPTIC_CURVE=secp192r1" >&2
    exit 1
fi

if "${container_runtime}" exec --user "${expected_uid}:${expected_gid}" \
    --env IONOS_RSA_KEY_SIZE=1024 \
    "${container_name}" /certbot_script.sh >/dev/null 2>&1; then
    echo "certbot_script.sh accepted invalid IONOS_RSA_KEY_SIZE=1024" >&2
    exit 1
fi

"${container_runtime}" exec -i --user "${expected_uid}:${expected_gid}" \
    "${container_name}" python - <<'PY'
import datetime, os, tempfile
from cryptography import x509
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec, rsa
from cryptography.x509.oid import NameOID

def make_cert(path, key):
    subject = issuer = x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, "smoke-test.example")])
    now = datetime.datetime.now(datetime.timezone.utc)
    cert = (
        x509.CertificateBuilder()
        .subject_name(subject)
        .issuer_name(issuer)
        .public_key(key.public_key())
        .serial_number(x509.random_serial_number())
        .not_valid_before(now - datetime.timedelta(minutes=1))
        .not_valid_after(now + datetime.timedelta(days=1))
        .sign(key, hashes.SHA384())
    )
    with open(path, "wb") as fh:
        fh.write(cert.public_bytes(serialization.Encoding.PEM))

def matches(path, want_type, want_curve, want_rsa_bits):
    with open(path, "rb") as fh:
        pub = x509.load_pem_x509_certificate(fh.read()).public_key()
    if want_type == "ecdsa":
        return isinstance(pub, ec.EllipticCurvePublicKey) and pub.curve.name == want_curve
    return isinstance(pub, rsa.RSAPublicKey) and pub.key_size == int(want_rsa_bits)

with tempfile.TemporaryDirectory() as tmp:
    p256 = os.path.join(tmp, "p256.pem")
    p384 = os.path.join(tmp, "p384.pem")
    r4096 = os.path.join(tmp, "r4096.pem")
    make_cert(p256, ec.generate_private_key(ec.SECP256R1()))
    make_cert(p384, ec.generate_private_key(ec.SECP384R1()))
    make_cert(r4096, rsa.generate_private_key(public_exponent=65537, key_size=4096))

    assert not matches(p256, "ecdsa", "secp384r1", "4096")
    assert matches(p384, "ecdsa", "secp384r1", "4096")
    assert not matches(r4096, "ecdsa", "secp384r1", "4096")
    assert matches(r4096, "rsa", "secp384r1", "4096")
PY

"${container_runtime}" exec --user "${expected_uid}:${expected_gid}" \
    "${container_name}" certbot --version
"${container_runtime}" exec --user "${expected_uid}:${expected_gid}" \
    "${container_name}" certbot plugins | grep -q dns-ionos
"${container_runtime}" exec --user "${expected_uid}:${expected_gid}" \
    "${container_name}" supercronic -version

echo "smoke test passed for ${image}"
