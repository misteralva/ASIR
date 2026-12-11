# Política de backups 3-2-1 con Restic — Memoria técnica y guía paso a paso

Servidor web **Nginx + MariaDB** sobre Debian 13 en VirtualBox. Backups cifrados (AES-256) y deduplicados con **Restic**, automatizados con **systemd timers**, con retención 7d/4s/6m y prueba de recuperación ante desastres.

> 📸 = captura que hay que hacer para la sección de evidencias.
> Todos los comandos se ejecutan como **root** salvo que se indique lo contrario.

---

## 0. Arquitectura

```mermaid
flowchart LR
    subgraph SRV["VM 1 · srv-web (producción)"]
        DATA["Datos en producción<br/>/var/www/html · /etc · MariaDB"]
        DUMP["Volcado SQL<br/>/var/backups/db"]
        LOCAL[("Copia 1 · repo LOCAL<br/>disco local<br/>/var/backups/restic-local")]
        DATA --> DUMP
        DUMP --> LOCAL
        DATA --> LOCAL
    end
    subgraph NAS["VM 2 · nas-backup"]
        NASREPO[("Copia 2 · repo NAS<br/>soporte distinto: red SFTP<br/>/srv/backups/restic-web")]
    end
    subgraph OFF["Disco virtual desconectable"]
        OFFREPO[("Copia 3 · repo OFFSITE<br/>offline, solo conectado<br/>durante la réplica")]
    end
    LOCAL -- "restic copy (SFTP + SSH)" --> NASREPO
    LOCAL -- "restic copy (si está montado)" --> OFFREPO
    TIMER["systemd timer<br/>02:00 diario<br/>Persistent=true"] -.-> SRV
```

| Elemento | Máquina / soporte | IP |
|---|---|---|
| Producción + repo local | `srv-web` (Debian 13) | 192.168.56.10 |
| Repo en red (NAS simulado) | `nas-backup` (Debian 13) | 192.168.56.20 |
| Repo offsite | Disco virtual `offsite.vdi` (se conecta/desconecta) | — |

---

## 1. Fase de diseño

### 1.1 Inventario de datos y frecuencia

| Dato | Ruta | Criticidad | Ritmo de cambio | Frecuencia | Destinos |
|---|---|---|---|---|---|
| Base de datos `tienda` (volcado SQL) | `/var/backups/db/tienda.sql` | Crítica | Alto | Diaria (02:00) | Local + NAS + Offsite |
| Sitio web | `/var/www/html` | Alta | Medio/bajo | Diaria | Local + NAS + Offsite |
| Configuración del sistema (Nginx, MariaDB, SSH, systemd...) | `/etc` | Alta | Bajo | Diaria | Local + NAS + Offsite |
| Certificados TLS | `/etc/ssl` (dentro de `/etc`) | Crítica | Muy bajo | Diaria (la deduplicación hace que cueste ~0) | Local + NAS + Offsite |
| Cabecera LUKS2 (extra) | `luks-header-*.img` | Crítica | Casi nulo | Al crear/cambiar claves | Solo medio offline |

**Decisiones de diseño**

- **No se copia `/var/lib/mysql` en caliente.** Copiar los ficheros de datos de una base en ejecución puede dar una copia inconsistente. Se hace un volcado lógico con `mariadb-dump --single-transaction` (snapshot consistente) y se respalda el `.sql`.
- **El volcado no se comprime.** Un `.sql.gz` cambia entero con cualquier modificación y destruiría la deduplicación; Restic ya comprime por sí mismo.
- **Frecuencia diaria única** porque el coste incremental es mínimo gracias a la deduplicación. En un entorno real la BD podría respaldarse con más frecuencia (cada pocas horas).
- **Restic frente a Borg:** ambos cifran con AES-256 y deduplican. Se elige Restic porque soporta de forma nativa SFTP, S3 y REST (por si se amplía el destino), y porque `restic copy` permite replicar snapshots entre repositorios de forma sencilla.

### 1.2 Justificación del modelo 3-2-1

