#!/usr/bin/env python3
"""Boot Lab 3's ARM images in QEMU and record the serial console."""

import argparse
import os
from pathlib import Path
import queue
import re
import shutil
import subprocess
import sys
import threading
import time


LAB = Path(__file__).resolve().parent
SHELL_PROMPT = r"^/(?:[^\r\n]*\S)? # *$"
BOOT_NOTICE = r"Please press Enter to activate this console\."
SHELL = re.compile(SHELL_PROMPT, re.MULTILINE)
BOOT = re.compile(f"{SHELL_PROMPT}|{BOOT_NOTICE}", re.MULTILINE)
KERNEL_PANIC = re.compile(r"Kernel panic - not syncing:[^\n]*")
ANSI = re.compile(r"\x1b\[[0-?]*[ -/]*[@-~]")
ARM = re.compile(r"^armv[5-8][a-z0-9]*$", re.MULTILINE)
POWER_DOWN = re.compile(r"reboot:\s+Power down|Power down\.", re.IGNORECASE)
CHECK_INIT = "dmesg | grep init"
COMMANDS = (
    "uname -a",
    "ls -l",
    CHECK_INIT,
    "busybox --help | head -15",
    "uname -m",
    "cat /proc/cmdline",
    "ps",
)


class VerificationError(Exception):
    """The emulator or guest failed a verification step."""


def clean_console(data):
    output = ANSI.sub("", data.decode("utf-8", errors="replace"))
    return re.sub(r"\r+\n?", "\n", output)


class SerialConsole:
    def __init__(self, process, raw_log):
        self.process = process
        self.raw_log = raw_log
        self.transcript = bytearray()
        self.chunks = queue.Queue()
        self.at_eof = False
        self.reader = threading.Thread(target=self._read_pipe, daemon=True)
        self.reader.start()

    def _read_pipe(self):
        try:
            while data := os.read(self.process.stdout.fileno(), 4096):
                self.chunks.put(data)
        except OSError as error:
            self.chunks.put(error)
        finally:
            self.chunks.put(None)

    def _read_chunk(self, deadline, description):
        if self.at_eof:
            return False
        try:
            data = self.chunks.get(timeout=max(0, deadline - time.monotonic()))
        except queue.Empty as error:
            raise VerificationError(f"Timed out while waiting for {description}.") from error
        if data is None:
            self.at_eof = True
            return False
        if isinstance(data, OSError):
            raise VerificationError(f"Could not read the QEMU console: {data}") from data
        self.transcript.extend(data)
        self.raw_log.write(data)
        self.raw_log.flush()
        return True

    def wait_for(self, pattern, seconds, description, start=0):
        deadline = time.monotonic() + seconds
        while True:
            output = clean_console(self.transcript[start:])
            panic = KERNEL_PANIC.search(output)
            if panic:
                raise VerificationError(panic.group())
            if pattern.search(output):
                return output
            if time.monotonic() >= deadline:
                raise VerificationError(f"Timed out while waiting for {description}.")
            if not self._read_chunk(deadline, description):
                raise VerificationError(f"QEMU closed the console before {description}.")

    def send(self, command=""):
        try:
            self.process.stdin.write(command.encode("ascii") + b"\n")
            self.process.stdin.flush()
        except OSError as error:
            raise VerificationError("QEMU closed its console while receiving input.") from error

    def drain(self, seconds):
        deadline = time.monotonic() + seconds
        while not self.at_eof:
            self._read_chunk(deadline, "QEMU to close its console")


