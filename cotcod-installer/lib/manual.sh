#!/usr/bin/env bash

record_manual_step() {
    local step=$1 label evidence required_step iso_source iso_algorithm iso_checksum iso_date expected_length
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
            prompt_text iso_source "Source officielle de téléchargement ou référence du média : "
            while :; do
                prompt_text iso_algorithm "Algorithme du checksum officiel (SHA-256 ou SHA-512) : "
                iso_algorithm=${iso_algorithm^^}
                case "$iso_algorithm" in
                    SHA-256|SHA256) iso_algorithm=SHA-256; expected_length=64; break ;;
                    SHA-512|SHA512) iso_algorithm=SHA-512; expected_length=128; break ;;
                    *) warn "Choisissez SHA-256 ou SHA-512, selon le manifeste officiel de la distribution." ;;
                esac
            done
            while :; do
                prompt_text iso_checksum "$iso_algorithm officiel (64 caractères hexadécimaux pour SHA-256, 128 pour SHA-512) : "
                [[ "$iso_checksum" =~ ^[A-Fa-f0-9]+$ && ${#iso_checksum} -eq $expected_length ]] && break
                warn "$iso_algorithm doit contenir exactement $expected_length caractères hexadécimaux."
            done
            while :; do
                prompt_text iso_date "Date de vérification (AAAA-MM-JJ) : "
                date -d "$iso_date" +%F >/dev/null 2>&1 && { iso_date=$(date -d "$iso_date" +%F); break; }
                warn "Date invalide; utilisez AAAA-MM-JJ."
            done
            evidence="source=$iso_source; algorithme=$iso_algorithm; checksum=$iso_checksum; vérifiée_le=$iso_date; checksum comparé au manifeste officiel signé avant installation"
            ;;
        supported_release|os_support)
            [[ -n "$(jq -r '.host.distribution // empty' "$STATE_FILE")" && -n "$(jq -r '.host.version // empty' "$STATE_FILE")" ]] \
                || die "L'inventaire du système est absent."
            printf 'Système détecté : %s %s (%s)\n' "$(jq -r '.host.distribution' "$STATE_FILE")" "$(jq -r '.host.version' "$STATE_FILE")" "$(jq -r '.host.architecture' "$STATE_FILE")"
            prompt_text evidence "Référence de vérification de prise en charge (source officielle et statut Stable/LTS) : "
            [[ -n "$evidence" ]] || die "Une référence de validation de version est obligatoire."
            ;;
        minimal_installation)
            confirm_yes_no "Confirmez-vous : installation minimale, sans interface graphique, serveur d'impression, serveur multimédia ni service métier ?" \
                || die "Le système ne respecte pas le profil minimal; corrigez-le avant de poursuivre."
            prompt_text evidence "Services non nécessaires supprimés et composants conservés (référence) : "
            [[ -n "$evidence" ]] || die "Consignez les services examinés."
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
            printf 'Désactivez et arrêtez après examen les services inutiles, puis attestez la revue.\n'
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
        state_update '.steps.iso_verification = {status:"succeeded", completion_type:"technician_attestation", source:$source, algorithm:$algorithm, checksum:$checksum, verified_at:$verified, evidence:$evidence, completed_at:$now}' \
            --arg source "$iso_source" --arg algorithm "$iso_algorithm" --arg checksum "$iso_checksum" --arg verified "$iso_date" --arg evidence "$evidence"
    fi
    log "Étape manuelle '$step' consignée comme validée par le technicien."
}
