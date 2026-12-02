# Installateur CotCod — Setup Essentiel

L’installateur guide le technicien dans le protocole pour Debian et Ubuntu
Server, sur amd64 ou arm64. Le système et sa version sont détectés
automatiquement depuis `/etc/os-release`. La progression est enregistrée dans
un état JSON protégé, avec sauvegardes des fichiers avant modification.

## Lancer le parcours

Depuis le dossier de l’installateur sur le serveur de test, lancez une seule
commande :

```bash
sudo ./cotcod-installer.sh
```

L’assistant collecte les informations, affiche les valeurs détectées et guide
les étapes dans l’ordre. Il s’arrête aux contrôles qui nécessitent une action du
technicien : vérification des services, partitionnement, tests réseau et SSH,
scan externe, test Fail2Ban et redémarrages. Pour SSH, l’assistant affiche les
commandes de création/déploiement de clé et attend que chaque nouvelle connexion
soit vérifiée avant de désactiver le mot de passe ou changer le port. Le test
MFA impose ensuite clé ED25519 et TOTP sans réutiliser l’authentification PAM
par mot de passe Unix. Le script arrête et désactive les unités de service
inutiles que le technicien aura désignées, après confirmation, puis vérifie
qu’elles restent arrêtées. Il n’efface pas de paquets applicatifs existants sans
analyse dédiée. Le test Fail2Ban demande cinq échecs depuis un poste externe,
vérifie le bannissement, puis débannit l’adresse et confirme son retrait. Les
protections sont appliquées après la validation du MFA, conformément à l’ordre
du protocole.

La vérification du média ISO et la validation du statut Stable/LTS sont aussi
consignées au début du parcours. Le script télécharge le manifeste officiel et
sa signature, vérifie la signature avec le trousseau Debian/Ubuntu installé et
affiche l'empreinte complète de la clé signataire. Si une ISO est présente dans
`/media`, `/mnt`, le dossier `Downloads` d’un compte ou le dossier courant, le
script calcule son empreinte SHA-512 (Debian) ou SHA-256 (Ubuntu) et la compare
au manifeste signé. Sinon, il compare l'empreinte calculée sur le poste
technicien à la valeur extraite du même manifeste signé.

Si l’assistant demande un redémarrage, redémarrez le serveur puis relancez la
même commande. La dernière session inachevée est reprise automatiquement. Pour
commencer volontairement une nouvelle session, utilisez :

```bash
sudo ./cotcod-installer.sh --new-session
```

Au démarrage, l’assistant vérifie les commandes requises pour l’ensemble du
parcours. S’il en manque, il regroupe leurs paquets APT et les installe avant
de commencer, après une confirmation `[Y/n]` (Entrée accepte l’installation).
Il choisit les paquets réseau selon la distribution détectée. Le socle inclut
`python3-systemd`, requis par Fail2Ban pour lire le journal systemd, et
`python3-yaml`, utilisé pour retirer les adresses, routes et DNS Netplan IPv4
qui se cumuleraient avec la configuration CotCod,
`apparmor-profiles` pour fournir le profil SSH exigé par le protocole, et
`console-data`, qui apporte les keymaps console dont le clavier US. La
distribution classe ce profil SSH comme expérimental : il sera placé en mode
enforce conformément au protocole. Gardez un accès console disponible et testez
une nouvelle connexion avant de terminer le parcours.
L’installation des outils nécessite un accès réseau fonctionnel et la résolution
DNS des dépôts configurés. Avant l’actualisation APT, l’assistant teste les
miroirs officiels Debian/Ubuntu et peut remplacer un miroir officiel inaccessible
par un miroir officiel vérifié. Sur Ubuntu, il active aussi `universe` dans les
sources officielles, nécessaire à certains outils du protocole comme Fail2Ban;
chaque fichier modifié est sauvegardé avant écriture. Les dépôts tiers ne sont
pas modifiés. Si aucun miroir officiel n’est accessible, l’assistant interrompt
l’étape au lieu de continuer avec des index périmés et indique de vérifier le DNS
et la connectivité avant de relancer.

Les confirmations des actions et des contrôles utilisent `[Y/n]` : Entrée ou
`Y` accepte, `n` annule. L’assistant ne redémarre jamais la machine de lui-même.
Un accès console doit rester disponible pendant les changements réseau et SSH.

## Parcours automatisé

