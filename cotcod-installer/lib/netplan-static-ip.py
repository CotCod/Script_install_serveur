#!/usr/bin/env python3
"""Remove conflicting IPv4/DNS Netplan values while preserving other settings."""

import fnmatch
import ipaddress
import os
import stat
import sys
import tempfile
from pathlib import Path

import yaml


def fail(message):
    raise SystemExit(message)


def as_values(value):
    return value if isinstance(value, list) else [value]


def interface_matches(device_id, settings, interface, mac, driver):
    if device_id == interface or settings.get("set-name") == interface:
        return True
    match = settings.get("match", {})
    if not isinstance(match, dict):
        return False
    names = match.get("name")
    if names is not None and any(fnmatch.fnmatchcase(interface, pattern) for pattern in as_values(names)):
        return True
    wanted_macs = match.get("macaddress")
    if mac and wanted_macs is not None:
        if any(str(value).lower() == mac.lower() for value in as_values(wanted_macs)):
            return True
    wanted_drivers = match.get("driver")
    if driver and wanted_drivers is not None:
        if any(fnmatch.fnmatchcase(driver, pattern) for pattern in as_values(wanted_drivers)):
            return True
    return False


def is_ipv4_address(value):
    address = value.get("address") if isinstance(value, dict) else value
    try:
        return ipaddress.ip_interface(str(address)).version == 4
    except ValueError:
        return False


def is_default_ipv4_route(route):
    if not isinstance(route, dict):
        return False
    destination = route.get("to", "")
    if str(destination).lower() == "default":
        via = route.get("via")
        if via is None:
            return False
        try:
            return ipaddress.ip_address(str(via)).version == 4
        except ValueError:
            return False
    try:
        network = ipaddress.ip_network(str(destination), strict=False)
    except ValueError:
        return False
    return network.version == 4 and network.prefixlen == 0


def clean_device(settings):
    changed = False
    addresses = settings.get("addresses")
    if isinstance(addresses, list):
        retained = [item for item in addresses if not is_ipv4_address(item)]
        if retained != addresses:
            changed = True
            if retained:
                settings["addresses"] = retained
            else:
                settings.pop("addresses", None)
    for key in ("dhcp4", "gateway4"):
        if key in settings:
            settings.pop(key)
            changed = True
    routes = settings.get("routes")
    if isinstance(routes, list):
        retained = [route for route in routes if not is_default_ipv4_route(route)]
        if retained != routes:
            changed = True
            if retained:
                settings["routes"] = retained
            else:
                settings.pop("routes", None)
    nameservers = settings.get("nameservers")
    if isinstance(nameservers, dict) and "addresses" in nameservers:
        nameservers.pop("addresses")
        changed = True
        if not nameservers:
            settings.pop("nameservers", None)
    return changed


def load_config(path):
    try:
        with path.open(encoding="utf-8") as source:
            data = yaml.safe_load(source)
    except (OSError, yaml.YAMLError) as error:
        fail(f"Lecture YAML impossible pour {path}: {error}")
    if data is None:
        return {}
    if not isinstance(data, dict):
        fail(f"Configuration Netplan non structurée dans {path}.")
    return data


def save_config(path, data):
    if path.is_symlink() or not path.is_file():
        fail(f"Le fichier Netplan {path} n'est pas un fichier régulier; modification refusée.")
    old_stat = path.stat()
    fd, temporary = tempfile.mkstemp(prefix=".cotcod-netplan.", dir=path.parent, text=True)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as destination:
            yaml.safe_dump(data, destination, sort_keys=False, allow_unicode=True, default_flow_style=False)
        os.chmod(temporary, stat.S_IMODE(old_stat.st_mode))
        os.chown(temporary, old_stat.st_uid, old_stat.st_gid)
        os.replace(temporary, path)
    except Exception:
        try:
            os.unlink(temporary)
        except OSError:
            pass
        raise


def main():
    if len(sys.argv) != 3:
        fail("Usage: netplan-static-ip.py ROOT INTERFACE")
    root = Path(sys.argv[1])
    interface = sys.argv[2]
    etc_dir = root / "etc/netplan"
    mac_path = root / "sys/class/net" / interface / "address"
    driver_path = root / "sys/class/net" / interface / "device/driver"
    try:
        mac = mac_path.read_text(encoding="ascii").strip()
    except OSError:
        mac = ""
    try:
        driver = driver_path.resolve().name
    except OSError:
        driver = ""

    target_ids = set()
    configs = []
    for config_dir in (root / "run/netplan", root / "lib/netplan", etc_dir):
        if not config_dir.is_dir():
            continue
        for path in sorted(config_dir.glob("*.yaml")):
            data = load_config(path)
            network = data.get("network", {})
            if not isinstance(network, dict):
                fail(f"Section network invalide dans {path}.")
            ethernets = network.get("ethernets", {})
            if not isinstance(ethernets, dict):
                fail(f"Section ethernets invalide dans {path}.")
            matches = [
                device_id
                for device_id, settings in ethernets.items()
                if isinstance(settings, dict)
                and interface_matches(str(device_id), settings, interface, mac, driver)
            ]
            global_nameservers = network.get("nameservers", {})
            has_global_dns = isinstance(global_nameservers, dict) and "addresses" in global_nameservers
            if (matches or has_global_dns) and config_dir != etc_dir:
                fail(f"Netplan définit {interface} dans {config_dir}; cette configuration n'est pas gérée automatiquement.")
            if matches:
                target_ids.update(matches)
            if config_dir == etc_dir:
                configs.append((path, data, network, ethernets, matches))

    if len(target_ids) > 1:
        fail(f"Plusieurs identifiants Netplan correspondent à {interface}: {', '.join(sorted(target_ids))}.")
    device_id = next(iter(target_ids), interface)

    # Global DNS addresses also merge with per-interface values; remove them so
    # the CotCod DNS pair is the only resolver set after the final file is read.
    for path, data, network, ethernets, matches in configs:
        changed = False
        for matched_id in matches:
            settings = ethernets[matched_id]
            changed = clean_device(settings) or changed
        global_nameservers = network.get("nameservers")
        if isinstance(global_nameservers, dict) and "addresses" in global_nameservers:
            global_nameservers.pop("addresses")
            changed = True
            if not global_nameservers:
                network.pop("nameservers", None)
        if changed:
            save_config(path, data)

    print(device_id)


if __name__ == "__main__":
    main()
