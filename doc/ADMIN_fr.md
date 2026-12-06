Utilisez la page **The Gate** du panneau de configuration pour donner une IP publique à votre Compy (ce serveur YunoHost) via une VPS Debian bon marché, ou la page Interfaces avancées pour envoyer des fichiers de configuration WireGuard® classiques.

Après la configuration de The Gate, ce serveur envoie tout le trafic Internet IPv4 via la VPS, sauf les réseaux locaux (LAN, RFC1918, CGNAT Starlink). YunoHost voit alors l'IP publique de la VPS : diagnostic, Let's Encrypt, DynDNS nohost.me (automatique, sans `dyndns update --ipv4` manuel) et le courrier sortant utilisent cette adresse. Définissez un enregistrement PTR/rDNS pour la VPS dans le panneau du fournisseur. Pour un domaine personnalisé, pointez l'enregistrement A vers la VPS et ne publiez pas d'enregistrement AAAA (IPv6 Internet est désactivé tant que le tunnel est actif ; réglez l'exposition DNS sur IPv4 uniquement).

La VPS est un point de défaillance unique et tout le débit transite par elle (l'offre OVH US standard est typiquement illimitée à 500 Mbps). Si la VPS tombe, votre Compy perd Internet jusqu'à ce que le chien de garde (environ 3 minutes) abatte le tunnel, ou que vous cliquiez sur Couper le tunnel. Le LAN et le SSH local restent joignables. La mise en service vérifie d'abord la connectivité et annule automatiquement le changement en cas d'échec.

Si un bouton échoue, le panneau peut n'afficher que « Failed to run action ». Les détails sont dans Outils > Journaux (ou `yunohost log show`). Si une entrée de journal reste ouverte, exécutez `sudo systemctl restart yunohost-api`.


## Pairs WireGuard supplémentaires

Vous pouvez ajouter d'autres appareils (par exemple un Mac) au même tunnel VPS, pour qu'ils atteignent votre Compy à son adresse WireGuard (par défaut `10.99.0.2`) même hors du LAN.

1. Sur la page The Gate, à l'étape **3 — Tunnel et ports**, collez la clé **publique** WireGuard de chaque appareil, une par ligne. Vous pouvez imposer une adresse avec `KEY=IP` (la clé se termine déjà par `=`, donc une ligne ressemble à `Abcd...xyz==10.99.0.3`). Si vous omettez l'IP, la VPS attribue la prochaine adresse libre après ce Compy (`.3`, `.4`, …).
2. Activez **Autoriser le trafic entre les pairs** si ces appareils doivent parler à ce Compy (ou entre eux) via la VPS. C'est désactivé par défaut.
3. Cliquez sur **Enregistrer**, puis **Connecter et configurer la VPS** (ou **Resynchroniser les ports** si le tunnel est déjà en place). Après une exécution réussie, le champ des pairs supplémentaires est réécrit avec les adresses attribuées.

La VPS conserve la liste (`/etc/compy/extra-peers.list`) d'une exécution à l'autre. Un champ vide n'efface la liste de la VPS qu'une fois que ce serveur l'a synchronisée (après Connecter, Resynchroniser ou Adopter depuis ce serveur) ; un contrôleur neuf ou tout juste mis à jour avec un champ vide laisse la liste de la VPS intacte, puis l'affiche dans le champ.

Exemple de configuration client pour un Mac (utilisez l'adresse attribuée, la clé publique de la VPS, et l'IP publique et le port WireGuard de la VPS). `AllowedIPs` doit être **tout le sous-réseau du tunnel**, pas seulement l'adresse de la VPS, pour que le Mac atteigne ce Compy. `PersistentKeepalive = 25` maintient le mapping NAT :

```ini
[Interface]
Address = 10.99.0.3/32
PrivateKey = <cle-privee-du-mac>

[Peer]
PublicKey = <cle-publique-de-la-VPS>
Endpoint = <ip-publique-vps>:51820
AllowedIPs = 10.99.0.0/24
PersistentKeepalive = 25
```

Sur macOS, `wg-quick` exige bash 4 ou plus récent (`brew install bash`), et `sudo` doit trouver Homebrew en premier dans `PATH`. Ne faites pas de redirection de port vers ce tunnel ; traitez-le comme un réseau privé.

## Modes : contrôleur et client

Le réglage **Mode de ce serveur** (en haut de la page The Gate, et question d'installation) choisit le rôle de ce serveur :

- **controller** (par défaut, conservé lors d'une mise à jour) : ce serveur gère la VPS via SSH. Normalement votre Compy. Un seul serveur doit être le contrôleur d'une Gate à la fois.
- **client** : ce serveur utilise seulement un tunnel depuis une configuration écrite par le contrôleur (un *hôte supplémentaire*). Il n'a pas besoin d'accès SSH à la VPS et ne la modifie jamais. Les boutons des étapes 1 à 5 refusent de s'exécuter dans ce mode.

Un hôte supplémentaire n'a pas besoin de cette application : le plus simple est de télécharger sa configuration depuis le contrôleur et de la téléverser dans l'application officielle YunoHost WireGuard client (voir *Télécharger la configuration de l'hôte* et *Utiliser la configuration sur l'autre serveur* plus bas). Le mode client est l'alternative si vous voulez la vérification, le retour arrière et le chien de garde de The Gate sur ce serveur.

## Hôtes supplémentaires (d'autres serveurs, chacun avec sa propre IP publique)

Un hôte supplémentaire est un autre serveur (par exemple un second YunoHost) qui sort sur Internet avec **sa propre IPv4 publique supplémentaire sur la VPS** (une *Additional IP* OVH) et reçoit ses propres ports redirigés. Tout reste dans la même table nftables `ip compy`, le même `wg0` et le même `/etc/compy` sur la VPS. Les ports de votre Compy ne sont redirigés que pour l'**IP principale de la VPS** ; ceux de chaque hôte seulement pour **son** IP, donc un même port (25, 443, …) peut servir une fois par IP. Le trafic sortant d'un hôte est SNATé vers sa propre IP (son courrier part de sa propre adresse) ; votre Compy et les pairs supplémentaires gardent l'IP principale. Le Compy et les hôtes peuvent joindre les ports publics des uns et des autres via les IP publiques (par exemple le courrier entre eux) ; le reste du trafic entre eux dépend toujours de **Autoriser le trafic entre les pairs**.

### 1. Ajouter l'IP supplémentaire sur la VPS

Commandez l'Additional IP dans le panneau OVH et rattachez-la à la VPS (réglez aussi son reverse DNS si l'hôte envoie du courrier). Puis, sur la VPS (remplacez `eth0` par l'interface de `ip -4 route show default` et `203.0.113.7` par votre IP) :

```sh
sudo ip addr add 203.0.113.7/32 dev eth0      # immédiat, jusqu'au redémarrage
```

Rendez-la permanente selon votre image (le guide OVH « Configurer une IP Additional en alias » détaille chaque image) :

- ifupdown (`/etc/network/interfaces`, image Debian OVH habituelle) : créez `/etc/network/interfaces.d/51-gate-additional-ips`
  ```
  auto eth0:1
  iface eth0:1 inet static
      address 203.0.113.7
      netmask 255.255.255.255
  ```
  Si cloud-init réécrit la configuration réseau, créez aussi `/etc/cloud/cloud.cfg.d/99-disable-network-config.cfg` contenant `network: {config: disabled}`.
- netplan : créez `/etc/netplan/51-gate-additional-ips.yaml` (même identifiant d'interface que dans `50-cloud-init.yaml`), puis `sudo netplan try`
  ```yaml
  network:
    version: 2
    ethernets:
      eth0:
        addresses:
          - 203.0.113.7/32
  ```

Si une IP manque, Connecter/Resynchroniser écrit quand même les règles mais affiche un avertissement avec ces indications dans Outils > Journaux.

### 2. Déclarer l'hôte sur le contrôleur

À l'**étape 5 — Hôtes supplémentaires**, une ligne par hôte, champs dans n'importe quel ordre (`#` commence un commentaire) :

```
name=mail2 public=203.0.113.7 tcp=25,80,443,587,993
name=web3  public=203.0.113.8 key=AbC...xyz= ip=10.99.0.11 tcp=80,443 udp=51821
```

| champ | sens |
| --- | --- |
| `name` | nom, obligatoire : lettres, chiffres, `.`, `_`, `-`, 32 au plus |
| `public` | l'IPv4 publique de l'hôte sur la VPS, obligatoire |
| `key` | clé publique WireGuard de l'hôte. Vide : ce serveur génère une paire de clés (`/opt/yunohost/wireguard_client/hosts/NOM.key`, root uniquement) |
| `ip` | adresse dans le tunnel. Vide : la prochaine libre à partir de `.10` |
| `tcp`, `udp` | ports ou plages redirigés de cette IP publique vers l'hôte |

Enregistrez, puis **Resynchroniser les ports**. Le champ est réécrit avec la clé et l'adresse de chaque hôte. La VPS refuse un même port deux fois sur une IP (les ports de votre Compy comptent pour l'IP principale), le port SSH de la VPS et le port WireGuard. Les hôtes sont conservés sur la VPS (`/etc/compy/hosts.list`) d'une exécution à l'autre, comme les pairs supplémentaires.

### 3. Télécharger la configuration de l'hôte

Après chaque Connecter / Resynchroniser (ou **Écrire les configurations des hôtes**), le contrôleur écrit `/opt/yunohost/wireguard_client/hosts/NOM.conf` (root uniquement, mode 600 ; le dossier est créé s'il manque). Si la ligne de l'hôte n'a pas de `key=`, ce serveur génère une paire de clés (`NOM.key`, root uniquement) ou réutilise celle qu'il a déjà, remplit `PrivateKey` dans le fichier, et réécrit `key=<clé publique>` dans le panneau. Ouvrez **Étape 5 — Hôtes supplémentaires** : sous la liste, chaque hôte qui a un nom, une IP de tunnel **et** une clé privée générée ici a un lien **Download NOM.conf** (rechargez la page après Écrire ou Resynchroniser), et le même texte dans un bloc **Show the config as text** si votre navigateur bloque le téléchargement. Il faut être connecté à l'administration : le lien fait partie de la page de configuration de l'administration, rien n'est publié sur un chemin web.

Le fichier est une configuration tunnel complet : `Endpoint` = IP principale et port WireGuard de la VPS, `AllowedIPs = 0.0.0.0/0`, `PersistentKeepalive = 25`, `MTU = 1420`, pas de `DNS=`, plus des lignes `PostUp`/`PostDown` (voir plus bas). Traitez-le comme un secret et supprimez votre copie téléchargée ensuite.

Si la ligne a un `key=` que ce serveur n'a pas (vous avez collé la clé publique d'un autre serveur, ou le fichier de clé a disparu), l'étape 5 affiche un **avertissement et pas de téléchargement pour l'application officielle** : ce fichier serait refusé par wg-quick (Key is not the correct length or format: <PASTE-PRIVATE-KEY-HERE>). Pour que ce contrôleur génère une nouvelle clé et mette à jour le pair sur la VPS : supprimez le jeton `key=...` de la ligne de cet hôte, enregistrez, cliquez sur **Resynchroniser les ports**, rechargez la page et téléchargez. (Une resynchronisation ultérieure qui se contente de réécrire la ligne en `key=<la clé publique générée>` ne remplace pas la clé.) N'utilisez The Gate en mode client sur l'autre serveur que si ce `key=` est vraiment la clé de cet autre serveur.


En ligne de commande sur le contrôleur, les mêmes fichiers sont dans le dossier des hôtes : `sudo cat /opt/yunohost/wireguard_client/hosts/mail2.conf`.

### 4. Utiliser la configuration sur l'autre serveur

**Recommandé : l'application officielle YunoHost « WireGuard client » sur l'autre serveur.** The Gate reste alors dédiée au contrôleur, et les autres serveurs n'ont besoin que de l'application officielle :

1. Sur l'autre serveur, installez **WireGuard client** depuis le catalogue YunoHost (une fois).
2. Ouvrez **Applications > WireGuard client > Configuration**. Dans **List of VPN clients to handle**, ajoutez une étiquette. Utilisez celle affichée sous le lien : le nom de l'hôte avec seulement des lettres, chiffres et `_`, 15 caractères au plus (par exemple `mail2`). Cliquez sur **Enregistrer**.
3. Une section pour cette étiquette apparaît. Cochez **Enable interface at boot**, choisissez le `mail2.conf` téléchargé sous **Configuration file for the interface**, puis **Enregistrer** à nouveau. L'application copie le fichier tel quel dans son dossier et démarre `wireguard_client@mail2`.
4. Vérifiez : `sudo wg show` montre un handshake récent, et `curl -4 https://ip.yunohost.org` affiche l'adresse `public=` de l'hôte.
5. Supprimez la copie téléchargée.

Ce que fait l'application officielle, d'après son code (version 1.0.20210914) : elle ne lit ni ne vérifie le fichier ; il doit seulement être détecté comme texte brut (`text/plain`) au téléversement, puis `wg-quick up` l'exécute en root. L'étiquette devient le nom de l'interface. La vérification de l'étiquette n'est pas appliquée par YunoHost (problème YunoHost 2777) : n'utilisez que lettres, chiffres et `_`. Il n'y a ni vérification ni retour arrière : si la VPS est injoignable, le serveur n'a simplement plus d'internet sortant tant que vous n'arrêtez pas le tunnel (`sudo systemctl stop wireguard_client@mail2`, ce qui retire aussi les routes). The Gate en mode client vérifie le tunnel, annule en cas d'échec et a un chien de garde.

Ce que contient la configuration téléchargée pour que l'application officielle n'ait aucun réglage supplémentaire (le tout est testé avec l'analyseur de wg-quick et, dans un espace de noms réseau, avec ses règles de routage) :

| dans le fichier | effet sur l'autre serveur |
| --- | --- |
| `AllowedIPs = 0.0.0.0/0` | tout le trafic internet IPv4 passe par le tunnel. Le `Table=auto` par défaut de wg-quick marque ses propres paquets et garde les réseaux connectés du serveur (son LAN ou le sous-réseau du fournisseur) en local (`suppress_prefixlength 0`). |
| routes de contournement dans `PostUp` | l'application officielle n'a aucun réglage pour les réseaux qui restent hors du tunnel, donc le fichier ajoute des routes dans la table principale par la passerelle par défaut habituelle pour `10.0.0.0/8`, `172.16.0.0/12`, `192.168.0.0/16`, `169.254.0.0/16`, `100.64.0.0/10` (CGNAT) et le `/32` du point d'accès de la VPS. Seuls les préfixes sans route sont ajoutés (marqués `proto 98`), et `PostDown` ne retire que ceux-là. |
| règles de réponse dans `PostUp` | `ip rule from <chaque IPv4 globale de l'interface principale> lookup main` à la priorité 9800 : les réponses aux connexions qui arrivent sur l'IP publique propre du serveur (SSH, administration web) gardent le chemin normal, donc vous ne vous enfermez pas dehors. Les nouvelles connexions sortantes passent par la VPS. |
| IPv6 dans `PostUp` | `ip -6 route replace blackhole default metric 8192` (n'agit que si le serveur n'a pas de route IPv6 par défaut). L'IPv6 n'est pas tunnelisée : ne publiez pas d'AAAA et utilisez `curl -4` pour le test ; un serveur avec de l'IPv6 native peut encore afficher sa propre adresse IPv6 ailleurs. |
| pas de `DNS=` | sur un serveur YunoHost, `DNS=` demande resolvconf et remplacerait le résolveur du serveur. |
| pas de `Table`, `PreUp`, `SaveConfig` | inutiles. |

Vous n'avez donc rien d'autre à régler sur l'autre serveur (l'application officielle n'a pas de réglage de contournement du LAN, et il n'en faut pas). Le serveur doit gérer WireGuard (dans le noyau depuis 5.6, installé avec l'application officielle) et avoir l'outil `ip`.

**Alternative : The Gate en mode client** sur l'autre serveur (garde la vérification, le retour arrière et le chien de garde). Dans les deux cas le tunnel doit montrer l'IP publique de l'hôte (`ip.yunohost.org`).

- **En une fois** (le contrôleur a généré la clé) : copiez le fichier sur l'hôte (téléchargement ou `sudo cat`), puis
  ```sh
  sudo yunohost app install https://github.com/egnad-the-android/wireguard_client_ynh -a "compy_mode=client&compy_client_conf_path=/root/mail2.conf"
  sudo rm /root/mail2.conf
  ```
- **Sans jamais transférer de clé privée** : installez d'abord en mode client, recopiez la clé publique WireGuard affichée sur sa page The Gate (aussi affichée à l'installation) dans `key=` sur le contrôleur, resynchronisez, copiez la configuration avec marqueur, puis sur l'hôte indiquez son chemin (ou collez-la) et cliquez sur **Importer et démarrer le tunnel**, ou :
  ```sh
  sudo yunohost app config set wireguard_client compy.client.compy_client_conf_path -v /root/mail2.conf
  sudo yunohost app action run wireguard_client compy.clientbtn.compy_import_conf
  ```

À l'import, les lignes DNS/Table/PreUp/PostUp/PreDown/PostDown du fichier sont retirées et les routes de contournement et le blocage IPv6 de The Gate sont ajoutés. Une configuration collée n'est gardée que dans un fichier réservé à root, supprimé après un import réussi. Pointez les domaines de l'hôte vers son IP publique (enregistrement A, pas d'AAAA).

## Reprise : reprendre une Gate existante

Tout l'état de la Gate est sur la VPS (`/etc/compy` : ports, pairs supplémentaires, hôtes, clés publiques, sous-réseau, clé du pair principal, IP principale), donc n'importe quel serveur YunoHost avec cette app peut reprendre la main si le contrôleur disparaît :

1. Installez The Gate (ou passez le **Mode** à controller sur un hôte client existant).
2. Ajoutez la clé SSH publique de ce serveur (étape 1) à l'utilisateur de la VPS, par exemple depuis la console du fournisseur.
3. Indiquez l'adresse de la VPS, **Tester la connexion**, comparez l'empreinte, **Épingler la clé d'hôte**.
4. Cliquez sur **Adopter la Gate existante**. Cela lit l'état de la VPS (lecture seule, rien n'est effacé) et remplit ports, sous-réseau, pairs supplémentaires et hôtes sur cette page.
5. Ensuite, au choix :
   - **garder l'ancien pair principal** : utilisez Resynchroniser comme d'habitude ; la VPS garde sa clé de pair principal, ou
   - **devenir le pair principal** : activez **Remplacer le pair principal**, enregistrez, cliquez sur **Connecter et configurer la VPS**. Ce serveur reçoit alors les ports de l'IP principale et l'ancien serveur principal perd son tunnel. Si ce serveur était un hôte supplémentaire, son entrée d'hôte est retirée automatiquement.

Sans Remplacer le pair principal, la VPS refuse une autre clé principale : un second contrôleur ne peut pas prendre la main par accident. Après une reprise, n'utilisez plus l'ancien contrôleur pour modifier la VPS (sa resynchronisation est refusée par ce même garde-fou une fois le pair principal changé). Les clés générées par l'ancien contrôleur pour des hôtes ne sont pas sur la VPS : ces hôtes continuent de fonctionner, mais les configurations réécrites par le nouveau contrôleur contiennent un marqueur, sauf si vous les réimportez.

## Ligne de commande

Boutons : `sudo yunohost app action run wireguard_client compy.<section>.<bouton>` ; réglages : `sudo yunohost app config set wireguard_client compy.<section>.<réglage> -v <valeur>`.

| action | commande |
| --- | --- |
| Resynchroniser | `sudo yunohost app action run wireguard_client compy.setup.compy_resync_ports` |
| Connecter et configurer | `sudo yunohost app action run wireguard_client compy.setup.compy_setup_vps` |
| définir les hôtes | `sudo yunohost app config set wireguard_client compy.hosts.compy_hosts -v "name=mail2 public=203.0.113.7 tcp=25,443"` |
| écrire les configurations des hôtes | `sudo yunohost app action run wireguard_client compy.hostsbtn.compy_gen_host_confs` |
| adopter | `sudo yunohost app action run wireguard_client compy.recoverybtn.compy_adopt` |
| remplacer le pair principal | `sudo yunohost app config set wireguard_client compy.recovery.compy_replace_home -v 1` |
| mode | `sudo yunohost app config set wireguard_client compy.mode.compy_mode -v client` |
| importer (client) | `sudo yunohost app action run wireguard_client compy.clientbtn.compy_import_conf` |
| couper / démarrer le tunnel | `... compy.tunnelctl.compy_tunnel_off` / `... compy.tunnelctl.compy_tunnel_on` |

Sur la VPS, `sudo /usr/local/sbin/compy-vps-setup --export-state` affiche l'état enregistré sans rien modifier.

Ce paquet est un fork de YunoHost-Apps/wireguard_client_ynh. Il n'est pas affilié à YunoHost ni à WireGuard, et n'est pas approuvé par eux. WireGuard est une marque déposée de Jason A. Donenfeld.
