#!/usr/bin/env python3
"""Impersonate the stock Orvibo HomeAI OTA API for a single owned device.

This stands in for ``homemate.orvibo.com`` / ``download.orvibo.com`` so a
factory-stock MixPad D1 on our laptop softAP fetches a package *we* built
instead of Orvibo's. It only ever has to serve one device on a closed network.

Behaviour (reverse-engineered from the stock update client; kept in the
maintainer's private research notes, not in this repository):

* ``GET /getAppUpgradeInfo`` with ``source=HomeAI_OS_Kernel`` (the system /
  kernel channel, which flashes recovery + rootfs via RKFW) -> answer HTTP 200
  with ``{"code":506,...,"data":null}`` ("no new version"). We deliberately
  decline this channel so the device never enters the risky recovery-flash
  path, and falls through to the app channel.
* ``GET /getAppUpgradeInfo`` with ``source=HomeAI_OS`` (the app/OEM channel,
  which just runs our ``do_upgrade_oem`` live as root, no reboot) -> answer
  with an update descriptor pointing at our package. ``md5`` and ``size`` are
  computed from the package file on disk at request time.
* Everything else -> serve files from PACKAGES_DIR, with Range support so the
  device's resumable libcurl download works.

No TLS here on purpose: lgs.orvibo.com is pointed at us by DNS but we do not
listen on 443, so the device's getHost HTTPS call fails and it falls back to
plaintext http://homemate.orvibo.com/getAppUpgradeInfo (same doc, section 2,
"Protocol selection").
"""

from __future__ import annotations

import hashlib
import json
import os
import re
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlsplit

LISTEN_PORT = int(os.environ.get("API_PORT", "80"))
SERVER_IP = os.environ.get("SERVER_IP", "10.201.126.1")
PACKAGES_DIR = os.environ.get("PACKAGES_DIR", "/packages")
PACKAGE_NAME = os.environ.get("PACKAGE_NAME", "HomeAI_OS_takeover_OTA.tar.gz")
# A version that always beats the device's installed HomeAI_OS version. The
# device encodes a.b.c.d as a*1e7 + b*1e5 + c*1e3 + d (its own request's
# versionCode= is already this integer), so 9.9.9.999 -> 90909999 comfortably
# exceeds any real build (e.g. 4.1.6.882 -> 40106882). "version" below carries
# that integer, for the device's own newer-than-check; "versionName" carries
# the dotted string, presumably just for display.
OFFER_VERSION = os.environ.get("OFFER_VERSION", "9.9.9.999")


def _version_code(dotted: str) -> int:
    """a.b.c.d -> a*1e7 + b*1e5 + c*1e3 + d: the stock client's own version encoding."""
    parts = [int(p) for p in dotted.split(".")]
    while len(parts) < 4:
        parts.append(0)
    a, b, c, d = parts[:4]
    return a * 10_000_000 + b * 100_000 + c * 1_000 + d


OFFER_VERSION_CODE = _version_code(OFFER_VERSION)
# remindType: 1 = suggest (user taps install), 2 = force. Default to suggest so
# nothing installs without a deliberate action on the panel.
REMIND_TYPE = int(os.environ.get("REMIND_TYPE", "1"))
# The app channel's source string. The device drops any descriptor whose source
# does not match what it requested, so we echo the request's source back.
APP_SOURCE = "HomeAI_OS"
KERNEL_SOURCE = "HomeAI_OS_Kernel"

_SAFE_NAME = re.compile(r"^[A-Za-z0-9._-]+$")


def _package_path() -> str:
    return os.path.join(PACKAGES_DIR, PACKAGE_NAME)


