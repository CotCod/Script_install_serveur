#!/usr/bin/env bash

log() { printf '[%s] %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*"; }
warn() { printf '[%s] AVERTISSEMENT: %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" >&2; }
die() { printf '[%s] ERREUR: %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" >&2; exit 1; }

require_root() {
    [[ ${EUID:-$(id -u)} -eq 0 ]] || die "Ce programme doit être exécuté avec les privilèges root."
}

validate_state_dir() {
    local dir=$1
    [[ -n "$dir" && "$dir" != / && "$dir" != *$'\n'* ]] || die "Répertoire d'état invalide."
    [[ ! -L "$dir" ]] || die "Le répertoire d'état ne peut pas être un lien symbolique."
    mkdir -p -- "$dir"
    [[ -d "$dir" && ! -L "$dir" ]] || die "Le répertoire d'état doit être un vrai répertoire, pas un lien symbolique."
    chmod 700 -- "$dir"
}

command_exists() { command -v "$1" >/dev/null 2>&1; }

cotcod_service_is_essential() {
    local unit=$1 virtualization
    case "$unit" in
        apparmor.service|console-setup.service|cron.service|dbus.service|fail2ban.service|ifupdown-pre.service|keyboard-setup.service|kmod-static-nodes.service|networking.service|NetworkManager.service|NetworkManager-wait-online.service|resolvconf.service|ssh.service|systemd-binfmt.service|systemd-fsck@*.service|systemd-journal-flush.service|systemd-journald.service|systemd-logind.service|systemd-modules-load.service|systemd-random-seed.service|systemd-remount-fs.service|systemd-sysctl.service|systemd-timesyncd.service|systemd-tmpfiles-setup*.service|systemd-udev*.service|systemd-user-sessions.service|systemd-networkd.service|systemd-networkd-wait-online.service|systemd-resolved.service|user-runtime-dir@*.service|user@*.service|ufw.service|wtmpdb-update-boot.service|getty@*.service|ifup@*.service)
            return 0
            ;;
        blk-availability.service|lvm2-monitor.service)
            dpkg-query -W -f='${db:Status-Status}' lvm2 2>/dev/null | grep -qx installed
            return
            ;;
        open-vm-tools.service|vgauth.service)
            virtualization=$(systemd-detect-virt 2>/dev/null || true)
            [[ "$virtualization" == vmware ]]
            return
            ;;
        *)
            return 1
            ;;
    esac
}

cotcod_nonessential_server_packages() {
    local pattern
    pattern='^(task-.*desktop|ubuntu-desktop($|-)|gnome-shell($|-)|gnome-session($|-)|kde-plasma-desktop($|-)|plasma-desktop($|-)|xfce4($|-)|xubuntu-desktop($|-)|lubuntu-desktop($|-)|cups($|-)|cups-daemon($|-)|cups-browsed($|-)|samba($|-)|smbd($|-)|nmbd($|-)|apache2($|-)|nginx($|-)|lighttpd($|-)|caddy($|-)|haproxy($|-)|varnish($|-)|mysql-server($|-)|mariadb-server($|-)|postgresql-[0-9]+($|-)|redis-server($|-)|mongodb-server($|-)|mongodb-org-server($|-)|elasticsearch($|-)|opensearch($|-)|memcached($|-)|rabbitmq-server($|-)|clickhouse-server($|-)|influxdb($|-)|postfix($|-)|exim4($|-)|dovecot($|-)|courier-.*|docker($|-)|containerd($|-)|podman($|-)|kubelet($|-)|kubeadm($|-)|kubectl($|-)|lxd($|-)|incus($|-)|prometheus($|-)|grafana($|-)|telegraf($|-)|zabbix-.*|nagios-.*|icinga-.*|netdata($|-)|collectd($|-)|wireguard($|-)|openvpn($|-)|strongswan($|-)|tailscale($|-)|cockpit($|-)|webmin($|-)|restic($|-)|borgbackup($|-)|duplicity($|-)|bacula-.*|rsnapshot($|-)|plexmediaserver($|-)|jellyfin($|-)|minidlna($|-)|mediatomb($|-))'
    dpkg-query -W -f='${binary:Package} ${db:Status-Status}\n' 2>/dev/null \
        | awk -v pattern="$pattern" '$2 == "installed" {name=$1; sub(/:.*/, "", name); if (name ~ pattern) print $1}'
}

