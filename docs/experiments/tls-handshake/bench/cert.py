# Copyright (C) 2026 Toit contributors.
import os
from datetime import datetime
from pathlib import Path

from cryptography import x509
from cryptography.hazmat.primitives import hashes
from cryptography.hazmat.primitives import serialization as s
from cryptography.hazmat.primitives.asymmetric import ec

os.umask(0o077)
out = Path("out")
chain = []
issuer = signer = None
for i, cn in enumerate(["Lab CA", "Lab Intermediate", "bench.test"]):
    key = ec.generate_private_key(ec.SECP256R1())
    name = x509.Name([x509.NameAttribute(x509.NameOID.COMMON_NAME, cn)])
    builder = (
        x509.CertificateBuilder()
        .subject_name(name)
        .issuer_name(issuer if i else name)
        .public_key(key.public_key())
        .serial_number(100 + i)
        .not_valid_before(datetime(2025, 1, 1))
        .not_valid_after(datetime(2036, 1, 1))
        .add_extension(x509.BasicConstraints(i < 2, None), True)
        .add_extension(
            x509.KeyUsage(True, False, False, False, False, i < 2, i < 2, False, False),
            True,
        )
    )
    if i == 2:
        builder = builder.add_extension(
            x509.SubjectAlternativeName([x509.DNSName(cn)]), False
        )
    cert = builder.sign(signer if i else key, hashes.SHA256())
    chain.append(cert)
    issuer, signer = name, key
root = chain[0]
(out / "chain.pem").write_bytes(
    b"".join(c.public_bytes(s.Encoding.PEM) for c in chain[:0:-1])
)
(out / "key.pem").write_bytes(
    key.private_bytes(s.Encoding.PEM, s.PrivateFormat.PKCS8, s.NoEncryption())
)


def arr(b):
    return "#[" + ", ".join(map(str, b)) + "]"


Path("cert.toit").write_text(
    "// Copyright (C) 2026 Toit contributors.\n"
    + "DER ::= "
    + arr(root.public_bytes(s.Encoding.DER))
    + "\nDN ::= "
    + arr(root.subject.public_bytes())
    + "\nSPKI ::= "
    + arr(
        root.public_key().public_bytes(
            s.Encoding.DER, s.PublicFormat.SubjectPublicKeyInfo
        )
    )
    + "\n"
)
