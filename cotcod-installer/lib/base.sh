#!/usr/bin/env bash

ensure_hostname_hosts_entry() {
    local hostname=$1 tmp
    tmp=$(mktemp /etc/.hosts.cotcod.XXXXXX) || die "Impossible de préparer /etc/hosts."
    awk -v hostname="$hostname" '
        BEGIN { found=0 }
        $1 == "127.0.1.1" {
            found=1
            has_hostname=0
            line=$1
            comment=""
            for (i=2; i<=NF; i++) {
                if ($i ~ /^#/) {
                    for (; i<=NF; i++) comment=comment (comment == "" ? "" : " ") $i
                    break
                }
                line=line " " $i
                if ($i == hostname) has_hostname=1
            }
            if (!has_hostname) line=line " " hostname
            if (comment != "") line=line " " comment
            print line
            next
        }
        { print }
        END { if (!found) print "127.0.1.1 " hostname }
    ' /etc/hosts > "$tmp" || { rm -f -- "$tmp"; die "Impossible de mettre à jour /etc/hosts."; }
    chmod --reference=/etc/hosts "$tmp"
    chown root:root "$tmp"
    mv -f -- "$tmp" /etc/hosts || die "Impossible d'installer la nouvelle configuration /etc/hosts."
}

base_prepare() {
    local hostname os kernel upgradable reboot_required package status services critical_packages
    local -a packages missing

    require_command dpkg-query
    require_command paste
    require_command uname

    source /etc/os-release
    packages=(vim curl wget sudo net-tools bash-completion htop unzip ufw fail2ban python3-systemd python3-yaml \
        apparmor apparmor-utils apparmor-profiles rsync logrotate ca-certificates locales console-setup console-data)
    [[ "${ID:-}" != debian ]] || packages+=(resolvconf)

    hostname=$(hostnamectl --static 2>/dev/null || hostname)
    os=${PRETTY_NAME:-${ID:-unknown} ${VERSION_ID:-}}
    kernel=$(uname -r)
    upgradable=$(apt list --upgradable 2>/dev/null | awk 'NR > 1 {sub(/\/.*/, "", $1); print $1}' | paste -sd, -)
    services=$(systemctl list-units --type=service --state=active --no-legend --no-pager) \
        || die "Impossible de relever les services actifs."
    [[ -e /var/run/reboot-required ]] && reboot_required=true || reboot_required=false
    critical_packages=$(dpkg-query -W -f='${binary:Package} ${Version} ${db:Status-Status}\n' \
        'linux-image-*' systemd libc6 openssl 2>/dev/null | awk '$3 == "installed" {print $1 "=" $2}' | sort)

    missing=()
    for package in "${packages[@]}"; do
        status=$(dpkg-query -W -f='${db:Status-Status}' "$package" 2>/dev/null || true)
        [[ "$status" == installed ]] || missing+=("$package")
    done

    local missing_csv
    missing_csv=$(IFS=,; printf '%s' "${missing[*]}")
    state_put_base_plan "$hostname" "$os" "$kernel" "${upgradable:-}" "$missing_csv" "$reboot_required" "${packages[*]}"
    state_update '.steps.base_installation.inventory.running_services = $services | .report.system.running_services_before_review = $services' \
        --arg services "$services"
    state_update '.steps.base_installation.inventory.critical_packages_before = $packages' --arg packages "$critical_packages"

    log "Inventaire initial enregistré en lecture seule."
    log "Paquets CotCod absents : ${missing_csv:-aucun}."
    log "Paquets pouvant être mis à jour : ${upgradable:-aucun détecté dans les index locaux}."
    log "Aucune mise à jour ni installation n'a été lancée."
}

