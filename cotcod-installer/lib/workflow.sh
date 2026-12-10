#!/usr/bin/env bash

collect_preparation() {
    local session_id=$1 client hostname hostname_prefix instance ip role criticality admins detected_ip choice admin_index other_index
    local -a admin_list
    while :; do
        prompt_value client "Nom du client : "
        [[ "$client" =~ ^[a-z0-9]([a-z0-9-]{0,30}[a-z0-9])?$ ]] && break
        warn "Nom client invalide : utilisez 1 à 32 minuscules, chiffres ou tirets."
    done
    while :; do
        prompt_value role "Rôle du serveur : "
        [[ "$role" =~ ^[a-z0-9]([a-z0-9-]{0,30}[a-z0-9])?$ ]] && break
        warn "Rôle invalide : utilisez 1 à 32 minuscules, chiffres ou tirets."
    done
    hostname_prefix="srv-${client}-${role}"
    while ((${#hostname_prefix} + 2 > 63)); do
        warn "Le hostname dépasserait la limite Linux de 63 caractères; raccourcissez le rôle du serveur."
        while :; do
            prompt_value role "Rôle du serveur (plus court) : "
            [[ "$role" =~ ^[a-z0-9]([a-z0-9-]{0,30}[a-z0-9])?$ ]] && break
            warn "Rôle invalide : utilisez 1 à 32 minuscules, chiffres ou tirets."
        done
        hostname_prefix="srv-${client}-${role}"
    done
    printf 'Nom proposé : %sXX\n' "$hostname_prefix"
    while :; do
        prompt_value instance "Numéro d’instance (deux chiffres) : "
        [[ "$instance" =~ ^[0-9]{2}$ ]] && break
        warn "Numéro invalide : saisissez exactement deux chiffres (00 à 99)."
    done
    hostname="${hostname_prefix}${instance}"
    printf 'Nom du serveur retenu : %s\n' "$hostname"

    detected_ip=$(detect_primary_ipv4) || detected_ip=
    if [[ -n "$detected_ip" ]]; then
        log "Adresse IPv4 principale détectée automatiquement : $detected_ip"
        while :; do
            read -r -p "Utiliser cette adresse ? [Y/n] " choice || die "Lecture interrompue."
            choice=${choice,,}
            case "$choice" in
                ""|y|yes) ip=$detected_ip; break ;;
                n|no) ip=; break ;;
                *) warn "Répondez par Y (yes) ou n (no)." ;;
            esac
        done
    else
        warn "Aucune adresse IPv4 principale détectée; saisissez-la manuellement."
        ip=
    fi
    if [[ -z "$ip" ]]; then
        while :; do
            prompt_value ip "Adresse IPv4 du serveur : "
            valid_ipv4 "$ip" && break
            warn "Adresse IPv4 invalide : saisissez quatre nombres entre 0 et 255, séparés par des points."
        done
    fi
    while :; do
        prompt_value criticality "Criticité (faible/moyenne/haute/critique) : "
        [[ "$criticality" =~ ^(faible|moyenne|haute|critique)$ ]] && break
        warn "Choisissez faible, moyenne, haute ou critique."
    done
    while :; do
        prompt_value admins "Comptes administrateurs autorisés (séparés par des virgules) : "
        if [[ ${#admins} -gt 512 || ! "$admins" =~ ^[a-z_][a-z0-9_-]*[a-z0-9_](,[a-z_][a-z0-9_-]*[a-z0-9_])*$ ]]; then
            warn "Liste invalide : saisissez des identifiants Linux séparés par des virgules."
            continue
        fi
        if [[ ",$admins," =~ ,(root|admin|administrator|support|tech|user|test|cotcod)(,|,) ]]; then
            warn "La liste contient un compte interdit par le protocole."
            continue
        fi
        IFS=, read -r -a admin_list <<< "$admins"
        local admins_valid=true
        for admin_index in "${!admin_list[@]}"; do
            if ((${#admin_list[$admin_index]} > 32)); then admins_valid=false; break; fi
            for other_index in "${!admin_list[@]}"; do
                [[ "$other_index" -gt "$admin_index" ]] || continue
                if [[ "${admin_list[$admin_index]}" == "${admin_list[$other_index]}" ]]; then admins_valid=false; break 2; fi
            done
        done
        [[ "$admins_valid" == true ]] || { warn "Chaque identifiant doit être unique et ne pas dépasser 32 caractères."; continue; }
        break
    done
    state_put_preparation "$client" "$hostname" "$ip" "$role" "$criticality" "$admins"
    log "Préparation enregistrée pour $hostname."
    state_show_preparation
    confirm_yes_no "Vérifiez ces informations et continuer ?" \
        || die "Préparation non confirmée; aucune action système effectuée."
    state_confirm_preparation
}

workflow_status() {
    jq -r --arg step "$1" '.steps[$step].status // "not_started"' "$STATE_FILE"
}

workflow_attest() {
    local step=$1 instruction=$2
    [[ "$(workflow_status "$step")" != succeeded ]] || return 0
    printf '\nContrôle technicien requis : %s\n' "$instruction"
    if [[ "$step" == fail2ban || "$step" == fail2ban_test ]]; then
        record_manual_step "$step"
        return
    fi
    read -r -p "Réalisez ce contrôle maintenant, puis appuyez sur Entrée pour le consigner. " _ || die "Lecture interrompue."
    record_manual_step "$step"
}

workflow_attest_admin_connections() {
    local step=$1 port=$2 method=$3 admin
    local step_status missing_test
    local -a admins
    mapfile -t admins < <(jq -r '.preparation.authorized_admins[]' "$STATE_FILE")
    step_status=$(workflow_status "$step")
    if [[ "$step_status" == succeeded ]]; then
        if [[ "$step" == ssh_key_test || "$step" == ssh_password_test ]]; then
            return 0
        fi
        missing_test=false
        for admin in "${admins[@]}"; do
            jq -e --arg step "$step" --arg admin "$admin" \
                '(.steps[$step].tested_admins // []) | index($admin) != null' "$STATE_FILE" >/dev/null 2>&1 \
                || missing_test=true
        done
        [[ "$missing_test" == true ]] || return 0
        log "Le contrôle SSH $step d'une ancienne session n'est pas détaillé par administrateur; une nouvelle vérification est requise."
        state_set_status "$step" not_started
    fi
    for admin in "${admins[@]}"; do
        jq -e --arg step "$step" --arg admin "$admin" \
            '(.steps[$step].tested_admins // []) | index($admin) != null' "$STATE_FILE" >/dev/null 2>&1 \
            && continue
        confirm_yes_no "L’administrateur $admin a-t-il ouvert une nouvelle session SSH $method sur le port $port et confirmé son accès ?" \
            || die "Le test SSH de $admin n'est pas validé; gardez les sessions de secours ouvertes."
        state_update '.steps[$step].tested_admins = (((.steps[$step].tested_admins // []) + [$admin]) | unique) | .steps[$step].last_admin_test_at = $now' \
            --arg step "$step" --arg admin "$admin"
    done
    record_manual_step "$step"
}

workflow_show_ssh_test_commands() {
    local port=$1 show_deployment=${2:-true} admin ip
    local windows_public_key windows_private_key remote_install_command
    local -a admins
    ip=$(jq -r '.preparation.ip_address' "$STATE_FILE")
    mapfile -t admins < <(jq -r '.preparation.authorized_admins[]' "$STATE_FILE")
    windows_public_key='$env:USERPROFILE\.ssh\id_ed25519.pub'
    windows_private_key='$env:USERPROFILE\.ssh\id_ed25519'
    remote_install_command='set -eu; umask 077; mkdir -p ~/.ssh; if ! grep -qxF "$(cat ~/cotcod-key.pub)" ~/.ssh/authorized_keys 2>/dev/null; then cat ~/cotcod-key.pub >> ~/.ssh/authorized_keys; fi; rm -f ~/cotcod-key.pub; chmod 700 ~/.ssh; chmod 600 ~/.ssh/authorized_keys'

    printf '\nCommandes à exécuter sur le poste du technicien (le serveur ne peut pas détecter son système d’exploitation).\n'
    if [[ "$show_deployment" == true ]]; then
        printf '\nLinux / macOS — créer la clé seulement si elle n’existe pas, puis l’installer :\n'
        printf '  test -f ~/.ssh/id_ed25519.pub || ssh-keygen -t ed25519 -a 100\n'
        printf '  Le transfert demandera le mot de passe actuel du compte administrateur sur le serveur. Saisissez-le dans l’invite SSH.\n'
        for admin in "${admins[@]}"; do
            printf '  ssh-copy-id -o PreferredAuthentications=password -o PubkeyAuthentication=no -i ~/.ssh/id_ed25519.pub %s@%s\n' "$admin" "$ip"
        done

        printf '\nWindows 10/11 PowerShell — OpenSSH Client :\n'
        printf '  Get-Command ssh, ssh-keygen, scp\n'
        printf '  if (-not (Test-Path "%s")) { ssh-keygen -t ed25519 -a 100 }\n' "$windows_public_key"
        printf '  scp et ssh demanderont le mot de passe actuel du compte administrateur dans leur invite.\n'
        for admin in "${admins[@]}"; do
            printf '  scp -o PreferredAuthentications=password -o PubkeyAuthentication=no -P %s "%s" %s@%s:cotcod-key.pub\n' "$port" "$windows_public_key" "$admin" "$ip"
            printf "  ssh -o PreferredAuthentications=password -o PubkeyAuthentication=no -p %s %s@%s '%s'\n" "$port" "$admin" "$ip" "$remote_install_command"
        done
    fi

    printf '\nOuvrez une nouvelle session de test par clé sur le port %s :\n' "$port"
    for admin in "${admins[@]}"; do
        printf '  Linux/macOS: ssh -p %s -i ~/.ssh/id_ed25519 %s@%s\n' "$port" "$admin" "$ip"
        printf '  Windows:    ssh -p %s -i "%s" %s@%s\n' "$port" "$windows_private_key" "$admin" "$ip"
    done
}

run_installation_workflow() {
    local session_id=$1 boot_id_before current_boot ssh_port
    printf '\n=== Assistant CotCod Setup Essentiel ===\n'
    printf 'L’assistant conserve sa progression. Après un redémarrage demandé, relancez simplement : sudo ./cotcod-installer.sh\n\n'
    preflight

    workflow_attest supported_release "Vérifiez la version détectée sur la page officielle Debian/Ubuntu et confirmez qu'elle est Stable ou Ubuntu Server LTS prise en charge."
    workflow_attest minimal_installation "Confirmez que l'installation initiale est minimale et n'inclut ni bureau, ni impression, ni multimédia, ni service métier."

    if [[ "$(jq -r '.preparation.client // empty' "$STATE_FILE")" == "" ]]; then
        collect_preparation "$session_id"
    elif [[ "$(jq -r '.steps.preparation.confirmed // false' "$STATE_FILE")" != true ]]; then
        state_show_preparation
        confirm_yes_no "Valider ces informations et continuer ?" \
            || die "Préparation non confirmée."
        state_confirm_preparation
    fi
    state_require_confirmed preparation

    if [[ "$(workflow_status base_installation)" != succeeded ]]; then
        if [[ "$(workflow_status base_installation)" == not_started ]]; then base_prepare; fi
        base_apply "$session_id"
    fi
    if [[ "$(workflow_status base_reboot)" == required ]]; then
        boot_id_before=$(jq -r '.steps.base_reboot.boot_id_before' "$STATE_FILE")
        current_boot=$(cat /proc/sys/kernel/random/boot_id)
        if [[ "$current_boot" == "$boot_id_before" ]]; then
            warn "Un redémarrage est requis pour continuer. Redémarrez le serveur, puis relancez sudo ./cotcod-installer.sh."
            return 0
        fi
        workflow_attest base_reboot "Le serveur a redémarré après les mises à jour."
    fi
    if [[ "$(workflow_status services_review)" == succeeded ]] \
        && ! jq -e '[.steps.services_review.retained_units | type == "array",
                     .steps.services_review.essential_units | type == "array",
                     .steps.services_review.justification_required_units | type == "array",
                     .steps.services_review.retained_service_justifications | type == "object",
                     .steps.services_review.active_services_after_review | type == "string"] | all' \
            "$STATE_FILE" >/dev/null 2>&1; then
        log "L'ancienne revue des services ne distingue pas les services essentiels de ceux à justifier; elle sera reprise."
        state_set_status services_review not_started
    fi
    workflow_attest services_review "Examinez les services actifs affichés; désactivez ceux qui ne sont pas nécessaires."

    if [[ "$(workflow_status storage)" == succeeded ]] && ! jq -e '.steps.storage.partitioning_notes != null' "$STATE_FILE" >/dev/null; then
        state_set_status storage not_started
    fi
    if [[ "$(workflow_status storage)" != succeeded ]]; then
        storage_inspect "$session_id"
        workflow_attest storage "Vérifiez les disques, systèmes de fichiers, montages et la validation de /etc/fstab."
    fi
    if [[ "$(workflow_status network)" != succeeded ]]; then
        if [[ "$(jq -r '.steps.network.audit_status // ""' "$STATE_FILE")" != inspected ]]; then network_inspect "$session_id"; fi
        if [[ "$(jq -r '.steps.network.configuration // "not_started"' "$STATE_FILE")" != succeeded ]]; then network_configure "$session_id"; fi
        network_inspect "$session_id"
        workflow_attest network "Depuis le poste technicien, vérifiez l’adresse fixe, la passerelle, le DNS et l’accès SSH."
    fi
    if [[ "$(workflow_status users)" != succeeded ]]; then users_apply "$session_id"; fi
    workflow_attest root_password_vault "Définissez le mot de passe root pour le dépannage local et consignez-le dans le Coffre des secrets CotCod; ne saisissez jamais ce secret dans l'installateur."

    if [[ "$(workflow_status ssh)" == succeeded ]] && ssh_socket_activation_present; then
        ssh_port=$(jq -r '.steps.ssh.port // empty' "$STATE_FILE")
        [[ -n "$ssh_port" ]] || die "Port SSH absent dans une ancienne session utilisant ssh.socket."
        ssh_switch_to_service_for_custom_port \
            || die "La reprise du changement de port nécessite la validation du technicien."
        state_update '.steps.ssh.status = "in_progress"'
    fi
    if [[ "$(workflow_status ssh)" != succeeded ]]; then
        if [[ "$(jq -r '.steps.ssh.initial_configuration // ""' "$STATE_FILE")" != succeeded ]]; then ssh_initial_configure "$session_id"; fi
        workflow_show_ssh_test_commands 22
        workflow_attest_admin_connections ssh_key_test 22 "avec clé ED25519"
        if [[ "$(jq -r '.steps.ssh.hardening // "not_started"' "$STATE_FILE")" != succeeded ]]; then ssh_harden "$session_id"; fi
        workflow_attest_admin_connections ssh_password_test 22 "par clé ED25519 après désactivation du mot de passe"
        if [[ "$(jq -r '.steps.ssh.port_change // "not_started"' "$STATE_FILE")" != succeeded ]]; then ssh_change_port "$session_id"; fi
        ssh_port=$(jq -r '.steps.ssh.port' "$STATE_FILE")
        workflow_show_ssh_test_commands "$ssh_port" false
        workflow_attest_admin_connections ssh "$ssh_port" "par clé ED25519 sur le port personnalisé"
    fi
    ssh_port=$(jq -r '.steps.ssh.port' "$STATE_FILE")
    workflow_attest_admin_connections ssh "$ssh_port" "par clé ED25519 sur le port personnalisé"
    if [[ "$(workflow_status mfa)" != succeeded ]]; then
        mfa_configure "$session_id"
    fi
    workflow_attest_admin_connections mfa "$ssh_port" "avec clé ED25519 et code TOTP"
    if [[ "$(workflow_status apparmor)" == succeeded ]] \
        && { ! dpkg-query -W -f='${db:Status-Status}' apparmor-profiles 2>/dev/null | grep -qx installed \
            || [[ ! -e /etc/apparmor.d/usr.sbin.sshd ]]; }; then
        state_set_status apparmor not_started
    fi
    if [[ "$(workflow_status firewall)" != succeeded || "$(workflow_status fail2ban)" != succeeded \
        || "$(workflow_status sysctl)" != succeeded || "$(workflow_status apparmor)" != succeeded ]]; then
        protection_configure "$session_id"
    fi
    workflow_attest_admin_connections firewall_access_test "$ssh_port" "par clé ED25519 et TOTP après activation d’UFW et AppArmor"
    workflow_attest external_scan "Depuis un réseau externe, vérifiez que seul le port SSH attendu est exposé."
    workflow_attest fail2ban_test "Effectuez cinq échecs SSH depuis un poste de test distinct, observez le bannissement, puis vérifiez le déblocage."

    if [[ "$(workflow_status reboot_validation)" != succeeded ]]; then
        boot_id_before=$(jq -r '.steps.reboot_validation.boot_id_before // empty' "$STATE_FILE")
        current_boot=$(cat /proc/sys/kernel/random/boot_id)
        if [[ -z "$boot_id_before" || "$current_boot" == "$boot_id_before" ]]; then
            warn "Redémarrez le serveur pour vérifier la persistance des protections, puis relancez sudo ./cotcod-installer.sh."
            return 0
        fi
        workflow_attest reboot_validation "Vérifiez après redémarrage l’accès SSH, le pare-feu et les services de protection."
    fi

    audit_final
    generate_session_report "$session_id"
}
