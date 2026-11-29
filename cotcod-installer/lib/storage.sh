#!/usr/bin/env bash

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
