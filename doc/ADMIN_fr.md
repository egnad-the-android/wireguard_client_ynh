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
- **client** : ce serveur utilise seulement un tunnel depuis une configuration écrite par le contrôleur (un *hôte supplémentaire*). Il n'a pas besoin d'accès SSH à la VPS et ne la modifie jamais.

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

### 3. Récupérer la configuration de l'hôte

Après chaque Connecter / Resynchroniser (ou **Écrire les configurations des hôtes**), le contrôleur écrit `/opt/yunohost/wireguard_client/hosts/NOM.conf` (mode 600). C'est une configuration tunnel complet : `Endpoint` = IP principale et port WireGuard de la VPS, `AllowedIPs = 0.0.0.0/0` (le `Table=auto` par défaut de wg-quick garde les routes LAN connectées de l'hôte, comme sur votre Compy), `PersistentKeepalive = 25`. Si ce serveur a généré la clé, `PrivateKey` est remplie (le fichier n'est alors jamais affiché dans les journaux) ; si vous avez donné `key=`, elle contient le marqueur `<PASTE-PRIVATE-KEY-HERE>` et le serveur qui l'importe y met sa propre clé.

```sh
sudo cat /opt/yunohost/wireguard_client/hosts/mail2.conf
sudo scp /opt/yunohost/wireguard_client/hosts/mail2.conf admin@second-serveur:/tmp/mail2.conf
```

### 4. Installer The Gate sur l'hôte en mode client

Dans les deux cas le tunnel est vérifié (handshake, ping dans le tunnel, `ip.yunohost.org` renvoie l'IP publique de l'hôte) et annulé en cas d'échec. Aucun SSH vers la VPS n'est nécessaire.

- **En une fois** (le contrôleur a généré la clé) : copiez le fichier sur l'hôte, puis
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
| Resynchroniser | `sudo yunohost app action run wireguard_client compy.actions.compy_resync_ports` |
| Connecter et configurer | `sudo yunohost app action run wireguard_client compy.actions.compy_setup_vps` |
| définir les hôtes | `sudo yunohost app config set wireguard_client compy.hosts.compy_hosts -v "name=mail2 public=203.0.113.7 tcp=25,443"` |
| écrire les configurations des hôtes | `sudo yunohost app action run wireguard_client compy.hostsbtn.compy_gen_host_confs` |
| adopter | `sudo yunohost app action run wireguard_client compy.recoverybtn.compy_adopt` |
| remplacer le pair principal | `sudo yunohost app config set wireguard_client compy.recovery.compy_replace_home -v 1` |
| mode | `sudo yunohost app config set wireguard_client compy.mode.compy_mode -v client` |
| importer (client) | `sudo yunohost app action run wireguard_client compy.clientbtn.compy_import_conf` |
| couper / démarrer le tunnel | `... compy.tunnelctl.compy_tunnel_off` / `... compy.tunnelctl.compy_tunnel_on` |

Sur la VPS, `sudo /usr/local/sbin/compy-vps-setup --export-state` affiche l'état enregistré sans rien modifier.

Ce paquet est un fork de YunoHost-Apps/wireguard_client_ynh. Il n'est pas affilié à YunoHost ni à WireGuard, et n'est pas approuvé par eux. WireGuard est une marque déposée de Jason A. Donenfeld.
