"""Local HTTPS origins for public-IP and geolocation checks, behind a CONNECT fixture."""
import json
import os
from pathlib import Path
import shutil
import ssl
import subprocess
import time
from urllib.parse import urlsplit


class GeoFixture:
    primary = "ipv4.icanhazip.com"
    secondary = "api.ipify.org"
    providers = (primary, secondary, "ipwho.is", "api.ip.sb")

    def __init__(self, directory, zone="America/New_York"):
        directory = Path(directory)
        directory.mkdir(parents=True, exist_ok=True)
        self.ca = directory / "geo.pem"
        key = directory / "geo.key"
        config = directory / "cert.cnf"
        names = ",".join("DNS:" + host for host in self.providers)
        config.write_text(f"""[req]
prompt=no
distinguished_name=dn
x509_extensions=ext
[dn]
CN=Local test geo
[ext]
basicConstraints=critical,CA:TRUE
subjectAltName={names}
keyUsage=digitalSignature,keyCertSign,keyEncipherment
extendedKeyUsage=serverAuth
""")
        openssl = "/usr/bin/openssl"
        if os.name == "nt":
            openssl = shutil.which("openssl") or Path(shutil.which("git")).resolve().parents[1] / "usr/bin/openssl.exe"
        subprocess.run([openssl, "req", "-x509", "-nodes", "-newkey", "rsa:2048",
                        "-days", "1", "-keyout", str(key), "-out", str(self.ca),
                        "-config", str(config)], check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        self.context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        self.context.load_cert_chain(str(self.ca), str(key))
        # These values are data only. The proxy never connects to the addresses.
        self.ip = "93.184.216.34"
        self.echo_overrides = {}
        self.guest_ip = None
        self.location_ip = None
        self.location_overrides = {}
        self.country = "US"
        self.region = "New York"
        self.city = "New York"
        self.zone = zone
        self.http_errors = set()
        self.retry_after = {}
        self.timeouts = set()
        self.requests = []
        self.invalid_paths = []

    def handle_connect(self, handler, authority):
        if authority not in {host + ":443" for host in self.providers}:
            return False
        host = authority.rsplit(":", 1)[0]
        self.requests.append(host)
        handler.send_response_only(200, "Connection Established")
        handler.end_headers()
        handler.wfile.flush()
        handler.close_connection = True
        try:
            with self.context.wrap_socket(handler.connection, server_side=True) as tls:
                tls.settimeout(5)
                request = b""
                while b"\r\n\r\n" not in request and len(request) < 8192:
                    chunk = tls.recv(2048)
                    if not chunk:
                        return True
                    request += chunk
                target = urlsplit(request.split(b" ", 2)[1].decode("ascii")).path
                status = b"200 OK"
                if host in self.timeouts:
                    time.sleep(3)
                    return True
                extra_headers = b""
                if host in self.retry_after:
                    status, data = b"429 Too Many Requests", b"rate limited"
                    extra_headers = b"Retry-After: " + self.retry_after[host].encode("ascii") + b"\r\n"
                elif host in self.http_errors:
                    status, data = b"503 Service Unavailable", b"unavailable"
                elif host in (self.primary, self.secondary):
                    ip = self.echo_overrides.get(host, self.ip)
                    # Debian's http.client sends no User-Agent. The host uses Go net/http.
                    if self.guest_ip and b"\r\nuser-agent:" not in request.lower():
                        ip = self.guest_ip
                    data = (ip + "\n").encode()
                else:
                    expected = ("/geoip/" if host == "api.ip.sb" else "/") + self.ip
                    if target.rstrip("/") != expected:
                        self.invalid_paths.append((host, target))
                        status, data = b"404 Not Found", b"query the measured address"
                    else:
                        zone = {"id": self.zone} if host == "ipwho.is" else self.zone
                        fields = {"success": True, "timezone": zone, "ip": self.location_ip or self.ip,
                                  "country_code": self.country, "region": self.region, "city": self.city}
                        fields.update(self.location_overrides.get(host, {}))
                        data = json.dumps({k: v for k, v in fields.items() if v is not None}).encode()
                tls.sendall(b"HTTP/1.1 " + status + b"\r\n" + extra_headers + b"Connection: close\r\nContent-Length: "
                            + str(len(data)).encode() + b"\r\n\r\n" + data)
        except (OSError, ValueError, IndexError):
            pass
        return True
