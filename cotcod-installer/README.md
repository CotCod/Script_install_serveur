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
par mot de passe Unix. Le test
Fail2Ban demande cinq échecs depuis un poste externe, vérifie le bannissement,
puis débannit l’adresse et confirme son retrait. Les protections sont appliquées
après la validation du MFA, conformément à l’ordre du protocole.

La vérification du média ISO et la validation du statut Stable/LTS sont aussi
consignées au début du parcours. Le script propose le manifeste officiel selon
la distribution détectée. Si une ISO est présente dans `/media`, `/mnt`, le
dossier `Downloads` d’un compte ou le dossier courant, son empreinte SHA-256 ou SHA-512 est calculée localement et
comparée à celle du manifeste. Sinon, le technicien peut saisir l'empreinte
calculée sur son poste; le script la compare à la valeur attendue du manifeste.
La vérification de la signature du manifeste reste attestée par le technicien.

Si l’assistant demande un redémarrage, redémarrez le serveur puis relancez la
même commande. La dernière session inachevée est reprise automatiquement. Pour
commencer volontairement une nouvelle session, utilisez :

```bash
sudo ./cotcod-installer.sh --new-session
```

Au démarrage, l’assistant vérifie les commandes requises pour l’ensemble du
parcours. S’il en manque, il regroupe leurs paquets APT et les installe avant
de commencer, après une confirmation `[Y/n]` (Entrée accepte l’installation).
Il choisit les paquets réseau selon la distribution détectée.
L’installation des outils nécessite un accès réseau fonctionnel et la résolution
DNS des dépôts configurés. Avant l’actualisation APT, l’assistant teste les
miroirs officiels Debian/Ubuntu et peut remplacer un miroir officiel inaccessible
par un miroir officiel vérifié; les fichiers sources sont sauvegardés au préalable.
Les dépôts tiers ne sont pas modifiés. Si aucun miroir officiel n’est accessible,
l’assistant interrompt l’étape au lieu de continuer avec des index périmés et
indique de vérifier le DNS et la connectivité avant de relancer.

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
   distincte des services désactivés et des services conservés avec justification.
4. Inventaire des disques, UUID, systèmes de fichiers, types de supports et
   options; contrôle `findmnt --verify`, puis test confirmé `mount -a`.
5. Configuration réseau IPv4 statique avec retour arrière programmé, tests
   `ping` vers la passerelle, 1.1.1.1 et google.com, puis test externe technicien.
6. Politique des mots de passe pour les comptes locaux, création des comptes
   administrateurs nominatifs, définition du mot de passe root et attestation de
   son dépôt dans le Coffre des secrets.
7. Configuration SSH progressive : test de clé, désactivation du mot de passe,
   changement de port et nouveau test.
8. Enrôlement TOTP avec anti-réutilisation et limitation des tentatives; UFW,
   Fail2Ban, sysctl et AppArmor.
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