set_system_path() {
    local dir
    for dir in /usr/local/sbin /usr/sbin /sbin; do
        case ":${PATH:-}:" in
            *":$dir:"*) ;;
            *) PATH="$dir${PATH:+:$PATH}" ;;
        esac
    done
    export PATH
}

confirm_yes_no() {
    local prompt=$1 answer
    while :; do
        read -r -p "$prompt [Y/n] " answer || return 2
        case "${answer,,}" in
            ""|y|yes) return 0 ;;
            n|no) return 1 ;;
            *) warn "Répondez par Y (yes) ou n (no)." ;;
        esac
    done
}

apt_repair_official_sources() {
    local helper="${SCRIPT_DIR:-$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)}/lib/apt-sources.py"
    [[ -f "$helper" ]] || { warn "Le module de vérification des dépôts APT est absent : $helper"; return 1; }
    if ! command_exists python3; then
        warn "Python 3 n'est pas encore installé; le contrôle automatique des miroirs APT sera repris après son installation."
        return 0
    fi
    log "Vérification des miroirs officiels Debian/Ubuntu configurés."
    python3 "$helper"
}

apt_update_strict() {
    local output status
    apt_repair_official_sources || return 1
    output=$(mktemp /tmp/cotcod-apt-update.XXXXXX) || { warn "Impossible de créer un journal temporaire pour APT."; return 1; }
    log "Actualisation des index APT (les erreurs de dépôt interrompent l'installation)."
    if apt-get -o APT::Update::Error-Mode=any -o Acquire::Retries=0 update >"$output" 2>&1; then
        status=0
    else
        status=$?
    fi
    cat "$output"
    if ((status == 0)) && ! grep -Eqi '^(W: )?(Failed to fetch|Some index files failed to download)' "$output"; then
        rm -f -- "$output"
        return 0
    fi
    if grep -Eqi 'Temporary failure resolving|Could not resolve|Name or service not known|Temporary failure in name resolution' "$output"; then
        rm -f -- "$output"
        warn "APT ne peut pas résoudre le nom d’un dépôt. Vérifiez la configuration DNS (/etc/resolv.conf ou systemd-resolved) et l’accès réseau, puis relancez l’installateur. Les index APT périmés ne seront pas utilisés."
        return 1
    fi
    rm -f -- "$output"
    warn "Échec de l'actualisation des index APT (code $status); les index incomplets ou périmés ne seront pas utilisés. Vérifiez les dépôts et la connectivité avant de relancer."
    return 1
}

apt_run_logged() {
    local description=$1 output status
    shift
    output=$(mktemp /tmp/cotcod-apt-command.XXXXXX) || { warn "Impossible de créer un journal temporaire pour APT."; return 1; }
    log "Exécution APT : $description."
    if "$@" >"$output" 2>&1; then
        cat "$output"
        rm -f -- "$output"
        return 0
    else
        status=$?
    fi
    cat "$output"
    if grep -Eqi 'Temporary failure resolving|Could not resolve|Name or service not known|Temporary failure in name resolution' "$output"; then
        rm -f -- "$output"
        warn "Échec de $description : les dépôts APT ne sont pas joignables par DNS. Corrigez le DNS et l’accès réseau, puis relancez l’installateur."
        return "${status:-1}"
    fi
    rm -f -- "$output"
    return "$status"
}

