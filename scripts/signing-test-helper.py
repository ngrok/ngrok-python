"""Stand-ins for test-windows-signing.sh, which must not reach the network or
need a Windows build.

  python3 -I signing-test-helper.py pe <out>
      Writes the smallest PE32+ image osslsigncode will sign: headers and
      an empty data directory, no sections. Stands in for a built .pyd.

  python3 -I signing-test-helper.py tsa <openssl ts config> <work dir>
      Serves RFC 3161 timestamps on 127.0.0.1, standing in for DigiCert's
      TSA: each POSTed query is answered by `openssl ts -reply`, signed by
      the test's own TSA certificate. Prints its port once listening.

  python3 -I signing-test-helper.py wheel <out.whl> <pyd> [options]
      Writes a wheel laid out as maturin builds ours (ngrok/ngrok.pyd, a
      dist-info directory, RECORD last) with <pyd> as the extension and a
      RECORD that matches, unless an option breaks it on purpose:
      --record-pyd FILE lists FILE's hash and size for the .pyd instead,
      --duplicate adds the .pyd a second time, --extra NAME adds a member
      NAME (listed in RECORD), --no-pyd leaves the extension out,
      --pyd-path NAME puts the extension at NAME, --stale NAME lists a wrong
      hash (and the right size) for member NAME, --no-record-self leaves
      RECORD's own line out, --hashed-record-self gives that line a hash and
      size.
"""

import argparse
import base64
import hashlib
import http.server
import os
import struct
import subprocess
import tempfile
import warnings
import zipfile


def write_pe(out):
    file_alignment = 0x200
    dos = bytearray(0x40)
    dos[0:2] = b"MZ"
    struct.pack_into("<I", dos, 0x3C, len(dos))  # e_lfanew

    optional = bytearray(0xF0)  # PE32+ with 16 data directories
    struct.pack_into("<H", optional, 0, 0x20B)  # magic
    struct.pack_into("<Q", optional, 24, 0x180000000)  # ImageBase
    struct.pack_into("<I", optional, 32, 0x1000)  # SectionAlignment
    struct.pack_into("<I", optional, 36, file_alignment)  # FileAlignment
    struct.pack_into("<H", optional, 40, 6)  # MajorOperatingSystemVersion
    struct.pack_into("<H", optional, 48, 6)  # MajorSubsystemVersion
    struct.pack_into("<I", optional, 56, 0x1000)  # SizeOfImage
    struct.pack_into("<I", optional, 60, file_alignment)  # SizeOfHeaders
    struct.pack_into("<H", optional, 68, 3)  # Subsystem: console
    struct.pack_into("<I", optional, 108, 16)  # NumberOfRvaAndSizes

    coff = struct.pack(
        "<HHIIIHH",
        0x8664,  # Machine: x64
        0,  # NumberOfSections
        0,
        0,
        0,
        len(optional),
        0x2022,  # Characteristics: executable, large address aware, DLL
    )
    image = bytes(dos) + b"PE\0\0" + coff + bytes(optional)
    image += bytes(file_alignment - len(image))
    with open(out, "wb") as f:
        f.write(image)


def serve_tsa(config, work_dir):
    class Handler(http.server.BaseHTTPRequestHandler):
        def do_POST(self):
            query = self.rfile.read(int(self.headers["Content-Length"]))
            with tempfile.TemporaryDirectory(dir=work_dir) as tmp:
                query_path = os.path.join(tmp, "query.tsq")
                reply_path = os.path.join(tmp, "reply.tsr")
                with open(query_path, "wb") as f:
                    f.write(query)
                subprocess.run(
                    [
                        "openssl",
                        "ts",
                        "-reply",
                        "-config",
                        config,
                        "-queryfile",
                        query_path,
                        "-out",
                        reply_path,
                    ],
                    check=True,
                    capture_output=True,
                )
                with open(reply_path, "rb") as f:
                    reply = f.read()
            self.send_response(200)
            self.send_header("Content-Type", "application/timestamp-reply")
            self.send_header("Content-Length", str(len(reply)))
            self.end_headers()
            self.wfile.write(reply)

        def log_message(self, *args):
            pass

    server = http.server.HTTPServer(("127.0.0.1", 0), Handler)
    print(server.server_address[1], flush=True)
    server.serve_forever()


