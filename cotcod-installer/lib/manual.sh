#!/usr/bin/env bash

fail2ban_jail_contains_ip() {
    local address=$1 status=$2
    printf '%s\n' "$status" \
        | python3 -c 'import re,sys; ip=sys.argv[1]; print("1" if re.search(r"(?<![0-9A-Fa-f:.])"+re.escape(ip)+r"(?![0-9A-Fa-f:.])",sys.stdin.read()) else "0")' "$address" \
        | grep -qx 1
}

record_manual_step() {
    local step=$1 label evidence="" required_step iso_source iso_algorithm iso_checksum iso_date expected_length iso_path calculated_checksum reference_checksum iso_default iso_candidate disabled_services retained_services iso_index test_ip fail2ban_status_before fail2ban_status_after
    local -a iso_candidates=()
    case "$step" in
        iso_verification) label="Vérification de la provenance, de l'empreinte de contrôle et de la date de l'image ISO (chapitre 3)" ;;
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
        external_scan) label="Vérification externe qu'uniquement SSH est exposé (chapitre 10)" ;;
        fail2ban) label="Test de bannissement puis déblocage Fail2Ban depuis un poste de test (chapitre 11)" ;;
        reboot_validation) label="Validation après redémarrage du serveur (chapitres 10, 12 et 13)" ;;
        *) die "Étape manuelle inconnue : $step" ;;
    esac

    case "$step" in
        iso_verification)
            local distro version arch
            distro=$(jq -r '.host.distribution // "unknown"' "$STATE_FILE")
            version=$(jq -r '.host.version // "unknown"' "$STATE_FILE")
            arch=$(jq -r '.host.architecture // "amd64"' "$STATE_FILE")
            if [[ "$distro" == debian ]]; then
                iso_default="https://cdimage.debian.org/debian-cd/current/$arch/iso-cd/SHA512SUMS"
            elif [[ "$distro" == ubuntu ]]; then
                iso_default="https://releases.ubuntu.com/$version/SHA256SUMS"
            else
                iso_default=""
            fi
            [[ -z "$iso_default" ]] || printf 'Manifeste officiel suggéré pour %s %s (%s) : %s\n' "$distro" "$version" "$arch" "$iso_default"
            iso_source=$iso_default
            if [[ -n "$iso_default" ]]; then
                read -r -p "Manifeste officiel (Entrée accepte l’URL suggérée) [$iso_default] : " iso_source || die "Lecture interrompue."
                iso_source=${iso_source:-$iso_default}
            else
                prompt_text iso_source "URL du manifeste officiel (et de sa signature) ou référence du média : "
            fi
            while :; do
                prompt_text iso_algorithm "Algorithme du checksum officiel (SHA-256 ou SHA-512) : "
                iso_algorithm=${iso_algorithm^^}
                case "$iso_algorithm" in
                    SHA-256|SHA256) iso_algorithm=SHA-256; expected_length=64; break ;;
                    SHA-512|SHA512) iso_algorithm=SHA-512; expected_length=128; break ;;
                    *) warn "Choisissez SHA-256 ou SHA-512, selon le manifeste officiel de la distribution." ;;
                esac
            done
            local nullglob_was_set=false
            shopt -q nullglob && nullglob_was_set=true
            shopt -s nullglob
            iso_candidates=(/media/*/*.iso /mnt/*.iso /mnt/*/*.iso /home/*/Downloads/*.iso /root/Downloads/*.iso "$PWD"/*.iso)
            [[ "$nullglob_was_set" == true ]] || shopt -u nullglob
            iso_path=""
            if ((${#iso_candidates[@]} == 1)); then
                iso_path=${iso_candidates[0]}
                printf 'ISO détectée : %s\n' "$iso_path"
            elif ((${#iso_candidates[@]} > 1)); then
                printf 'Plusieurs ISO détectées :\n'
                for iso_index in "${!iso_candidates[@]}"; do printf '  %s) %s\n' "$((iso_index + 1))" "${iso_candidates[$iso_index]}"; done
                while :; do
                    prompt_value iso_index "Numéro de l’ISO à vérifier (0 pour contrôle sur le poste technicien) : "
                    [[ "$iso_index" == 0 ]] && break
                    if [[ "$iso_index" =~ ^[0-9]+$ ]] && ((iso_index >= 1 && iso_index <= ${#iso_candidates[@]})); then
                        iso_path=${iso_candidates[$((iso_index - 1))]}
                        break
                    fi
                    warn "Choisissez un numéro de la liste ou 0 pour le contrôle externe."
                done
            else
                printf 'Aucune ISO trouvée sur le serveur; la comparaison utilisera l’empreinte calculée sur le poste technicien.\n'
            fi
            calculated_checksum=""
            if [[ -n "$iso_path" ]]; then
                [[ -f "$iso_path" && -r "$iso_path" ]] || die "Le fichier ISO indiqué est absent ou illisible : $iso_path"
                case "$iso_algorithm" in
                    SHA-256) calculated_checksum=$(sha256sum -- "$iso_path" | awk '{print $1}') ;;
                    SHA-512) calculated_checksum=$(sha512sum -- "$iso_path" | awk '{print $1}') ;;
                esac
                printf 'Empreinte calculée localement (%s) : %s\n' "$iso_algorithm" "$calculated_checksum"
            fi
            while :; do
                prompt_text reference_checksum "Empreinte attendue indiquée dans le manifeste officiel ($expected_length caractères hexadécimaux) : "
                [[ "$reference_checksum" =~ ^[A-Fa-f0-9]+$ && ${#reference_checksum} -eq $expected_length ]] && break
                warn "$iso_algorithm doit contenir exactement $expected_length caractères hexadécimaux."
            done
            if [[ -n "$calculated_checksum" ]]; then
                [[ "${calculated_checksum,,}" == "${reference_checksum,,}" ]] || die "L’empreinte calculée de l’ISO ne correspond pas au manifeste officiel; n’utilisez pas cette image."
                iso_checksum=$calculated_checksum
            else
                while :; do
                    prompt_text iso_checksum "Empreinte calculée sur le poste technicien ($expected_length caractères hexadécimaux) : "
                    [[ "$iso_checksum" =~ ^[A-Fa-f0-9]+$ && ${#iso_checksum} -eq $expected_length ]] && break
                    warn "$iso_algorithm doit contenir exactement $expected_length caractères hexadécimaux."
                done
                [[ "${iso_checksum,,}" == "${reference_checksum,,}" ]] || die "L’empreinte du poste technicien ne correspond pas à celle du manifeste officiel."
            fi
            while :; do
                prompt_text iso_date "Date de vérification (AAAA-MM-JJ) : "
                date -d "$iso_date" +%F >/dev/null 2>&1 && { iso_date=$(date -d "$iso_date" +%F); break; }
                warn "Date invalide; utilisez AAAA-MM-JJ."
            done
            evidence="source=$iso_source; algorithme=$iso_algorithm; empreinte_attendue=$reference_checksum; empreinte_vérifiée=$iso_checksum; méthode=$( [[ -n "$calculated_checksum" ]] && printf local_iso || printf poste_technicien ); ISO=${iso_path:-absente_du_serveur}; vérifiée_le=$iso_date; empreinte correspondante au manifeste officiel"
            ;;
        supported_release|os_support)
            [[ -n "$(jq -r '.host.distribution // empty' "$STATE_FILE")" && -n "$(jq -r '.host.version // empty' "$STATE_FILE")" ]] \
                || die "L'inventaire du système est absent."
            printf 'Système détecté : %s %s (%s)\n' "$(jq -r '.host.distribution' "$STATE_FILE")" "$(jq -r '.host.version' "$STATE_FILE")" "$(jq -r '.host.architecture' "$STATE_FILE")"
            prompt_text evidence "Référence de vérification de prise en charge (source officielle et statut Stable/LTS) : "
            [[ -n "$evidence" ]] || die "Une référence de validation de version est obligatoire."
            ;;
        minimal_installation)
            local running_services installed_components removed_services retained_services
            running_services=$(systemctl list-units --type=service --state=running --no-legend --no-pager 2>/dev/null || true)
            installed_components=$(dpkg-query -W -f='${binary:Package}\t${db:Status-Status}\n' 2>/dev/null | awk '$2=="installed" && $1 ~ /^(task-.*desktop|gnome|kde|plasma|xfce|cups|samba|apache2|nginx|mysql|mariadb|postgresql|docker|podman|plexmediaserver|jellyfin)/ {print $1}' | paste -sd, -)
            printf 'Services actuellement actifs :\n%s\n' "${running_services:-aucun service actif détecté}"
            printf 'Composants graphiques, impression, partage ou applicatifs détectés : %s\n' "${installed_components:-aucun paquet détecté dans ces catégories}"
            prompt_text removed_services "Services inutiles réellement arrêtés/désactivés (ou aucun) : "
            prompt_text retained_services "Services/composants conservés avec leur justification (ou aucun) : "
            [[ -n "$removed_services" && -n "$retained_services" ]] || die "Renseignez les deux listes; utilisez explicitement 'aucun' lorsqu’elles sont vides."
            confirm_yes_no "Après examen, confirmez-vous que seuls les services nécessaires au rôle du serveur restent actifs ?" \
                || die "Le profil minimal n'est pas validé."
            evidence="services_actifs_avant=$running_services; composants_installés_ciblés=${installed_components:-aucun}; services_arrêtés_désactivés=$removed_services; services_composants_conservés_justification=$retained_services"
            ;;
        root_password_vault)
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
        root_password_vault)
            [[ "$(jq -r '.steps.users.status // ""' "$STATE_FILE")" == succeeded ]] \
                || die "Configurez d'abord les comptes administrateurs."
            ;;
        services_review)
            [[ "$(jq -r '.steps.base_installation.status // ""' "$STATE_FILE")" == succeeded ]] \
                || die "Terminez l'installation initiale avant de revoir les services."
            jq -e '.steps.base_installation.inventory.running_services != null' "$STATE_FILE" >/dev/null \
                || die "L'inventaire des services actifs est absent; relancez --prepare-base."
            local running_services
            running_services=$(systemctl list-units --type=service --state=running --no-legend --no-pager) \
                || die "Impossible de relever les services actifs après installation."
            state_update '.steps.base_installation.inventory.running_services_after_install = $services | .report.system.running_services_after_install = $services' --arg services "$running_services"
            printf 'Services actifs après installation :\n%s\n' "$running_services"
            prompt_text disabled_services "Services inutiles arrêtés et désactivés (ou aucun) : "
            prompt_text retained_services "Services actifs conservés avec justification (ou aucun) : "
            [[ -n "$disabled_services" && -n "$retained_services" ]] || die "Renseignez les services arrêtés et conservés; utilisez 'aucun' si nécessaire."
            evidence="services_actifs_apres_installation=$running_services; services_arrêtés_désactivés=$disabled_services; services_conservés_justification=$retained_services"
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
        firewall|external_scan)
            [[ "$(jq -r '.steps.firewall.status // ""' "$STATE_FILE")" == succeeded ]] \
                || die "Configurez d'abord UFW et validez l'accès SSH."
            if [[ "$step" == external_scan ]]; then
                [[ "$(jq -r '.steps.firewall.completion_type // ""' "$STATE_FILE")" == technician_attestation ]] \
                    || die "Consignez d'abord le test SSH après activation du pare-feu."
            fi
            ;;
        fail2ban)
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
            for required_step in firewall external_scan fail2ban sysctl apparmor; do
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
    if [[ "$step" == iso_verification ]]; then
        state_update '.steps.iso_verification = {status:"succeeded", completion_type:"checksum_comparison", source:$source, algorithm:$algorithm, checksum:$checksum, reference_checksum:$reference, calculation_method:$method, iso_path:$iso_path, verified_at:$verified, evidence:$evidence, completed_at:$now}' \
            --arg source "$iso_source" --arg algorithm "$iso_algorithm" --arg checksum "$iso_checksum" --arg reference "$reference_checksum" \
            --arg method "$( [[ -n "$calculated_checksum" ]] && printf local_iso || printf poste_technicien )" --arg iso_path "${iso_path:-}" --arg verified "$iso_date" --arg evidence "$evidence"
    fi
    log "Étape manuelle '$step' consignée comme validée par le technicien."
}
