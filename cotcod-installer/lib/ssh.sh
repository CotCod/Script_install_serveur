#!/usr/bin/env bash

ssh_require_admin_ed25519_keys() {
    local username authorized_keys
    local -a admins
    mapfile -t admins < <(jq -r '.preparation.authorized_admins[]' "$STATE_FILE")
    for username in "${admins[@]}"; do
        authorized_keys="/home/$username/.ssh/authorized_keys"
        [[ -s "$authorized_keys" ]] \
            || die "La clé publique de $username est absente; déployez-la avec ssh-copy-id avant de continuer."
        ssh-keygen -lf "$authorized_keys" 2>/dev/null | grep -q '(ED25519)' \
            || die "Aucune clé ED25519 valide n’est installée pour $username dans $authorized_keys."
    done
}

ssh_initial_configure() {
    local session_id=$1 ssh_config effective initial_status
    state_require_confirmed preparation
    [[ "$(jq -r '.steps.base_installation.status // ""' "$STATE_FILE")" == succeeded ]] \
        || die "Terminez d'abord l'installation initiale."
    [[ "$(jq -r '.steps.users.status // ""' "$STATE_FILE")" == succeeded ]] \
        || die "Configurez d'abord les comptes administrateurs."
    initial_status=$(jq -r '.steps.ssh.initial_configuration // "not_started"' "$STATE_FILE")
    [[ "$initial_status" != succeeded ]] || { log "La configuration SSH initiale est déjà appliquée."; return 0; }
    case "$(jq -r '.steps.ssh.status // "not_started"' "$STATE_FILE")" in
        not_started|in_progress|failed) ;;
        *) die "État SSH inattendu; vérifiez la session et les sauvegardes." ;;
    esac

    printf 'Configuration SSH initiale : accès root interdit, mot de passe temporairement actif pour tester les clés.\n'
    confirm_yes_no "Installer ou reprendre la configuration initiale SSH ?" || die "Configuration SSH annulée."

    local backup_dir="$STATE_DIR/backups/$session_id"
    mkdir -p -- "$backup_dir"
    chmod 700 -- "$STATE_DIR/backups" "$backup_dir"
    backup_file /etc/ssh "$backup_dir"
    if ! apt-get install -y --no-install-recommends openssh-server; then
        state_set_status ssh failed
        die "Échec de l'installation d'OpenSSH."
    fi

    ssh_config=$(cat <<'EOF'
# Configuration CotCod - Setup Essentiel
Port 22
PermitRootLogin no
PubkeyAuthentication yes
PasswordAuthentication yes
KbdInteractiveAuthentication yes
UsePAM yes
PermitEmptyPasswords no
X11Forwarding no
AllowTcpForwarding no
AllowAgentForwarding no
PermitTunnel no
MaxAuthTries 3
LoginGraceTime 30
ClientAliveInterval 300
ClientAliveCountMax 2
StrictModes yes
EOF
)
    write_config_file /etc/ssh/sshd_config.d/99-cotcod.conf "$ssh_config"
    if ! sshd -t; then
        state_set_status ssh failed
        die "sshd -t a rejeté la configuration; restaurez la sauvegarde avant de poursuivre."
    fi
    effective=$(sshd -T 2>/dev/null)
    [[ "$effective" == *$'permitrootlogin no'* && "$effective" == *$'pubkeyauthentication yes'* && "$effective" == *$'passwordauthentication yes'* ]] \
        && [[ "$(awk '$1 == "port" {print $2; exit}' <<< "$effective")" == 22 ]] \
        || { state_set_status ssh failed; die "La configuration effective ne respecte pas les paramètres SSH CotCod."; }
    systemctl enable ssh || { state_set_status ssh failed; die "Impossible d'activer SSH au démarrage."; }
    if systemctl is-active --quiet ssh; then
        systemctl reload ssh || { state_set_status ssh failed; die "Impossible de recharger la configuration SSH initiale."; }
    else
        systemctl start ssh || { state_set_status ssh failed; die "Impossible de démarrer le service SSH."; }
    fi
    systemctl is-active --quiet ssh || { state_set_status ssh failed; die "Le service SSH n'est pas actif après rechargement."; }

    state_update '.steps.ssh = {status:"in_progress", initial_configuration:"succeeded", key_test:"pending", port_test:"pending", mfa_test:"pending", config_file:"/etc/ssh/sshd_config.d/99-cotcod.conf"} | .report.ssh = {version:$version, config_file:"/etc/ssh/sshd_config.d/99-cotcod.conf", root_login:"no", pubkey_authentication:"yes", password_authentication:"yes (temporary)", configured_at:$now}' \
        --arg version "$(sshd -V 2>&1 | head -n1)"
    log "Configuration SSH initiale appliquée. Gardez cette session ouverte."
    log "Déployez une clé ED25519 pour chaque administrateur, ouvrez une nouvelle session, puis consignez le test avec --record-manual ssh_key_test."
}