dependency_package_for() {
    case "$1" in
        apt|apt-get) printf apt ;;
        adduser) printf adduser ;;
        jq) printf jq ;;
        awk) printf mawk ;;
        bash) printf bash ;;
        blkid|findmnt|lsblk|mount|runuser) printf util-linux ;;
        chage|passwd|useradd|usermod|chpasswd) printf passwd ;;
        curl) printf curl ;;
        cat|chmod|chown|cp|cut|date|df|dirname|head|install|mkdir|mktemp|mv|nproc|numfmt|paste|rm|sha256sum|sha512sum|shuf|stat|timeout|tr|uname) printf coreutils ;;
        dpkg|dpkg-query) printf dpkg ;;
        fail2ban-client) printf fail2ban ;;
        find) printf findutils ;;
        gpgv) printf gpgv ;;
        free|sysctl) printf procps ;;
        getent|iconv|locale) printf libc-bin ;;
        google-authenticator) printf libpam-google-authenticator ;;
        grep) printf grep ;;
        hostname) printf hostname ;;
        hostnamectl|journalctl|localectl|systemctl|systemd-run|timedatectl) printf systemd ;;
        id) printf coreutils ;;
        ifdown|ifup) printf ifupdown ;;
        ip|ss) printf iproute2 ;;
        ping) printf iputils-ping ;;
        locale-gen|update-locale) printf locales ;;
        netplan) printf netplan.io ;;
        python3) printf python3 ;;
        resolvconf) printf resolvconf ;;
        sed) printf sed ;;
        ssh-keygen) printf openssh-client ;;
        sshd) printf openssh-server ;;
        setupcon) printf console-setup ;;
        sudo|visudo) printf sudo ;;
        tar) printf tar ;;
        ufw) printf ufw ;;
        aa-enforce|aa-status) printf apparmor-utils ;;
        *) return 1 ;;
    esac
}

