#!/usr/bin/env python3
"""Minimal DLNA MediaRenderer fixture for the guoapp iOS simulator regression.

The iOS simulator shares the macOS network stack, so a renderer listening on
the host is reachable from the app. Discovery is deterministic over the
loopback SSDP probe (UDP 127.0.0.1:19001) that CastDiscovery always sends.

It serves:
  * SSDP M-SEARCH answers on the loopback probe port and, optionally, on the
    standard multicast group 239.255.255.250:1900;
  * the UPnP device description (MediaRenderer:1 + AVTransport/
    RenderingControl) over HTTP;
  * benign SOAP responses for control POSTs so a cast attempt does not hard
    fail (the discovery regression itself never sends a control request).

Only the Python 3 standard library is used. All logs go to stdout; redirect
to a file when collecting evidence.

Example:
  python3 integration_test/fixtures/mock_dlna_renderer.py
  python3 integration_test/fixtures/mock_dlna_renderer.py --no-multicast \
      --http-port 18080 --loopback-port 19001
"""
import argparse
import datetime
import socket
import struct
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

DEFAULT_UDN = "uuid:guo-mock-renderer-0001-5eeda1"
DEFAULT_FRIENDLY_NAME = "GuoMock TV (Sim)"
DEFAULT_HTTP_PORT = 18080
DEFAULT_LOOPBACK_PORT = 19001
DEFAULT_MULTICAST_PORT = 1900
MCAST_GROUP = "239.255.255.250"
MEDIA_RENDERER_TYPE = "urn:schemas-upnp-org:device:MediaRenderer:1"


class MockRenderer:
    def __init__(self, args):
        self.udn = args.udn
        self.friendly_name = args.friendly_name
        self.http_port = args.http_port
        self.loopback_port = args.loopback_port
        self.multicast_port = args.multicast_port
        self.location_host = args.location_host
        self.enable_multicast = args.multicast
        self.location = f"http://{self.location_host}:{self.http_port}/desc.xml"
        self.description_xml = self._build_description().encode("utf-8")

    def log(self, message):
        stamp = datetime.datetime.now().strftime("%H:%M:%S.%f")[:-3]
        print(f"[{stamp}] {message}", flush=True)

    def _build_description(self):
        return f"""<?xml version="1.0" encoding="UTF-8"?>
<root xmlns="urn:schemas-upnp-org:device-1-0">
  <specVersion><major>1</major><minor>0</minor></specVersion>
  <device>
    <deviceType>{MEDIA_RENDERER_TYPE}</deviceType>
    <friendlyName>{self.friendly_name}</friendlyName>
    <manufacturer>GuoMock Labs</manufacturer>
    <manufacturerURL>https://example.invalid/guomock</manufacturerURL>
    <modelDescription>Simulated DLNA Renderer</modelDescription>
    <modelName>GuoMockRenderer-Sim</modelName>
    <modelNumber>1.0</modelNumber>
    <UDN>{self.udn}</UDN>
    <serviceList>
      <service>
        <serviceType>urn:schemas-upnp-org:service:AVTransport:1</serviceType>
        <serviceId>urn:upnp-org:serviceId:AVTransport</serviceId>
        <controlURL>/AVTransport/control</controlURL>
        <eventSubURL>/AVTransport/event</eventSubURL>
        <SCPDURL>/AVTransport/scpd.xml</SCPDURL>
      </service>
      <service>
        <serviceType>urn:schemas-upnp-org:service:RenderingControl:1</serviceType>
        <serviceId>urn:upnp-org:serviceId:RenderingControl</serviceId>
        <controlURL>/RenderingControl/control</controlURL>
        <eventSubURL>/RenderingControl/event</eventSubURL>
        <SCPDURL>/RenderingControl/scpd.xml</SCPDURL>
      </service>
    </serviceList>
  </device>
</root>
"""

    def ssdp_response(self, search_target):
        date = datetime.datetime.utcnow().strftime(
            "%a, %d %b %Y %H:%M:%S GMT"
        )
        return (
            "HTTP/1.1 200 OK\r\n"
            "CACHE-CONTROL: max-age=1800\r\n"
            f"DATE: {date}\r\n"
            "EXT:\r\n"
            f"LOCATION: {self.location}\r\n"
            "SERVER: GuoMock/1.0 UPnP/1.0 GuoMockRenderer/1.0\r\n"
            f"ST: {search_target}\r\n"
            f"USN: {self.udn}::{search_target}\r\n"
            "BOOTID.UPNP.ORG: 1\r\n"
            "CONFIGID.UPNP.ORG: 1\r\n"
            "\r\n"
        ).encode("utf-8")

    def serve_ssdp(self, bind_host, port, join_multicast):
        sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM, socket.IPPROTO_UDP)
        sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        try:
            sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEPORT, 1)
        except OSError:
            # SO_REUSEPORT is unavailable on some platforms; REUSEADDR suffices.
            pass
        sock.bind((bind_host, port))
        if join_multicast:
            membership = struct.pack(
                "4sl", socket.inet_aton(MCAST_GROUP), socket.INADDR_ANY
            )
            sock.setsockopt(socket.IPPROTO_IP, socket.IP_ADD_MEMBERSHIP, membership)
        self.log(
            f"SSDP listener bound {bind_host}:{port} mcast={join_multicast}"
        )
        while True:
            try:
                data, addr = sock.recvfrom(65507)
            except OSError as error:
                self.log(f"udp {port} recv error: {error}")
                continue
            text = data.decode("utf-8", "replace")
            if "M-SEARCH" not in text:
                continue
            search_target = MEDIA_RENDERER_TYPE
            for line in text.splitlines():
                if line.lower().startswith("st:"):
                    search_target = line.split(":", 1)[1].strip() or search_target
            response_st = (
                MEDIA_RENDERER_TYPE
                if search_target == "ssdp:all"
                else search_target
            )
            self.log(
                f"udp:{port} M-SEARCH from {addr} ST={search_target}"
            )
            try:
                sock.sendto(self.ssdp_response(response_st), addr)
            except OSError as error:
                self.log(f"udp:{port} send error: {error}")

    def make_handler(self):
        renderer = self

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, fmt, *args):
                renderer.log(f"http {self.address_string()} {fmt % args}")

            def _send(self, body, content_type="application/xml; charset=utf-8",
                      status=200):
                self.send_response(status)
                self.send_header("Content-Type", content_type)
                self.send_header("Content-Length", str(len(body)))
                self.send_header("EXT", "")
                self.end_headers()
                self.wfile.write(body)

            def do_GET(self):
                renderer.log(f"HTTP GET {self.path} from {self.client_address}")
                if self.path.startswith("/desc.xml"):
                    self._send(renderer.description_xml)
                elif self.path.startswith(
                    ("/AVTransport/scpd", "/RenderingControl/scpd")
                ):
                    self._send(SCPD_XML)
                else:
                    self._send(b"<root/>")

            def do_POST(self):
                length = int(self.headers.get("Content-Length", 0) or 0)
                body = self.rfile.read(length) if length else b""
                renderer.log(
                    f"HTTP POST {self.path} from {self.client_address} "
                    f"body={body[:200]!r}"
                )
                # Generic benign UPnP response so control calls do not hard-fail.
                self._send(
                    SOAP_OK_XML,
                    content_type='text/xml; charset="utf-8"',
                )

        return Handler

    def run(self):
        threading.Thread(
            target=self.serve_ssdp,
            args=("127.0.0.1", self.loopback_port, False),
            daemon=True,
        ).start()
        if self.enable_multicast:
            threading.Thread(
                target=self.serve_ssdp,
                args=("0.0.0.0", self.multicast_port, True),
                daemon=True,
            ).start()
        httpd = ThreadingHTTPServer(
            ("0.0.0.0", self.http_port), self.make_handler()
        )
        self.log(f"HTTP description server on 0.0.0.0:{self.http_port}")
        self.log(f"mock renderer ready udn={self.udn} name={self.friendly_name}")
        try:
            httpd.serve_forever()
        except KeyboardInterrupt:
            self.log("shutting down")
        finally:
            httpd.server_close()


