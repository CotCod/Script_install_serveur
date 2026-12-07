#!/usr/bin/env bash

fail2ban_jail_contains_ip() {
    local address=$1 status=$2
    printf '%s\n' "$status" \
        | python3 -c 'import re,sys; ip=sys.argv[1]; print("1" if re.search(r"(?<![0-9A-Fa-f:.])"+re.escape(ip)+r"(?![0-9A-Fa-f:.])",sys.stdin.read()) else "0")' "$address" \
        | grep -qx 1
}

record_manual_step() {
    local step=$1 label evidence="" required_step test_ip fail2ban_status_before fail2ban_status_after
    case "$step" in
        supported_release) label="Validation que la distribution et sa version sont Debian Stable ou Ubuntu Server LTS" ;;
        os_support) label="Validation de l'adéquation du système détecté à la demande client" ;;
        minimal_installation) label="Validation de l'installation minimale : aucun bureau, impression ou service non nécessaire" ;;
        root_password_vault) label="Validation de la conservation du mot de passe root dans le Coffre des secrets CotCod" ;;
        base_reboot) label="Redémarrage requis après mise à jour initiale (chapitre 4)" ;;
        services_review) label="Revue des services actifs et désactivation des services inutiles (chapitre 4)" ;;
        storage) label="Contrôle/validation du partitionnement et des montages (chapitre 5)" ;;
        network) label="Test de connectivité et validation réseau depuis le poste technicien (chapitre 6)" ;;
        users) label="Validation des comptes nominatifs, de sudo et des permissions (chapitre 7)" ;;
        ssh_key_test) label="Test d'une nouvelle connexion SSH ED25519 sur le port 22 avant durcissement (chapitre 8)" ;;
        ssh_password_test) label="Test d'une nouvelle connexion SSH par clé après désactivation du mot de passe (chapitre 8)" ;;
        ssh) label="Test d'une nouvelle connexion SSH par clé sur le port final (chapitre 8)" ;;
        mfa) label="Test de connexion SSH avec clé ED25519 et code TOTP (chapitre 9)" ;;
        firewall) label="Test de connectivité SSH après activation du pare-feu (chapitre 10)" ;;
        firewall_access_test) label="Test d'une nouvelle connexion SSH après activation UFW et AppArmor (chapitres 10 et 13)" ;;
        external_scan) label="Vérification externe qu'uniquement SSH est exposé (chapitre 10)" ;;
        fail2ban) label="Test de bannissement puis déblocage Fail2Ban depuis un poste de test (chapitre 11)" ;;
        fail2ban_test) label="Test de bannissement puis déblocage Fail2Ban depuis un poste de test (chapitre 11)" ;;
        reboot_validation) label="Validation après redémarrage du serveur (chapitres 10, 12 et 13)" ;;
        *) die "Étape manuelle inconnue : $step" ;;
    esac

    case "$step" in
        supported_release|os_support)
            [[ -n "$(jq -r '.host.distribution // empty' "$STATE_FILE")" && -n "$(jq -r '.host.version // empty' "$STATE_FILE")" ]] \
                || die "L'inventaire du système est absent."
            printf 'Système détecté : %s %s (%s)\n' "$(jq -r '.host.distribution' "$STATE_FILE")" "$(jq -r '.host.version' "$STATE_FILE")" "$(jq -r '.host.architecture' "$STATE_FILE")"
            prompt_text evidence "Référence de vérification de prise en charge (source officielle et statut Stable/LTS) : "
            [[ -n "$evidence" ]] || die "Une référence de validation de version est obligatoire."
            ;;
        minimal_installation)
            local running_services installed_components
            running_services=$(systemctl list-units --type=service --state=active --no-legend --no-pager 2>/dev/null || true)
            installed_components=$(cotcod_nonessential_server_packages | paste -sd, -)
            printf 'Services actuellement actifs :\n%s\n' "${running_services:-aucun service actif détecté}"
            printf 'Composants graphiques, impression, partage, services métiers, conteneurs, supervision ou sauvegarde détectés : %s\n' "${installed_components:-aucun paquet détecté dans ces catégories}"
            [[ -z "$installed_components" ]] \
                || die "L'installation n'est pas minimale : retirez ou faites valider ces composants avant de continuer : $installed_components. Aucun paquet ne sera purgé automatiquement."
            confirm_yes_no "Confirmez-vous que l’installation initiale est minimale : SSH Server et utilitaires système standards uniquement, sans bureau, impression, multimédia ni service métier ?" \
                || die "Le profil minimal n'est pas validé."
            evidence="services_actifs_a_l'installation=$running_services; composants_hors_perimetre_detectes=${installed_components:-aucun}; profil_minimal_confirme=SSH_Server_et_utilitaires_standards"
            ;;
        root_password_vault)
            [[ "$(jq -r '.steps.users.status // ""' "$STATE_FILE")" == succeeded ]] \
                || die "Configurez d'abord les comptes administrateurs."
            confirm_yes_no "Le mot de passe root est-il défini, réservé au dépannage local et enregistré dans le Coffre des secrets CotCod ?" \
                || die "La gestion du compte root doit être régularisée avant de poursuivre."
            evidence="mot de passe root conservé dans le Coffre des secrets CotCod; aucun secret n'a été saisi dans l'installateur"
            ;;
        storage)
            [[ "$(jq -r '.steps.base_installation.status // ""' "$STATE_FILE")" == succeeded ]] \
                || die "Terminez l'installation initiale avant de valider le stockage."
            [[ "$(jq -r '.steps.storage.audit_status // ""' "$STATE_FILE")" == inspected ]] \
                || die "Lancez d'abord l'inventaire avec --inspect-storage."
            [[ "$(jq -r '.steps.storage.mount_a.status // ""' "$STATE_FILE")" == succeeded ]] \
                || die "Le contrôle mount -a n'a pas réussi."
            prompt_text evidence "Schéma adapté au rôle, capacité/type, UUID, options noexec/nosuid/nodev ou justification des exceptions : "
            [[ -n "$evidence" ]] || die "La justification et les caractéristiques du stockage sont obligatoires."
            ;;
        services_review)
            [[ "$(jq -r '.steps.base_installation.status // ""' "$STATE_FILE")" == succeeded ]] \
                || die "Terminez l'installation initiale avant de revoir les services."
            jq -e '.steps.base_installation.inventory.running_services != null' "$STATE_FILE" >/dev/null \
                || die "L'inventaire des services actifs est absent; relancez --prepare-base."
            local running_services running_services_after
            local service_input service_unit service_active service_enabled service_json retained_units_json retained_services_json service_reason essential_units_json justification_required_units_json
            local -a service_units=()
            local -a retained_units=()
            local -a essential_units=()
            local -a justification_required_units=()
            local -A service_seen=()
            running_services=$(systemctl list-units --type=service --state=active --no-legend --no-pager) \
                || die "Impossible de relever les services actifs après installation."
            state_update '.steps.base_installation.inventory.running_services_after_install = $services | .report.system.running_services_after_install = $services' --arg services "$running_services"
            printf 'Services actifs après installation :\n%s\n' "$running_services"
            printf '\nServices reconnus comme nécessaires au système ou au Setup CotCod (aucune justification requise) :\n'
            while IFS= read -r service_unit; do
                [[ -n "$service_unit" ]] || continue
                cotcod_service_is_essential "$service_unit" && printf '  %s\n' "$service_unit"
            done < <(awk 'NF {print $1}' <<< "$running_services")
            printf 'Les autres services conservés devront être justifiés ou peuvent être désactivés après vérification.\n'
            prompt_text service_input "Unités de service inutiles à arrêter et désactiver (séparées par des espaces/virgules, ou aucun) : "
            [[ -n "$service_input" ]] || die "Indiquez les unités à désactiver, ou saisissez explicitement 'aucun'."
            if [[ "${service_input,,}" != aucun && "${service_input,,}" != none ]]; then
                read -r -a service_units <<< "${service_input//,/ }"
                ((${#service_units[@]} > 0)) || die "Aucune unité de service n'a été fournie."
                for service_unit in "${service_units[@]}"; do
                    [[ "$service_unit" =~ ^[A-Za-z0-9_.@:-]+$ ]] || die "Nom d'unité systemd invalide : $service_unit"
                    [[ -z "${service_seen[$service_unit]:-}" ]] || die "L'unité '$service_unit' apparaît plusieurs fois dans la liste."
                    service_seen[$service_unit]=1
                    cotcod_service_is_essential "$service_unit" \
                        && die "L'unité essentielle '$service_unit' ne peut pas être désactivée par cette étape."
                    case "$service_unit" in
                        ssh|ssh.service|sshd|sshd.service|ssh.socket|networking|networking.service|systemd-networkd|systemd-networkd.service|NetworkManager|NetworkManager.service|systemd-resolved|systemd-resolved.service|systemd-journald|systemd-journald.service|systemd-logind|systemd-logind.service|systemd-udevd|systemd-udevd.service|dbus|dbus.service|apparmor|apparmor.service|ufw|ufw.service|fail2ban|fail2ban.service|systemd-timesyncd|systemd-timesyncd.service)
                            die "L'unité essentielle '$service_unit' ne peut pas être désactivée par cette étape."
                            ;;
                    esac
                    [[ "$(systemctl is-active "$service_unit" 2>/dev/null || true)" == active ]] \
                        || die "L'unité '$service_unit' ne figure pas parmi les services actifs; retirez-la de la liste."
                    [[ "$(systemctl show "$service_unit" -p LoadState --value 2>/dev/null)" == loaded ]] \
                        || die "L'unité '$service_unit' n'est pas chargée ou n'existe pas."
                done
                printf 'Unités qui seront arrêtées et désactivées : %s\n' "${service_units[*]}"
                confirm_yes_no "Appliquer ces désactivations de services ?" \
                    || die "Revue des services annulée; aucune unité n'a été modifiée."
                for service_unit in "${service_units[@]}"; do
                    service_active=$(systemctl is-active "$service_unit" 2>/dev/null || true)
                    service_enabled=$(systemctl is-enabled "$service_unit" 2>/dev/null || true)
                    state_update '.steps.services_review.changes[$unit] = {previous_active:$active, previous_enabled:$enabled, status:"in_progress"}' \
                        --arg unit "$service_unit" --arg active "$service_active" --arg enabled "$service_enabled"
                    systemctl disable --now "$service_unit" \
                        || { state_update '.steps.services_review.changes[$unit].status = "failed"' --arg unit "$service_unit"; die "Impossible d'arrêter et désactiver $service_unit. L'état antérieur est enregistré dans la session."; }
                    [[ "$(systemctl is-active "$service_unit" 2>/dev/null || true)" != active ]] \
                        || { state_update '.steps.services_review.changes[$unit].status = "failed"' --arg unit "$service_unit"; die "La vérification d'arrêt a échoué pour $service_unit."; }
                    service_enabled=$(systemctl is-enabled "$service_unit" 2>/dev/null || true)
                    case "$service_enabled" in
                        enabled|enabled-runtime)
                            state_update '.steps.services_review.changes[$unit].status = "failed"' --arg unit "$service_unit"
                            die "La vérification de désactivation au démarrage a échoué pour $service_unit ($service_enabled)."
                            ;;
                    esac
                    state_update '.steps.services_review.changes[$unit].status = "succeeded" | .steps.services_review.changes[$unit].changed_at = $now' \
                        --arg unit "$service_unit"
                done
            else
                service_units=()
            fi
            if ((${#service_units[@]})); then
                service_json=$(printf '%s\n' "${service_units[@]}" | jq -R . | jq -s .)
            else
                service_json='[]'
            fi
            running_services_after=$(systemctl list-units --type=service --state=active --no-legend --no-pager) \
                || die "Impossible de relever les services actifs après désactivation."
            while IFS= read -r service_unit; do
                [[ -n "$service_unit" ]] || continue
                retained_units+=("$service_unit")
                if cotcod_service_is_essential "$service_unit"; then
                    essential_units+=("$service_unit")
                else
                    justification_required_units+=("$service_unit")
                fi
            done < <(awk 'NF {print $1}' <<< "$running_services_after")
            retained_services_json='{}'
            for service_unit in "${justification_required_units[@]}"; do
                while :; do
                    prompt_text service_reason "Justification du maintien du service actif $service_unit (au moins 20 caractères) : "
                    [[ ${#service_reason} -ge 20 ]] && break
                    warn "La justification de $service_unit est trop courte; précisez sa fonction pour ce serveur."
                done
                retained_services_json=$(jq --arg unit "$service_unit" --arg reason "$service_reason" '. + {($unit):$reason}' <<< "$retained_services_json")
            done
            if ((${#retained_units[@]} == 0)); then
                retained_services_json='{}'
                retained_units_json='[]'
                printf 'Aucun service actif à conserver après la revue.\n'
            else
                retained_units_json=$(printf '%s\n' "${retained_units[@]}" | jq -R . | jq -s .)
            fi
            if ((${#essential_units[@]})); then
                essential_units_json=$(printf '%s\n' "${essential_units[@]}" | jq -R . | jq -s .)
            else
                essential_units_json='[]'
            fi
            if ((${#justification_required_units[@]})); then
                justification_required_units_json=$(printf '%s\n' "${justification_required_units[@]}" | jq -R . | jq -s .)
            else
                justification_required_units_json='[]'
            fi
            state_update '.steps.services_review.disabled_units = $units | .steps.services_review.retained_units = $retained_units | .steps.services_review.essential_units = $essential | .steps.services_review.justification_required_units = $required | .steps.services_review.active_services_after_review = $active | .steps.services_review.retained_service_justifications = $reasons | .report.system.services_disabled = $units | .report.system.services_essential = $essential | .report.system.services_requiring_justification = $required | .report.system.services_retained_justification = $reasons | .report.system.running_services_after_review = $active' \
                --argjson units "$service_json" --argjson retained_units "$retained_units_json" \
                --argjson essential "$essential_units_json" --argjson required "$justification_required_units_json" \
                --argjson reasons "$retained_services_json" --arg active "$running_services_after"
            evidence="services_actifs_avant_revue=$running_services; services_arrêtés_désactivés=${service_units[*]:-aucun}; services_actifs_conservés_apres_revue=$running_services_after; services_système_sans_justification=${essential_units[*]:-aucun}; justifications_par_unité=$retained_services_json"
            ;;
        base_reboot)
            [[ "$(jq -r '.steps.base_reboot.status // ""' "$STATE_FILE")" == required ]] || die "Aucun redémarrage initial n'est requis dans cette session."
            [[ "$(cat /proc/sys/kernel/random/boot_id)" != "$(jq -r '.steps.base_reboot.boot_id_before' "$STATE_FILE")" ]] || die "Le noyau n'a pas redémarré depuis la mise à jour."
            ;;
        network)
            [[ "$(jq -r '.steps.storage.status // ""' "$STATE_FILE")" == succeeded ]] \
                || die "Validez d'abord le partitionnement et les montages."
            [[ "$(jq -r '.steps.network.audit_status // ""' "$STATE_FILE")" == inspected ]] \
                || die "Lancez d'abord l'inventaire avec --inspect-network."
            [[ "$(jq -r '.steps.network.configuration // "not_started"' "$STATE_FILE")" != in_progress && "$(jq -r '.steps.network.configuration // "not_started"' "$STATE_FILE")" != failed ]] \
                || die "Le retour arrière réseau doit être terminé et sa restauration vérifiée avant validation."
            [[ "$(jq -r '.steps.network.configuration // "not_started"' "$STATE_FILE")" == succeeded ]] \
                || die "Appliquez et confirmez d'abord la configuration réseau avec --configure-network."
            ;;
        users)
            [[ "$(jq -r '.steps.network.status // ""' "$STATE_FILE")" == succeeded ]] \
                || die "Validez d'abord la configuration réseau."
            ;;
        ssh)
            [[ "$(jq -r '.steps.users.status // ""' "$STATE_FILE")" == succeeded ]] \
                || die "Configurez et validez d'abord les comptes administrateurs."
            [[ "$(jq -r '.steps.ssh.hardening // ""' "$STATE_FILE")" == succeeded ]] \
                || die "Désactivez d'abord l'authentification SSH par mot de passe."
            [[ "$(jq -r '.steps.ssh.port_change // ""' "$STATE_FILE")" == succeeded ]] \
                || die "Changez d'abord le port SSH après le test intermédiaire."
            ;;
        ssh_password_test)
            [[ "$(jq -r '.steps.ssh.hardening // ""' "$STATE_FILE")" == succeeded ]] \
                || die "Désactivez d'abord l'authentification SSH par mot de passe."
            ;;
        ssh_key_test)
            [[ "$(jq -r '.steps.ssh.initial_configuration // ""' "$STATE_FILE")" == succeeded ]] \
                || die "Appliquez d'abord la configuration SSH initiale."
            ;;
        mfa)
            [[ "$(jq -r '.steps.ssh.status // ""' "$STATE_FILE")" == succeeded ]] \
                || die "Validez d'abord l'accès SSH par clé sur son port final."
            ;;
        firewall|firewall_access_test|external_scan)
            [[ "$(jq -r '.steps.firewall.status // ""' "$STATE_FILE")" == succeeded ]] \
                || die "Configurez d'abord UFW et validez l'accès SSH."
            if [[ "$step" == external_scan ]]; then
                [[ "$(jq -r '.steps.firewall_access_test.status // ""' "$STATE_FILE")" == succeeded ]] \
                    || die "Consignez d'abord le test SSH après activation du pare-feu."
            fi
            ;;
        fail2ban|fail2ban_test)
            [[ "$(jq -r '.steps.fail2ban.status // ""' "$STATE_FILE")" == succeeded ]] \
                || die "Configurez d'abord Fail2Ban."
            [[ "$(jq -r '.steps.external_scan.status // ""' "$STATE_FILE")" == succeeded ]] \
                || die "Consignez d'abord le scan externe après activation du pare-feu."
            while :; do
                prompt_value test_ip "Adresse IP du poste de test externe : "
                python3 -c 'import ipaddress,sys; ipaddress.ip_address(sys.argv[1])' "$test_ip" >/dev/null 2>&1 && break
                warn "Adresse IP invalide."
            done
            fail2ban_status_before=$(fail2ban-client status sshd 2>&1) \
                || die "Impossible de lire l’état de la jail sshd."
            if fail2ban_jail_contains_ip "$test_ip" "$fail2ban_status_before"; then
                die "L’adresse $test_ip est déjà bannie; choisissez un poste de test non banni pour contrôler un nouveau bannissement."
            fi
            printf 'Depuis %s, effectuez cinq connexions SSH échouées vers le port %s; n’utilisez pas la session technicien actuelle.\n' \
                "$test_ip" "$(jq -r '.steps.ssh.port' "$STATE_FILE")"
            read -r -p "Appuyez sur Entrée après les cinq échecs de connexion : " _ || die "Lecture interrompue."
            fail2ban_status_after=$(fail2ban-client status sshd 2>&1) \
                || die "Impossible de relire l’état de la jail sshd après le test."
            if ! fail2ban_jail_contains_ip "$test_ip" "$fail2ban_status_after"; then
                printf '%s\n' "$fail2ban_status_after"
                die "Fail2Ban n’a pas banni $test_ip après cinq échecs. Vérifiez les journaux SSH et Fail2Ban; l’étape reste non validée."
            fi
            fail2ban-client set sshd unbanip "$test_ip" \
                || die "Le test a banni $test_ip, mais son débannissement a échoué; débannissez-le manuellement avant de poursuivre."
            fail2ban_status_after=$(fail2ban-client status sshd 2>&1) \
                || die "Impossible de vérifier l’état après débannissement."
            if fail2ban_jail_contains_ip "$test_ip" "$fail2ban_status_after"; then
                die "$test_ip apparaît toujours dans la liste des IP bannies après la demande de débannissement."
            fi
            evidence="test SSH depuis $test_ip; bannissement automatique observé après cinq échecs; adresse débannie et absence vérifiée dans la jail sshd"
            ;;
        reboot_validation)
            for required_step in firewall firewall_access_test external_scan fail2ban fail2ban_test sysctl apparmor; do
                [[ "$(jq -r --arg step "$required_step" '.steps[$step].status // ""' "$STATE_FILE")" == succeeded ]] \
                    || die "Terminez d'abord l'étape '$required_step'."
            done
            [[ -n "$(jq -r '.steps.reboot_validation.boot_id_before // empty' "$STATE_FILE")" ]] \
                || die "La configuration n'a pas enregistré l'identifiant de démarrage avant le redémarrage."
            [[ "$(cat /proc/sys/kernel/random/boot_id)" != "$(jq -r '.steps.reboot_validation.boot_id_before' "$STATE_FILE")" ]] \
                || die "Le serveur n'a pas redémarré depuis la configuration des protections."
            ;;
    esac

    printf 'Étape manuelle à valider : %s\n' "$label"
    printf 'Ne confirmez qu’après avoir réalisé et vérifié ce contrôle.\n'
    confirm_yes_no "Consigner la réussite de ce contrôle ?" \
        || die "Validation annulée."
    if [[ -z "$evidence" ]]; then prompt_text evidence "Note ou référence de preuve (sans secret) : "; fi
    state_record_manual_step "$step" "$evidence"
    if [[ "$step" == supported_release || "$step" == os_support ]]; then
        state_update '.steps.os_support.status = "succeeded" | .steps.supported_release.status = "succeeded" | .steps.supported_release.evidence = $evidence' --arg evidence "$evidence"
    fi
    log "Étape manuelle '$step' consignée comme validée par le technicien."
}
