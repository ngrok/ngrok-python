"""Find the Windows wheels, and take the native extension out of one and put
a signed one back, for publish.yml's sign-windows and pypi-publish jobs.

  python3 -I windows-wheel.py select DIR
      Prints the path of the one wheel in DIR for each of win_amd64, win32
      and win_arm64, in that order. Fails if one is missing, if a platform
      has two, or if DIR holds any other Windows wheel or a wheel tagged any,
      so that no wheel pip installs on Windows reaches PyPI without passing
      through signing.

  python3 -I windows-wheel.py assemble UNSIGNED SIGNED DIST
      Copies into DIST every wheel of UNSIGNED that is not a Windows wheel,
      and every wheel of SIGNED.

  python3 -I windows-wheel.py check WHEEL
      Fails unless WHEEL is consistent: every member is listed in RECORD
      with its SHA-256 and size, RECORD lists itself with neither, and lists
      nothing missing; no name appears twice or leaves the wheel; its one
      .pyd is ngrok/ngrok.pyd and it holds no other .pyd, .dll or .exe.

  python3 -I windows-wheel.py extract WHEEL OUT
      Checks WHEEL, then writes its .pyd to OUT.

  python3 -I windows-wheel.py replace WHEEL PYD
      Checks WHEEL, then replaces its .pyd with PYD and the .pyd's RECORD
      line with PYD's hash and size, keeping every other member's bytes,
      compression, timestamp and mode. The new wheel replaces WHEEL by
      rename, so a failure leaves WHEEL as it was.

It reads wheels as data and never imports or runs what they hold. Errors
go to stderr as "WHEEL: Error: ..." and exit 1.
"""

import base64
import csv
import hashlib
import io
import os
import shutil
import sys
import tempfile
import zipfile

PLATFORMS = ("win_amd64", "win32", "win_arm64")
PE_SUFFIXES = (".pyd", ".dll", ".exe")
# python/ngrok/__init__.py imports the extension as .ngrok.
PYD = "ngrok/ngrok.pyd"


class WheelError(Exception):
    pass


def platform_tag(name):
    # name-version(-build)?-python-abi-platform.whl. pip lowercases tags,
    # so WIN_AMD64 installs as win_amd64 and ANY as any.
    return name[: -len(".whl")].split("-")[-1].lower()


def is_windows(name):
    # A compressed tag set such as win_amd64.win32 is still Windows.
    return any(part.startswith("win") for part in platform_tag(name).split("."))


def wheels(directory):
    return sorted(n for n in os.listdir(directory) if n.endswith(".whl"))


def select(directory):
    found = {platform: [] for platform in PLATFORMS}
    errors = []
    for name in wheels(directory):
        # A compressed tag set such as any.manylinux_2_17_x86_64 is any too.
        if "any" in platform_tag(name).split("."):
            # pip installs it on Windows too, unsigned.
            errors.append(f"unexpected platform-independent wheel {name}")
            continue
        if not is_windows(name):
            continue
        tag = platform_tag(name)
        if tag in found:
            found[tag].append(name)
        else:
            errors.append(f"unexpected Windows wheel {name}")
    for platform, names in found.items():
        if not names:
            errors.append(f"no {platform} wheel in {directory}")
        elif len(names) > 1:
            errors.append(
                f"expected one {platform} wheel, found {len(names)}: {' '.join(names)}"
            )
    if errors:
        raise WheelError("; ".join(errors))
    return [os.path.join(directory, found[platform][0]) for platform in PLATFORMS]


def assemble(unsigned, signed, dist):
    os.makedirs(dist)
    sources = [os.path.join(unsigned, n) for n in wheels(unsigned) if not is_windows(n)]
    sources += [os.path.join(signed, n) for n in wheels(signed)]
    for source in sources:
        target = os.path.join(dist, os.path.basename(source))
        if os.path.exists(target):
            raise WheelError(
                f"{os.path.basename(source)} is in both {unsigned} and {signed}"
            )
        shutil.copy2(source, target)


def record_hash(data):
    return (
        "sha256="
        + base64.urlsafe_b64encode(hashlib.sha256(data).digest()).rstrip(b"=").decode()
    )


def safe(name):
    # Windows drops a trailing dot or space from each path component and
    # reads "name::$DATA" as "name", so such a member would overwrite
    # another one, such as the signed .pyd, when pip installs the wheel.
    parts = name.split("/")
    return not (
        name.startswith("/")
        or "\\" in name
        or ":" in name
        or any(part == "" or part.endswith((".", " ")) for part in parts)
    )


