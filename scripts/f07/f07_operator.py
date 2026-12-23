"""Run on the staging VM as the release operator. No stored Chatwoot login."""

import getpass
import hmac
import http.client
import json
from pathlib import Path
import signal
import socket
import ssl
import sys
import warnings

ROOT = Path("/var/lib/vgas-staging/f07")
DOMAIN = "chat.voelgoed.co.za"


def verify(get):
    profile = get("/api/v1/profile")
    if type(profile["id"]) is not int or profile["id"] != 1 or profile["confirmed"] is not True:
        return False
    accounts = [a for a in profile["accounts"] if a["id"] == 2]
    if len(accounts) != 1 or accounts[0]["role"] != "administrator" or accounts[0]["status"] != "active":
        return False
    members = get("/api/v1/accounts/2/inbox_members/2")["payload"]
    return any(type(m["id"]) is int and m["id"] == 1 for m in members)


def request(path, token):
    conn = http.client.HTTPSConnection(DOMAIN, timeout=3, context=ssl.create_default_context())
    try:
        conn.request("GET", path, headers={"api_access_token": token, "Accept": "application/json"})
        response = conn.getresponse()
        if response.status != 200 or response.headers.get_content_type() != "application/json":
            raise ValueError
        data = response.read(262145)
        if len(data) > 262144:
            raise ValueError
        return json.loads(data)
    finally:
        conn.close()


def main(command):
    if command not in ("prepare", "status", "enable", "disable"):
        raise ValueError
    warnings.simplefilter("error", getpass.GetPassWarning)
    token = getpass.getpass("Chatwoot personal access token (hidden): ")
    if not token.isascii() or not token.isalnum() or len(token) > 256:
        raise ValueError
    signal.alarm(15)
    with socket.socket(socket.AF_UNIX) as client:
        client.settimeout(10)
        client.connect(str(ROOT / "run/operator.sock"))
        with client.makefile("rb") as stream:
            nonce = stream.readline(66).strip()
            if len(nonce) != 64 or not verify(lambda path: request(path, token)):
                raise ValueError
            key = (ROOT / "operator.key").read_bytes()
            payload = b"vgas-f07:2:2:1:" + nonce + b":" + command.encode()
            mac = hmac.digest(key, payload, "sha256").hex()
            client.sendall(f"{command} {mac}\n".encode())
            result = stream.readline(32).strip()
            if result not in (b"prepared", b"enabled", b"disabled"):
                raise ValueError
            print(result.decode())


if __name__ == "__main__":
    try:
        main(*sys.argv[1:])
    except Exception:
        sys.exit("F07 command unconfirmed. Check status before taking further action.")