base_apply() {
    local session_id=$1 target_hostname current_hostname boot_id base_status selections_backup critical_packages_before critical_packages_after
    local -a packages
    state_require_confirmed preparation
    [[ "$(jq -r '.steps.os_support.status // "not_started"' "$STATE_FILE")" == succeeded ]] \
        || die "La détection automatique de la distribution manque; relancez le préflight avant l'application."
    for required_attestation in iso_verification supported_release minimal_installation; do
        [[ "$(jq -r --arg step "$required_attestation" '.steps[$step].status // "not_started"' "$STATE_FILE")" == succeeded ]] \
            || die "L'attestation obligatoire '$required_attestation' doit être consignée avant les modifications système."
    done
    require_command apt-get
    require_command dpkg
    require_command hostnamectl
    require_command locale-gen
    require_command update-locale
    require_command localectl
    require_command timedatectl
    base_status=$(jq -r '.steps.base_installation.status // "not_started"' "$STATE_FILE")
    [[ "$base_status" == prepared || "$base_status" == in_progress ]] \
        || die "Le plan d'installation initial doit être préparé avant son application."

    state_show_preparation
    printf '\nCette étape mettra à jour le système et installera les outils CotCod. Une sauvegarde de /etc sera créée.\n'
    confirm_yes_no "Appliquer maintenant les mises à jour et la configuration de base ?" \
        || die "Application annulée; aucune modification système n'a été lancée."

    local backup_dir="$STATE_DIR/backups/$session_id"
    mkdir -p -- "$backup_dir"
    chmod 700 -- "$STATE_DIR/backups" "$backup_dir"
    backup_file /etc "$backup_dir"
    selections_backup="$backup_dir/dpkg-selections-before.txt"
    if [[ -e "$selections_backup" ]]; then
        selections_backup=$(mktemp "$backup_dir/dpkg-selections-retry.XXXXXX") \
            || die "Impossible de préparer la sauvegarde des sélections dpkg."
    fi
    dpkg --get-selections > "$selections_backup"
    chmod 600 -- "$selections_backup"

    target_hostname=$(jq -r '.preparation.hostname' "$STATE_FILE")
    current_hostname=$(hostnamectl --static 2>/dev/null || hostname)
    critical_packages_before=$(dpkg-query -W -f='${binary:Package} ${Version} ${db:Status-Status}\n' \
        'linux-image-*' systemd libc6 openssl 2>/dev/null | awk '$3 == "installed" {print $1 "=" $2}' | sort)

    packages=(vim curl wget sudo net-tools bash-completion htop unzip ufw fail2ban python3-systemd python3-yaml \
        apparmor apparmor-utils apparmor-profiles rsync logrotate ca-certificates locales console-setup console-data)
    source /etc/os-release
    [[ "${ID:-}" != debian ]] || packages+=(resolvconf)

    state_set_status base_installation in_progress
    state_set_status base_apt_update running
    if apt_update_strict; then
        state_set_status base_apt_update succeeded
    else
        state_set_status base_apt_update failed
        die "Échec d'apt-get update. Le système n'a pas poursuivi les étapes suivantes."
    fi

    state_set_status base_full_upgrade running
    if apt_run_logged "la mise à niveau complète du système" apt-get full-upgrade -y; then
        state_set_status base_full_upgrade succeeded
    else
        state_set_status base_full_upgrade failed
        die "Échec d'apt-get full-upgrade. Vérifiez l'état des paquets avant de poursuivre."
    fi

    state_set_status base_packages running
    if apt_run_logged "l'installation des outils CotCod (${packages[*]})" apt-get install -y --no-install-recommends "${packages[@]}"; then
        state_set_status base_packages succeeded
    else
        state_set_status base_packages failed
        die "Échec d'installation des outils CotCod. Vérifiez l'état des paquets avant de poursuivre."
    fi

    state_set_status base_system_configuration running
    if [[ "$current_hostname" != "$target_hostname" ]]; then
        hostnamectl set-hostname "$target_hostname" || { state_set_status base_system_configuration failed; die "Impossible de définir le hostname CotCod."; }
    fi
    ensure_hostname_hosts_entry "$target_hostname"
    if ! grep -qE '^[[:space:]]*fr_FR.UTF-8[[:space:]]+UTF-8([[:space:]]|$)' /etc/locale.gen; then
        printf '\nfr_FR.UTF-8 UTF-8\n' >> /etc/locale.gen
    fi
    unset LANGUAGE LC_ALL
    locale-gen fr_FR.UTF-8 || { state_set_status base_system_configuration failed; die "La génération de fr_FR.UTF-8 a échoué."; }
    update-locale --no-checks LANG=fr_FR.UTF-8 LANGUAGE=en_US:en \
        || { state_set_status base_system_configuration failed; die "Impossible de définir la locale française."; }
    local keyboard_tmp
    keyboard_tmp=$(mktemp /etc/default/.keyboard.cotcod.XXXXXX)
    if [[ -f /etc/default/keyboard ]]; then
        awk '
            BEGIN { model=layout=variant=options=backspace=0 }
            /^XKBMODEL=/ { if (!model++) print "XKBMODEL=\"pc105\""; next }
            /^XKBLAYOUT=/ { if (!layout++) print "XKBLAYOUT=\"us\""; next }
            /^XKBVARIANT=/ { if (!variant++) print "XKBVARIANT=\"\""; next }
            /^XKBOPTIONS=/ { if (!options++) print "XKBOPTIONS=\"\""; next }
            /^BACKSPACE=/ { if (!backspace++) print "BACKSPACE=\"guess\""; next }
            { print }
            END {
                if (!model) print "XKBMODEL=\"pc105\""
                if (!layout) print "XKBLAYOUT=\"us\""
                if (!variant) print "XKBVARIANT=\"\""
                if (!options) print "XKBOPTIONS=\"\""
                if (!backspace) print "BACKSPACE=\"guess\""
            }
        ' /etc/default/keyboard > "$keyboard_tmp"
    else
        printf 'XKBMODEL="pc105"\nXKBLAYOUT="us"\nXKBVARIANT=""\nXKBOPTIONS=""\nBACKSPACE="guess"\n' > "$keyboard_tmp"
    fi
    chmod 644 "$keyboard_tmp"
    chown root:root "$keyboard_tmp"
    mv -f -- "$keyboard_tmp" /etc/default/keyboard
    [[ -r /usr/share/keymaps/i386/qwerty/us.kmap.gz ]] \
        || { state_set_status base_system_configuration failed; die "La carte clavier US n'est toujours pas installée malgré console-data."; }
    local setupcon_output
    if setupcon_output=$(setupcon 2>&1); then
        log "Disposition clavier US appliquée à la console active."
    else
        warn "Le clavier US est configuré dans /etc/default/keyboard et sera appliqué à la console au prochain démarrage; l'application immédiate n'est pas disponible dans cet environnement : $setupcon_output"
    fi
    timedatectl set-timezone Europe/Paris || { state_set_status base_system_configuration failed; die "Impossible de définir le fuseau Europe/Paris."; }
    state_update '.steps.base_system_configuration = {status:"succeeded", hostname:$hostname, locale:"fr_FR.UTF-8", keyboard:"us", timezone:"Europe/Paris", configured_at:$now} | .report.system.hostname_requested=$hostname | .report.system.locale="fr_FR.UTF-8" | .report.system.keyboard="us" | .report.system.timezone="Europe/Paris"' \
        --arg hostname "$target_hostname"

    critical_packages_after=$(dpkg-query -W -f='${binary:Package} ${Version} ${db:Status-Status}\n' \
        'linux-image-*' systemd libc6 openssl 2>/dev/null | awk '$3 == "installed" {print $1 "=" $2}' | sort)
    if [[ -e /var/run/reboot-required || "$critical_packages_before" != "$critical_packages_after" ]]; then
        state_set_status base_reboot required
        boot_id=$(cat /proc/sys/kernel/random/boot_id)
        state_update '.steps.base_reboot = {status:"required", boot_id_before:$boot_id, critical_packages_before:$before, critical_packages_after:$after, requested_at:$now}' \
            --arg boot_id "$boot_id" --arg before "$critical_packages_before" --arg after "$critical_packages_after"
        warn "Le noyau, systemd, libc/OpenSSL ont changé ou le système demande un redémarrage. Redémarrez avant de poursuivre; l'installateur ne redémarrera pas la machine."
    else
        state_update '.steps.base_reboot = {status:"not_required", checked_at:$now}'
    fi
    state_set_status base_installation succeeded
    log "Mises à jour et outils CotCod installés."
}