ssh_harden() {
    local session_id=$1 old_config new_config effective
    state_require_confirmed preparation
    [[ "$(jq -r '.steps.ssh.initial_configuration // ""' "$STATE_FILE")" == succeeded ]] \
        || die "Appliquez d'abord la configuration SSH initiale."
    [[ "$(jq -r '.steps.ssh_key_test.status // ""' "$STATE_FILE")" == succeeded ]] \
        || die "Validez une connexion ED25519 dans une nouvelle session avant de désactiver le mot de passe."
    ssh_require_admin_ed25519_keys
    [[ "$(jq -r '.steps.ssh.hardening // "not_started"' "$STATE_FILE")" == not_started ]] \
        || die "Le durcissement SSH a déjà commencé."

    printf 'Cette étape désactive uniquement l’authentification SSH par mot de passe. Le port ne change pas encore.\n'
    printf 'La session actuelle doit rester ouverte; testez ensuite une nouvelle connexion par clé.\n'
    confirm_yes_no "Désactiver maintenant l’authentification SSH par mot de passe ?" || die "Durcissement SSH annulé."

    local backup_dir="$STATE_DIR/backups/$session_id"
    mkdir -p -- "$backup_dir"
    chmod 700 -- "$STATE_DIR/backups" "$backup_dir"
    backup_file /etc/ssh/sshd_config.d/99-cotcod.conf "$backup_dir"
    old_config=$(cat /etc/ssh/sshd_config.d/99-cotcod.conf)
    new_config=$(awk '
        $1 == "PasswordAuthentication" { if (!pw) print "PasswordAuthentication no"; pw=1; next }
        $1 == "KbdInteractiveAuthentication" { if (!kbd) print "KbdInteractiveAuthentication no"; kbd=1; next }
        { print }
        END {
            if (!pw) print "PasswordAuthentication no"
            if (!kbd) print "KbdInteractiveAuthentication no"
        }
    ' <<< "$old_config")
    write_config_file /etc/ssh/sshd_config.d/99-cotcod.conf "$new_config"
    if ! sshd -t; then
        write_config_file /etc/ssh/sshd_config.d/99-cotcod.conf "$old_config"
        state_set_status ssh failed
        die "sshd -t a rejeté le durcissement; la configuration précédente a été restaurée."
    fi
    effective=$(sshd -T 2>/dev/null)
    [[ "$effective" == *$'passwordauthentication no'* && "$effective" == *$'kbdinteractiveauthentication no'* \
        && "$effective" == *$'permitrootlogin no'* && "$effective" == *$'pubkeyauthentication yes'* ]] \
        || { write_config_file /etc/ssh/sshd_config.d/99-cotcod.conf "$old_config"; state_set_status ssh failed; die "Les valeurs effectives de sshd ne correspondent pas au plan; la configuration précédente a été restaurée."; }
    systemctl reload ssh || { write_config_file /etc/ssh/sshd_config.d/99-cotcod.conf "$old_config"; systemctl reload ssh || true; state_set_status ssh failed; die "Le rechargement SSH a échoué; la configuration précédente a été restaurée."; }
    state_update '.steps.ssh.hardening = "succeeded" | .steps.ssh.status = "in_progress" | .report.ssh.password_authentication = "no" | .report.ssh.root_login = "no" | .report.ssh.public_key_authentication = "yes" | .report.ssh.configured_at = $now'
    log "Authentification par mot de passe désactivée. Gardez la session actuelle ouverte."
    log "Testez une nouvelle connexion par clé sur le port 22 puis utilisez --record-manual ssh_password_test --session $session_id."
}

ssh_change_port() {
    local session_id=$1 port old_config new_config effective backup_dir effective_port_count attempts
    state_require_confirmed preparation
    [[ "$(jq -r '.steps.ssh.hardening // ""' "$STATE_FILE")" == succeeded ]] \
        || die "Désactivez d'abord l'authentification par mot de passe."
    [[ "$(jq -r '.steps.ssh_password_test.status // ""' "$STATE_FILE")" == succeeded ]] \
        || die "Validez d'abord une nouvelle connexion par clé sur le port actuel."
    ssh_require_admin_ed25519_keys
    [[ "$(jq -r '.steps.ssh.port_change // "not_started"' "$STATE_FILE")" == not_started ]] \
        || die "Le changement de port SSH a déjà commencé."
    require_command shuf
    require_command ss
    attempts=0
    while ((attempts < 50)); do
        port=$(shuf -i 49152-65535 -n 1) || die "Impossible de choisir un port SSH aléatoire."
        if ! ss -H -ltn | awk -v port="$port" '$4 ~ (":" port "$") {used=1} END {exit used}'; then
            attempts=$((attempts + 1))
            continue
        fi
        break
    done
    ((attempts < 50)) || die "Aucun port libre n'a été trouvé dans la plage CotCod."
    printf 'Le port SSH va passer de 22 à %s/tcp. Gardez cette session ouverte et vérifiez l’accès console.\n' "$port"
    confirm_yes_no "Déplacer SSH vers le port $port maintenant ?" || die "Changement de port annulé."
    backup_dir="$STATE_DIR/backups/$session_id"
    mkdir -p -- "$backup_dir"
    chmod 700 -- "$STATE_DIR/backups" "$backup_dir"
    backup_file /etc/ssh/sshd_config.d/99-cotcod.conf "$backup_dir"
    old_config=$(cat /etc/ssh/sshd_config.d/99-cotcod.conf)
    new_config=$(awk -v port="$port" '
        $1 == "Port" { if (!seen++) print "Port " port; next }
        { print }
        END { if (!seen) print "Port " port }
    ' <<< "$old_config")
    write_config_file /etc/ssh/sshd_config.d/99-cotcod.conf "$new_config"
    if ! sshd -t; then
        write_config_file /etc/ssh/sshd_config.d/99-cotcod.conf "$old_config"
        state_set_status ssh failed
        die "sshd -t a rejeté le nouveau port; la configuration précédente a été restaurée."
    fi
    effective=$(sshd -T 2>/dev/null) || { write_config_file /etc/ssh/sshd_config.d/99-cotcod.conf "$old_config"; state_set_status ssh failed; die "Impossible de lire la configuration SSH effective; la configuration précédente a été restaurée."; }
    effective_port_count=$(awk '$1 == "port" {count++; if ($2 != expected) wrong=1} END {print count+0; exit wrong}' expected="$port" <<< "$effective") || effective_port_count=0
    [[ "$effective_port_count" == 1 ]] && grep -Fqx 'passwordauthentication no' <<< "$effective" \
        || { write_config_file /etc/ssh/sshd_config.d/99-cotcod.conf "$old_config"; state_set_status ssh failed; die "La configuration SSH effective ne correspond pas uniquement au port prévu; configuration restaurée."; }
    systemctl reload ssh || { write_config_file /etc/ssh/sshd_config.d/99-cotcod.conf "$old_config"; systemctl reload ssh || true; state_set_status ssh failed; die "Le rechargement de SSH a échoué; configuration précédente restaurée."; }
    if ! ss -H -ltn | awk -v port="$port" '$4 ~ (":" port "$") {found=1} END {exit !found}' \
        || ss -H -ltn | awk '$4 ~ /:22$/ {found=1} END {exit !found}'; then
        write_config_file /etc/ssh/sshd_config.d/99-cotcod.conf "$old_config"
        systemctl reload ssh || true
        state_set_status ssh failed
        die "Le nouveau port n'est pas seul à l'écoute (activation par socket possible); configuration précédente restaurée."
    fi
    state_update '.steps.ssh.port_change = "succeeded" | .steps.ssh.port = $port | .steps.ssh.status = "in_progress" | .report.ssh.port = $port | .report.ssh.port_changed_at = $now' --arg port "$port"
    log "SSH écoute désormais sur le port $port. Gardez la session actuelle ouverte."
    log "Testez une nouvelle connexion par clé sur ce port puis consignez --record-manual ssh."
}

mfa_configure() {
    local session_id=$1 user auth_pam ssh_config existing_pam auth_effective mfa_state old_auth_pam old_ssh_config enrollment_status
    local -a admins
    state_require_confirmed preparation
    [[ "$(jq -r '.steps.ssh.status // ""' "$STATE_FILE")" == succeeded ]] \
        || die "Validez d'abord la nouvelle connexion SSH par clé sur le port personnalisé."
    mfa_state=$(jq -r '.steps.mfa.status // "not_started"' "$STATE_FILE")
    [[ "$mfa_state" == not_started || "$mfa_state" == in_progress || "$mfa_state" == failed ]] \
        || die "L'étape MFA est en état '$mfa_state'; vérifiez les comptes et sauvegardes avant reprise."
    if [[ "$mfa_state" == failed ]]; then
        confirm_yes_no "L'étape MFA précédente a échoué. Après examen des sauvegardes, reprendre son application ?" \
            || die "Reprise MFA annulée."
    fi
    mapfile -t admins < <(jq -r '.preparation.authorized_admins[]' "$STATE_FILE")
    for user in "${admins[@]}"; do
        [[ -f "/home/$user/.ssh/authorized_keys" ]] || die "La clé SSH de $user est absente; corrigez l'accès avant d'activer le MFA."
    done
    ssh_require_admin_ed25519_keys

    printf 'Le secret TOTP et les codes de récupération seront présentés à chaque utilisateur et ne seront pas enregistrés par CotCod.\n'
    confirm_yes_no "Installer le module TOTP et enrôler les comptes administrateurs ?" || die "Configuration MFA annulée."

    local backup_dir="$STATE_DIR/backups/$session_id"
    mkdir -p -- "$backup_dir"
    chmod 700 -- "$STATE_DIR/backups" "$backup_dir"
    backup_file /etc/pam.d/sshd "$backup_dir"
    backup_file /etc/ssh/sshd_config.d/99-cotcod.conf "$backup_dir"
    if ! apt-get install -y --no-install-recommends libpam-google-authenticator; then
        state_set_status mfa failed
        die "Échec de l'installation de libpam-google-authenticator."
    fi

    state_set_status mfa in_progress
    for user in "${admins[@]}"; do
        enrollment_status=$(jq -r --arg user "$user" '.steps.mfa.enrollments[$user].status // "not_started"' "$STATE_FILE")
        if [[ "$enrollment_status" != succeeded ]]; then
            if [[ -f "/home/$user/.google_authenticator" ]]; then
                printf 'Un secret MFA existe déjà pour %s; le protocole exige un secret neuf. Il sera remplacé et les anciens codes cesseront de fonctionner.\n' "$user"
                confirm_yes_no "Générer et remettre un nouveau secret TOTP à $user ?" \
                    || die "Le nouvel enrôlement MFA de $user est obligatoire."
            fi
            printf '\nEnrôlement TOTP de %s. L’utilisateur doit conserver lui-même ses codes de récupération.\n' "$user"
            runuser --login "$user" --command 'google-authenticator --time-based --disallow-reuse --force --rate-limit=3 --rate-time=30'
        else
            printf 'Enrôlement déjà consigné pour %s; vérification de la reprise.\n' "$user"
        fi
        [[ -f "/home/$user/.google_authenticator" ]] || { state_set_status mfa failed; die "Fichier TOTP absent pour $user."; }
        chmod 600 "/home/$user/.google_authenticator"
        chown "$user:$user" "/home/$user/.google_authenticator"
        grep -q '^" TOTP_AUTH$' "/home/$user/.google_authenticator" \
            || { state_set_status mfa failed; die "Le compte $user n'utilise pas un secret TOTP."; }
        grep -q '^" DISALLOW_REUSE' "/home/$user/.google_authenticator" \
            || { state_set_status mfa failed; die "La réutilisation des codes TOTP n'est pas interdite pour $user."; }
        grep -Eq '^" RATE_LIMIT 3 30([[:space:]]|$)' "/home/$user/.google_authenticator" \
            || { state_set_status mfa failed; die "La limitation MFA (3 tentatives par 30 secondes) est absente pour $user."; }
        grep -q '^" HOTP_COUNTER ' "/home/$user/.google_authenticator" \
            && { state_set_status mfa failed; die "Le compte $user est en mode HOTP; seul TOTP est conforme."; }
        state_update '.steps.mfa.enrollments[$user] = {status:"succeeded", configured_at:$now, file:"/home/" + $user + "/.google_authenticator"}' --arg user "$user"
    done

    auth_pam=$(awk '
        $1 == "@include" && $2 == "common-auth" { print "# CotCod: SSH authentication uses an ED25519 key and TOTP, not a Unix password."; next }
        $1 == "auth" && ($2 == "include" || $2 == "substack") && $3 == "common-auth" { print "# CotCod: SSH authentication uses an ED25519 key and TOTP, not a Unix password."; next }
        $1 == "auth" && $0 ~ /pam_unix\.so/ { print "# CotCod: SSH password authentication is disabled."; next }
        $1 == "auth" && $0 ~ /pam_google_authenticator\.so/ { if (!totp++) print "auth required pam_google_authenticator.so"; next }
        { print }
        END { if (!totp) print "auth required pam_google_authenticator.so" }
    ' /etc/pam.d/sshd)
    # Keep the original file for rollback, not the transformed PAM stack.
    old_auth_pam=$(cat /etc/pam.d/sshd)
    write_config_file /etc/pam.d/sshd "$auth_pam"
    ssh_config=$(cat /etc/ssh/sshd_config.d/99-cotcod.conf)
    old_ssh_config=$ssh_config
    existing_pam=$(awk '$1 == "AuthenticationMethods" {found=1} END {print found+0}' <<< "$ssh_config")
    ssh_config=$(awk '
        $1 == "KbdInteractiveAuthentication" { if (!kbd) print "KbdInteractiveAuthentication yes"; kbd=1; next }
        $1 == "AuthenticationMethods" { if (!methods) print "AuthenticationMethods publickey,keyboard-interactive"; methods=1; next }
        { print }
        END {
            if (!kbd) print "KbdInteractiveAuthentication yes"
            if (!methods) print "AuthenticationMethods publickey,keyboard-interactive"
        }
    ' <<< "$ssh_config")
    write_config_file /etc/ssh/sshd_config.d/99-cotcod.conf "$ssh_config"
    if ! sshd -t; then
        write_config_file /etc/pam.d/sshd "$old_auth_pam"
        write_config_file /etc/ssh/sshd_config.d/99-cotcod.conf "$old_ssh_config"
        state_set_status mfa failed
        die "sshd -t a rejeté l'activation MFA; les configurations SSH et PAM précédentes ont été restaurées."
    fi
    auth_effective=$(sshd -T 2>/dev/null)
    [[ "$auth_effective" == *$'authenticationmethods publickey,keyboard-interactive'* ]] \
        || { write_config_file /etc/pam.d/sshd "$old_auth_pam"; write_config_file /etc/ssh/sshd_config.d/99-cotcod.conf "$old_ssh_config"; state_set_status mfa failed; die "sshd n'impose pas la clé et le MFA; les configurations précédentes ont été restaurées."; }
    systemctl reload ssh || { write_config_file /etc/pam.d/sshd "$old_auth_pam"; write_config_file /etc/ssh/sshd_config.d/99-cotcod.conf "$old_ssh_config"; systemctl reload ssh || true; state_set_status mfa failed; die "Rechargement SSH impossible; configurations précédentes restaurées."; }

    state_update '.steps.mfa = (.steps.mfa + {status:"in_progress", configured:true, accounts:$accounts, pam_file:"/etc/pam.d/sshd", configured_at:$now}) | .report.mfa = {solution:"libpam-google-authenticator (TOTP)", accounts:$accounts, recovery_codes:"remis aux utilisateurs; non conservés par CotCod", configured_at:$now}' \
        --argjson accounts "$(printf '%s\n' "${admins[@]}" | jq -R . | jq -s .)"
    log "MFA configuré. Ne fermez pas la session SSH actuelle."
    log "Testez depuis une nouvelle session : clé ED25519 puis code TOTP, puis consignez avec --record-manual mfa."
}
