# Homelab Docker

Colección de stacks de Docker Compose independientes para un homelab en Raspberry Pi 5.

## Redes compartidas

Todos los stacks se conectan a redes Docker **externas** (creadas una sola vez, fuera de cualquier `docker-compose.yml`) en vez de definir redes propias. Antes de levantar cualquier servicio, hay que crearlas:

```bash
cd shared-networks && ./create_networks.sh
```

| Red | Subred | Uso |
|---|---|---|
| `infra_net` | 172.30.20.0/24 | Portainer, Mosquitto, JDownloader2 |
| `media_net` | 172.30.10.0/24 | Jellyfin, Immich, Deemix |
| `dev_net` | 172.30.30.0/24 | Apache, MariaDB, Adminer |
| `monitor_net` | 172.30.40.0/24 | OpenSpeedTest, ServerBox Monitor |

Cuatro servicios no usan estas redes porque corren en `network_mode: host`:

- **crafty-4**: necesita un rango amplio de puertos para servidores de Minecraft.
- **homeassistant**: necesita mDNS/discovery en la LAN. Su Mosquitto sí sigue en `infra_net`.
- **transmission**: el mapeo UPnP del puerto de peers (51413) usa multicast, que no sale de una red bridge, e `infra_net` no tiene IPv6.
- **myspeed**: el bridge + NAT de Docker limitaba la velocidad de bajada medida (~300 vs ~1100 Mbps).

Con red host no hay `ports:`: los posibles conflictos de puertos se comprueban contra el host, no contra otros contenedores.