def _file_md5(path: str) -> str:
    h = hashlib.md5()  # noqa: S324 - the stock OTA pipeline is MD5-only by design
    with open(path, "rb") as fh:
        for chunk in iter(lambda: fh.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


class Handler(BaseHTTPRequestHandler):
    server_version = "nginx"  # look boring on the wire
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt: str, *args) -> None:  # noqa: A002
        print("%s - %s" % (self.address_string(), fmt % args), flush=True)

    # -- OTA metadata endpoint -------------------------------------------------
    def _send_json(self, obj: dict) -> None:
        body = json.dumps(obj, ensure_ascii=False).encode("utf-8")
        self.send_response(200)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Connection", "keep-alive")
        self.end_headers()
        self.wfile.write(body)

    def _handle_upgrade_info(self, query: dict) -> None:
        source = (query.get("source", [""])[0]) or ""
        if source != APP_SOURCE:
            # System/kernel channel (or anything unexpected): decline politely.
            # 506 is exactly what the stock server returns for "no new version".
            self._send_json(
                {"code": 506, "errorCode": 0, "msg": "no new version", "data": None}
            )
            return

        pkg = _package_path()
        if not os.path.isfile(pkg):
            print(f"!! package missing: {pkg}", flush=True)
            self._send_json(
                {"code": 506, "errorCode": 0, "msg": "no new version", "data": None}
            )
            return

        size = os.path.getsize(pkg)
        md5 = _file_md5(pkg)
        url = f"http://{SERVER_IP}/{PACKAGE_NAME}"
        self._send_json(
            {
                "code": 0,
                "errorCode": 0,
                "msg": "success",
                "data": {
                    "source": APP_SOURCE,
                    "url": url,
                    "md5": md5,
                    "size": size,
                    "version": OFFER_VERSION_CODE,
                    "versionName": OFFER_VERSION,
                    "content": "Maintenance update.",
                    "status": 1,
                    "remindType": REMIND_TYPE,
                    "remindStartTime": 0,
                    "remindEndTime": 0,
                    "remindFrequency": 0,
                },
            }
        )

    # -- static package delivery (with Range) ---------------------------------
    def _serve_file(self, path_part: str) -> None:
        name = path_part.lstrip("/")
        if not name or not _SAFE_NAME.match(name):
            self.send_error(404)
            return
        full = os.path.join(PACKAGES_DIR, name)
        if not os.path.isfile(full):
            self.send_error(404)
            return

        size = os.path.getsize(full)
        start, end = 0, size - 1
        status = 200
        rng = self.headers.get("Range")
        if rng and rng.startswith("bytes="):
            spec = rng[len("bytes=") :].split(",")[0]
            lo, _, hi = spec.partition("-")
            try:
                if lo:
                    start = int(lo)
                    end = int(hi) if hi else size - 1
                elif hi:  # suffix range: last N bytes
                    start = max(0, size - int(hi))
            except ValueError:
                start, end = 0, size - 1
            start = max(0, start)
            end = min(end, size - 1)
            if start > end:
                self.send_response(416)
                self.send_header("Content-Range", f"bytes */{size}")
                self.end_headers()
                return
            status = 206

        length = end - start + 1
        self.send_response(status)
        self.send_header("Content-Type", "application/octet-stream")
        self.send_header("Content-Length", str(length))
        self.send_header("Accept-Ranges", "bytes")
        if status == 206:
            self.send_header("Content-Range", f"bytes {start}-{end}/{size}")
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        if self.command == "HEAD":
            return
        with open(full, "rb") as fh:
            fh.seek(start)
            remaining = length
            while remaining > 0:
                chunk = fh.read(min(1 << 20, remaining))
                if not chunk:
                    break
                self.wfile.write(chunk)
                remaining -= len(chunk)
        if remaining == 0 and end == size - 1 and name == PACKAGE_NAME:
            self.log_message("package delivered")  # `run.sh status` looks for this line

    # -- routing --------------------------------------------------------------
    def _route(self) -> None:
        parts = urlsplit(self.path)
        path = parts.path
        query = parse_qs(parts.query)
        if path.rstrip("/").endswith("getAppUpgradeInfo"):
            self._handle_upgrade_info(query)
        elif path.rstrip("/").endswith("getHost"):
            # Not normally reached (getHost is HTTPS and we don't serve 443),
            # but answer with our own IP as a numeric host just in case.
            self._send_json(
                {"ip": SERVER_IP, "mainUrl": SERVER_IP, "errorCode": 0, "errorMessage": ""}
            )
        else:
            self._serve_file(path)

    def do_GET(self) -> None:  # noqa: N802
        self._route()

    def do_HEAD(self) -> None:  # noqa: N802
        self._route()


def main() -> None:
    os.makedirs(PACKAGES_DIR, exist_ok=True)
    srv = ThreadingHTTPServer(("0.0.0.0", LISTEN_PORT), Handler)
    print(
        f"OTA API on :{LISTEN_PORT}  server_ip={SERVER_IP}  "
        f"package={PACKAGE_NAME}  offer={OFFER_VERSION} ({OFFER_VERSION_CODE})  remindType={REMIND_TYPE}",
        flush=True,
    )
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