install_dependency_packages() {
    local -a packages=("$@")
    local package
    local -a remaining_packages=()
    ((${#packages[@]})) || return 0

    printf 'Dépendances manquantes : %s\n' "${packages[*]}"
    confirm_yes_no "Les installer maintenant avant de commencer le parcours ?" \
        || die "Installation des dépendances annulée; le parcours n'a pas commencé."

    # The source-repair helper itself needs Python. On minimal Ubuntu installs,
    # bootstrap Python from the already configured main repository first so the
    # helper can enable Universe before installing packages such as Fail2Ban.
    if ! command_exists python3; then
        for package in "${packages[@]}"; do
            [[ "$package" == python3 ]] || remaining_packages+=("$package")
        done
        log "Python 3 manque; installation initiale depuis les dépôts configurés pour activer ensuite la réparation automatique des sources."
        apt_update_strict || die "Échec de l'actualisation APT; Python 3 n'a pas été installé."
        apt_run_logged "l'installation initiale de Python 3" apt-get install -y --no-install-recommends python3 \
            || die "Impossible d'installer Python 3 depuis les dépôts configurés; aucune autre dépendance n'a été installée."
        command_exists python3 || die "Python 3 reste absent après sa tentative d'installation; les sources APT ne peuvent pas être réparées automatiquement."
        packages=("${remaining_packages[@]}")
    fi
    ((${#packages[@]})) || return 0

    log "Actualisation des index APT avant l'installation des dépendances."
    apt_update_strict || die "Échec de l'actualisation APT; les dépendances n'ont pas été installées."
    log "Installation groupée des dépendances : ${packages[*]}"
    apt_run_logged "l'installation groupée des dépendances" apt-get install -y --no-install-recommends "${packages[@]}" \
        || die "Échec de l'installation groupée des dépendances."
}

ensure_required_commands() {
    local distro command package
    local -a required_commands missing_packages=()
    declare -A package_seen=()

    command_exists apt-get || die "apt-get est absent; impossible d'installer automatiquement les dépendances."
    command_exists dpkg || die "dpkg est absent; impossible de déterminer l'architecture Debian/Ubuntu."
    source /etc/os-release
    distro=${ID:-unknown}
    required_commands=(
        adduser apt apt-get awk bash blkid cat chage chmod chown cp curl cut date df dirname dpkg dpkg-query gpgv
        fail2ban-client find findmnt free getent google-authenticator grep head hostname
        hostnamectl iconv id install ip jq journalctl locale locale-gen localectl lsblk mount mktemp
        mkdir mv nproc numfmt passwd paste python3 rm runuser sed shuf ss sshd ssh-keygen stat sudo tr
        sha256sum sha512sum sysctl systemctl systemd-run tar timedatectl timeout ufw uname update-locale useradd
        usermod chpasswd visudo aa-enforce aa-status
    )
    required_commands+=(ping)
    case "$distro" in
        debian) required_commands+=(ifdown ifup resolvconf) ;;
        ubuntu) required_commands+=(netplan) ;;
    esac

    for command in "${required_commands[@]}"; do
        command_exists "$command" && continue
        package=$(dependency_package_for "$command") \
            || die "Aucun paquet Debian/Ubuntu connu pour la commande requise absente : $command"
        [[ -n "${package_seen[$package]:-}" ]] && continue
        package_seen[$package]=1
        missing_packages+=("$package")
    done

    # Fail2Ban's required systemd backend has no fallback when the Python
    # systemd journal bindings are absent. Install these even though they are
    # not exposed as a standalone command.
    if command_exists python3 && ! python3 -c 'import systemd.journal' >/dev/null 2>&1; then
        if [[ -z "${package_seen[python3-systemd]:-}" ]]; then
            package_seen[python3-systemd]=1
            missing_packages+=(python3-systemd)
        fi
    fi
    if ! dpkg-query -W -f='${db:Status-Status}' python3-yaml 2>/dev/null | grep -qx installed; then
        if [[ -z "${package_seen[python3-yaml]:-}" ]]; then
            package_seen[python3-yaml]=1
            missing_packages+=(python3-yaml)
        fi
    fi
    case "$distro" in
        debian) package=debian-keyring ;;
        ubuntu) package=ubuntu-keyring ;;
        *) package= ;;
    esac
    if [[ -n "$package" ]] && ! dpkg-query -W -f='${db:Status-Status}' "$package" 2>/dev/null | grep -qx installed; then
        if [[ -z "${package_seen[$package]:-}" ]]; then
            package_seen[$package]=1
            missing_packages+=("$package")
        fi
    fi

    if ((${#missing_packages[@]})); then
        install_dependency_packages "${missing_packages[@]}"
    fi

    for command in "${required_commands[@]}"; do
        command_exists "$command" \
            || die "La commande requise '$command' reste absente après l'installation de ses dépendances."
    done
    python3 -c 'import systemd.journal' >/dev/null 2>&1 \
        || die "Le module Python systemd.journal (paquet python3-systemd) reste indisponible après l'installation; Fail2Ban ne peut pas utiliser journald."
    python3 -c 'import yaml' >/dev/null 2>&1 \
        || die "Le module Python yaml (paquet python3-yaml) reste indisponible après l'installation; Netplan ne peut pas être configuré sans ambiguïté."
    case "$distro" in
        debian) [[ -r /usr/share/keyrings/debian-role-keys.gpg || -r /usr/share/keyrings/debian-role-keys.pgp ]] || die "Le trousseau Debian de validation des images est absent après installation de debian-keyring." ;;
        ubuntu) [[ -r /usr/share/keyrings/ubuntu-archive-keyring.gpg ]] || die "Le trousseau Ubuntu de validation des images est absent après installation de ubuntu-keyring." ;;
    esac
    log "Toutes les commandes requises sont disponibles avant le début du parcours."
}

require_command() {
    local command=$1 package
    command_exists "$command" && return 0
    package=$(dependency_package_for "$command") \
        || die "Commande requise absente et paquet non identifié : $command"
    warn "La commande '$command' manque malgré le contrôle initial; installation de '$package'."
    install_dependency_packages "$package"
    command_exists "$command" \
        || die "La commande requise '$command' reste absente après l'installation de '$package'."
}

preflight() {
    local distro version arch
    require_command awk
    require_command date
    require_command find
    require_command id

    [[ -r /etc/os-release ]] || die "/etc/os-release est inaccessible."
    source /etc/os-release
    distro=${ID:-unknown}
    version=${VERSION_ID:-unknown}
    arch=$(dpkg --print-architecture 2>/dev/null || uname -m)

    case "$distro" in
        debian|ubuntu) ;;
        *) die "Distribution non supportée: $distro" ;;
    esac
    case "$arch" in
        amd64|arm64|x86_64|aarch64) ;;
        *) die "Architecture non supportée: $arch" ;;
    esac

    command_exists apt || die "Commande requise absente: apt"
    command_exists systemctl || die "Commande requise absente: systemctl"

    state_put_host "$distro" "$version" "$arch" "${PRETTY_NAME:-$distro}"
    state_update '.steps.os_support = ((.steps.os_support // {}) + {status:(if .steps.os_support.status == "succeeded" then "succeeded" else "detected" end), completion_type:"automatic_detection", distribution:$distro, version:$version, architecture:$arch, detected_at:$now}) | .steps.supported_release = (.steps.supported_release // {status:"not_started"}) | .steps.minimal_installation = (.steps.minimal_installation // {status:"not_started"})' \
        --arg distro "$distro" --arg version "$version" --arg arch "$arch"
    log "Système détecté: ${PRETTY_NAME:-$distro} ($arch)"
    log "Préflight non invasif réussi."
}