| Premisa | Cómo se cumple |
|---|---|
| **3 copias** de backup (además de producción) | Repo local, repo NAS y repo offsite |
| **2 soportes distintos** | Disco local de `srv-web` y almacenamiento en red (`nas-backup`); el tercero es un disco desconectable |
| **1 copia offsite/inmutable** | El disco `offsite.vdi` solo se conecta durante la réplica y se desconecta después: un atacante con root en `srv-web` **no puede alcanzarlo** cuando está desconectado. Además el repo está cifrado |

**Limitaciones reconocidas:** el repo NAS es accesible por SFTP con la clave de `srv-web`, así que un atacante con root podría borrarlo (no es *append-only*). Por eso la copia verdaderamente inmutable es la offline. Mejora futura: usar `rest-server --append-only` en el NAS.

---

## 2. Laboratorio en VirtualBox

### 2.1 Crear las máquinas virtuales

Descarga la ISO *netinstall* de Debian 13 y crea dos VMs (Máquina → Nueva):

| Ajuste | `srv-web` | `nas-backup` |
|---|---|---|
| Nombre | `srv-web` | `nas-backup` |
| RAM | 2048 MB | 1024 MB |
| Disco | 20 GB (VDI, dinámico) | 20 GB (VDI, dinámico) |
| Controlador de disco | **SATA** (necesario para conectar discos en caliente) | SATA |
| Adaptador 1 | NAT (salida a internet para `apt`) | NAT |
| Adaptador 2 | Solo anfitrión (*Host-only*) `vboxnet0` | Solo anfitrión `vboxnet0` |

En el instalador: hostname `srv-web` / `nas-backup`, y en *Selección de software* deja marcados **solo** "servidor SSH" y "utilidades estándar del sistema" (sin escritorio). 📸 Captura de las dos VMs en VirtualBox.

### 2.2 IP fija en la red Host-only (en ambas VMs)

```bash
ip -br a          # localiza el nombre de la 2ª interfaz (normalmente enp0s8)
```

```bash
# srv-web:  192.168.56.10   |   nas-backup: 192.168.56.20
cat > /etc/network/interfaces.d/enp0s8 <<'EOF'
auto enp0s8
iface enp0s8 inet static
    address 192.168.56.10/24
EOF
ifup enp0s8
```

- `auto enp0s8`: levanta la interfaz al arrancar.
- `inet static` + `address`: IP fija en la red Host-only (en `nas-backup` usa `.20`).
- `ifup`: la activa sin reiniciar.

Prueba: `ping -c 2 192.168.56.20` desde `srv-web`.

---

## 3. Servicios en `srv-web`

```bash
apt update
apt install -y nginx mariadb-server restic openssl git
systemctl enable --now nginx mariadb
```

**Web de ejemplo con datos para ver la deduplicación**

```bash
echo '<h1>Tienda ASIR</h1>' > /var/www/html/index.html
mkdir -p /var/www/html/media
# 20 MB de datos aleatorios: así se ve bien la diferencia entre copia completa e incremental
dd if=/dev/urandom of=/var/www/html/media/catalogo.bin bs=1M count=20
```

**Certificado TLS autofirmado (dato crítico a respaldar)**

```bash
openssl req -x509 -nodes -days 365 -newkey rsa:2048 \
  -keyout /etc/ssl/private/srv-web.key -out /etc/ssl/certs/srv-web.crt -subj "/CN=srv-web"
```

**Base de datos**

```bash
mariadb <<'SQL'
CREATE DATABASE tienda;
USE tienda;
CREATE TABLE productos (id INT AUTO_INCREMENT PRIMARY KEY, nombre VARCHAR(50), precio DECIMAL(8,2));
INSERT INTO productos (nombre, precio) VALUES ('Teclado',24.90),('Ratón',12.50),('Monitor',139.00);
SQL
```

(En Debian, `root` entra a MariaDB por *unix socket*: no hay contraseña en el script de backup.)

---

## 4. El NAS (`nas-backup`)

```bash
adduser backup                      # usuario dedicado; pon una contraseña temporal
mkdir -p /srv/backups/restic-web
chown -R backup:backup /srv/backups
chmod 700 /srv/backups
```

### 4.1 Clave SSH desde `srv-web` hacia el NAS

En **`srv-web`**:

