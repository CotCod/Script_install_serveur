#!/usr/bin/env bash

storage_fstab_add_options() {
    local mountpoint=$1 requested_options=$2 fstab=${3:-/etc/fstab}
    python3 - "$fstab" "$mountpoint" "$requested_options" <<'PY'
import os, stat, sys, tempfile
from pathlib import Path

path = Path(sys.argv[1])
mountpoint = sys.argv[2]
requested = sys.argv[3].split(",")
original = path.read_text(encoding="utf-8")
count = 0
updated = []
for line in original.splitlines(keepends=True):
    stripped = line.lstrip()
    if not stripped or stripped.startswith("#"):
        updated.append(line)
        continue
    body, marker, comment = line.partition("#")
    fields = body.split()
    if len(fields) >= 4 and fields[1].replace(r"\040", " ") == mountpoint:
        count += 1
        options = fields[3].split(",")
        for option in requested:
            if option not in options:
                options.append(option)
        fields[3] = ",".join(options)
        newline = "\n" if line.endswith("\n") else ""
        updated.append("\t".join(fields) + ("\t#" + comment.rstrip("\n") if marker else "") + newline)
    else:
        updated.append(line)
if count != 1:
    raise SystemExit(f"{mountpoint}: {count} entrées fstab exactes trouvées; une seule est requise")
metadata = path.stat()
fd, temporary = tempfile.mkstemp(prefix=".fstab.cotcod.", dir=str(path.parent))
try:
    with os.fdopen(fd, "w", encoding="utf-8") as stream:
        stream.write("".join(updated))
    os.chmod(temporary, stat.S_IMODE(metadata.st_mode))
    os.chown(temporary, metadata.st_uid, metadata.st_gid)
    os.replace(temporary, path)
except BaseException:
    try:
        os.unlink(temporary)
    except FileNotFoundError:
        pass
    raise
PY
}

storage_restore_fstab() {
    local original_content=$1 tmp
    tmp=$(mktemp /etc/.fstab.cotcod-restore.XXXXXX) || return 1
    printf '%s\n' "$original_content" > "$tmp" || { rm -f -- "$tmp"; return 1; }
    chmod --reference=/etc/fstab "$tmp" && chown --reference=/etc/fstab "$tmp" \
        && mv -f -- "$tmp" /etc/fstab
}

storage_removable_mountpoints() {
    findmnt --json --output TARGET,MAJ:MIN 2>/dev/null | python3 -c '
import json, subprocess, sys
mounts = json.load(sys.stdin).get("filesystems", [])
devices = {}
for line in subprocess.check_output(["lsblk", "-nrpo", "MAJ:MIN,RM,TRAN"], text=True).splitlines():
    fields = line.split()
    if len(fields) >= 2:
        transport = fields[2].lower() if len(fields) >= 3 else ""
        devices[fields[0]] = (fields[1] == "1" or transport == "usb")
seen = set()
def visit(items):
    for item in items:
        target = item.get("target")
        majmin = item.get("maj:min")
        if target and majmin and devices.get(majmin, False) and target not in seen:
            seen.add(target)
            print(target)
        visit(item.get("children", []))
visit(mounts)
'
}

storage_security_mount_targets() {
    local logical_target actual_target removable_target
    local -A seen=()
    for logical_target in /tmp /var/tmp /var/log /home; do
        [[ -d "$logical_target" ]] || continue
        actual_target=$(findmnt -n -o TARGET --target "$logical_target" 2>/dev/null || true)
        [[ -n "$actual_target" && "$actual_target" != / ]] || continue
        if [[ -z "${seen[$actual_target]:-}" ]]; then
            seen[$actual_target]=1
            printf '%s\n' "$actual_target"
        fi
    done
    while IFS= read -r removable_target; do
        [[ -n "$removable_target" ]] || continue
        if [[ -z "${seen[$removable_target]:-}" ]]; then
            seen[$removable_target]=1
            printf '%s\n' "$removable_target"
        fi
    done < <(storage_removable_mountpoints)
}

