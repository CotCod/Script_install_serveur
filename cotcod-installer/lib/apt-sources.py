#!/usr/bin/env python3
"""Repair unreachable official Debian/Ubuntu mirrors without touching third parties."""

from __future__ import annotations

import os
import re
import shutil
import socket
import stat
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path


APT_ETC = Path(os.environ.get("COTCOD_APT_ETC", "/etc/apt"))
BACKUP_ROOT = Path(
    os.environ.get("COTCOD_APT_BACKUP_DIR", "/var/lib/cotcod-installer/apt-source-backups")
)
OS_RELEASE = Path(os.environ.get("COTCOD_OS_RELEASE", "/etc/os-release"))
DEBIAN_HOST = re.compile(r"^(?:deb|security|ftp(?:\.[a-z0-9-]+)?)\.debian\.org$", re.I)
UBUNTU_HOST = re.compile(
    r"^(?:archive|security|ports)\.ubuntu\.com$|^[a-z0-9-]+\.(?:archive|ports)\.ubuntu\.com$",
    re.I,
)
LEGACY_ENTRY = re.compile(
    r"^(?P<prefix>\s*deb(?:-src)?\s+(?:\[[^]]*\]\s+)?)(?P<uri>\S+)(?P<space>\s+)(?P<suite>\S+)(?P<tail>.*)$"
)
_PROBE_CACHE: dict[tuple[str, tuple[str, ...]], bool] = {}


def read_os_release() -> dict[str, str]:
    values: dict[str, str] = {}
    try:
        lines = OS_RELEASE.read_text(encoding="utf-8").splitlines()
    except OSError as exc:
        raise RuntimeError(f"Impossible de lire {OS_RELEASE}: {exc}") from exc
    for line in lines:
        if "=" not in line or line.lstrip().startswith("#"):
            continue
        key, value = line.split("=", 1)
        values[key] = value.strip().strip('"').strip("'")
    return values


def distro_for_host(host: str, distro: str) -> bool:
    if distro == "debian":
        return bool(DEBIAN_HOST.fullmatch(host))
    if distro == "ubuntu":
        return bool(UBUNTU_HOST.fullmatch(host))
    return False


def probe_uri(uri: str, suites: list[str]) -> bool:
    """Return true only if an official InRelease endpoint responds successfully."""
    cache_key = (uri, tuple(suites))
    if cache_key in _PROBE_CACHE:
        return _PROBE_CACHE[cache_key]
    result = False
    try:
        parsed = urllib.parse.urlsplit(uri)
        if parsed.scheme not in {"http", "https"} or not parsed.hostname or parsed.port:
            return False
        if not socket.getaddrinfo(parsed.hostname, parsed.port or (443 if parsed.scheme == "https" else 80)):
            return False
        check_suites = [suite for suite in suites if suite and suite != "*"]
        if not check_suites:
            result = True
            _PROBE_CACHE[cache_key] = result
            return result
        for suite in check_suites:
            path = parsed.path.rstrip("/") + "/dists/" + urllib.parse.quote(suite, safe="/") + "/InRelease"
            url = urllib.parse.urlunsplit((parsed.scheme, parsed.netloc, path, "", ""))
            request = urllib.request.Request(url, headers={"User-Agent": "cotcod-installer/apt-check", "Range": "bytes=0-0"})
            with urllib.request.urlopen(request, timeout=5) as response:
                if response.status < 200 or response.status >= 400:
                    _PROBE_CACHE[cache_key] = False
                    return False
        result = True
    except (OSError, ValueError, urllib.error.URLError):
        result = False
    _PROBE_CACHE[cache_key] = result
    return result


def candidate_hosts(distro: str, original_host: str, uri: str, arch: str) -> list[str]:
    path = urllib.parse.urlsplit(uri).path.lower()
    if distro == "debian":
        if "security" in path or original_host == "security.debian.org":
            return ["deb.debian.org", "security.debian.org", "ftp.debian.org", "ftp.fr.debian.org"]
        return ["deb.debian.org", "ftp.debian.org", "ftp.fr.debian.org"]
    if distro == "ubuntu":
        if arch in {"arm64", "armhf", "armel", "ppc64el", "riscv64", "s390x"}:
            return ["ports.ubuntu.com"]
        if "security" in path or original_host == "security.ubuntu.com":
            return ["security.ubuntu.com", "archive.ubuntu.com"]
        return ["archive.ubuntu.com", "security.ubuntu.com"]
    return []


