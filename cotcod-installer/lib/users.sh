#!/usr/bin/env bash

set_login_parameter() {
    local key=$1 value=$2 tmp
    tmp=$(mktemp /etc/.login.defs.cotcod.XXXXXX)
    awk -v key="$key" -v value="$value" '
        $1 == key { if (!done) print key "\t" value; done=1; next }
        { print }
        END { if (!done) print key "\t" value }
    ' /etc/login.defs > "$tmp"
    chmod --reference=/etc/login.defs "$tmp"
    chown --reference=/etc/login.defs "$tmp"
    mv -f -- "$tmp" /etc/login.defs
}

users_apply() {
    local session_id=$1 user pwquality_line pam_tmp group_list created_at
    local first_name last_name first_norm last_norm base expected_id prefix_length idx j k duplicate
    local corrected_id admin_json name_json users_status configured_status
    local -a admins display_names bases first_norms last_norms expected_ids

    state_require_confirmed preparation
    [[ "$(jq -r '.steps.base_installation.status // ""' "$STATE_FILE")" == succeeded ]] \
        || die "Terminez d'abord l'installation initiale (chapitre 4)."
    [[ "$(jq -r '.steps.network.status // ""' "$STATE_FILE")" == succeeded ]] \
        || die "Validez d'abord la configuration réseau (chapitre 6)."
    users_status=$(jq -r '.steps.users.status // "not_started"' "$STATE_FILE")
    case "$users_status" in
        succeeded) log "Les comptes administrateurs sont déjà configurés."; return 0 ;;
        not_started) ;;
        in_progress|failed)
            confirm_yes_no "La configuration des comptes a été interrompue. Reprendre les seuls comptes non terminés ?" \
                || die "Reprise de la configuration des comptes annulée."
            ;;
        *) die "État inattendu pour les comptes administrateurs : $users_status." ;;
    esac
    mapfile -t admins < <(jq -r '.preparation.authorized_admins[]' "$STATE_FILE")
    ((${#admins[@]} > 0)) || die "Aucun administrateur autorisé n'est enregistré."
    require_command iconv
    for user in "${admins[@]}"; do
        [[ "$user" =~ ^[a-z_][a-z0-9_-]*[a-z0-9_]$ ]] || die "Identifiant administrateur invalide : $user"
        case "$user" in root|admin|administrator|support|tech|user|test|cotcod)
            die "Compte interdit par le protocole : $user"
            ;;
        esac
    done
    for ((idx=0; idx<${#admins[@]}; idx++)); do
        for ((j=idx+1; j<${#admins[@]}; j++)); do
            [[ "${admins[$idx]}" != "${admins[$j]}" ]] || die "Le compte ${admins[$idx]} est répété dans la liste des administrateurs."
        done
    done

    for idx in "${!admins[@]}"; do
        user=${admins[$idx]}
        while :; do
            prompt_value first_name "Prénom de $user : "
            [[ "$first_name" =~ ^[[:alpha:]][[:alpha:]-]*$ ]] || { warn "Saisissez un prénom en lettres, éventuellement avec tiret."; continue; }
            prompt_value last_name "Nom de famille de $user : "
            [[ "$last_name" =~ ^[[:alpha:]][[:alpha:]-]*$ ]] || { warn "Saisissez un nom en lettres, éventuellement avec tiret."; continue; }
            first_norm=$(printf '%s' "$first_name" | iconv -f UTF-8 -t ASCII//TRANSLIT | tr '[:upper:]' '[:lower:]' | tr -cd 'a-z')
            last_norm=$(printf '%s' "$last_name" | iconv -f UTF-8 -t ASCII//TRANSLIT | tr '[:upper:]' '[:lower:]' | tr -cd 'a-z')
            if [[ -z "$first_norm" || -z "$last_norm" ]]; then
                warn "Le prénom et le nom doivent produire des lettres latines pour appliquer la convention de compte CotCod."
                continue
            fi
            if ((${#first_norm} > 24)); then
                warn "Le prénom est trop long pour générer un identifiant Linux conforme en cas de doublon (maximum 24 lettres après translittération)."
                continue
            fi
            base="${first_norm:0:1}${last_norm:0:8}"
            display_names[$idx]="$first_name $last_name"
            bases[$idx]=$base
            first_norms[$idx]=$first_norm
            last_norms[$idx]=$last_norm
            break
        done
    done

    for idx in "${!admins[@]}"; do
        user=${admins[$idx]}
        expected_id=${bases[$idx]}
        duplicate=false
        for ((j=0; j<idx; j++)); do
            [[ "${bases[$j]}" == "${bases[$idx]}" ]] && duplicate=true
        done
        if [[ "$duplicate" == true ]]; then
            prefix_length=2
            while ((prefix_length <= ${#first_norms[$idx]})); do
                expected_id="${first_norms[$idx]:0:prefix_length}${last_norms[$idx]:0:8}"
                duplicate=false
                for ((k=0; k<idx; k++)); do
                    [[ "${expected_ids[$k]}" != "$expected_id" ]] || duplicate=true
                done
                [[ "$duplicate" == false ]] && break
                prefix_length=$((prefix_length + 1))
            done
            [[ "$duplicate" == false ]] \
                || die "Les identités ${display_names[$idx]} produisent le même identifiant malgré l'extension du prénom. Corrigez la liste des personnes autorisées ou demandez une validation technique avant de créer ce compte."
        fi
        while [[ "$user" != "$expected_id" ]]; do
            if [[ -n "$expected_id" ]]; then
                warn "Convention de nommage : l'identifiant attendu pour ${display_names[$idx]} est $expected_id."
            else
                warn "Les noms saisis produisent un doublon impossible à résoudre automatiquement; renseignez un identifiant nominatif unique conforme à CotCod."
            fi
            prompt_value corrected_id "Identifiant Linux à utiliser : "
            [[ "$corrected_id" =~ ^[a-z_][a-z0-9_-]*[a-z0-9_]$ ]] || { warn "Identifiant invalide."; continue; }
            case "$corrected_id" in root|admin|administrator|support|tech|user|test|cotcod) warn "Compte interdit par le protocole."; continue ;; esac
            for j in "${!admins[@]}"; do [[ "$j" == "$idx" || "${admins[$j]}" != "$corrected_id" ]] || die "L'identifiant $corrected_id est déjà utilisé dans la liste."; done
            admins[$idx]=$corrected_id
            user=$corrected_id
        done
        expected_ids[$idx]=$user
    done

    local existing_record existing_uid existing_home
    for user in "${admins[@]}"; do
        configured_status=$(jq -r --arg user "$user" '.steps.users.accounts[$user].status // "not_started"' "$STATE_FILE")
        if [[ "$configured_status" == succeeded ]]; then
            getent passwd "$user" >/dev/null || die "L'état indique que $user est configuré, mais le compte est absent."
            group_list=$(id -nG "$user")
            [[ " $group_list " == *" sudo "* ]] || die "Le compte $user a perdu son appartenance au groupe sudo."
            continue
        fi
        if getent passwd "$user" >/dev/null; then
            awk -F: -v user="$user" '$1 == user {found=1} END {exit !found}' /etc/passwd \
                || die "Le compte $user est fourni par un annuaire externe, pas par /etc/passwd; les comptes externes ne sont pas modifiés par cet installateur."
            existing_record=$(getent passwd "$user")
            existing_uid=$(cut -d: -f3 <<< "$existing_record")
            existing_home=$(cut -d: -f6 <<< "$existing_record")
            ((existing_uid >= 1000)) || die "Le compte $user est un compte système (UID $existing_uid); il ne peut pas être un administrateur nominatif."
            [[ "$existing_home" == "/home/$user" ]] || die "Le répertoire de $user est '$existing_home', attendu '/home/$user'; régularisez-le manuellement."
            [[ -d "$existing_home" ]] || die "Le répertoire personnel de $user est absent; régularisez-le manuellement."
            confirm_yes_no "Le compte $user existe déjà. Après vérification de son propriétaire, le réutiliser ?" || die "Réutilisation du compte $user annulée."
        fi
    done

    printf 'Comptes administrateurs à contrôler/créer : %s\n' "${admins[*]}"
    printf 'Les mots de passe seront saisis directement par passwd et ne seront pas enregistrés.\n'
    confirm_yes_no "Créer ou configurer ces comptes et appliquer la politique de mots de passe ?" || die "Configuration des comptes annulée."
    admin_json=$(printf '%s\n' "${admins[@]}" | jq -R . | jq -s .)
    name_json=$(printf '%s\n' "${display_names[@]}" | jq -R . | jq -s .)
    state_update '.preparation.authorized_admins = $admins | .report.users = {identities:[$admins|to_entries[]|{username:.value,display_name:$names[.key]}]}' \
        --argjson admins "$admin_json" --argjson names "$name_json"

    local backup_dir="$STATE_DIR/backups/$session_id"
    mkdir -p -- "$backup_dir"
    chmod 700 -- "$STATE_DIR/backups" "$backup_dir"
    backup_file /etc/login.defs "$backup_dir"
    backup_file /etc/pam.d/common-password "$backup_dir"
    backup_file /etc/security/pwquality.conf "$backup_dir"
    backup_file /etc/passwd "$backup_dir"
    backup_file /etc/group "$backup_dir"
    backup_file /etc/shadow "$backup_dir"
    backup_file /etc/gshadow "$backup_dir"

    state_set_status users in_progress
    if apt-get install -y --no-install-recommends libpam-pwquality; then
        :
    else
        state_set_status users failed
        die "Échec de l'installation de libpam-pwquality."
    fi

    set_login_parameter PASS_MAX_DAYS 30
    set_login_parameter PASS_MIN_DAYS 1
    set_login_parameter PASS_WARN_AGE 7

    pwquality_line='password requisite pam_pwquality.so retry=3 minlen=8 ucredit=-1 lcredit=-1 dcredit=-1 ocredit=-1 usercheck=1'
    pam_tmp=$(mktemp /etc/pam.d/.common-password.cotcod.XXXXXX)
    awk -v line="$pwquality_line" '
        /pam_pwquality\.so/ { next }
        /pam_unix\.so/ && !inserted { print line; inserted=1 }
        { print }
        END { if (!inserted) print line }
    ' /etc/pam.d/common-password > "$pam_tmp"
    chmod --reference=/etc/pam.d/common-password "$pam_tmp"
    chown --reference=/etc/pam.d/common-password "$pam_tmp"
    mv -f -- "$pam_tmp" /etc/pam.d/common-password

    for idx in "${!admins[@]}"; do
        user=${admins[$idx]}
        configured_status=$(jq -r --arg user "$user" '.steps.users.accounts[$user].status // "not_started"' "$STATE_FILE")
        if [[ "$configured_status" == succeeded ]]; then
            group_list=$(id -nG "$user")
            state_update '.report.users.accounts[$user] = ((.report.users.accounts[$user] // {}) + {display_name:$display, groups:$groups, home_permissions:$home, account_status:"already_configured"})' \
                --arg user "$user" --arg display "${display_names[$idx]}" --arg groups "$group_list" \
                --arg home "$(stat -c '%a' "/home/$user" 2>/dev/null || printf absent)"
            log "Compte $user déjà configuré; son mot de passe n'est pas redéfini pendant la reprise."
            continue
        fi
        if ! getent passwd "$user" >/dev/null; then
            printf 'Création du compte %s.\n' "$user"
            adduser --disabled-password --gecos "${display_names[$idx]}" "$user"
            created_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)
        else
            created_at="déjà présent"
        fi
        usermod -c "${display_names[$idx]}" "$user"
        usermod -aG sudo "$user"
        chage -M 30 -m 1 -W 7 "$user"
        printf 'Définition ou renouvellement du mot de passe de %s selon la politique CotCod.\n' "$user"
        passwd "$user" || { state_set_status users failed; die "Impossible de définir un mot de passe conforme pour $user."; }
        [[ -d "/home/$user" ]] && chmod 750 "/home/$user"
        group_list=$(id -nG "$user")
        [[ " $group_list " == *" sudo "* ]] || { state_set_status users failed; die "Le compte $user n'est pas membre du groupe sudo."; }
        state_update '.steps.users.accounts[$user] = {status:"succeeded", configured_at:$now} | .report.users.accounts[$user] = {display_name:$display, groups:$groups, home_permissions:$home, account_created:$created, password_policy:"pwquality minlen=8 upper/lower/digit/special; max age 30d; warning 7d"}' \
            --arg user "$user" --arg display "${display_names[$idx]}" --arg groups "$group_list" \
            --arg home "$(stat -c '%a' "/home/$user" 2>/dev/null || printf absent)" \
            --arg created "$created_at"
    done
    printf '\nDéfinissez le mot de passe root de secours local. Il ne sera ni affiché ni enregistré par CotCod.\n'
    passwd root || { state_set_status users failed; die "Impossible de définir le mot de passe root de secours."; }
    local account_name account_uid
    while IFS=: read -r account_name _ account_uid _ _ _ _; do
        [[ "$account_uid" =~ ^[0-9]+$ ]] || continue
        ((account_uid >= 1000)) || continue
        [[ "$account_name" != nobody ]] || continue
        chage -M 30 -m 1 -W 7 "$account_name" \
            || { state_set_status users failed; die "Impossible d'appliquer la politique d'expiration au compte $account_name."; }
    done < /etc/passwd
    chage -M 30 -m 1 -W 7 root

    state_set_status users succeeded
    state_update '.report.users.password_policy = {PASS_MAX_DAYS:30, PASS_MIN_DAYS:1, PASS_WARN_AGE:7, pam_pwquality:"retry=3 minlen=8 ucredit=-1 lcredit=-1 dcredit=-1 ocredit=-1 usercheck=1"} | .report.users.configured_at = $now'
    log "Comptes administrateurs et politique de mots de passe configurés."
}
