#!/usr/bin/env python3
"""Create a dependency-free CotCod installation report PDF from session JSON."""

import json
import sys
import textwrap
from datetime import datetime, timezone
from pathlib import Path


def pdf_string(value):
    raw = str(value).encode("cp1252", errors="replace")
    out = bytearray(b"(")
    for byte in raw:
        if byte in (ord("("), ord(")"), ord("\\")):
            out.extend(b"\\" + bytes((byte,)))
        elif byte < 32 or byte >= 127:
            out.extend(("\\%03o" % byte).encode("ascii"))
        else:
            out.append(byte)
    out.extend(b")")
    return bytes(out)


def sections(state):
    preparation = state.get("preparation", {})
    host = state.get("host", {})
    steps = state.get("steps", {})
    report = state.get("report", {})
    return [
        ("INFORMATIONS GÉNÉRALES — PÉRIMÈTRE ET SESSION", {
            "Session": state.get("session_id", ""),
            "Client": preparation.get("client", "Non renseigné"),
            "Serveur": preparation.get("hostname", "Non renseigné"),
            "Adresse IPv4": preparation.get("ip_address", "Non renseignée"),
            "Rôle": preparation.get("role", "Non renseigné"),
            "Criticité": preparation.get("criticality", "Non renseignée"),
            "Administrateurs autorisés": ", ".join(preparation.get("authorized_admins", [])) or "Non renseignés",
            "Début de session": state.get("started_at", ""),
            "Généré le": datetime.now(timezone.utc).strftime("%Y-%m-%d %H:%M UTC"),
            **report.get("general", {}),
        }),
        ("CHAPITRES 2 À 4 — SYSTÈME ET INSTALLATION INITIALE", {
            "Distribution": host.get("pretty_name", "Non relevée"),
            "Version": host.get("version", ""),
            "Architecture": host.get("architecture", ""),
            "Noyau": report.get("kernel", "Non relevé"),
            "Hostname constaté": report.get("hostname", "Non relevé"),
            "Inventaire initial": steps.get("base_installation", {}),
            "Vérification ISO": steps.get("iso_verification", {}),
            "Validation Debian Stable / Ubuntu Server LTS": steps.get("supported_release", {}),
            "Installation minimale": steps.get("minimal_installation", {}),
            "Revue des services": steps.get("services_review", {}),
            **report.get("system", {}),
        }),
        ("CHAPITRE 5 — PARTITIONNEMENT ET STOCKAGE", report.get("storage", {"État": "À renseigner"})),
        ("CHAPITRE 6 — CONFIGURATION RÉSEAU", report.get("network", {"État": "À renseigner"})),
        ("CHAPITRE 7 — GESTION DES UTILISATEURS", {
            **report.get("users", {"État": "À renseigner"}),
            "Compte root et coffre": steps.get("root_password_vault", {}),
        }),
        ("CHAPITRE 8 — SÉCURISATION SSH", report.get("ssh", {"État": "À renseigner"})),
        ("CHAPITRE 9 — AUTHENTIFICATION MULTIFACTEUR", report.get("mfa", {"État": "À renseigner"})),
        ("CHAPITRE 10 — PARE-FEU ET FILTRAGE RÉSEAU", report.get("firewall", {"État": "À renseigner"})),
        ("CHAPITRE 11 — PROTECTION CONTRE LA FORCE BRUTE", report.get("fail2ban", {"État": "À renseigner"})),
        ("CHAPITRE 12 — DURCISSEMENT SYSTÈME SYSCTL", report.get("sysctl", {"État": "À renseigner"})),
        ("CHAPITRE 13 — PROTECTION APPARMOR", report.get("apparmor", {"État": "À renseigner"})),
        ("JOURNALISATION LOCALE", report.get("logging", {"État": "À renseigner"})),
        ("CHAPITRE 14 — CONTRÔLE FINAL DE L'INSTALLATION", {
            "Étapes": steps,
            **report.get("final_audit", {}),
        }),
        ("ANNEXE — OBSERVATIONS", {
            "Non-conformités": state.get("non_conformities", []),
            "Observations": report.get("observations", "Aucune observation saisie."),
        }),
        ("ANNEXE — VALIDATION ET SIGNATURES", {
            "Statut du protocole": "complete" if steps.get("final_audit", {}).get("status") == "succeeded" else state.get("status", "in_progress"),
            "Technicien": report.get("technician", "À compléter"),
            "Date de validation": report.get("validated_at", "À compléter"),
            "Signature technicien": "________________________________________",
            "Nom du représentant client": report.get("validation", {}).get("client_representative", "À compléter"),
            "Fonction": report.get("validation", {}).get("representative_role", "À compléter"),
            "Signature réception": "________________________________________",
        }),
    ]