def replace_host(uri: str, host: str) -> str | None:
    parsed = urllib.parse.urlsplit(uri)
    if not parsed.hostname or parsed.port or parsed.username or parsed.password:
        return None
    netloc = host if ":" not in host else f"[{host}]"
    path = parsed.path
    if host == "deb.debian.org" and not path.strip("/"):
        path = "/debian-security" if "security" in uri else "/debian"
    if host == "ports.ubuntu.com" and path.rstrip("/") in {"", "/ubuntu"}:
        path = "/ubuntu-ports"
    return urllib.parse.urlunsplit((parsed.scheme or "https", netloc, path, parsed.query, parsed.fragment))


def append_component(value: str, component: str) -> str:
    """Append a source component before any inline comment, preserving line endings."""
    newline = "\r\n" if value.endswith("\r\n") else "\n" if value.endswith("\n") else ""
    body = value[: -len(newline)] if newline else value
    content, marker, comment = body.partition("#")
    if component.lower() not in {item.lower() for item in content.split()}:
        content += ("" if content.endswith((" ", "\t")) else " ") + component
    if marker and content and not content.endswith((" ", "\t")):
        content += " "
    return content + (marker + comment if marker else "") + newline


def rewrite_legacy(text: str, distro: str, arch: str) -> tuple[str, bool]:
    changed = False
    output: list[str] = []
    for line in text.splitlines(keepends=True):
        body = line.rstrip("\r\n")
        match = LEGACY_ENTRY.match(body)
        if not match:
            output.append(line)
            continue
        uri = match.group("uri")
        tail = match.group("tail")
        host = urllib.parse.urlsplit(uri).hostname or ""
        if distro == "ubuntu" and distro_for_host(host, distro):
            updated_tail = append_component(tail, "universe")
            if updated_tail != tail:
                tail = updated_tail
                changed = True
        replacement = choose_uri(uri, [match.group("suite")], distro, arch)
        if replacement != uri:
            uri = replacement
            changed = True
        output.append(
            match.group("prefix")
            + uri
            + match.group("space")
            + match.group("suite")
            + tail
            + line[len(body) :]
        )
    return "".join(output), changed


def choose_uri(uri: str, suites: list[str], distro: str, arch: str) -> str:
    parsed = urllib.parse.urlsplit(uri)
    host = parsed.hostname or ""
    if not distro_for_host(host, distro) or probe_uri(uri, suites):
        return uri
    for candidate in candidate_hosts(distro, host, uri, arch):
        if candidate == host:
            continue
        replacement = replace_host(uri, candidate)
        if replacement and probe_uri(replacement, suites):
            print(f"Miroir officiel indisponible ({host}); miroir accessible sélectionné : {candidate}")
            return replacement
    print(f"AVERTISSEMENT : aucun miroir officiel vérifié pour {uri}; entrée conservée.")
    return uri


def rewrite_deb822(text: str, distro: str, arch: str) -> tuple[str, bool]:
    changed = False
    output: list[str] = []
    stanza: list[str] = []

    def flush(lines: list[str]) -> list[str]:
        nonlocal changed
        if any(re.match(r"^\s*Enabled:\s*no\s*$", item, re.I) for item in lines):
            return lines
        suites: list[str] = []
        current_field = ""
        for item in lines:
            if item[:1].isspace():
                if current_field == "suites":
                    suites.extend(item.split())
            else:
                current_field = item.partition(":")[0].lower()
                if current_field == "suites":
                    suites.extend(item.partition(":")[2].split())
        result: list[str] = list(lines)
        uris: list[str] = []
        current_field = ""
        for item in lines:
            if item[:1].isspace():
                if current_field == "uris":
                    uris.extend(item.split())
            else:
                current_field = item.partition(":")[0].lower()
                if current_field == "uris":
                    uris.extend(item.partition(":")[2].split())

        # Fail2Ban, console-data, and some other required Ubuntu packages are in
        # Universe. Enable it only for source stanzas that contain exclusively
        # official Ubuntu mirrors; never add a component to a third-party URI.
        official_ubuntu_stanza = (
            distro == "ubuntu"
            and bool(uris)
            and all(distro_for_host(urllib.parse.urlsplit(uri).hostname or "", distro) for uri in uris)
        )
        if official_ubuntu_stanza:
            component_field = None
            component_lines: list[int] = []
            components: set[str] = set()
            current_field = ""
            for index, item in enumerate(result):
                if item[:1].isspace():
                    if current_field == "components":
                        component_lines.append(index)
                        components.update(item.partition("#")[0].split())
                else:
                    key, separator, value = item.partition(":")
                    current_field = key.lower() if separator else ""
                    if current_field == "components":
                        component_field = index
                        component_lines.append(index)
                        components.update(value.partition("#")[0].split())
            if "universe" not in {item.lower() for item in components}:
                if component_field is None:
                    result.append("Components: universe\n")
                else:
                    index = component_lines[-1]
                    if index == component_field:
                        key, _, value = result[index].partition(":")
                        result[index] = key + ":" + append_component(value, "universe")
                    else:
                        result[index] = append_component(result[index], "universe")
                changed = True

        in_uris = False
        for index, item in enumerate(result):
            if not item.strip():
                continue
            if not item[:1].isspace():
                key, separator, _ = item.partition(":")
                in_uris = bool(separator and key.lower() == "uris")
            if in_uris:
                def replace(match: re.Match[str]) -> str:
                    nonlocal changed
                    uri = match.group(0)
                    replacement = choose_uri(uri, suites, distro, arch)
                    changed |= replacement != uri
                    return replacement

                item = re.sub(r"https?://[^\s]+", replace, item)
                result[index] = item
        return result

    for line in text.splitlines(keepends=True):
        if not line.strip():
            output.extend(flush(stanza))
            stanza = []
            output.append(line)
        else:
            stanza.append(line)
    output.extend(flush(stanza))
    return "".join(output), changed