SCPD_XML = b"""<?xml version="1.0" encoding="UTF-8"?>
<scpd xmlns="urn:schemas-upnp-org:service-1-0">
  <serviceStateTable>
    <stateVariable sendEvents="no"><name>A_ARG_TYPE_InstanceID</name><dataType>ui4</dataType></stateVariable>
  </serviceStateTable>
</scpd>
"""

SOAP_OK_XML = (
    '<?xml version="1.0"?>'
    '<s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/">'
    '<s:Body><u:Response xmlns:u="urn:schemas-upnp-org:service:AVTransport:1"/>'
    "</s:Body></s:Envelope>"
).encode("utf-8")


def parse_args():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--udn", default=DEFAULT_UDN)
    parser.add_argument("--friendly-name", default=DEFAULT_FRIENDLY_NAME)
    parser.add_argument("--http-port", type=int, default=DEFAULT_HTTP_PORT)
    parser.add_argument(
        "--loopback-port", type=int, default=DEFAULT_LOOPBACK_PORT
    )
    parser.add_argument(
        "--multicast-port", type=int, default=DEFAULT_MULTICAST_PORT
    )
    parser.add_argument(
        "--location-host",
        default="127.0.0.1",
        help="host advertised in LOCATION; 127.0.0.1 for the simulator",
    )
    parser.add_argument(
        "--multicast",
        action=argparse.BooleanOptionalAction,
        default=True,
        help="also bind the 239.255.255.250:1900 multicast listener",
    )
    return parser.parse_args()


if __name__ == "__main__":
    MockRenderer(parse_args()).run()