def make_operations_guide(state, destination):
    preparation = state.get("preparation", {})
    host = state.get("host", {})
    report = state.get("report", {})
    ssh = report.get("ssh", {})
    network = report.get("network", {})
    storage = report.get("storage", {})
    firewall = report.get("firewall", {})
    identities = report.get("users", {}).get("identities", [])
    administrators = preparation.get("authorized_admins", [])
    identity_summary = ", ".join(
        f"{item.get('display_name', '')} ({item.get('username', '')})".strip()
        for item in identities
    ) or ", ".join(administrators) or "Non renseignés"
    content = f"""DOCUMENTATION D'EXPLOITATION COTCOD — SETUP ESSENTIEL
Session : {state.get('session_id', '')}
Client : {preparation.get('client', 'Non renseigné')}
Serveur : {preparation.get('hostname', 'Non renseigné')}
Rôle : {preparation.get('role', 'Non renseigné')}
Système d'exploitation : {host.get('pretty_name', 'Non relevé')}
Version : {host.get('version', 'Non relevée')}
Administrateurs autorisés : {identity_summary}

RÉSEAU
Adresse IPv4 : {network.get('ipv4', preparation.get('ip_address', 'À renseigner'))}/{network.get('prefix', 'à renseigner')}
Interface : {network.get('interface', 'voir rapport d’installation')}
Passerelle : {network.get('gateway', 'à renseigner')}
DNS : 1.1.1.1 et 1.0.0.1
Fuseau horaire : Europe/Paris
Méthode : {network.get('method', 'voir rapport d’installation')}
Configuration : {network.get('config_file', 'voir rapport d’installation')}

COMPTES ET MOTS DE PASSE
Chaque administrateur dispose d’un compte nominatif et de sudo. Les secrets root,
TOTP et codes de récupération ne figurent pas dans ce document. Le mot de passe
root se trouve dans le Coffre des secrets CotCod. Les Recovery Codes sont remis
à chaque administrateur et conservés par lui seul.
Politique locale : minimum 8 caractères, majuscule, minuscule, chiffre et caractère
spécial; expiration 30 jours, avertissement 7 jours avant expiration.
Pour créer un nouvel administrateur : vérifier son autorisation CotCod, appliquer
la convention première lettre du prénom + huit premières lettres du nom, créer le
compte nominatif, définir son mot de passe conforme, appliquer chage -M 30 -m 1 -W 7,
l'ajouter au groupe sudo, déployer une clé ED25519, enrôler son TOTP et tester
clé + code TOTP depuis une nouvelle session avant de lui remettre l'accès.

SSH
Port d’administration : {ssh.get('port', 'voir le rapport d’installation')}/tcp
Fichier de configuration : /etc/ssh/sshd_config.d/99-cotcod.conf
Mode de démarrage : {ssh.get('activation_mode', 'voir le rapport d’installation')}
Authentification : clé ED25519 et TOTP; mot de passe SSH et accès root interdits.
Vérifier la configuration : sshd -t && sshd -T
Conserver une session active pendant toute modification et valider une nouvelle
connexion avant de fermer la session existante.

PARE-FEU
Solution : UFW; politique entrante deny, sortante allow; IPv6 activé.
Vérifier : ufw status verbose
Règles relevées à la clôture : {firewall.get('rules', 'voir rapport PDF')}
Seul le port SSH indiqué ci-dessus est autorisé en entrée.
Toute ouverture additionnelle relève d’une validation technique CotCod préalable et doit être documentée dans le changement de niveau supérieur.

FAIL2BAN
Configuration : /etc/fail2ban/jail.d/99-cotcod.conf
Jail : sshd; bantime 1h; findtime 10m; maxretry 5; ignoreip inclut 127.0.0.1/8 et ::1.
État : fail2ban-client status sshd
Journaux : journalctl -u fail2ban
Débloquer une adresse : sudo fail2ban-client set sshd unbanip ADRESSE_IP
Les adresses d’administration permanentes ne doivent être ajoutées à ignoreip
qu’après validation technique dans un niveau supérieur du référentiel.

SYSCTL
Fichier CotCod : /etc/sysctl.d/99-cotcod.conf
Vérifier : sudo sysctl --system
Après modification autorisée : sauvegarder le fichier, le modifier, puis exécuter
sudo sysctl --system et contrôler les valeurs avec sysctl NOM_DU_PARAMÈTRE.
Ne pas modifier directement /etc/sysctl.conf.

APPARMOR ET JOURNAUX
État des profils : sudo aa-status
Service : systemctl status apparmor
Journaux AppArmor : journalctl -eu apparmor
Journal système : journalctl -p crit..alert -b
Rotation des journaux : logrotate; état de stockage : journalctl --disk-usage.

STOCKAGE
Capacité et type de support : {storage.get('storage_types', storage.get('device_types', 'voir rapport PDF'))}
Périphériques et UUID : {storage.get('block_devices', 'voir rapport PDF')}\n{storage.get('uuids', '')}
Systèmes de fichiers : {storage.get('filesystems', 'voir rapport PDF')}
Montages et options : {storage.get('mounts', 'voir rapport PDF')}
Exceptions de partitionnement : {storage.get('partitioning_notes', {})}
Exceptions noexec/nosuid/nodev : {storage.get('mount_option_exceptions', {})}
Contrôler les montages avec findmnt --verify --verbose et les UUID avec blkid.
Les changements de partitionnement ou de fstab nécessitent une sauvegarde préalable,
un contrôle mount -a et une validation technique.

MFA — RÉINITIALISATION
1. Maintenir une session administrateur de secours ou l’accès console.
2. Désactiver temporairement le compte concerné avec usermod -L UTILISATEUR.
3. Supprimer l’ancien fichier : rm -f /home/UTILISATEUR/.google_authenticator.
4. Réenrôler avec google-authenticator -t -d -f -r 3 -R 30, remettre les nouveaux codes de récupération,
   puis tester une nouvelle connexion SSH avec clé et TOTP.
5. Réactiver le compte avec usermod -U UTILISATEUR après validation.
Ne jamais copier le secret TOTP ou les codes dans le rapport ou les journaux.

DÉPART D'UN ADMINISTRATEUR
Désactiver immédiatement le compte (usermod -L UTILISATEUR), retirer sa clé de
/home/UTILISATEUR/.ssh/authorized_keys, supprimer son enrôlement TOTP, mettre à jour
la liste des administrateurs CotCod et le Coffre des secrets, puis auditer les accès.

Sauvegardes de configuration avant modification : {Path(destination).parent / 'backups' / state.get('session_id', '')}
Rapport d'installation : {report.get('pdf_path', Path(destination).parent / (state.get('session_id', 'session') + '.pdf'))}
"""
    Path(destination).write_text(content, encoding="utf-8")
    Path(destination).chmod(0o600)


