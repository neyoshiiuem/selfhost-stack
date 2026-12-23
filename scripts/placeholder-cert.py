"""Write a 2-day self-signed certificate into /tls if none exists yet.

Runs inside the certbot container (see init-tls.sh), which already ships
Python and the `cryptography` package, so no extra image or openssl is needed.
"""

import datetime
import os
import sys

from cryptography import x509
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec
from cryptography.x509.oid import NameOID

TLS_DIR = os.environ.get("TLS_DIR", "/tls")
NGINX_UID = 101  # nginx-unprivileged runs as this user
cert_path = os.path.join(TLS_DIR, "fullchain.pem")
key_path = os.path.join(TLS_DIR, "privkey.pem")

if os.path.exists(cert_path) and os.path.getsize(cert_path) > 0:
    print(f"{cert_path} already present, leaving it alone")
    sys.exit(0)

key = ec.generate_private_key(ec.SECP256R1())
name = x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, "placeholder.invalid")])
now = datetime.datetime.now(datetime.timezone.utc)
cert = (
    x509.CertificateBuilder()
    .subject_name(name)
    .issuer_name(name)
    .public_key(key.public_key())
    .serial_number(x509.random_serial_number())
    .not_valid_before(now - datetime.timedelta(minutes=5))
    .not_valid_after(now + datetime.timedelta(days=2))
    .sign(key, hashes.SHA256())
)

os.umask(0o077)
with open(key_path, "wb") as f:
    f.write(
        key.private_bytes(
            serialization.Encoding.PEM,
            serialization.PrivateFormat.PKCS8,
            serialization.NoEncryption(),
        )
    )
with open(cert_path, "wb") as f:
    f.write(cert.public_bytes(serialization.Encoding.PEM))

if os.geteuid() == 0:
    for p in (key_path, cert_path):
        os.chown(p, NGINX_UID, NGINX_UID)
print(f"wrote placeholder certificate to {TLS_DIR}")
