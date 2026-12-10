#!/usr/bin/env bash

audit_final() {
    local expected_ip expected_hostname expected_client expected_role expected_gateway expected_iface expected_prefix actual_address actual_hostname os kernel default_route default_route_count active_dns= dns_addresses= expected_dns ntp_state timezone timesyncd_active
    local sshd_effective= ssh_port=absent sshd_port_count=0 forbidden_packages firewall_status fail2ban_status apparmor_status failed_units upgrades
    local ssh_socket_state ssh_socket_enabled ssh_service_enabled ufw_enabled fail2ban_enabled apparmor_enabled ntp_enabled apparmor_service_active fail2ban_journalmatch fail2ban_jails
    local storage_json interfaces_json links_json disks_json mounts_json findings components package_name package_version
    local cpu_model cpu_count ram serial_uuid total_disk_bytes total_disk readable_total ports journal_summary
    local locale_file keyboard_status apparmor_errors inbound_rules inbound_allow_count unexpected_inbound_rules
    local storage_target storage_actual_target storage_options storage_missing storage_justification storage_option
    local user group_list home_mode auth_file_mode shadow_policy forbidden_user home_owner key_owner sudo_check authorized_keys fail2ban_active apparmor_kernel journal_critical
    local fail2ban_ignore storage_uuid_violations human_accounts apparmor_loaded_count apparmor_enforce_count apparmor_complain_count storage_types_json
    local human_account authorized listeners_json unexpected_listeners test_target retained_units_json essential_units_json justification_required_units_json test_step
    local active_services_snapshot active_service_units retained_service_units
    local -a failures=()
    local -a admins
    local -a disabled_units
    local -a security_targets
    local step

    for step in supported_release minimal_installation os_support base_installation services_review storage network users root_password_vault ssh_key_test ssh_password_test ssh mfa firewall firewall_access_test external_scan fail2ban fail2ban_test sysctl apparmor reboot_validation; do
        if [[ "$(jq -r --arg step "$step" '.steps[$step].status // "not_started"' "$STATE_FILE")" != succeeded ]]; then
            failures+=("Étape non validée : $step")
        fi
    done
    if [[ "$(jq -r '.steps.base_reboot.status // "not_required"' "$STATE_FILE")" == required ]]; then
        [[ "$(jq -r '.steps.base_reboot.status' "$STATE_FILE")" == succeeded ]] || failures+=("Redémarrage initial requis non validé")
        [[ "$(cat /proc/sys/kernel/random/boot_id)" != "$(jq -r '.steps.base_reboot.boot_id_before' "$STATE_FILE")" ]] || failures+=("Le serveur n'a pas redémarré après la mise à jour initiale")
    fi
    [[ ! -e /var/run/reboot-required ]] || failures+=("Redémarrage système en attente")
    [[ "$(jq -r '.steps.storage.mount_a.status // ""' "$STATE_FILE")" == succeeded ]] || failures+=("Le test mount -a n'a pas réussi")
    [[ -n "$(jq -r '.steps.storage.evidence // empty' "$STATE_FILE")" ]] || failures+=("La revue du partitionnement, des UUID, capacités et options de montage n'est pas documentée")
    storage_uuid_violations=$(awk '!/^[[:space:]]*#/ && NF >= 3 && $3 != "swap" && ($1 ~ /^\/dev\// || $1 ~ /^LABEL=/) {print $1 " -> " $2}' /etc/fstab)
    [[ -z "$storage_uuid_violations" ]] || failures+=("Montages permanents utilisant /dev au lieu d'UUID/PARTUUID : $storage_uuid_violations")
    for storage_target in /var /var/log /tmp /home; do
        [[ -d "$storage_target" ]] || continue
        storage_actual_target=$(findmnt -n -o TARGET --target "$storage_target" 2>/dev/null || true)
        if [[ "$storage_actual_target" != "$storage_target" ]]; then
            storage_justification=$(jq -r --arg target "$storage_target" '.steps.storage.partitioning_notes[$target] // ""' "$STATE_FILE")
            [[ ${#storage_justification} -ge 20 ]] \
                || failures+=("Le point $storage_target ne dispose pas d'une partition distincte et l'exception de partitionnement n'est pas justifiée")
        fi
    done
    mapfile -t security_targets < <(storage_security_mount_targets)
    for storage_target in "${security_targets[@]}"; do
        storage_options=$(findmnt -n -o OPTIONS --mountpoint "$storage_target" 2>/dev/null || true)
        storage_missing=
        for storage_option in nodev nosuid noexec; do
            [[ ",$storage_options," == *",$storage_option,"* ]] || storage_missing+="${storage_missing:+,}$storage_option"
        done
        if [[ -n "$storage_missing" ]]; then
            storage_justification=$(jq -r --arg target "$storage_target" '.steps.storage.mount_option_exceptions[$target].justification // ""' "$STATE_FILE")
            [[ ${#storage_justification} -ge 20 ]] \
                || failures+=("Options nodev,nosuid,noexec absentes sur la partition protégée $storage_target sans justification de compatibilité")
            for storage_option in ${storage_missing//,/ }; do
                jq -e --arg target "$storage_target" --arg option "$storage_option" \
                    '.steps.storage.mount_option_exceptions[$target].missing | split(",") | index($option) != null' \
                    "$STATE_FILE" >/dev/null 2>&1 \
                    || failures+=("Exception de stockage pour $storage_target ne documente pas l'option absente $storage_option")
            done
        fi
    done

    expected_ip=$(jq -r '.preparation.ip_address // ""' "$STATE_FILE")
    expected_hostname=$(jq -r '.preparation.hostname // ""' "$STATE_FILE")
    expected_client=$(jq -r '.preparation.client // ""' "$STATE_FILE")
    expected_role=$(jq -r '.preparation.role // ""' "$STATE_FILE")
    expected_gateway=$(jq -r '.steps.network.gateway // ""' "$STATE_FILE")
    expected_iface=$(jq -r '.steps.network.interface // ""' "$STATE_FILE")
    expected_prefix=$(jq -r '.steps.network.prefix // ""' "$STATE_FILE")
    actual_hostname=$(hostnamectl --static 2>/dev/null || hostname)
    source /etc/os-release
    os=${PRETTY_NAME:-${ID:-unknown}}
    kernel=$(uname -r)
    cpu_model=$(awk -F: '/model name/ {gsub(/^[[:space:]]+/, "", $2); print $2; exit}' /proc/cpuinfo)
    cpu_count=$(nproc 2>/dev/null || printf unknown)
    ram=$(free -h 2>/dev/null | awk '/^Mem:/ {print $2; exit}')
    serial_uuid=$(cat /sys/class/dmi/id/product_uuid 2>/dev/null || printf unknown)
    total_disk_bytes=$(lsblk -b -dn -o SIZE 2>/dev/null | awk '{sum += $1} END {print sum+0}')
    readable_total=$(numfmt --to=iec "$total_disk_bytes" 2>/dev/null || printf unknown)

    if [[ "$actual_hostname" != "$expected_hostname" ]]; then failures+=("Hostname constaté différent du hostname demandé"); fi
    [[ "$expected_hostname" =~ ^srv-[a-z0-9][a-z0-9-]*[a-z0-9][0-9]{2}$ && "$expected_hostname" == "srv-${expected_client}-${expected_role}${expected_hostname: -2}" ]] \
        || failures+=("Hostname préparé non conforme au format srv-client-rôleXX")
    awk -v hostname="$expected_hostname" '$1 == "127.0.1.1" {for (i=2; i<=NF; i++) if ($i == hostname) found=1} END {exit !found}' /etc/hosts \
        || failures+=("Hostname préparé absent de la résolution locale dans /etc/hosts")
    locale_file=$(cat /etc/default/locale 2>/dev/null || true)
    grep -Eq '^LANG="?fr_FR.UTF-8"?$' <<< "$locale_file" || failures+=("Locale par défaut différente de fr_FR.UTF-8")
    grep -Eq '^LANGUAGE="?en_US:en"?$' <<< "$locale_file" || failures+=("Préférence LANGUAGE différente de en_US:en")
    grep -Eq '^LC_ALL=' <<< "$locale_file" && failures+=("LC_ALL doit rester non défini pour que LANGUAGE soit pris en compte")
    locale -a 2>/dev/null | grep -Eiq '^fr_FR\.utf-?8$' || failures+=("Locale fr_FR.UTF-8 absente des locales générées")
    if [[ -r /etc/default/keyboard ]]; then
        grep -Eq '^XKBLAYOUT="?us"?$' /etc/default/keyboard || failures+=("Disposition clavier différente de us")
    else
        failures+=("Configuration clavier /etc/default/keyboard absente")
    fi
    keyboard_status=$(localectl status 2>&1 || true)
    actual_address=$(ip -4 -o address show dev "$expected_iface" scope global 2>/dev/null | awk 'NR == 1 {print $4}')
    [[ "$actual_address" == "$expected_ip/$expected_prefix" ]] || failures+=("Adresse/préfixe IPv4 prévu absent de l'interface $expected_iface")
    default_route=$(ip -4 route show default 2>/dev/null || true)
    default_route_count=$(awk 'NF {count++} END {print count+0}' <<< "$default_route")
    [[ -n "$default_route" ]] || failures+=("Route IPv4 par défaut absente")
    [[ "$default_route_count" == 1 ]] || failures+=("Une seule route IPv4 par défaut doit être active")
    [[ "$default_route" == *"via $expected_gateway"* && "$default_route" == *"dev $expected_iface"* ]] || failures+=("Route par défaut différente de la passerelle/interface configurée")
    [[ "$(jq -r '.steps.network.connectivity.status // ""' "$STATE_FILE")" == succeeded ]] || failures+=("Les tests ping passerelle, 1.1.1.1 et google.com ne sont pas tous réussis")
    for test_target in "$expected_gateway" 1.1.1.1 google.com; do
        if ! ping -n -c 1 -W 2 "$test_target" >/dev/null 2>&1; then
            failures+=("Test réseau final en échec : ping $test_target")
        fi
    done

    if command_exists resolvectl; then
        active_dns=$(resolvectl dns 2>/dev/null || true)
    fi
    [[ -n "$active_dns" ]] || active_dns=$(cat /etc/resolv.conf 2>/dev/null || true)
    dns_addresses=$(python3 -c '
import ipaddress, re, sys
addresses = set()
for token in re.findall(r"[0-9A-Fa-f:.]+", sys.argv[1]):
    try:
        addresses.add(str(ipaddress.ip_address(token)))
    except ValueError:
        pass
print("\n".join(sorted(addresses)))
' "$active_dns")
    expected_dns=$(printf '%s\n' 1.0.0.1 1.1.1.1 | sort)
    [[ "$dns_addresses" == "$expected_dns" ]] \
        || failures+=("Les DNS actifs doivent être exactement 1.1.1.1 et 1.0.0.1 sur $expected_iface; détectés : ${dns_addresses//$'\n'/, }")
    getent ahostsv4 google.com >/dev/null 2>&1 || failures+=("Résolution DNS externe de google.com en échec")

    ntp_state=$(timedatectl show -p NTPSynchronized --value 2>/dev/null || true)
    [[ "$ntp_state" == yes ]] || failures+=("Horloge système non synchronisée")
    timezone=$(timedatectl show -p Timezone --value 2>/dev/null || true)
    [[ "$timezone" == Europe/Paris ]] || failures+=("Fuseau horaire différent d'Europe/Paris")
    timesyncd_active=$(systemctl is-active systemd-timesyncd 2>/dev/null || true)
    [[ "$timesyncd_active" == active ]] || failures+=("systemd-timesyncd inactif")
    ntp_enabled=$(systemctl is-enabled systemd-timesyncd 2>/dev/null || true)
    [[ "$ntp_enabled" == enabled || "$ntp_enabled" == enabled-runtime ]] || failures+=("systemd-timesyncd non activé au démarrage")
    for package_name in chrony ntp ntpsec openntpd; do
        [[ "$(dpkg-query -W -f='${db:Status-Status}' "$package_name" 2>/dev/null || true)" != installed ]] \
            || failures+=("Service NTP alternatif installé : $package_name")
    done

    upgrades=$(apt list --upgradable 2>/dev/null | awk 'NR > 1 {print $1}')
    [[ -z "$upgrades" ]] || failures+=("Des paquets restent à mettre à jour")
    [[ ! -e /var/run/reboot-required ]] || failures+=("Redémarrage système en attente")
    for package_name in nano vim curl wget sudo net-tools bash-completion htop unzip ufw fail2ban python3-systemd python3-yaml apparmor apparmor-utils apparmor-profiles rsync logrotate ca-certificates locales console-setup console-data; do
        dpkg-query -W -f='${db:Status-Status}' "$package_name" 2>/dev/null | grep -qx installed \
            || failures+=("Paquet CotCod absent : $package_name")
    done
    if [[ "${ID:-}" == debian ]]; then
        dpkg-query -W -f='${db:Status-Status}' resolvconf 2>/dev/null | grep -qx installed \
            || failures+=("Paquet CotCod absent : resolvconf (nécessaire aux DNS ifupdown)")
    fi
    for package_name in ubuntu-desktop ubuntu-desktop-minimal task-gnome-desktop task-kde-desktop task-xfce-desktop \
        xserver-xorg-core gdm3 gnome-shell kubuntu-desktop kde-plasma-desktop plasma-desktop lightdm \
        xubuntu-desktop lubuntu-desktop xfce4 lxde mate-desktop-environment cinnamon-desktop-environment; do
        if dpkg-query -W -f='${db:Status-Status}' "$package_name" 2>/dev/null | grep -qx installed; then
            failures+=("Environnement graphique installé : $package_name")
        fi
    done
    for package_name in cups cups-daemon cups-browsed minidlna mediatomb; do
        if dpkg-query -W -f='${db:Status-Status}' "$package_name" 2>/dev/null | grep -qx installed; then
            failures+=("Service d'impression ou multimédia installé : $package_name")
        fi
    done
    forbidden_packages=$(cotcod_nonessential_server_packages)
    [[ -z "$forbidden_packages" ]] \
        || failures+=("Composants hors périmètre Setup Essentiel encore installés : ${forbidden_packages//$'\n'/, }")

    if command_exists sshd; then
        sshd_effective=$(sshd -T 2>/dev/null || true)
        ssh_port=$(awk '$1 == "port" {print $2; exit}' <<< "$sshd_effective")
        sshd_port_count=$(awk '$1 == "port" {n++} END {print n+0}' <<< "$sshd_effective")
        [[ "$sshd_port_count" == 1 ]] || failures+=("SSH doit écouter sur un seul port configuré")
        [[ "$sshd_effective" == *$'permitrootlogin no'* ]] || failures+=("SSH : connexion root non interdite")
        [[ "$sshd_effective" == *$'passwordauthentication no'* ]] || failures+=("SSH : authentification par mot de passe active")
        [[ "$sshd_effective" == *$'pubkeyauthentication yes'* ]] || failures+=("SSH : authentification par clé inactive")
        [[ "$sshd_effective" == *$'authenticationmethods publickey,keyboard-interactive'* ]] || failures+=("SSH : méthodes publickey et TOTP non imposées")
        [[ "$sshd_effective" == *$'kbdinteractiveauthentication yes'* ]] || failures+=("SSH : keyboard-interactive désactivé")
        [[ "$sshd_effective" == *$'x11forwarding no'* && "$sshd_effective" == *$'allowtcpforwarding no'* && "$sshd_effective" == *$'allowagentforwarding no'* ]] \
            || failures+=("SSH : transferts ou X11 encore autorisés")
        local ssh_setting
        for ssh_setting in 'permittunnel no' 'usepam yes' 'permitemptypasswords no' 'maxauthtries 3' 'logingracetime 30' 'clientaliveinterval 300' 'clientalivecountmax 2' 'strictmodes yes'; do
            grep -Fqx "$ssh_setting" <<< "$sshd_effective" || failures+=("SSH : paramètre effectif non conforme ($ssh_setting)")
        done
        [[ "$ssh_port" =~ ^[0-9]+$ ]] && ((ssh_port >= 49152 && ssh_port <= 65535)) || failures+=("Port SSH hors de la plage 49152–65535")
        ssh_socket_state=$(systemctl is-active ssh.socket 2>/dev/null || true)
        [[ "$ssh_socket_state" != active ]] || failures+=("ssh.socket reste actif et peut exposer le port SSH précédent")
        ssh_socket_enabled=$(systemctl is-enabled ssh.socket 2>/dev/null || true)
        case "$ssh_socket_enabled" in
            enabled|enabled-runtime) failures+=("ssh.socket est encore activé au démarrage et pourrait réexposer le port 22") ;;
        esac
        ssh_service_enabled=$(systemctl is-enabled ssh.service 2>/dev/null || true)
        [[ "$ssh_service_enabled" == enabled || "$ssh_service_enabled" == enabled-runtime ]] \
            || failures+=("ssh.service n'est pas activé pour démarrer avec le port personnalisé")
        ss -H -ltn | awk -v port="$ssh_port" '$4 ~ (":" port "$") {found=1} END {exit !found}' \
            || failures+=("Le port SSH configuré n'est pas réellement à l'écoute")
        if ss -H -ltn | awk '$4 ~ /:22$/ {found=1} END {exit !found}'; then
            failures+=("Le port SSH 22 reste à l'écoute")
        fi
        listeners_json=$(ss -H -tulpn 2>&1 || true)
        unexpected_listeners=$(awk -v ssh_port="$ssh_port" '
            {
                proto=$1
                local_addr=$5
                if (proto !~ /^(tcp|udp)$/) next
                if (proto == "tcp" && $2 != "LISTEN") next
                if (proto == "udp" && $2 != "UNCONN") next
                if (local_addr ~ /^127\./ || local_addr ~ /^\[::1\]:/ || local_addr ~ /^::1:/) next
                port=local_addr
                sub(/^.*:/, "", port)
                if (proto == "udp" && (port == 68 || port == 546)) next
                if (proto != "tcp" || port != ssh_port) print proto " " local_addr
            }
        ' <<< "$listeners_json")
        [[ -z "$unexpected_listeners" ]] || failures+=("Services réseau inattendus à l'écoute hors boucle locale : $unexpected_listeners")
    else
        ssh_port=absent
        failures+=("OpenSSH serveur absent")
    fi

    firewall_status=$(ufw status 2>/dev/null || true)
    [[ "$firewall_status" == *"Status: active"* ]] || failures+=("UFW inactif")
    ufw_enabled=$(systemctl is-enabled ufw 2>/dev/null || true)
    [[ "$ufw_enabled" == enabled || "$ufw_enabled" == enabled-runtime ]] || failures+=("UFW non activé au démarrage")
    [[ "$firewall_status" == *"deny (incoming)"* && "$firewall_status" == *"allow (outgoing)"* ]] || failures+=("Politiques UFW par défaut non conformes")
    grep -Eq '^IPV6=yes' /etc/default/ufw 2>/dev/null || failures+=("UFW IPv6 désactivé")
    ports=$(ufw status numbered 2>/dev/null || true)
    [[ "$ports" == *"$ssh_port/tcp"* ]] || failures+=("Règle UFW du port SSH absente")
    inbound_rules=$(awk '/^[[:space:]]*\[[[:space:]]*[0-9]+\]/ && /ALLOW IN/ {print}' <<< "$ports")
    inbound_allow_count=$(awk '/^[[:space:]]*\[[[:space:]]*[0-9]+\]/ && /ALLOW IN/ {n++} END {print n+0}' <<< "$ports")
    [[ "$inbound_allow_count" -gt 0 ]] || failures+=("UFW ne présente aucune règle entrante SSH autorisée")
    unexpected_inbound_rules=$(awk -v expected="${ssh_port}/tcp" '
        /^[[:space:]]*\[[[:space:]]*[0-9]+\]/ && /ALLOW IN/ {
            line=$0
            sub(/^[[:space:]]*\[[^]]+\][[:space:]]*/, "", line)
            n=split(line, field, /[[:space:]]+/)
            rule=field[1]
            if (rule != expected) print $0
        }
    ' <<< "$ports")
    [[ -z "$unexpected_inbound_rules" ]] \
        || failures+=("UFW autorise des flux entrants autres que le port SSH : $unexpected_inbound_rules")
    ufw_validate_cotcod_rules "$ssh_port" "$ports" \
        || failures+=("UFW doit contenir exactement une règle CotCod SSH IPv4 et une IPv6, avec le commentaire attendu, sans règle supplémentaire")

    fail2ban_status=$(fail2ban-client status sshd 2>&1 || true)
    [[ "$fail2ban_status" == *"Jail list:"* || "$fail2ban_status" == *"Currently banned:"* ]] || failures+=("Jail SSH Fail2Ban inactive")
    fail2ban_active=$(systemctl is-active fail2ban 2>/dev/null || true)
    [[ "$fail2ban_active" == active ]] || failures+=("Service Fail2Ban inactif")
    fail2ban_enabled=$(systemctl is-enabled fail2ban 2>/dev/null || true)
    [[ "$fail2ban_enabled" == enabled || "$fail2ban_enabled" == enabled-runtime ]] || failures+=("Fail2Ban non activé au démarrage")
    fail2ban_jails=$(fail2ban-client status 2>/dev/null | sed -n 's/.*Jail list:[[:space:]]*//p' | tr -d '[:space:]')
    [[ "$fail2ban_jails" == sshd ]] || failures+=("Fail2Ban doit activer exclusivement la jail sshd; jails relevées : ${fail2ban_jails:-aucune détectée}")
    [[ "$(fail2ban-client get sshd maxretry 2>/dev/null || true)" == 5 ]] || failures+=("Fail2Ban maxretry différent de 5")
    [[ "$(fail2ban-client get sshd findtime 2>/dev/null || true)" == 600 ]] || failures+=("Fail2Ban findtime différent de 10 minutes")
    [[ "$(fail2ban-client get sshd bantime 2>/dev/null || true)" == 3600 ]] || failures+=("Fail2Ban bantime différent de 1 heure")
    [[ "$(fail2ban-client get sshd port 2>/dev/null || true)" == *"$ssh_port"* ]] || failures+=("Fail2Ban ne surveille pas le port SSH configuré")
    fail2ban_ignore=$(fail2ban-client get sshd ignoreip 2>/dev/null || true)
    [[ "$fail2ban_ignore" == *127.0.0.1/8* && "$fail2ban_ignore" == *::1* ]] || failures+=("Fail2Ban n'exclut pas les adresses locales via ignoreip")
    grep -Eq '^[[:space:]]*backend[[:space:]]*=[[:space:]]*systemd[[:space:]]*$' /etc/fail2ban/jail.d/99-cotcod.conf 2>/dev/null \
        || failures+=("Fail2Ban doit lire le journal systemd selon le protocole")
    if grep -Eq '^[[:space:]]*logpath[[:space:]]*=' /etc/fail2ban/jail.d/99-cotcod.conf 2>/dev/null; then
        failures+=("La configuration Fail2Ban ne doit pas définir logpath avec le backend systemd")
    fi
    fail2ban_journalmatch=$(fail2ban-client get sshd journalmatch 2>/dev/null || true)
    [[ "$fail2ban_journalmatch" == *'_SYSTEMD_UNIT=ssh.service'* && "$fail2ban_journalmatch" == *'_COMM=sshd'* ]] \
        || failures+=("La jail sshd Fail2Ban ne surveille pas le journal du service OpenSSH ssh.service")

    local key value
    while read -r key value; do
        [[ -n "$key" ]] || continue
        [[ "$(sysctl -n "$key" 2>/dev/null || true)" == "$value" ]] || failures+=("Sysctl non conforme : $key")
    done <<'EOF'
kernel.randomize_va_space 2
kernel.yama.ptrace_scope 1
net.ipv4.ip_forward 0
net.ipv4.tcp_syncookies 1
fs.protected_symlinks 1
net.ipv4.conf.all.accept_redirects 0
net.ipv4.conf.default.accept_redirects 0
net.ipv4.conf.all.secure_redirects 0
net.ipv4.conf.default.secure_redirects 0
net.ipv4.conf.all.send_redirects 0
net.ipv4.conf.default.send_redirects 0
net.ipv4.conf.all.accept_source_route 0
net.ipv4.conf.default.accept_source_route 0
net.ipv6.conf.all.forwarding 0
net.ipv6.conf.all.accept_redirects 0
net.ipv6.conf.default.accept_redirects 0
net.ipv6.conf.all.accept_source_route 0
net.ipv6.conf.default.accept_source_route 0
net.ipv4.conf.all.rp_filter 1
net.ipv4.conf.default.rp_filter 1
net.ipv4.conf.all.log_martians 1
net.ipv4.icmp_ignore_bogus_error_responses 1
net.ipv4.icmp_echo_ignore_broadcasts 1
fs.protected_hardlinks 1
fs.protected_fifos 2
fs.protected_regular 2
fs.suid_dumpable 0
kernel.sysrq 0
kernel.unprivileged_bpf_disabled 1
kernel.dmesg_restrict 1
kernel.kptr_restrict 2
EOF
    [[ -f /etc/sysctl.d/99-cotcod.conf ]] || failures+=("Fichier Sysctl CotCod absent")
    if grep -Eq '^[[:space:]]*[^#[:space:]]' /etc/sysctl.conf 2>/dev/null; then
        failures+=("/etc/sysctl.conf contient des paramètres; le protocole réserve ces paramètres à /etc/sysctl.d/")
    fi

    apparmor_status=$(aa-status 2>&1 || true)
    apparmor_service_active=$(systemctl is-active apparmor 2>/dev/null || true)
    [[ "$apparmor_service_active" == active ]] || failures+=("Service AppArmor inactif")
    apparmor_enabled=$(systemctl is-enabled apparmor 2>/dev/null || true)
    [[ "$apparmor_enabled" == enabled || "$apparmor_enabled" == enabled-runtime ]] || failures+=("AppArmor non activé au démarrage")
    apparmor_errors=$(journalctl -u apparmor -p err..alert -n 100 --no-pager 2>&1 || true)
    apparmor_kernel=$(cat /sys/module/apparmor/parameters/enabled 2>/dev/null || true)
    journal_critical=$(journalctl -p crit..alert -b --no-pager 2>&1 || true)
    [[ "$apparmor_status" == *"apparmor module is loaded"* || "$apparmor_status" == *"apparmor is enabled"* ]] || failures+=("AppArmor inactif")
    [[ "$apparmor_status" == *"enforce"* ]] || failures+=("Aucun profil AppArmor en mode enforce")
    [[ "$apparmor_kernel" == Y ]] || failures+=("Module AppArmor non chargé dans le noyau")
    grep -Eq '[1-9][0-9]* profiles? (are|is) in complain mode' <<< "$apparmor_status" && failures+=("Un ou plusieurs profils AppArmor sont en complain")
    apparmor_loaded_count=$(sed -nE 's/^[[:space:]]*([0-9]+) profiles? (are|is) loaded\..*/\1/p' <<< "$apparmor_status" | head -n1)
    apparmor_enforce_count=$(sed -nE 's/^[[:space:]]*([0-9]+) profiles? (are|is) in enforce mode\..*/\1/p' <<< "$apparmor_status" | head -n1)
    apparmor_complain_count=$(sed -nE 's/^[[:space:]]*([0-9]+) profiles? (are|is) in complain mode\..*/\1/p' <<< "$apparmor_status" | head -n1)
    [[ "$apparmor_loaded_count" =~ ^[0-9]+$ && "$apparmor_enforce_count" =~ ^[0-9]+$ && "$apparmor_loaded_count" == "$apparmor_enforce_count" ]] \
        || failures+=("Tous les profils AppArmor chargés ne sont pas en mode enforce")
    [[ -e /etc/apparmor.d/usr.sbin.sshd ]] || failures+=("Fichier de profil AppArmor sshd absent de /etc/apparmor.d")
    [[ "$apparmor_status" == *"/usr/sbin/sshd"* ]] || failures+=("Profil AppArmor /usr/sbin/sshd non chargé")
    [[ -z "$apparmor_errors" || "$apparmor_errors" == *"-- No entries --"* ]] || failures+=("Erreurs AppArmor détectées dans les journaux")
    [[ -z "$journal_critical" || "$journal_critical" == *"-- No entries --"* ]] || failures+=("Erreurs critiques ou alertes présentes dans le journal courant")

    failed_units=$(systemctl --failed --no-legend 2>/dev/null | awk 'NF {n++} END {print n+0}')
    [[ "$failed_units" == 0 ]] || failures+=("Unités systemd en échec : $failed_units")
    retained_units_json=$(jq -c '.steps.services_review.retained_units // empty' "$STATE_FILE")
    essential_units_json=$(jq -c '.steps.services_review.essential_units // empty' "$STATE_FILE")
    justification_required_units_json=$(jq -c '.steps.services_review.justification_required_units // empty' "$STATE_FILE")
    [[ "$retained_units_json" =~ ^\[ ]] \
        || failures+=("La liste JSON des services conservés après revue est absente ou invalide")
    [[ "$essential_units_json" =~ ^\[ && "$justification_required_units_json" =~ ^\[ ]] \
        || failures+=("La classification des services essentiels et à justifier est absente ou invalide")
    jq -e --argjson units "${retained_units_json:-[]}" \
        --argjson essential "${essential_units_json:-[]}" \
        --argjson required "${justification_required_units_json:-[]}" \
        '(.steps.services_review.retained_service_justifications // {}) as $reasons
         | ((($essential + $required) | sort) == ($units | sort))
         and (($essential | unique | length) == ($essential | length))
         and (($required | unique | length) == ($required | length))
         and (($reasons | keys | sort) == ($required | sort))
         and all($required[]; (($reasons[.] // "") | length) >= 20)' \
        "$STATE_FILE" >/dev/null 2>&1 \
        || failures+=("La revue des services ne sépare pas correctement les services essentiels et ceux qui nécessitent une justification")
    local classified_unit
    while IFS= read -r classified_unit; do
        [[ -n "$classified_unit" ]] || continue
        cotcod_service_is_essential "$classified_unit" \
            || failures+=("Service non essentiel classé sans justification : $classified_unit")
    done < <(jq -r '.steps.services_review.essential_units[]? // empty' "$STATE_FILE")
    while IFS= read -r classified_unit; do
        [[ -n "$classified_unit" ]] || continue
        if cotcod_service_is_essential "$classified_unit"; then
            failures+=("Le service essentiel $classified_unit ne devrait pas demander de justification")
        fi
    done < <(jq -r '.steps.services_review.justification_required_units[]? // empty' "$STATE_FILE")
    active_services_snapshot=$(jq -r '.steps.services_review.active_services_after_review // ""' "$STATE_FILE")
    active_service_units=$(awk 'NF {print $1}' <<< "$active_services_snapshot" | sort)
    retained_service_units=$(jq -r '.steps.services_review.retained_units[]? // empty' "$STATE_FILE" | sort)
    [[ -n "$active_services_snapshot" || -z "$retained_service_units" ]] \
        || failures+=("L'inventaire des services actifs conservés après revue est absent")
    [[ "$active_service_units" == "$retained_service_units" ]] \
        || failures+=("La liste des services actifs après revue ne correspond pas aux services justifiés")
    mapfile -t disabled_units < <(jq -r '.steps.services_review.disabled_units[]? // empty' "$STATE_FILE")
    local disabled_unit
    for disabled_unit in "${disabled_units[@]}"; do
        [[ "$(jq -r --arg unit "$disabled_unit" '.steps.services_review.changes[$unit].status // ""' "$STATE_FILE")" == succeeded ]] \
            || failures+=("La désactivation de $disabled_unit n'est pas consignée comme réussie")
        [[ "$(systemctl is-active "$disabled_unit" 2>/dev/null || true)" != active ]] \
            || failures+=("Service déclaré désactivé toujours actif : $disabled_unit")
        case "$(systemctl is-enabled "$disabled_unit" 2>/dev/null || true)" in
            enabled|enabled-runtime) failures+=("Service déclaré désactivé encore activé au démarrage : $disabled_unit") ;;
        esac
    done

    if command_exists findmnt; then
        findmnt --verify --verbose >/dev/null 2>&1 || failures+=("Vérification de /etc/fstab en échec")
    else
        failures+=("Commande findmnt absente pour contrôler /etc/fstab")
    fi

    [[ "$(grep -E '^[[:space:]]*PASS_MAX_DAYS[[:space:]]+30([[:space:]]|$)' /etc/login.defs 2>/dev/null)" ]] || failures+=("PASS_MAX_DAYS n'est pas 30")
    [[ "$(grep -E '^[[:space:]]*PASS_MIN_DAYS[[:space:]]+1([[:space:]]|$)' /etc/login.defs 2>/dev/null)" ]] || failures+=("PASS_MIN_DAYS n'est pas 1")
    [[ "$(grep -E '^[[:space:]]*PASS_WARN_AGE[[:space:]]+7([[:space:]]|$)' /etc/login.defs 2>/dev/null)" ]] || failures+=("PASS_WARN_AGE n'est pas 7")
    grep -q 'pam_pwquality.so.*minlen=8.*ucredit=-1.*lcredit=-1.*dcredit=-1.*ocredit=-1.*usercheck=1' /etc/pam.d/common-password 2>/dev/null \
        || failures+=("Module PAM pwquality absent ou non conforme")
    grep -q '^auth required pam_google_authenticator.so$' /etc/pam.d/sshd 2>/dev/null \
        || failures+=("Module PAM TOTP absent ou non conforme")
    if grep -Eq '^[[:space:]]*(@include[[:space:]]+common-auth|auth[[:space:]]+(include|substack)[[:space:]]+common-auth|auth[[:space:]]+[^#]*pam_unix\.so)' /etc/pam.d/sshd 2>/dev/null; then
        failures+=("La pile PAM SSH autorise encore l'authentification par mot de passe au lieu de clé ED25519 + TOTP")
    fi
    [[ "$(awk -F: '$1 == "root" {print $4 ":" $5 ":" $6; exit}' /etc/shadow)" == 1:30:7 ]] \
        || failures+=("Politique d'expiration root non conforme")
    [[ "$(passwd -S root 2>/dev/null | awk '{print $2}')" == P ]] || failures+=("Le compte root ne possède pas de mot de passe de secours local actif")
    for forbidden_user in admin administrator support tech user test cotcod; do
        if awk -F: -v user="$forbidden_user" '$1 == user {found=1} END {exit !found}' /etc/passwd; then failures+=("Compte interdit présent : $forbidden_user"); fi
    done
    mapfile -t admins < <(jq -r '.preparation.authorized_admins[]' "$STATE_FILE")
    for test_step in ssh mfa firewall_access_test; do
        for user in "${admins[@]}"; do
            jq -e --arg step "$test_step" --arg admin "$user" \
                '(.steps[$step].tested_admins // []) | index($admin) != null' "$STATE_FILE" >/dev/null 2>&1 \
                || failures+=("Le test d'accès SSH pour $user après l'étape '$test_step' n'est pas consigné")
        done
    done
    human_accounts=$(awk -F: '$3 >= 1000 && $1 != "nobody" && $7 !~ /(nologin|false)$/ {print $1}' /etc/passwd)
    while IFS= read -r human_account; do
        [[ -n "$human_account" ]] || continue
        authorized=false
        for user in "${admins[@]}"; do [[ "$user" == "$human_account" ]] && authorized=true; done
        [[ "$authorized" == true ]] || failures+=("Compte local nominatif non autorisé par la préparation : $human_account")
        [[ "$(awk -F: -v user="$human_account" '$1 == user {print $4 ":" $5 ":" $6; exit}' /etc/shadow)" == 1:30:7 ]] \
            || failures+=("Politique d'expiration non conforme pour le compte local $human_account")
    done <<< "$human_accounts"
    authorized_keys=$(printf '/home/%s/.ssh/authorized_keys\n' "${admins[@]}")
    for user in "${admins[@]}"; do
        [[ "$(jq -r --arg user "$user" '.steps.mfa.enrollments[$user].status // ""' "$STATE_FILE")" == succeeded ]] \
            || failures+=("Le nouvel enrôlement TOTP de $user n'est pas consigné dans cette session")
        group_list=$(id -nG "$user" 2>/dev/null || true)
        [[ " $group_list " == *" sudo "* ]] || failures+=("$user n'est pas membre de sudo")
        sudo_check=$(sudo -n -l -U "$user" 2>&1 || true)
        [[ "$sudo_check" == *"(ALL : ALL) ALL"* || "$sudo_check" == *"(ALL:ALL) ALL"* ]] || failures+=("Les privilèges sudo de $user ne sont pas opérationnels")
        home_mode=$(stat -c '%a' "/home/$user" 2>/dev/null || printf absent)
        [[ "$home_mode" == 750 ]] || failures+=("Permissions du home de $user différentes de 750")
        home_owner=$(stat -c '%U' "/home/$user" 2>/dev/null || printf absent)
        [[ "$home_owner" == "$user" ]] || failures+=("Propriétaire du home incorrect pour $user")
        home_mode=$(stat -c '%a' "/home/$user/.ssh" 2>/dev/null || printf absent)
        [[ "$home_mode" == 700 ]] || failures+=("Permissions de .ssh incorrectes pour $user")
        auth_file_mode=$(stat -c '%a' "/home/$user/.ssh/authorized_keys" 2>/dev/null || printf absent)
        [[ "$auth_file_mode" == 600 ]] || failures+=("authorized_keys absent ou permissions incorrectes pour $user")
        if ! awk 'NF && $1 !~ /^#/ {if ($1 != "ssh-ed25519") bad=1; seen=1} END {exit !(seen && !bad)}' "/home/$user/.ssh/authorized_keys" 2>/dev/null; then
            failures+=("authorized_keys de $user ne contient pas uniquement une clé ED25519")
        fi
        key_owner=$(stat -c '%U' "/home/$user/.ssh/authorized_keys" 2>/dev/null || printf absent)
        [[ "$key_owner" == "$user" ]] || failures+=("Propriétaire de authorized_keys incorrect pour $user")
        auth_file_mode=$(stat -c '%a' "/home/$user/.google_authenticator" 2>/dev/null || printf absent)
        [[ "$auth_file_mode" == 600 ]] || failures+=("Secret TOTP absent ou permissions incorrectes pour $user")
        [[ "$(stat -c '%U' "/home/$user/.google_authenticator" 2>/dev/null || true)" == "$user" ]] || failures+=("Propriétaire du secret TOTP incorrect pour $user")
        grep -q '^" TOTP_AUTH$' "/home/$user/.google_authenticator" 2>/dev/null || failures+=("Le secret MFA de $user n'est pas TOTP")
        grep -q '^" HOTP_COUNTER ' "/home/$user/.google_authenticator" 2>/dev/null && failures+=("Le secret MFA de $user utilise HOTP au lieu de TOTP")
        grep -q '^" DISALLOW_REUSE' "/home/$user/.google_authenticator" 2>/dev/null || failures+=("La réutilisation du code MFA reste possible pour $user")
        grep -Eq '^" RATE_LIMIT 3 30([[:space:]]|$)' "/home/$user/.google_authenticator" 2>/dev/null || failures+=("La limitation des tentatives MFA n'est pas conforme pour $user")
        shadow_policy=$(awk -F: -v user="$user" '$1 == user {print $4 ":" $5 ":" $6; exit}' /etc/shadow)
        [[ "$shadow_policy" == 1:30:7 ]] || failures+=("Politique d'expiration non conforme pour $user")
    done

    interfaces_json=$(ip -brief address 2>&1 || true)
    links_json=$(ip -brief link 2>&1 || true)
    disks_json=$(lsblk -f 2>&1 || true)
    storage_types_json=$(lsblk -dn -o NAME,ROTA,TRAN,MODEL,SIZE 2>&1 || true)
    mounts_json=$(findmnt -rn -o TARGET,SOURCE,FSTYPE,OPTIONS 2>&1 || true)
    storage_json=$(df -h 2>&1 || true)
    components=
    for package_name in nano openssh-server ufw fail2ban python3-systemd python3-yaml apparmor apparmor-profiles libpam-google-authenticator; do
        package_version=$(dpkg-query -W -f='${Version}' "$package_name" 2>/dev/null || printf absent)
        components+="$package_name: $package_version"$'\n'
    done
    journal_summary=$(journalctl --disk-usage 2>&1 || true)
    [[ "$(systemctl is-active systemd-journald 2>/dev/null || true)" == active ]] || failures+=("systemd-journald inactif")
    findings=$(printf '%s\n' "${failures[@]}")

    state_update '.report.kernel = $kernel | .report.hostname = $hostname | .report.system = ((.report.system // {}) + {operating_system:$os, kernel:$kernel, upgradable_packages:$upgrades, failed_systemd_units:$failed_units, hardware:{cpu_model:$cpu_model, vcpu:$cpu_count, ram:$ram, machine_id:$serial, total_storage:$total_disk}, component_versions:$components}) | .report.network = ((.report.network // {}) + {expected_ipv4:$expected_ip, active_interfaces:$interfaces, link_addresses:$links, default_route:$route, active_dns:$dns, ntp_synchronized:$ntp, timezone:$timezone}) | .report.storage = ((.report.storage // {}) + {filesystems:$filesystems, block_devices:$disks, storage_types:$storage_types, mounts:$mounts, uuid_policy_violations:$uuid_violations, partitioning_notes:(.steps.storage.partitioning_notes // {}), mount_option_exceptions:(.steps.storage.mount_option_exceptions // {})}) | .report.users.authorized_keys = $authorized_keys | .report.users.root_usage = "réservé aux urgences, SSH interdit" | .report.ssh = ((.report.ssh // {}) + {effective_configuration:$ssh, port:$ssh_port}) | .report.firewall = ((.report.firewall // {}) + {status:$firewall, rules:$ports}) | .report.fail2ban = ((.report.fail2ban // {}) + {sshd_jail:$fail2ban, ignoreip:$ignoreip}) | .report.apparmor = ((.report.apparmor // {}) + {status:$apparmor, loaded_profiles:$loaded, enforce_profiles:$enforce, complain_profiles:$complain}) | .report.logging = {solution:"systemd-journald", journal_usage:$journal, rotation:"logrotate"} | .report.final_audit = {failures:$findings, performed_at:$now}' \
        --arg kernel "$kernel" --arg hostname "$actual_hostname" --arg os "$os" \
        --arg upgrades "${upgrades:-aucun}" --arg failed_units "$failed_units" \
        --arg cpu_model "${cpu_model:-unknown}" --arg cpu_count "$cpu_count" --arg ram "${ram:-unknown}" \
        --arg serial "$serial_uuid" --arg total_disk "$readable_total" --arg components "$components" \
        --arg expected_ip "$expected_ip" --arg interfaces "$interfaces_json" --arg links "$links_json" \
        --arg authorized_keys "$authorized_keys" \
        --arg route "${default_route:-absente}" --arg dns "$active_dns" \
        --arg ntp "$ntp_state ($timesyncd_active)" --arg timezone "$timezone" --arg filesystems "$storage_json" \
        --arg disks "$disks_json" --arg storage_types "$storage_types_json" --arg mounts "$mounts_json" \
        --arg ssh "$sshd_effective" --arg ssh_port "$ssh_port" \
        --arg firewall "$firewall_status" --arg ports "$ports" --arg fail2ban "$fail2ban_status" \
        --arg apparmor "$apparmor_status" --arg journal "$journal_summary" --arg findings "$findings" \
        --arg uuid_violations "$storage_uuid_violations" --arg ignoreip "$fail2ban_ignore" \
        --arg loaded "$apparmor_loaded_count" --arg enforce "$apparmor_enforce_count" --arg complain "$apparmor_complain_count"
    state_update '.report.system.locale = "fr_FR.UTF-8" | .report.system.language_preference = "en_US:en" | .report.system.keyboard = "us" | .report.system.keyboard_status = $keyboard | .report.system.timezone = $timezone | .report.firewall.allowed_inbound_rules = $inbound_rules | .report.apparmor.errors = $apparmor_errors | .report.apparmor.kernel_module = $apparmor_kernel | .report.logging.critical_alerts = $critical' \
        --arg timezone "$timezone" --arg inbound_rules "$inbound_rules" --arg apparmor_errors "$apparmor_errors" --arg keyboard "$keyboard_status" \
        --arg apparmor_kernel "$apparmor_kernel" --arg critical "$journal_critical"
    state_update '.report.system.network_listeners = $listeners' --arg listeners "${listeners_json:-non relevé}"

    if ((${#failures[@]})); then
        state_set_status final_audit failed
        printf 'Contrôle final en échec :\n' >&2
        printf ' - %s\n' "${failures[@]}" >&2
        die "Corrigez les points listés puis relancez le contrôle final."
    fi

    state_set_status final_audit succeeded
    state_update '.status = "audit_passed" | .report.validated_at = $now'
    log "Contrôle final réussi. Générer ensuite le rapport PDF pour clôturer la session."
}