```bash
# Clave ed25519 SIN passphrase (necesario para el backup desatendido). Se protege con permisos 600.
ssh-keygen -t ed25519 -f /root/.ssh/id_ed25519_backup -N "" -C "srv-web-backup"

cat >> /root/.ssh/config <<'EOF'
Host nas
    HostName 192.168.56.20
    User backup
    IdentityFile /root/.ssh/id_ed25519_backup
    IdentitiesOnly yes
EOF
chmod 600 /root/.ssh/config

ssh-copy-id -i /root/.ssh/id_ed25519_backup.pub backup@192.168.56.20
ssh nas hostname      # acepta la huella la primera vez; debe responder "nas-backup"
```

### 4.2 Endurecimiento (hazlo cuando todo funcione)

En **`nas-backup`**, edita `/home/backup/.ssh/authorized_keys` y antepón a la clave:

```
command="internal-sftp",restrict ssh-ed25519 AAAA...
```

- `command="internal-sftp"`: esa clave **solo** puede usar SFTP, no abrir una shell.
- `restrict`: desactiva reenvío de puertos, X11, agente y TTY.

Después bloquea la contraseña: `passwd -l backup`. A partir de aquí `ssh nas hostname` ya no funciona (es lo esperado); prueba con `sftp nas`.

---

## 5. Repositorios Restic cifrados

### 5.1 Clave del repositorio

```bash
install -m 600 /dev/null /etc/restic.key     # crea el archivo vacío YA con permisos 600
openssl rand -base64 32 > /etc/restic.key    # passphrase aleatoria
ls -l /etc/restic.key                        # -rw------- root root
export RESTIC_PASSWORD_FILE=/etc/restic.key  # restic leerá la clave de ahí
```

⚠️ **Guarda una copia de esta passphrase fuera de la VM** (gestor de contraseñas o papel). Si se pierde, **todos los backups son irrecuperables**. Nunca la subas a GitHub.

### 5.2 Repo local (copia 1)

```bash
restic init -r /var/backups/restic-local
```

### 5.3 Repo NAS (copia 2)

```bash
restic -r sftp:nas:/srv/backups/restic-web init \
  --from-repo /var/backups/restic-local --from-password-file /etc/restic.key --copy-chunker-params
```

`--copy-chunker-params` copia los parámetros de troceado del repo local: así `restic copy` deduplica entre ambos repos.

### 5.4 Disco offsite (copia 3)

Con la VM encendida, conecta el disco en caliente desde el **anfitrión**:

```bash
VBoxManage createmedium disk --filename offsite.vdi --size 5120
VBoxManage storageattach srv-web --storagectl "SATA" --port 1 --device 0 --type hdd --medium offsite.vdi
```

(El nombre del controlador es el que ves en la configuración de la VM; si no deja en caliente, apaga la VM, conéctalo y arranca.) En **`srv-web`**:

```bash
lsblk                                   # identifica el disco nuevo (p. ej. /dev/sdb)
mkfs.ext4 -L OFFSITE /dev/sdb           # solo la primera vez: formatea con etiqueta OFFSITE
mkdir -p /mnt/offsite
mount /dev/sdb /mnt/offsite             # NO se añade a fstab: debe estar desmontado casi siempre
restic -r /mnt/offsite/restic-offsite init \
  --from-repo /var/backups/restic-local --from-password-file /etc/restic.key --copy-chunker-params
umount /mnt/offsite
```

Para **desconectarlo** (air-gap) desde el anfitrión:

```bash
VBoxManage storageattach srv-web --storagectl "SATA" --port 1 --device 0 --type hdd --medium none
```

---

## 6. Primera copia completa e incrementales (manual)

```bash
export RESTIC_PASSWORD_FILE=/etc/restic.key
mkdir -p /var/backups/db
mariadb-dump --single-transaction --routines --events --databases tienda > /var/backups/db/tienda.sql

# Copia 1 (completa)
restic -r /var/backups/restic-local backup /etc /var/www/html /var/backups/db \
  --exclude /etc/restic.key --tag proyecto
```

📸 Salida: fíjate en *"Added to the repository: ~20 MiB"*.

**Modificaciones simuladas y 2ª copia**