validate_supported_platform() {
    local distro arch
    [[ -r /etc/os-release ]] || die "/etc/os-release est inaccessible."
    source /etc/os-release
    distro=${ID:-unknown}
    arch=$(dpkg --print-architecture 2>/dev/null || uname -m)
    case "$distro" in
        debian|ubuntu) ;;
        *) die "Distribution non supportée: $distro" ;;
    esac
    case "$arch" in
        amd64|arm64|x86_64|aarch64) ;;
        *) die "Architecture non supportée: $arch" ;;
    esac
    command_exists apt-get || die "Commande requise absente: apt-get (requise pour installer les dépendances)."
    command_exists dpkg || die "Commande requise absente: dpkg (requise pour déterminer l'architecture)."
}

valid_ipv4() {
    local address=$1 part
    local -a octets
    [[ "$address" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || return 1
    IFS=. read -r -a octets <<< "$address"
    for part in "${octets[@]}"; do
        [[ ${#part} -eq 1 || ${part:0:1} != 0 ]] || return 1
        ((10#$part <= 255)) || return 1
    done
}

detect_primary_ipv4() {
    command_exists ip || return 1
    local address
    address=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for (i=1; i<=NF; i++) if ($i == "src") {print $(i+1); exit}}') || true
    if valid_ipv4 "${address:-}"; then
        printf '%s\n' "$address"
        return 0
    fi
    return 1
}

prompt_value() {
    local __target=$1 prompt=$2 value
    while :; do
        read -r -p "$prompt" value || die "Lecture interrompue."
        value=${value#"${value%%[![:space:]]*}"}
        value=${value%"${value##*[![:space:]]}"}
        [[ -n "$value" ]] && { printf -v "$__target" '%s' "$value"; return; }
        warn "Cette information est obligatoire."
    done
}

prompt_text() {
    local __target=$1 prompt=$2 value
    while :; do
        read -r -p "$prompt" value || die "Lecture interrompue."
        value=${value#"${value%%[![:space:]]*}"}
        value=${value%"${value##*[![:space:]]}"}
        [[ -n "$value" ]] && { printf -v "$__target" '%s' "$value"; return; }
        warn "Cette information est obligatoire."
    done
}