def source_files() -> list[Path]:
    candidates = [APT_ETC / "sources.list"]
    source_parts = APT_ETC / "sources.list.d"
    if source_parts.is_dir():
        candidates.extend(sorted(source_parts.iterdir()))
    return [
        path
        for path in candidates
        if path.is_file()
        and not path.is_symlink()
        and (path == APT_ETC / "sources.list" or path.suffix in {".list", ".sources"})
    ]


def repair() -> int:
    os_release = read_os_release()
    distro = os_release.get("ID", "")
    arch = os.environ.get("COTCOD_ARCH", "")
    if not arch:
        import subprocess

        result = subprocess.run(["dpkg", "--print-architecture"], capture_output=True, text=True, check=False)
        arch = result.stdout.strip() if result.returncode == 0 else "amd64"
    if distro not in {"debian", "ubuntu"}:
        print(f"Aucune réparation automatique de dépôts pour la distribution {distro!r}.")
        return 0

    modifications: list[tuple[Path, str, str, int]] = []
    for path in source_files():
        try:
            original = path.read_text(encoding="utf-8")
        except (OSError, UnicodeError) as exc:
            print(f"AVERTISSEMENT : lecture impossible de {path}: {exc}")
            continue
        if path.suffix == ".sources":
            updated, changed = rewrite_deb822(original, distro, arch)
        else:
            updated, changed = rewrite_legacy(original, distro, arch)
        if changed:
            modifications.append((path, original, updated, stat.S_IMODE(path.stat().st_mode)))

    if not modifications:
        print("Aucun miroir officiel Debian/Ubuntu à remplacer.")
        return 0

    timestamp = time.strftime("%Y%m%dT%H%M%SZ", time.gmtime()) + f"-{time.time_ns() % 1_000_000_000:09d}"
    backup_dir = BACKUP_ROOT / timestamp
    backup_dir.mkdir(parents=True, mode=0o700, exist_ok=False)
    backup_dir.chmod(0o700)
    for path, original, updated, mode in modifications:
        relative = path.relative_to(APT_ETC)
        backup = backup_dir / relative
        backup.parent.mkdir(parents=True, mode=0o700, exist_ok=True)
        backup.write_text(original, encoding="utf-8")
        backup.chmod(0o600)

    for path, original, updated, mode in modifications:
        fd, temporary = tempfile.mkstemp(prefix=f".{path.name}.cotcod.", dir=path.parent)
        try:
            with os.fdopen(fd, "w", encoding="utf-8") as handle:
                handle.write(updated)
                handle.flush()
                os.fsync(handle.fileno())
            os.chmod(temporary, mode)
            os.chown(temporary, path.stat().st_uid, path.stat().st_gid)
            os.replace(temporary, path)
        finally:
            if os.path.exists(temporary):
                os.unlink(temporary)
        print(f"Dépôt officiel réparé : {path}")
    print(f"Sauvegarde des sources APT : {backup_dir}")
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(repair())
    except (OSError, RuntimeError) as exc:
        print(f"ERREUR : réparation des dépôts impossible : {exc}")
        raise SystemExit(1)