```bash
echo '<p>Oferta de diciembre</p>' >> /var/www/html/index.html
mariadb -e "INSERT INTO tienda.productos (nombre,precio) VALUES ('Webcam',39.90);"
mariadb-dump --single-transaction --routines --events --databases tienda > /var/backups/db/tienda.sql

restic -r /var/backups/restic-local backup /etc /var/www/html /var/backups/db \
  --exclude /etc/restic.key --tag proyecto
```

📸 Ahora *"Added to the repository"* será de unos pocos KiB: Restic ha troceado los ficheros en bloques, y los 20 MB de `catalogo.bin` (que no cambió) **no** se han vuelto a guardar. Compruébalo:

```bash
restic -r /var/backups/restic-local snapshots
restic -r /var/backups/restic-local diff <ID_snap1> <ID_snap2>   # qué cambió entre snapshots
restic -r /var/backups/restic-local stats --mode raw-data        # espacio real ocupado
```

---

## 7. Script de respaldo y purgado

Clona este repositorio en `srv-web` e instala el script:

```bash
git clone https://github.com/<tu-usuario>/<tu-repo>.git /root/practica-backup
install -o root -g root -m 700 /root/practica-backup/scripts/proyecto-backup.sh /usr/local/sbin/proyecto-backup.sh
```

[`scripts/proyecto-backup.sh`](scripts/proyecto-backup.sh) aplica la teoría de *Bash Scripting Defensivo*:

| Técnica | En el script |
|---|---|
| Portabilidad | `#!/usr/bin/env bash` |
| Hardening | `set -Eeuo pipefail` (+ `trap ERR` que indica línea y comando que falló) |
| Problema del PATH | `export PATH=...` explícito en las primeras líneas |
| Secretos | `RESTIC_PASSWORD_FILE=/etc/restic.key` (600); el script comprueba que los permisos sean 600 |
| Permisos del script | `root:root`, `700` |
| Sin falsos positivos | El volcado SQL va a un `.tmp` y solo sustituye al anterior si salió bien y no está vacío |
| Sin ejecuciones solapadas | `flock` sobre `/run/proyecto-backup.lock` |
| Trazabilidad | Salida con marca de tiempo → journal de systemd |
| Integridad | `restic check` tras cada backup |
| Retención | `restic forget --keep-daily 7 --keep-weekly 4 --keep-monthly 6 --prune` en los 3 repos |
| Resiliencia de réplicas | Si el NAS cae, el backup local ya está hecho; el script sigue con el offsite y sale con código ≠ 0 para que se vea el fallo |

Primera ejecución manual: `/usr/local/sbin/proyecto-backup.sh` 📸

---

## 8. Automatización con systemd timers

```bash
install -m 644 /root/practica-backup/systemd/proyecto-backup.service /etc/systemd/system/
install -m 644 /root/practica-backup/systemd/proyecto-backup.timer   /etc/systemd/system/

systemctl daemon-reload                       # relee las unidades nuevas
systemctl enable --now proyecto-backup.timer  # activa el timer ahora y en cada arranque
systemctl list-timers proyecto-backup.timer   # 📸 próxima ejecución programada
```

- `OnCalendar=*-*-* 02:00:00`: todos los días a las 02:00.
- `Persistent=true`: si la VM estaba apagada a esa hora, se ejecuta al arrancar.
- `Type=oneshot`: systemd espera a que el script termine y registra su código de salida.

Prueba manual del servicio y logs:

```bash
systemctl start proyecto-backup.service
journalctl -u proyecto-backup.service -n 40 --no-pager
systemctl status proyecto-backup.service
```

**Alternativa con cron** (no usada, por si se pide): `/etc/cron.d/proyecto-backup`

```
0 2 * * * root /usr/local/sbin/proyecto-backup.sh >> /var/log/backup-cron.log 2>&1
```

---

## 9. Replicar al offsite y desconectarlo

1. Anfitrión: conecta el disco (`storageattach ... --medium offsite.vdi`).
2. `srv-web`: `mount /dev/sdb /mnt/offsite` y `systemctl start proyecto-backup.service`.
3. Comprueba: `restic -r /mnt/offsite/restic-offsite snapshots` 📸
4. `umount /mnt/offsite` y desconecta el disco desde el anfitrión.

---

## 10. Prueba de recuperación ante desastres

**a) Estado previo y simulación del desastre**

```bash
find /var/www/html -type f -exec sha256sum {} + | sort -k2 > /root/web.sha256   # huella de la web sana
```