def verify_guest(console, boot_timeout, command_timeout, shutdown_timeout):
    boot = console.wait_for(BOOT, boot_timeout, "Linux and BusyBox to boot")
    if not SHELL.search(boot):
        start = len(console.transcript)
        console.send()
        console.wait_for(SHELL, command_timeout, "the BusyBox shell prompt", start)

    results = {}
    for command in COMMANDS:
        start = len(console.transcript)
        console.send(command)
        results[command] = console.wait_for(SHELL, command_timeout, command, start)

    if not ARM.search(results["uname -m"]):
        raise VerificationError("`uname -m` did not report 32-bit ARM.")
    if not re.search(r"^Linux\s", results["uname -a"], re.MULTILINE):
        raise VerificationError("`uname -a` did not report a Linux kernel.")
    if not re.search(r"^BusyBox\s+v[0-9]", results["busybox --help | head -15"], re.MULTILINE):
        raise VerificationError("BusyBox did not report its version.")
    init_lines = results[CHECK_INIT].splitlines()
    if not any("init" in line and line.strip() != CHECK_INIT for line in init_lines):
        raise VerificationError("The guest kernel log did not report initialization.")

    start = len(console.transcript)
    console.send("poweroff")
    deadline = time.monotonic() + shutdown_timeout
    console.drain(shutdown_timeout)
    exit_code = console.process.wait(timeout=max(0, deadline - time.monotonic()))
    shutdown = clean_console(console.transcript[start:])
    if exit_code != 0 or not POWER_DOWN.search(shutdown):
        raise VerificationError(f"Could not verify guest poweroff (QEMU exit code {exit_code}).")


def run_verification(args, raw_path, text_path):
    qemu = shutil.which("qemu-system-arm")
    if not qemu:
        raise VerificationError("qemu-system-arm was not found on PATH.")
    artifacts = LAB / "artifacts"
    for filename in ("zImage", "rootfs.cpio.gz"):
        if not (artifacts / filename).is_file():
            raise VerificationError(f"Missing QEMU input: {artifacts / filename}")

    argv = [
        qemu, "-kernel", "zImage", "-initrd", "rootfs.cpio.gz", "-machine", "virt",
        "-nographic", "-m", "512", "--append", "root=/dev/ram0 rw console=ttyAMA0,115200 mem=512M",
    ]
    raw_path.parent.mkdir(exist_ok=True)
    with raw_path.open("wb") as raw_log, subprocess.Popen(
        argv,
        cwd=artifacts,
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
    ) as process:
        console = SerialConsole(process, raw_log)
        try:
            verify_guest(console, args.boot_timeout, args.command_timeout, args.shutdown_timeout)
        finally:
            if process.poll() is None:
                process.kill()
                process.wait(timeout=5)
            try:
                console.drain(5)
            except VerificationError as error:
                print(error, file=sys.stderr)
            finally:
                output = clean_console(console.transcript)
                text_path.write_text(output, encoding="utf-8", newline="\n")


def positive_seconds(value):
    seconds = int(value)
    if seconds < 1:
        raise argparse.ArgumentTypeError("seconds must be positive")
    return seconds


def main():
    parser = argparse.ArgumentParser(
        description=__doc__,
        epilog=(
            "Uses artifacts/zImage and artifacts/rootfs.cpio.gz beside this script. "
            "Writes logs/qemu-serial.raw and logs/qemu-boot.log, including any partial console "
            "output on failure. Success reports ARM Linux, BusyBox and guest poweroff."
        ),
    )
    parser.add_argument("--boot-timeout", type=positive_seconds, default=180, metavar="SECONDS")
    parser.add_argument("--command-timeout", type=positive_seconds, default=30, metavar="SECONDS")
    parser.add_argument("--shutdown-timeout", type=positive_seconds, default=60, metavar="SECONDS")
    args = parser.parse_args()

    raw_path = LAB / "logs" / "qemu-serial.raw"
    text_path = LAB / "logs" / "qemu-boot.log"
    try:
        run_verification(args, raw_path, text_path)
    except (VerificationError, OSError, subprocess.TimeoutExpired) as error:
        print(f"QEMU verification failed: {error}", file=sys.stderr)
        return 1
    print(f"Verified ARM Linux, BusyBox and guest poweroff. Console log: {text_path}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
