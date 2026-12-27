"""Per-pairing HTTPS identity. No CA installation or persistent app keys."""

from datetime import datetime, timedelta, timezone
from ipaddress import IPv4Address
import os
from pathlib import Path
import secrets
import ssl
from tempfile import TemporaryDirectory


def create_context(host: str) -> tuple[ssl.SSLContext, str]:
    from cryptography import x509
    from cryptography.hazmat.primitives import hashes, serialization
    from cryptography.hazmat.primitives.asymmetric import ec

    ip = IPv4Address(host)
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.minimum_version = ssl.TLSVersion.TLSv1_2
    chain, key = os.getenv("AUTOEQ_TLS_CERT"), os.getenv("AUTOEQ_TLS_KEY")
    if chain or key:
        if not (chain and key):
            raise ValueError("请同时配置 AUTOEQ_TLS_CERT 与 AUTOEQ_TLS_KEY。")
        cert = x509.load_pem_x509_certificate(Path(chain).read_bytes())
        try:
            names = cert.extensions.get_extension_for_class(x509.SubjectAlternativeName).value
        except x509.ExtensionNotFound:
            raise ValueError("证书缺少主题备用名称。") from None
        if ip not in names.get_values_for_type(x509.IPAddress):
            raise ValueError("证书未包含当前选择的局域网 IP。")
        context.load_cert_chain(chain, key, password=b"")
    else:
        now = datetime.now(timezone.utc)
        private = ec.generate_private_key(ec.SECP256R1())
        name = x509.Name([x509.NameAttribute(x509.NameOID.COMMON_NAME, "AutoEQ Mobile")])
        cert = (x509.CertificateBuilder().subject_name(name).issuer_name(name)
                .public_key(private.public_key()).serial_number(x509.random_serial_number())
                .not_valid_before(now - timedelta(minutes=5)).not_valid_after(now + timedelta(days=1))
                .add_extension(x509.SubjectAlternativeName([x509.IPAddress(ip)]), critical=False)
                .add_extension(x509.BasicConstraints(ca=False, path_length=None), critical=True)
                .sign(private, hashes.SHA256()))
        password = secrets.token_bytes(32).hex().encode()
        with TemporaryDirectory(prefix="autoeq-pair-") as temp:
            bundle = Path(temp) / "server.pem"
            bundle.write_bytes(cert.public_bytes(serialization.Encoding.PEM) + private.private_bytes(
                serialization.Encoding.PEM, serialization.PrivateFormat.PKCS8,
                serialization.BestAvailableEncryption(password)))
            context.load_cert_chain(bundle, password=password)
    return context, cert.fingerprint(hashes.SHA256()).hex(":").upper()