```bash
rm -rf /var/www/html/*                          # borrado accidental de la web
mariadb -e "DROP DATABASE tienda;"              # pérdida de la base de datos
curl -s localhost | head -3                     # 📸 la web ya no responde con la tienda
```

**b) Restauración a una ubicación temporal aislada (desde el NAS)**

```bash
export RESTIC_PASSWORD_FILE=/etc/restic.key
restic -r sftp:nas:/srv/backups/restic-web snapshots
restic -r sftp:nas:/srv/backups/restic-web restore latest --target /tmp/restore_test
ls -R /tmp/restore_test | head -30             # 📸 evidencia de la restauración
```

Restic reconstruye las rutas originales dentro del destino: `/tmp/restore_test/var/www/html`, `/tmp/restore_test/var/backups/db`, etc. Validamos el contenido **antes** de tocar producción:

```bash
head -20 /tmp/restore_test/var/backups/db/tienda.sql
cd /tmp/restore_test/var/www/html && sha256sum -c <(sed 's# /var/www/html# .#' /root/web.sha256)
```

Si es correcto, se restaura a producción:

```bash
cp -a /tmp/restore_test/var/www/html/. /var/www/html/
mariadb < /tmp/restore_test/var/backups/db/tienda.sql
mariadb -e "SELECT * FROM tienda.productos;"   # 📸 datos recuperados
curl -s localhost
```

**c) Verificación de integridad de los repositorios**

```bash
restic -r /var/backups/restic-local check --read-data          # lee y verifica TODOS los datos
restic -r sftp:nas:/srv/backups/restic-web check --read-data
```

📸 `no errors were found`.

---

## 11. Extra: copia de la cabecera LUKS2 (air-gapped)

Como `srv-web` no usa LUKS en el proyecto, se simula un volumen cifrado en un fichero:

```bash
truncate -s 300M /root/datos-luks.img                          # fichero vacío de 300 MB
cryptsetup luksFormat --type luks2 /root/datos-luks.img        # cifra (te pide una passphrase)
cryptsetup open /root/datos-luks.img datos                     # lo abre como /dev/mapper/datos
mkfs.ext4 /dev/mapper/datos && mkdir -p /mnt/datos && mount /dev/mapper/datos /mnt/datos
```

Copia de la cabecera directamente al disco offsite (con el disco montado en `/mnt/offsite`):

```bash
cryptsetup luksHeaderBackup /root/datos-luks.img \
  --header-backup-file /mnt/offsite/luks-header-$(hostname).img
chmod 600 /mnt/offsite/luks-header-$(hostname).img
umount /mnt/offsite     # y desconectar el disco desde VirtualBox
```

- Si la cabecera se corrompe, los datos son irrecuperables **aunque se conozca la contraseña**, y el ransomware moderno la busca. Guardarla en el mismo servidor no sirve: por eso va al medio desconectado.
- Restauración: `cryptsetup luksHeaderRestore /root/datos-luks.img --header-backup-file /mnt/offsite/luks-header-<host>.img`
- La cabecera es material sensible (con la passphrase permite abrir el volumen): tratar el medio offline como una caja fuerte.

---

## 12. Checklist de evidencias

- [ ] 📸 VMs creadas en VirtualBox
- [ ] 📸 `restic backup` inicial y segunda copia (diferencia en *Added to the repository*)
- [ ] 📸 `restic snapshots` del repo local, NAS y offsite
- [ ] 📸 `systemctl list-timers proyecto-backup.timer`
- [ ] 📸 `journalctl -u proyecto-backup.service` con ejecución correcta
- [ ] 📸 Simulación del desastre + restauración en `/tmp/restore_test/` + datos recuperados
- [ ] 📸 `restic check --read-data` sin errores
- [ ] 📸 (Extra) `luksHeaderBackup` hacia el disco offsite

## 13. Mejoras futuras

- Repo NAS *append-only* con `rest-server` para inmutabilidad real en red.
- Aviso de fallo (exit status ≠ 0) hacia Zabbix (*trapper*) o correo.
- Passphrases distintas por repositorio y prueba de restauración automatizada periódica.
- Destino cloud S3/Backblaze como copia offsite real.
