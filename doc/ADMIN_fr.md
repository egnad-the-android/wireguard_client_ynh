Utilisez la page **The Gate** du panneau de configuration pour donner une IP publique à votre Compy (ce serveur YunoHost) via une VPS Debian bon marché, ou la page Interfaces avancées pour envoyer des fichiers de configuration WireGuard® classiques.

Après la configuration de The Gate, ce serveur envoie tout le trafic Internet IPv4 via la VPS, sauf les réseaux locaux (LAN, RFC1918, CGNAT Starlink). YunoHost voit alors l'IP publique de la VPS : diagnostic, Let's Encrypt, DynDNS nohost.me (automatique, sans `dyndns update --ipv4` manuel) et le courrier sortant utilisent cette adresse. Définissez un enregistrement PTR/rDNS pour la VPS dans le panneau du fournisseur. Pour un domaine personnalisé, pointez l'enregistrement A vers la VPS et ne publiez pas d'enregistrement AAAA (IPv6 Internet est désactivé tant que le tunnel est actif ; réglez l'exposition DNS sur IPv4 uniquement).

La VPS est un point de défaillance unique et tout le débit transite par elle (l'offre OVH US standard est typiquement illimitée à 500 Mbps). Si la VPS tombe, votre Compy perd Internet jusqu'à ce que le chien de garde (environ 3 minutes) abatte le tunnel, ou que vous cliquiez sur Couper le tunnel. Le LAN et le SSH local restent joignables. La mise en service vérifie d'abord la connectivité et annule automatiquement le changement en cas d'échec.

Si un bouton échoue, le panneau peut n'afficher que « Failed to run action ». Les détails sont dans Outils > Journaux (ou `yunohost log show`). Si une entrée de journal reste ouverte, exécutez `sudo systemctl restart yunohost-api`.


## Pairs WireGuard supplémentaires

Vous pouvez ajouter d'autres appareils (par exemple un Mac) au même tunnel VPS, pour qu'ils atteignent votre Compy à son adresse WireGuard (par défaut `10.99.0.2`) même hors du LAN.

1. Sur la page The Gate, à l'étape **3 — Tunnel et ports**, collez la clé **publique** WireGuard de chaque appareil, une par ligne. Vous pouvez imposer une adresse avec `KEY=IP` (la clé se termine déjà par `=`, donc une ligne ressemble à `Abcd...xyz==10.99.0.3`). Si vous omettez l'IP, la VPS attribue la prochaine adresse libre après ce Compy (`.3`, `.4`, …).
2. Activez **Autoriser le trafic entre les pairs** si ces appareils doivent parler à ce Compy (ou entre eux) via la VPS. C'est désactivé par défaut.
3. Cliquez sur **Enregistrer**, puis **Connecter et configurer la VPS** (ou **Resynchroniser les ports** si le tunnel est déjà en place). Après une exécution réussie, le champ des pairs supplémentaires est réécrit avec les adresses attribuées.

Si vous aviez déjà ajouté un pair à la main sur la VPS, collez sa clé publique dans ce champ et enregistrez avant de resynchroniser ; sinon ce pair est retiré pour que la VPS suive le panneau.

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

Ce paquet est un fork de YunoHost-Apps/wireguard_client_ynh. Il n'est pas affilié à YunoHost ni à WireGuard, et n'est pas approuvé par eux. WireGuard est une marque déposée de Jason A. Donenfeld.