def flatten(value, prefix=""):
    if isinstance(value, dict):
        rows = []
        for key, item in value.items():
            label = f"{prefix}.{key}" if prefix else str(key)
            rows.extend(flatten(item, label))
        return rows or [f"{prefix}: {{}}"]
    if isinstance(value, list):
        if not value:
            return [f"{prefix}: aucun"]
        rows = []
        for index, item in enumerate(value, 1):
            rows.extend(flatten(item, f"{prefix}[{index}]"))
        return rows
    if isinstance(value, bool):
        value = "oui" if value else "non"
    return [f"{prefix}: {value}"]


def make_pdf(state, destination):
    required = ("iso_verification", "supported_release", "minimal_installation", "os_support", "base_installation", "services_review", "storage", "network", "users", "root_password_vault", "ssh_key_test", "ssh_password_test", "ssh", "mfa",
                "firewall", "firewall_access_test", "external_scan", "fail2ban", "fail2ban_test", "sysctl", "apparmor", "reboot_validation", "final_audit")
    steps = state.get("steps", {})
    missing = [name for name in required if steps.get(name, {}).get("status") != "succeeded"]
    if steps.get("base_reboot", {}).get("status") == "required" and steps.get("base_reboot", {}).get("completion_type") != "technician_attestation":
        missing.append("base_reboot")
    title = "RAPPORT PROVISOIRE — PROTOCOLE INCOMPLET" if missing else "RAPPORT D'INSTALLATION — SETUP ESSENTIEL"

    pages = []
    lines = [(title, True), ("Référentiel CotCod Setup Essentiel — version 1.0", False), ("", False)]
    if missing:
        lines.append(("Étapes non validées : " + ", ".join(missing), True))
        lines.append(("Ce document ne vaut pas déclaration de conformité.", True))
        lines.append(("", False))
    lines.append(("DOCUMENTATION D'EXPLOITATION", True))
    lines.extend((part, False) for part in textwrap.wrap(
        "Un fichier texte séparé accompagne ce PDF et rassemble les procédures réseau, comptes, SSH, UFW, Fail2Ban, Sysctl, AppArmor, journalisation, MFA et stockage.",
        width=92))
    lines.append(("", False))
    for heading, content in sections(state):
        lines.append((heading, True))
        for line in flatten(content):
            lines.extend((part, False) for part in textwrap.wrap(line, width=92, subsequent_indent="  ") or [""])
        lines.append(("", False))

    page = []
    for line, bold in lines:
        if len(page) >= 48:
            pages.append(page)
            page = []
        page.append((line, bold))
    if page:
        pages.append(page)

    objects = [None, None,
               b"<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>",
               b"<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica-Bold /Encoding /WinAnsiEncoding >>"]
    page_refs = []
    for page_lines in pages:
        content = bytearray()
        y = 790
        for line, bold in page_lines:
            font = b"F2" if bold else b"F1"
            size = 12 if bold else 9
            content.extend(b"BT /" + font + b" " + str(size).encode() + b" Tf 44 " + str(y).encode() + b" Td ")
            content.extend(pdf_string(line) + b" Tj ET\n")
            y -= 15
        page_id = len(objects) + 1
        stream_id = page_id + 1
        page_refs.append(page_id)
        objects.extend([
            f"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 595 842] /Resources << /Font << /F1 3 0 R /F2 4 0 R >> >> /Contents {stream_id} 0 R >>".encode(),
            b"<< /Length " + str(len(content)).encode() + b" >>\nstream\n" + content + b"endstream",
        ])
    objects[0] = ("<< /Type /Catalog /Pages 2 0 R >>").encode()
    kids = " ".join(f"{reference} 0 R" for reference in page_refs)
    objects[1] = f"<< /Type /Pages /Kids [{kids}] /Count {len(page_refs)} >>".encode()

    output = bytearray(b"%PDF-1.4\n%\xe2\xe3\xcf\xd3\n")
    offsets = [0]
    for index, body in enumerate(objects, 1):
        offsets.append(len(output))
        output.extend(f"{index} 0 obj\n".encode() + body + b"\nendobj\n")
    xref_offset = len(output)
    output.extend(f"xref\n0 {len(objects) + 1}\n0000000000 65535 f \n".encode())
    for offset in offsets[1:]:
        output.extend(f"{offset:010d} 00000 n \n".encode())
    output.extend(f"trailer\n<< /Size {len(objects) + 1} /Root 1 0 R >>\nstartxref\n{xref_offset}\n%%EOF\n".encode())
    Path(destination).write_bytes(output)
    Path(destination).chmod(0o600)
    guide_path = Path(destination).parent / f"{state.get('session_id', 'session')}-documentation-exploitation.txt"
    make_operations_guide(state, guide_path)
    return missing


def main():
    if len(sys.argv) != 3:
        raise SystemExit("Usage: report.py SESSION.json OUTPUT.pdf")
    source, destination = map(Path, sys.argv[1:])
    state = json.loads(source.read_text(encoding="utf-8"))
    missing = make_pdf(state, destination)
    print(f"PDF créé: {destination}")
    if missing:
        print("Rapport provisoire : étapes manquantes = " + ", ".join(missing))


if __name__ == "__main__":
    main()
