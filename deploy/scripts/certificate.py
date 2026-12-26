"""Generate a per-device self-signed ECDSA P-256 TLS certificate for ld-endgame."""
import datetime as dt
import os
from pathlib import Path
import socket
from cryptography import x509
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec
from cryptography.x509.oid import ExtendedKeyUsageOID, NameOID


def generate_certificate(root, *, hostname=None, earliest_timestamp=None):
    root = Path(root)
    root.mkdir(parents=True, exist_ok=True)
    host = (hostname or socket.gethostname() or 'ldendgame').strip().lower().split('.')[0] or 'ldendgame'
    dns_names = []
    for candidate in (host, f'{host}.local', 'ldendgame', 'ldendgame.local'):
        if candidate not in dns_names:
            dns_names.append(candidate)
    key = ec.generate_private_key(ec.SECP256R1())
    name = x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, host)])
    now = dt.datetime.now(dt.timezone.utc)
    if earliest_timestamp is not None:
        now = max(now, dt.datetime.fromtimestamp(earliest_timestamp, dt.timezone.utc))
    cert = (
        x509.CertificateBuilder()
        .subject_name(name)
        .issuer_name(name)
        .public_key(key.public_key())
        .serial_number(x509.random_serial_number())
        .not_valid_before(now - dt.timedelta(days=1))
        .not_valid_after(now + dt.timedelta(days=3650))
        .add_extension(
            x509.SubjectAlternativeName([x509.DNSName(n) for n in dns_names]),
            False,
        )
        .add_extension(x509.BasicConstraints(ca=False, path_length=None), True)
        .add_extension(x509.KeyUsage(True, False, False, False, False, False, False, False, False), True)
        .add_extension(x509.ExtendedKeyUsage([ExtendedKeyUsageOID.SERVER_AUTH]), False)
        .sign(key, hashes.SHA256())
    )
    with (root / 'dashboard.key').open('xb') as dest:
        os.fchmod(dest.fileno(), 0o600)
        dest.write(
            key.private_bytes(
                serialization.Encoding.PEM,
                serialization.PrivateFormat.PKCS8,
                serialization.NoEncryption(),
            )
        )
    (root / 'dashboard.crt').write_bytes(cert.public_bytes(serialization.Encoding.PEM))


if __name__ == '__main__':
    os.umask(0o077)
    generate_certificate(Path('/etc/ld-endgame'))
