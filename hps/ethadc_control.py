"""Persist the ETHADC destination and control its systemd service."""
import ipaddress
import os
from pathlib import Path
import subprocess
import threading


class EthadcControl:
    unit = "endgame-ethadc.service"

    def __init__(self, path):
        self.path = Path(path)
        self.lock = threading.Lock()

    def _settings(self):
        try:
            lines = self.path.read_text().splitlines()
        except FileNotFoundError:
            return False, ""
        env = {}
        for raw in lines:
            line = raw.strip()
            if not line or line.startswith("#"):
                continue
            if "=" not in line:
                raise ValueError("Invalid ETHADC configuration file.")
            key, value = line.split("=", 1)
            env[key.strip()] = value.strip()
        if "ETHADC_ENABLED" not in env or "ETHADC_RECEIVER" not in env:
            raise ValueError("Incomplete ETHADC configuration file.")
        return env["ETHADC_ENABLED"] == "1", env["ETHADC_RECEIVER"]

    def _systemctl(self, *args):
        result = subprocess.run(["systemctl", *args, self.unit], capture_output=True,
                                text=True, check=True, timeout=18)
        return result.stdout.strip()

    def _status(self):
        enabled, receiver = self._settings()
        state = self._systemctl("show", "--property=SubState", "--value")
        return dict(enabled=enabled, receiver=receiver, state=state)

    def status(self):
        with self.lock:
            return self._status()

    def apply(self, data):
        if (not isinstance(data, dict) or set(data) != {"enabled", "receiver"}
                or type(data["enabled"]) is not bool or not isinstance(data["receiver"], str)):
            raise ValueError("Expected an enable setting and receiver IPv4 address.")
        receiver = data["receiver"].strip()
        enabled = data["enabled"]
        if receiver or enabled:
            try:
                ip = ipaddress.IPv4Address(receiver)
            except ValueError:
                raise ValueError("Enter the receiver's IPv4 address.") from None
            if (ip.is_multicast or ip.is_unspecified or ip.is_loopback
                    or ip.is_link_local or ip.is_reserved or int(ip) == 0xffffffff):
                raise ValueError("Enter a unicast receiver IPv4 address.")
        with self.lock:
            try:
                previous = self._settings()
            except (ValueError, KeyError):
                previous = None
            changed = (enabled, receiver) != previous
            if not enabled:
                # Keep Cubic selected until the sender has actually stopped.
                self._systemctl("stop")
            if changed:
                self.path.parent.mkdir(parents=True, exist_ok=True)
                temp = self.path.with_suffix(".tmp")
                try:
                    with temp.open("w") as output:
                        output.write(f"ETHADC_ENABLED={int(enabled)}\nETHADC_RECEIVER={receiver}\n")
                        output.flush()
                        os.fsync(output.fileno())
                    os.replace(temp, self.path)
                except BaseException:
                    try:
                        temp.unlink()
                    except OSError:
                        pass
                    raise
            if enabled:
                self._systemctl("--no-block", "restart" if changed else "start")
            return self._status()
