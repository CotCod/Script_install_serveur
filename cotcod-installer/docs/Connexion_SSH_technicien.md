# Déployer et tester une clé SSH depuis le poste du technicien

L’installateur tourne sur le serveur et ne peut pas détecter le système
d’exploitation du poste du technicien. Il affiche donc les commandes Linux/macOS
et Windows; utilisez uniquement le bloc correspondant à votre poste.

Pendant la première étape SSH, le serveur écoute encore sur le port 22 et
l’authentification par mot de passe reste temporairement autorisée pour permettre
le déploiement des clés. Le script ne désactive le mot de passe et ne change le
port qu’après le test réussi d’une nouvelle connexion par clé.

## Windows 10/11 — PowerShell

Ouvrez Windows Terminal ou PowerShell. Vérifiez que le client OpenSSH est
disponible :

```powershell
Get-Command ssh, ssh-keygen, scp
```

Si une commande manque, ajoutez la fonctionnalité **OpenSSH Client** dans
**Paramètres > Applications > Fonctionnalités facultatives**. Vous pouvez aussi
l’installer depuis une fenêtre PowerShell ouverte en administrateur :

```powershell
Add-WindowsCapability -Online -Name OpenSSH.Client~~~~0.0.1.0
```

Renseignez l’adresse, le compte administrateur autorisé et le port affichés par
l’installateur :

```powershell
$Server = "192.168.122.131"
$Admin = "rstrub"
$Port = 22
$Key = "$env:USERPROFILE\.ssh\id_ed25519"
```

Créez une clé ED25519 seulement si elle n’existe pas déjà. Une clé privée reste
sur le poste du technicien; seul le fichier `.pub` doit être transféré :

```powershell
if (-not (Test-Path "$Key.pub")) {
    ssh-keygen -t ed25519 -a 100 -C "$Admin@$env:COMPUTERNAME" -f $Key
}
ssh-keygen -lf "$Key.pub"
```

Si la clé n’est pas encore installée sur le serveur, transférez sa partie
publique puis ajoutez-la au compte. La commande évite de dupliquer exactement
la même clé si elle est déjà présente. `scp` puis `ssh` demanderont le mot de
passe actuel du compte Linux dans leur invite :

```powershell
scp -o PreferredAuthentications=password -o PubkeyAuthentication=no -P $Port "$Key.pub" "${Admin}@${Server}:cotcod-key.pub"
ssh -o PreferredAuthentications=password -o PubkeyAuthentication=no -p $Port "${Admin}@${Server}" 'set -eu; umask 077; mkdir -p ~/.ssh; if ! grep -qxF "$(cat ~/cotcod-key.pub)" ~/.ssh/authorized_keys 2>/dev/null; then cat ~/cotcod-key.pub >> ~/.ssh/authorized_keys; fi; rm -f ~/cotcod-key.pub; chmod 700 ~/.ssh; chmod 600 ~/.ssh/authorized_keys'
```

Le mot de passe n’est pas ajouté à la commande : saisissez-le seulement lorsque
PowerShell/OpenSSH le demande. L’authentification par mot de passe doit être
encore active sur le serveur pour cette étape.

Ouvrez ensuite **une nouvelle fenêtre PowerShell** et testez la connexion par
clé :

```powershell
ssh -p $Port -i $Key "${Admin}@${Server}"
```

Le test doit ouvrir une session sans demander le mot de passe du compte Linux
(la passphrase de la clé privée peut être demandée). Gardez la session existante
ouverte et confirmez le test dans l’installateur. Quand celui-ci affiche le port
CotCod personnalisé, remplacez `$Port` par ce numéro et refaites le test dans
une nouvelle fenêtre.

## Linux ou macOS

Vérifiez la clé existante et son empreinte :

```bash
test -f ~/.ssh/id_ed25519.pub || ssh-keygen -t ed25519 -a 100
ssh-keygen -lf ~/.ssh/id_ed25519.pub
```

Installez la clé si nécessaire, sans interrompre la commande :

```bash
ssh-copy-id -o PreferredAuthentications=password -o PubkeyAuthentication=no -i ~/.ssh/id_ed25519.pub rstrub@192.168.122.131
```

Saisissez le mot de passe actuel du compte `rstrub` lorsque SSH le demande. Il
ne doit pas être écrit dans la commande ou partagé dans un message.

Puis testez une nouvelle connexion :

```bash
ssh -p 22 -i ~/.ssh/id_ed25519 rstrub@192.168.122.131
```

Remplacez le compte, l’adresse et le port par les valeurs données par
l’installateur. Si `ssh-copy-id` indique que la clé existe déjà, ne forcez pas
l’ajout : testez directement la connexion par clé.

## Si `ssh-copy-id` a été interrompu

Les erreurs `cannot create .../ssh-copy-id...: Directory nonexistent` qui
suivent `^C` sont dues à l’interruption de `ssh-copy-id` et au nettoyage de ses
fichiers temporaires. Le message « All keys were skipped because they already
exist » ne confirme pas à lui seul que la connexion fonctionne. Ne faites pas
`Ctrl+C`; testez plutôt une nouvelle connexion avec la clé :

```bash
ssh -v -p 22 -i ~/.ssh/id_ed25519 rstrub@192.168.122.131
```

Sous PowerShell, utilisez la même commande avec `-i $Key` et les variables
`$Admin`, `$Server` et `$Port` définies plus haut. Une connexion ouverte avec
succès confirme le test. Si elle échoue, vérifiez l’empreinte publique avec
`ssh-keygen -lf` et relancez le transfert de la clé sans interrompre la commande.

Ne transmettez jamais le fichier privé `id_ed25519` ni sa passphrase. Le seul
fichier à déployer est `id_ed25519.pub`.