Le parcours effectue, dans l’ordre :

1. Détection de Debian/Ubuntu, version et architecture; collecte du client, du
   rôle, du numéro d’instance (le hostname `srv-client-rôleXX` est proposé),
   de l’IPv4 principale et des comptes administrateurs.
2. Inventaire puis mise à jour du système, installation des outils CotCod,
   configuration du hostname, de la locale française (`LANG=fr_FR.UTF-8`,
   `LANGUAGE=en_US:en`), du clavier et du fuseau horaire.
3. Inventaire des services actifs et composants serveur détectés, puis saisie
   distincte des services désactivés et justification d'au moins 20 caractères
   pour chaque service actif conservé. Le rapport enregistre les unités et
   leurs raisons séparément.
4. Inventaire des disques, UUID, systèmes de fichiers, types de supports et
   options; pour les partitions distinctes `/tmp`, `/var/tmp` et `/home`, le
   script vérifie les montages qui couvrent `/var`, `/var/log`, `/tmp`,
   `/var/tmp`, `/home` et les supports amovibles. Il demande s'il doit appliquer
   `nodev,nosuid,noexec`, puis remonte et vérifie le système de fichiers. Les exceptions de partitionnement ou de
   compatibilité doivent être justifiées, le fichier `fstab` est sauvegardé,
   et `mount -a` est testé après les changements.
5. Configuration réseau IPv4 statique et DNS Cloudflare exacts avec retour
   arrière programmé, tests `ping` vers la passerelle, 1.1.1.1 et google.com,
   puis test externe technicien. Les valeurs IPv4, route par défaut et DNS déjà
   déclarés dans Netplan sont remplacés proprement; les réglages Netplan
   externes à `/etc/netplan` sont signalés avant application.
6. Politique des mots de passe pour les comptes locaux, création des comptes
   administrateurs nominatifs, définition du mot de passe root et attestation de
   son dépôt dans le Coffre des secrets.
7. Configuration SSH progressive : chaque administrateur doit tester sa clé
   ED25519 sur une nouvelle session avant le durcissement, puis retester après
   désactivation du mot de passe et après le changement de port. Chaque compte
   est ensuite testé avec TOTP, puis après l'application d'UFW/AppArmor. Le compte root est refusé,
   seuls les administrateurs autorisés ont leurs clés dans `authorized_keys`,
   et les permissions sont contrôlées. Si `ssh.socket` est actif, le parcours
   le désactive et utilise `ssh.service` pour que l’ancien port ne reste pas
   ouvert.
8. Enrôlement TOTP avec anti-réutilisation et limitation des tentatives, puis
   application d'UFW, Fail2Ban, sysctl et AppArmor. UFW refuse tout entrant,
   autorise le sortant et ne contient que les règles TCP SSH CotCod en IPv4 et
   IPv6; le contrôle final refuse toute règle entrante supplémentaire.
   Fail2Ban lit le journal systemd avec son filtre SSH, sans `logpath` de
   fichier incompatible avec ce backend.
9. Scan externe, test réel de bannissement/déblocage, redémarrage, audit final,
   rapport PDF et documentation d'exploitation texte dans le répertoire d'état
   (par défaut `/var/lib/cotcod-installer`).

L’installateur intervient sur un système d’exploitation déjà installé. La
distribution, la version et l’architecture sont détectées automatiquement;
le chemin d’une ISO est facultatif.

Le rapport PDF est marqué provisoire tant que l’audit final n’a pas réussi. La
session n’est clôturée qu’après génération du rapport et du guide d’exploitation
à la suite d’un audit réussi. Les essais d'accès depuis un autre poste, le scan
Nmap, le bannissement/déblocage Fail2Ban et les redémarrages sont attestés avec
une référence de preuve; l'installateur ne les déclare jamais réussis lui-même.

## Options avancées

Le mode assistant est le parcours recommandé. Les options par étape restent
disponibles pour le dépannage et la reprise manuelle; elles nécessitent de
fournir l’identifiant de session avec `--session ID`.

```bash
sudo ./cotcod-installer.sh --help
```

Les mots de passe, secrets TOTP et codes de récupération ne sont pas
enregistrés dans l’état JSON.

La syntaxe Bash et Python a été vérifiée statiquement. L’exécution complète et
la génération réelle du PDF doivent être validées sur le serveur de test avant
toute utilisation opérationnelle.