class Wheel:
    """A wheel read whole and checked; members maps name to (ZipInfo, bytes)."""

    def __init__(self, path):
        self.path = path
        with zipfile.ZipFile(path) as archive:
            infos = archive.infolist()
            names = [info.filename for info in infos]
            for name in names:
                if not safe(name):
                    raise WheelError(f"unsafe member path {name}")
            for name in sorted(set(names)):
                if names.count(name) > 1:
                    raise WheelError(f"{name} appears more than once")
            self.comment = archive.comment
            self.order = names
            self.members = {info.filename: (info, archive.read(info)) for info in infos}

        records = [
            n for n in names if n.count("/") == 1 and n.endswith(".dist-info/RECORD")
        ]
        if len(records) != 1:
            raise WheelError(f"expected one .dist-info/RECORD, found {len(records)}")
        self.record = records[0]

        listed = {}
        for row in csv.reader(
            io.StringIO(self.members[self.record][1].decode("utf-8"))
        ):
            if not row:
                continue
            if len(row) != 3:
                raise WheelError(f"malformed RECORD line {row!r}")
            if row[0] in listed:
                raise WheelError(f"RECORD lists {row[0]} more than once")
            listed[row[0]] = row
        if listed.get(self.record) != [self.record, "", ""]:
            raise WheelError(f"RECORD does not list itself as {self.record},,")
        for name, (_, data) in self.members.items():
            if name == self.record:
                continue
            row = listed.get(name)
            if row is None:
                raise WheelError(f"{name} is not listed in RECORD")
            if row[1] != record_hash(data) or row[2] != str(len(data)):
                raise WheelError(f"{name} does not match its RECORD entry")
        for name in listed:
            if name not in self.members:
                raise WheelError(f"RECORD lists {name}, which the wheel does not hold")

        pyds = [n for n in names if n.lower().endswith(".pyd")]
        if len(pyds) != 1:
            raise WheelError(f"expected one .pyd, found {len(pyds)}")
        self.pyd = pyds[0]
        if self.pyd != PYD:
            raise WheelError(f"the .pyd is {self.pyd}, not {PYD}")
        for name in names:
            if name != self.pyd and name.lower().endswith(PE_SUFFIXES):
                raise WheelError(f"{name} is a Windows binary besides the .pyd")

    def replace(self, data):
        record = self.members[self.record][1].decode("utf-8")
        lines = record.splitlines(keepends=True)
        for i, line in enumerate(lines):
            row = next(csv.reader([line]), None)
            if row and row[0] == self.pyd:
                ending = line[len(line.rstrip("\r\n")) :]
                out = io.StringIO()
                csv.writer(out, lineterminator=ending).writerow(
                    [self.pyd, record_hash(data), len(data)]
                )
                lines[i] = out.getvalue()
        new_record = "".join(lines).encode("utf-8")

        directory = os.path.dirname(os.path.abspath(self.path))
        fd, temp = tempfile.mkstemp(suffix=".whl", dir=directory)
        try:
            with os.fdopen(fd, "wb") as f, zipfile.ZipFile(f, "w") as archive:
                archive.comment = self.comment
                for name in self.order:
                    info, content = self.members[name]
                    if name == self.pyd:
                        content = data
                    elif name == self.record:
                        content = new_record
                    archive.writestr(info, content)
            os.chmod(temp, os.stat(self.path).st_mode & 0o777)
            os.replace(temp, self.path)
        except BaseException:
            os.unlink(temp)
            raise


def main(argv):
    command, args = (argv[1], argv[2:]) if len(argv) > 1 else ("", [])
    subject = args[0] if args else ""
    try:
        if command == "select" and len(args) == 1:
            print("\n".join(select(args[0])))
        elif command == "assemble" and len(args) == 3:
            assemble(*args)
        elif command == "check" and len(args) == 1:
            Wheel(args[0])
        elif command == "extract" and len(args) == 2:
            wheel = Wheel(args[0])
            with open(args[1], "wb") as f:
                f.write(wheel.members[wheel.pyd][1])
        elif command == "replace" and len(args) == 2:
            wheel = Wheel(args[0])
            with open(args[1], "rb") as f:
                wheel.replace(f.read())
        else:
            sys.exit(
                "usage: windows-wheel.py select DIR | assemble UNSIGNED SIGNED DIST"
                " | check WHEEL | extract WHEEL OUT | replace WHEEL PYD"
            )
    except (WheelError, zipfile.BadZipFile, OSError, UnicodeDecodeError) as e:
        print(f"{os.path.basename(subject)}: Error: {e}", file=sys.stderr)
        sys.exit(1)


main(sys.argv)
