"""Check HTTPS through the same guest proxy used by Claude before opening its UI."""
from http.client import HTTPException, HTTPSConnection
from ipaddress import IPv4Address


def reachable(host):
    connection = HTTPSConnection("127.0.0.1", 17895, timeout=5)
    try:
        connection.set_tunnel(host, 443)
        connection.request("GET", "/", headers={"Host": host})
        response = connection.getresponse()
        if response.status != 200:
            return False
        IPv4Address(response.read(64).decode("ascii").strip())
        return True
    except (HTTPException, OSError, ValueError):
        return False
    finally:
        connection.close()


if __name__ == "__main__":
    raise SystemExit(0 if any(reachable(host) for host in ("ipv4.icanhazip.com", "api.ipify.org")) else 1)
