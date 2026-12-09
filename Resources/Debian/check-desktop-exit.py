"""Verify the workspace's bound IPv4 through the guest's application proxy."""
from http.client import HTTPException, HTTPSConnection
from ipaddress import IPv4Address
import sys


SOURCES = ("ipv4.icanhazip.com", "api.ipify.org")


def public_ip(data):
    if len(data) > 64:
        raise ValueError("oversized address")
    address = IPv4Address(data.decode("ascii").strip())
    if not address.is_global or address.is_multicast:
        raise ValueError("expected a public IPv4 address")
    return str(address)


def measure(host):
    connection = HTTPSConnection("127.0.0.1", 17895, timeout=5)
    try:
        connection.set_tunnel(host, 443)
        connection.request("GET", "/", headers={"Host": host})
        response = connection.getresponse()
        if response.status != 200:
            raise ValueError("unexpected HTTP status")
        return public_ip(response.read(65))
    finally:
        connection.close()


def check(binding, probe=measure):
    try:
        expected = public_ip(binding)
    except ValueError:
        raise ValueError("工作区绑定 IP 缺失或无效，请在工作台重新检查并绑定出口。") from None

    results = []
    for host in SOURCES:
        try:
            results.append(probe(host))
        except (HTTPException, OSError, ValueError):
            results.append(None)

    first, second = results
    if not first or not second or first != second:
        detail = "，".join(f"{host} {ip or '未取得'}" for host, ip in zip(SOURCES, results))
        raise ValueError(f"工作区绑定 IP {expected}。Debian 未能取得一致的出口 IP（{detail}），Claude 未启动。")

    print(f"[workbench] GUEST_IP {first}", flush=True)
    if first != expected:
        raise ValueError(f"工作区绑定 IP {expected}，Debian 实测 IP {first}。两者不一致，Claude 未启动。")


if __name__ == "__main__":
    try:
        check(sys.stdin.buffer.read(65))
    except ValueError as error:
        print(error, file=sys.stderr)
        raise SystemExit(1)