def record_line(name, data, size=None):
    digest = base64.urlsafe_b64encode(hashlib.sha256(data).digest()).rstrip(b"=")
    return f"{name},sha256={digest.decode()},{len(data) if size is None else size}\n"


def write_wheel(args):
    # ngrok-1.0.0-cp310-abi3-win_amd64.whl -> ngrok-1.0.0.dist-info
    name, version = os.path.basename(args.out).split("-")[:2]
    dist_info = f"{name}-{version}.dist-info"
    with open(args.pyd, "rb") as f:
        pyd = f.read()
    recorded_pyd = pyd
    if args.record_pyd:
        with open(args.record_pyd, "rb") as f:
            recorded_pyd = f.read()

    members = [("ngrok/__init__.py", b"from .ngrok import *\n")]
    if not args.no_pyd:
        members.append((args.pyd_path, pyd))
    members += [
        (extra, b"" if extra.endswith("/") else b"extra\n") for extra in args.extra
    ]
    members += [
        (
            f"{dist_info}/METADATA",
            f"Metadata-Version: 2.1\nName: {name}\nVersion: {version}\n".encode(),
        ),
        (
            f"{dist_info}/WHEEL",
            b"Wheel-Version: 1.0\nGenerator: signing-test-helper\nRoot-Is-Purelib: false\n",
        ),
    ]

    record = ""
    for member, data in members:
        if member in args.stale:
            record += record_line(member, data + b"stale", len(data))
        elif member == args.pyd_path:
            record += record_line(member, recorded_pyd)
        else:
            record += record_line(member, data)
    if args.hashed_record_self:
        record += record_line(f"{dist_info}/RECORD", b"")
    elif not args.no_record_self:
        record += f"{dist_info}/RECORD,,\n"

    with zipfile.ZipFile(args.out, "w", zipfile.ZIP_DEFLATED) as wheel:
        for member, data in members:
            if member.endswith("/"):
                wheel.mkdir(member)
                continue
            info = zipfile.ZipInfo(member, date_time=(2026, 1, 1, 0, 0, 0))
            info.compress_type = zipfile.ZIP_DEFLATED
            info.external_attr = (
                0o100755 if member.endswith(".pyd") else 0o100644
            ) << 16
            wheel.writestr(info, data)
            if args.duplicate and member == args.pyd_path:
                # zipfile warns about the duplicate name it is told to write.
                with warnings.catch_warnings():
                    warnings.simplefilter("ignore")
                    wheel.writestr(info, data)
        wheel.writestr(f"{dist_info}/RECORD", record)


def main():
    parser = argparse.ArgumentParser()
    commands = parser.add_subparsers(dest="command", required=True)
    pe = commands.add_parser("pe")
    pe.add_argument("out")
    tsa = commands.add_parser("tsa")
    tsa.add_argument("config")
    tsa.add_argument("work_dir")
    wheel = commands.add_parser("wheel")
    wheel.add_argument("out")
    wheel.add_argument("pyd")
    wheel.add_argument("--record-pyd")
    wheel.add_argument("--duplicate", action="store_true")
    wheel.add_argument("--extra", action="append", default=[])
    wheel.add_argument("--no-pyd", action="store_true")
    wheel.add_argument("--pyd-path", default="ngrok/ngrok.pyd")
    wheel.add_argument("--stale", action="append", default=[])
    wheel.add_argument("--no-record-self", action="store_true")
    wheel.add_argument("--hashed-record-self", action="store_true")
    args = parser.parse_args()
    if args.command == "pe":
        write_pe(args.out)
    elif args.command == "tsa":
        serve_tsa(args.config, args.work_dir)
    else:
        write_wheel(args)


main()