storage_review_mount_security() {
    local target actual_target current_options missing_options answer justification original_fstab fstab_matches
    local -a required_targets=(/var /var/log /tmp /home)
    local -a protected_targets=()
    local -a missing=()

    for target in "${required_targets[@]}"; do
        [[ -d "$target" ]] || continue
        actual_target=$(findmnt -n -o TARGET --target "$target" 2>/dev/null || true)
        if [[ "$actual_target" != "$target" ]]; then
            printf 'Aucune partition distincte pour %s (monté sur %s).\n' "$target" "${actual_target:-inconnu}"
            prompt_text justification "Justification du schéma de partitionnement pour $target : "
            [[ ${#justification} -ge 20 ]] || die "La justification du point de montage $target doit préciser le rôle, la capacité ou la contrainte technique."
            state_update '.steps.storage.partitioning_notes[$target] = $note' --arg target "$target" --arg note "$justification"
        fi
    done

    mapfile -t protected_targets < <(storage_security_mount_targets)
    for target in "${protected_targets[@]}"; do
        [[ -d "$target" ]] || continue
        actual_target=$(findmnt -n -o TARGET --target "$target" 2>/dev/null || true)
        [[ "$actual_target" == "$target" ]] || continue
        current_options=$(findmnt -n -o OPTIONS --mountpoint "$target" 2>/dev/null || true)
        missing=()
        local option
        for option in nodev nosuid noexec; do
            [[ ",$current_options," == *",$option,"* ]] || missing+=("$option")
        done
        ((${#missing[@]})) || continue
        printf 'Options de sécurité absentes sur %s : %s (options actuelles : %s)\n' \
            "$target" "${missing[*]}" "${current_options:-indisponibles}"
        fstab_matches=$(awk -v target="$target" 'BEGIN {escaped_space=sprintf("%c",92) "040"; pattern="\\" escaped_space} !/^[[:space:]]*#/ && NF >= 4 {mount=$2; gsub(pattern, " ", mount); if (mount == target) n++} END {print n+0}' /etc/fstab)
        if [[ "$fstab_matches" != 1 ]]; then
            prompt_text justification "Pas d'entrée fstab unique modifiable pour $target; justification et action prévue : "
            [[ ${#justification} -ge 20 ]] || die "La configuration de $target nécessite une justification et une action de régularisation."
            state_update '.steps.storage.mount_option_exceptions[$target] = {missing:$missing, justification:$note}' \
                --arg target "$target" --arg missing "$(IFS=,; printf '%s' "${missing[*]}")" --arg note "$justification"
            continue
        fi
        if confirm_yes_no "Ajouter nodev,nosuid,noexec à l'entrée fstab de $target et remonter le système de fichiers ?"; then
            [[ -f /etc/fstab && ! -L /etc/fstab ]] || die "/etc/fstab est absent ou est un lien symbolique; modification automatique refusée."
            original_fstab=$(cat /etc/fstab)
            backup_file /etc/fstab "$STATE_DIR/backups/$(jq -r '.session_id' "$STATE_FILE")"
            if ! storage_fstab_add_options "$target" nodev,nosuid,noexec; then
                storage_restore_fstab "$original_fstab" || die "Impossible de restaurer /etc/fstab après échec de mise à jour des options."
                die "Impossible de modifier l'unique entrée fstab de $target."
            fi
            if ! findmnt --verify --verbose >/dev/null 2>&1 || ! mount -o remount "$target"; then
                storage_restore_fstab "$original_fstab" || die "La modification de $target a échoué et /etc/fstab n'a pas pu être restauré."
                mount -o remount "$target" >/dev/null 2>&1 || true
                die "Le remontage sécurisé de $target a échoué; /etc/fstab a été restauré."
            fi
            current_options=$(findmnt -n -o OPTIONS --mountpoint "$target" 2>/dev/null || true)
            if [[ ",$current_options," != *,nodev,* || ",$current_options," != *,nosuid,* || ",$current_options," != *,noexec,* ]]; then
                storage_restore_fstab "$original_fstab" || die "Les options n'ont pas été appliquées et /etc/fstab n'a pas pu être restauré."
                mount -o remount "$target" >/dev/null 2>&1 || true
                die "Les options de sécurité ne sont pas toutes actives sur $target après remontage; /etc/fstab a été restauré."
            fi
            log "Options nodev,nosuid,noexec appliquées et vérifiées sur $target."
        else
            prompt_text justification "Justification de compatibilité pour les options manquantes sur $target : "
            [[ ${#justification} -ge 20 ]] || die "La justification de l'exception sur $target doit préciser l'incompatibilité ou le besoin du rôle."
            state_update '.steps.storage.mount_option_exceptions[$target] = {missing:$missing, justification:$note}' \
                --arg target "$target" --arg missing "$(IFS=,; printf '%s' "${missing[*]}")" --arg note "$justification"
        fi
    done
}

storage_inspect() {
    local session_id=$1
    local devices filesystems mounts fstab_check backup device_types uuids mount_a_output
    state_require_confirmed preparation
    [[ "$(jq -r '.steps.base_reboot.status // "not_required"' "$STATE_FILE")" != required ]] \
        || die "Le système attend un redémarrage après mise à jour. Redémarrez puis consignez --record-manual base_reboot avant de poursuivre."
    [[ "$(jq -r '.steps.base_installation.status // ""' "$STATE_FILE")" == succeeded ]] \
        || die "Terminez d'abord l'installation initiale (chapitre 4)."
    [[ "$(jq -r '.steps.services_review.status // ""' "$STATE_FILE")" == succeeded ]] \
        || die "Consignez d'abord la revue des services actifs avec --record-manual services_review."
    require_command lsblk
    require_command df
    require_command findmnt
    require_command blkid
    require_command mount

    devices=$(lsblk -f 2>&1 || true)
    filesystems=$(df -h 2>&1 || true)
    mounts=$(findmnt -rn -o TARGET,SOURCE,FSTYPE,SIZE,OPTIONS 2>&1 || true)
    fstab_check=$(findmnt --verify --verbose 2>&1 || true)
    backup=$(cat /etc/fstab 2>&1 || true)
    uuids=$(blkid 2>&1 || true)
    device_types=$(lsblk -dn -o NAME,ROTA,TRAN,MODEL,SIZE 2>&1 || true)
    if ! findmnt --verify --verbose >/dev/null 2>&1; then
        state_update '.steps.storage.audit_status = "failed" | .steps.storage.fstab_validation = $output' --arg output "$fstab_check"
        die "findmnt --verify signale une erreur dans /etc/fstab; corrigez-la avant le test mount -a."
    fi

    printf 'Types de stockage (ROTA=0 généralement flash/SSD, ROTA=1 généralement disque rotatif) :\n%s\n' "$device_types"
    printf '\nUUID et systèmes de fichiers :\n%s\n' "$uuids"
    printf '\nOptions de montage :\n%s\n' "$mounts"
    printf '\nValidation fstab :\n%s\n' "$fstab_check"
    storage_review_mount_security
    mounts=$(findmnt -rn -o TARGET,SOURCE,FSTYPE,SIZE,OPTIONS 2>&1 || true)
    fstab_check=$(findmnt --verify --verbose 2>&1 || true)
    backup=$(cat /etc/fstab 2>&1 || true)
    confirm_yes_no "Exécuter maintenant mount -a pour valider les montages définis dans /etc/fstab ?" \
        || die "Le test mount -a est obligatoire avant de valider le stockage."
    mount_a_output=$(mount -a 2>&1) || {
        state_update '.steps.storage.mount_a = {status:"failed", output:$output, checked_at:$now}' --arg output "$mount_a_output"
        die "mount -a a échoué; corrigez /etc/fstab avant de poursuivre."
    }
    findmnt --verify --verbose >/dev/null 2>&1 || die "La vérification de /etc/fstab échoue après mount -a."

    state_update '.steps.storage.audit_status = "inspected" | .steps.storage.mount_a = {status:"succeeded", output:$mount_output, checked_at:$now} | .steps.storage.inspected_at = $now | .report.storage = {block_devices:$devices, filesystems:$filesystems, mounts:$mounts, fstab:$fstab, fstab_validation:$fstab_check, uuids:$uuids, device_types:$device_types, mount_a:$mount_output, inspected_at:$now}' \
        --arg devices "$devices" --arg filesystems "$filesystems" \
        --arg mounts "$mounts" --arg fstab "$backup" --arg fstab_check "$fstab_check" \
        --arg uuids "$uuids" --arg device_types "$device_types" --arg mount_output "$mount_a_output"

    log "Inventaire stockage enregistré; mount -a a validé les montages demandés dans fstab."
    printf '%s\n' "$devices"
    printf '\n%s\n' "$filesystems"
    printf '\n%s\n' "$fstab_check"
    log "Après vérification du schéma, des UUID, de la capacité et des options de sécurité (avec justification des exceptions), consignez --record-manual storage --session $session_id."
}
