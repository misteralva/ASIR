# Plan de Respaldos, Recuperación e Inmutabilidad

### Política de backups 3-2-1 con Restic — Memoria técnica

**Escenario:** servidor web **Nginx + MariaDB** sobre Debian 13 en VirtualBox.
**Objetivo:** diseñar, implementar y automatizar una política de copias de seguridad profesional: cifrada, deduplicada, automatizada, con retención y verificada con una prueba real de recuperación.

> Las capturas reales del laboratorio están en la carpeta [`img/`](img/) y se muestran en cada apartado bajo **Evidencia**.
> Salvo que se indique lo contrario, **todos los comandos se ejecutan como `root`** (se entra con `su -`).
> Cada bloque de comandos va seguido de una explicación de **qué hace cada parte y para qué sirve**.

---

## Índice

0. [Conceptos clave](#0-conceptos-clave)
1. [Arquitectura y diseño 3-2-1](#1-arquitectura-y-diseño-3-2-1)
2. [Laboratorio en VirtualBox](#2-laboratorio-en-virtualbox)
3. [Servicios en srv-web](#3-servicios-en-srv-web-los-datos-a-proteger)
4. [El NAS (nas-backup) y acceso SSH](#4-el-nas-nas-backup-y-acceso-ssh)
5. [Repositorios Restic cifrados](#5-repositorios-restic-cifrados)
6. [Primera copia e incrementales](#6-primera-copia-completa-y-copias-incrementales)
7. [El script de backup](#7-el-script-de-backup-explicado)
8. [Automatización con systemd](#8-automatización-con-systemd-timers)
9. [Copia offsite](#9-la-tercera-copia-offsite-air-gapped)
10. [Prueba de recuperación ante desastres](#10-prueba-de-recuperación-ante-desastres)
11. [Extra: cabecera LUKS2](#11-extra-copia-de-la-cabecera-luks2)
12. [Checklist de evidencias](#12-checklist-de-evidencias)
13. [Incidencias encontradas](#13-incidencias-encontradas-y-solución)
14. [Mejoras futuras](#14-mejoras-futuras)

---

## 0. Conceptos clave

| Concepto | Qué significa | Por qué importa en esta práctica |
|---|---|---|
| **Estrategia 3-2-1** | 3 copias de los datos, en 2 soportes distintos, con 1 fuera de sitio (*offsite*) o inmutable | Si falla un disco, una máquina o un atacante borra las copias locales, sigue habiendo otra a salvo |
| **Snapshot de Restic** | Una "foto" del estado de los datos en un momento dado, guardada en el repositorio | Permite volver a cualquier día anterior (hasta donde llegue la retención) |
| **Cifrado** | Los datos se guardan ilegibles sin la passphrase. Restic usa AES-256 en modo contador autenticado con Poly1305-AES | Aunque alguien robe el disco o acceda al NAS, no puede leer nada |
| **Deduplicación** | Restic divide los ficheros en bloques (*chunks*) y solo guarda los bloques que no tiene ya | La segunda copia ocupa casi nada si los datos apenas cambiaron |
| **Copia incremental** | Cada copia solo añade lo que cambió respecto a la anterior | Backups rápidos y poco espacio; con Restic cada snapshot sigue siendo "completo" al restaurar |
| **Retención (pruning)** | Política de cuántos snapshots se conservan (7 diarios, 4 semanales, 6 mensuales) | Evita que el repositorio crezca sin límite |
| **Air-gap / offline** | Medio físicamente desconectado de la máquina | Un atacante con `root` no puede borrar lo que no está conectado |
| **Passphrase** | La contraseña que protege la clave de cifrado del repositorio | **Si se pierde, los backups son irrecuperables** |

> **Un snapshot de sistema de archivos (por ejemplo BTRFS) no es un backup:** vive en el mismo disco y un atacante con `root` puede borrarlo. Por eso esta práctica copia los datos a repositorios independientes.

---

## 1. Arquitectura y diseño 3-2-1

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
| Repo offsite | Disco virtual `offsite.vdi` que se conecta y desconecta | — |

### 1.1 Inventario de datos y frecuencia

| Dato | Ruta | Criticidad | Ritmo de cambio | Frecuencia | Destinos |
|---|---|---|---|---|---|
| Base de datos `tienda` (volcado SQL) | `/var/backups/db/tienda.sql` | Crítica | Alto | Diaria (02:00) | Local + NAS + Offsite |
| Sitio web | `/var/www/html` | Alta | Medio/bajo | Diaria | Local + NAS + Offsite |
| Configuración (Nginx, MariaDB, SSH, systemd...) | `/etc` | Alta | Bajo | Diaria | Local + NAS + Offsite |
| Certificados TLS | `/etc/ssl` (dentro de `/etc`) | Crítica | Muy bajo | Diaria (cuesta ~0 por la deduplicación) | Local + NAS + Offsite |
| Cabecera LUKS2 (extra) | `luks-header-*.img` | Crítica | Casi nulo | Al crear o cambiar claves | Solo medio offline |

### 1.2 Decisiones de diseño y su justificación

- **La base de datos se respalda con un volcado SQL, no copiando `/var/lib/mysql`.** Los ficheros de una base de datos en ejecución cambian mientras se copian, y la copia puede quedar corrupta o inconsistente. `mariadb-dump --single-transaction` genera una foto coherente sin parar el servicio.
- **El volcado no se comprime.** Si se comprimiera con gzip, un cambio mínimo alteraría todo el fichero comprimido y la deduplicación no funcionaría. Restic ya comprime por sí mismo.
- **Frecuencia diaria única.** Gracias a la deduplicación el coste de copiar datos que casi no cambian es mínimo. En producción la base de datos podría respaldarse cada pocas horas.
- **Restic frente a BorgBackup.** Ambos cifran con AES-256 y deduplican. Se elige Restic porque soporta de forma nativa SFTP, S3 y REST (permite ampliar destinos) y porque `restic copy` replica snapshots entre repositorios de forma sencilla.

### 1.3 Cómo se cumple el modelo 3-2-1

| Premisa | Cómo se cumple |
|---|---|
| **3 copias** de backup (además de producción) | Repo local, repo NAS y repo offsite |
| **2 soportes distintos** | Disco local de `srv-web` y almacenamiento en red (`nas-backup`); el tercero es un disco desconectable |
| **1 copia offsite/inmutable** | El disco offsite solo se conecta durante la réplica. Desconectado, un atacante con `root` en `srv-web` no puede alcanzarlo. Además, el repositorio está cifrado |

**Limitación reconocida:** el repo del NAS es accesible por SFTP con la clave de `srv-web`; un atacante con `root` podría borrarlo (no es *append-only*). Por eso la copia verdaderamente protegida es la offline. Mejora propuesta: `rest-server --append-only` en el NAS.

---

## 2. Laboratorio en VirtualBox

**Por qué dos VMs:** una copia de seguridad guardada en la misma máquina que los datos no sirve si esa máquina se pierde o es atacada. `nas-backup` simula el almacenamiento en red (el segundo soporte del 3-2-1).

### 2.1 Crear las máquinas virtuales

Con la ISO *netinstall* de Debian 13, crea dos VMs (Máquina → Nueva):

| Ajuste | `srv-web` | `nas-backup` | Motivo |
|---|---|---|---|
| RAM | 2048 MB | 1024 MB | Nginx + MariaDB necesitan más memoria que un simple receptor de ficheros |
| Disco | 20 GB (VDI dinámico) | 20 GB (VDI dinámico) | Espacio de sobra para datos y repositorios |
| Controlador | **SATA** | SATA | Permite conectar y desconectar discos con la VM encendida (disco offsite) |
| Adaptador 1 | NAT | NAT | Salida a internet para instalar paquetes con `apt` |
| Adaptador 2 | Solo anfitrión (*Host-only*) `vboxnet0` | Solo anfitrión `vboxnet0` | Red privada entre las dos VMs y el PC; el tráfico de backup no sale a internet |

En el instalador, deja marcados **solo** "servidor SSH" y "utilidades estándar del sistema": sin escritorio, para reducir superficie de ataque y consumo de recursos.


<!-- PENDIENTE: captura de las dos VMs en VirtualBox
![Máquinas virtuales en VirtualBox](img/00-vms-virtualbox.png) -->

### 2.2 Entrar como root

```bash
su -
```

- `su` cambia de usuario; sin nombre indicado, a `root`.
- El guion `-` es importante: carga el entorno completo de root, incluido el `PATH` con `/usr/sbin` y `/sbin`. Sin él, comandos como `adduser` o `ifup` dan "orden no encontrada".

### 2.3 Nombre de cada máquina

```bash
hostnamectl set-hostname srv-web           # en nas-backup: nas-backup
sed -i 's/127.0.1.1\s*debian/127.0.1.1\tsrv-web/' /etc/hosts
```

- `hostnamectl set-hostname`: cambia el nombre de la máquina de forma permanente.
- `sed -i 's/.../.../' /etc/hosts`: edita en el sitio el fichero `/etc/hosts`, donde Debian guarda también el nombre antiguo, para que sea coherente.
- **Para qué:** con las dos VMs llamadas igual (`debian`) sería imposible distinguirlas en logs, en capturas y en los snapshots de Restic, que guardan el nombre del equipo.

### 2.4 IP fija en la red Host-only

```bash
ip -br a
```

- `ip -br a` lista las interfaces de red en formato breve. Sirve para averiguar cómo se llama la segunda interfaz (normalmente `enp0s8`).

```bash
# srv-web: 192.168.56.10   |   nas-backup: 192.168.56.20
cat > /etc/network/interfaces.d/enp0s8 <<'EOF'
auto enp0s8
iface enp0s8 inet static
    address 192.168.56.10/24
EOF
ifup enp0s8
```

- `cat > fichero <<'EOF' ... EOF`: escribe todo el texto entre las dos marcas `EOF` dentro del fichero.
- `auto enp0s8`: activa la interfaz al arrancar.
- `inet static` + `address`: IP fija. Las IP fijas son necesarias porque `srv-web` debe encontrar siempre al NAS en la misma dirección.
- `/24`: máscara de red (255.255.255.0).
- `ifup enp0s8`: activa la interfaz ahora, sin reiniciar.

Prueba desde `srv-web`: `ping -c 2 192.168.56.20` (`-c 2` envía solo 2 paquetes).

---

## 3. Servicios en srv-web (los datos a proteger)

**Por qué:** una política de backup necesita datos reales que proteger. Se monta el servidor del escenario: web (Nginx) y base de datos (MariaDB).

```bash
apt update
apt install -y nginx mariadb-server restic openssl git
systemctl enable --now nginx mariadb
```

- `apt update`: refresca la lista de paquetes disponibles.
- `apt install -y ...`: instala los paquetes sin pedir confirmación. `restic` es la herramienta de backup, `openssl` genera claves y certificados, `git` permite clonar el repositorio de la práctica.
- `systemctl enable --now`: arranca los servicios ahora (`--now`) y hace que arranquen siempre con la máquina (`enable`).

### 3.1 Contenido web de ejemplo

```bash
echo '<h1>Tienda ASIR</h1>' > /var/www/html/index.html
mkdir -p /var/www/html/media
dd if=/dev/urandom of=/var/www/html/media/catalogo.bin bs=1M count=20
```

- `echo ... > fichero`: crea una página HTML mínima.
- `mkdir -p`: crea la carpeta (y las intermedias que falten).
- `dd if=/dev/urandom of=... bs=1M count=20`: crea un fichero de 20 MB con datos aleatorios (`if` = origen, `of` = destino, `bs` = tamaño de bloque, `count` = nº de bloques).
- **Para qué:** un fichero grande que no va a cambiar permite demostrar la deduplicación: la segunda copia no volverá a guardar esos 20 MB.

### 3.2 Certificado TLS autofirmado

```bash
openssl req -x509 -nodes -days 365 -newkey rsa:2048 \
  -keyout /etc/ssl/private/srv-web.key -out /etc/ssl/certs/srv-web.crt -subj "/CN=srv-web"
```

- `req -x509`: genera directamente un certificado autofirmado.
- `-nodes`: la clave privada no se cifra con contraseña (el servidor web debe poder arrancar solo).
- `-days 365`: validez de un año.
- `-newkey rsa:2048`: crea también una clave nueva RSA de 2048 bits.
- `-keyout` / `-out`: dónde se guardan la clave privada y el certificado.
- `-subj "/CN=srv-web"`: nombre del certificado, sin preguntas interactivas.
- **Para qué:** los certificados TLS son datos críticos; al estar en `/etc` quedan incluidos en el backup.

### 3.3 Base de datos

```bash
mariadb <<'SQL'
CREATE DATABASE tienda;
USE tienda;
CREATE TABLE productos (id INT AUTO_INCREMENT PRIMARY KEY, nombre VARCHAR(50), precio DECIMAL(8,2));
INSERT INTO productos (nombre, precio) VALUES ('Teclado',24.90),('Ratón',12.50),('Monitor',139.00);
SQL
```

- `mariadb <<'SQL' ... SQL`: abre el cliente de MariaDB y le envía las sentencias de golpe.
- `CREATE DATABASE` / `CREATE TABLE` / `INSERT`: crean la base `tienda`, la tabla `productos` y tres filas de ejemplo.
- En Debian, `root` entra a MariaDB por *unix socket* sin contraseña. Por eso el script de backup no necesita credenciales de base de datos.

---

## 4. El NAS (nas-backup) y acceso SSH

**Objetivo:** que `srv-web` pueda enviar los backups al NAS **sin que nadie teclee contraseñas** (a las 02:00 no habrá nadie) y con los mínimos privilegios posibles.

### 4.1 Usuario dedicado y carpeta de destino (en `nas-backup`)

```bash
adduser resticbak
mkdir -p /srv/backups/restic-web
chown -R resticbak:resticbak /srv/backups
chmod 700 /srv/backups
```

- `adduser resticbak`: crea un usuario solo para recibir backups, con su carpeta personal y contraseña. **No se usa el nombre `backup`:** en Debian ya existe como cuenta de sistema.
- `mkdir -p /srv/backups/restic-web`: carpeta donde vivirá el repositorio del NAS.
- `chown -R resticbak:resticbak`: hace dueño de la carpeta al usuario dedicado.
- `chmod 700`: solo ese usuario puede entrar. **Principio de mínimo privilegio.**

### 4.2 Clave SSH (en `srv-web`)

```bash
mkdir -p /root/.ssh && chmod 700 /root/.ssh
ssh-keygen -t ed25519 -f /root/.ssh/id_ed25519_backup -C "srv-web-backup"
```

- `chmod 700 /root/.ssh`: SSH exige que la carpeta sea privada.
- `ssh-keygen -t ed25519`: crea un par de claves (privada + pública) con un algoritmo moderno.
- `-f ...`: nombre del fichero; se crea también la pública con extensión `.pub`.
- `-C`: comentario para reconocer la clave.
- **Passphrase vacía (Intro dos veces):** necesario para el backup desatendido. La protección es que el fichero tiene permisos `600` y solo lo lee `root`.

```bash
cat >> /root/.ssh/config <<'EOF'
Host nas
    HostName 192.168.56.20
    User resticbak
    IdentityFile /root/.ssh/id_ed25519_backup
    IdentitiesOnly yes
EOF
chmod 600 /root/.ssh/config
```

- `cat >> ...`: **añade** (`>>`) al final del fichero sin borrar lo que hubiera.
- `Host nas`: crea el alias `nas`, para escribir `sftp:nas:...` en vez de usuario, IP y clave cada vez.
- `HostName` / `User`: a qué IP y con qué usuario conectar.
- `IdentityFile`: qué clave privada usar.
- `IdentitiesOnly yes`: usar solo esa clave, no probar otras.
- `chmod 600`: SSH rechaza configuraciones legibles por otros usuarios.

```bash
ssh-copy-id -i /root/.ssh/id_ed25519_backup.pub resticbak@192.168.56.20
```

- `ssh-copy-id`: instala la clave **pública** en el NAS (`~/.ssh/authorized_keys` del usuario `resticbak`). Pide la contraseña esta única vez.
- La primera conexión pregunta si se confía en la huella del servidor (`yes`); SSH la guarda en `known_hosts` y avisará si algún día cambia (posible suplantación).

### 4.3 Endurecimiento: solo SFTP (en `nas-backup`)

Se edita `/home/resticbak/.ssh/authorized_keys` y se antepone a la clave:

```
command="internal-sftp",restrict ssh-ed25519 AAAA...
```

- `command="internal-sftp"`: esa clave **solo** puede usar SFTP; no puede abrir una consola en el NAS.
- `restrict`: desactiva reenvío de puertos, X11, agente y terminal.
- Después se bloquea la contraseña: `passwd -l resticbak`.
- **Para qué:** si alguien roba la clave de `srv-web`, no obtiene una shell en el NAS.
- **Prueba:** `ssh nas hostname` ya no devuelve el nombre, sino *"This service allows sftp connections only"*. Es lo esperado. La prueba de conexión pasa a ser `sftp nas`.

---

## 5. Repositorios Restic cifrados

### 5.1 Clave del repositorio (en `srv-web`)

```bash
install -m 600 /dev/null /etc/restic.key
openssl rand -base64 32 > /etc/restic.key
ls -l /etc/restic.key
export RESTIC_PASSWORD_FILE=/etc/restic.key
```

- `install -m 600 /dev/null /etc/restic.key`: crea el fichero vacío **ya** con permisos 600, para que nunca sea legible por otros ni un instante.
- `openssl rand -base64 32`: genera 32 bytes aleatorios en texto; el `>` los guarda como passphrase.
- `ls -l`: debe mostrar `-rw------- root root`.
- `export RESTIC_PASSWORD_FILE=...`: indica a Restic dónde está la passphrase, así **no aparece nunca en texto plano** en scripts ni en el historial de comandos. Dura mientras la sesión esté abierta.

⚠️ **Guardar la passphrase fuera de las VMs** (gestor de contraseñas o papel). Nunca subirla a GitHub ni mostrarla en capturas.

### 5.2 Repositorio local (copia 1)

```bash
restic init -r /var/backups/restic-local
```

- `init`: crea un repositorio nuevo. Todo lo que se guarde en él estará cifrado con AES-256.
- `-r`: ruta del repositorio.

### 5.3 Repositorio en el NAS (copia 2)

```bash
restic -r sftp:nas:/srv/backups/restic-web init \
  --from-repo /var/backups/restic-local --from-password-file /etc/restic.key --copy-chunker-params
```

- `sftp:nas:/ruta`: formato `protocolo:host:ruta absoluta`. `nas` es el alias de `/root/.ssh/config`.
- `--from-repo` + `--from-password-file`: repositorio del que copiar parámetros.
- `--copy-chunker-params`: usa el mismo troceado de ficheros que el repo local, de modo que `restic copy` pueda **deduplicar entre ambos repositorios**.

### 5.4 Disco offsite (copia 3)

En el **anfitrión** (tu PC), con la VM encendida:

```bash
VBoxManage createmedium disk --filename offsite.vdi --size 5120
VBoxManage storageattach srv-web --storagectl "SATA" --port 1 --device 0 --type hdd --medium offsite.vdi
```

- `createmedium disk`: crea un disco virtual de 5 GB (5120 MB).
- `storageattach ... --medium offsite.vdi`: lo conecta a la VM en caliente.
- El nombre del controlador (`"SATA"`) es el que aparece en la configuración de la VM.

En `srv-web`:

```bash
lsblk
mkfs.ext4 -L OFFSITE /dev/sdb
mkdir -p /mnt/offsite
mount /dev/sdb /mnt/offsite
restic -r /mnt/offsite/restic-offsite init \
  --from-repo /var/backups/restic-local --from-password-file /etc/restic.key --copy-chunker-params
umount /mnt/offsite
```

- `lsblk`: lista discos para identificar el nuevo (aquí `/dev/sdb`; **verifícalo, formatear el disco equivocado destruye datos**).
- `mkfs.ext4 -L OFFSITE`: formatea con sistema ext4 y etiqueta `OFFSITE` (solo la primera vez).
- `mount` / `umount`: monta y desmonta el disco en `/mnt/offsite`.
- **No se añade a `/etc/fstab`:** el disco no debe montarse automáticamente; solo debe estar conectado durante la réplica.

Para desconectarlo (air-gap), desde el anfitrión: `VBoxManage storageattach srv-web --storagectl "SATA" --port 1 --device 0 --type hdd --medium none`.

---

## 6. Primera copia completa y copias incrementales

**Objetivo:** comprobar que Restic hace una copia completa la primera vez y solo guarda los cambios después (deduplicación).

```bash
export RESTIC_PASSWORD_FILE=/etc/restic.key
mkdir -p /var/backups/db
mariadb-dump --single-transaction --routines --events --databases tienda > /var/backups/db/tienda.sql
```

- `mariadb-dump`: exporta la base de datos como sentencias SQL.
- `--single-transaction`: foto coherente sin bloquear las tablas.
- `--routines --events`: incluye procedimientos almacenados y eventos programados.
- `--databases tienda`: añade `CREATE DATABASE` al volcado, así restaurar es un solo comando.

### 6.1 Copia completa

```bash
restic -r /var/backups/restic-local backup /etc /var/www/html /var/backups/db \
  --exclude /etc/restic.key --tag proyecto
```

- `backup` + rutas: qué directorios se guardan.
- `--exclude /etc/restic.key`: la clave de cifrado no debe guardarse dentro de sus propios backups.
- `--tag proyecto`: etiqueta para filtrar snapshots.


**Evidencia — Primera copia completa**

![Primera copia completa](img/01-primer-backup-completo.png)

- El primer intento falló con `wrong password or no key found` porque en esa sesión no estaba exportada `RESTIC_PASSWORD_FILE` y se tecleó la passphrase a mano mal (ver incidencias).
- En el segundo intento: `no parent snapshot found, will read all files` (primera copia), **581 ficheros nuevos** y **22,025 MiB añadidos (20,640 MiB almacenados** tras la compresión). Snapshot `9a66d653`.


### 6.2 Cambios simulados y segunda copia

```bash
echo '<p>Oferta de diciembre</p>' >> /var/www/html/index.html
mariadb -e "INSERT INTO tienda.productos (nombre,precio) VALUES ('Webcam',39.90);"
mariadb-dump --single-transaction --routines --events --databases tienda > /var/backups/db/tienda.sql

restic -r /var/backups/restic-local backup /etc /var/www/html /var/backups/db \
  --exclude /etc/restic.key --tag proyecto
```

- `>>` añade una línea a la web; `mariadb -e` ejecuta una sentencia SQL suelta (`-e` = *execute*) para añadir un producto.
- Se vuelve a volcar la base de datos y a ejecutar el mismo `backup`.

Ahora `Added to the repository` es de pocos KiB: Restic ha detectado que los bloques de `catalogo.bin` ya existen y **no los guarda otra vez**. Eso demuestra deduplicación e incrementalidad.
**Evidencia — Segunda copia incremental**

![Segunda copia incremental](img/02-segundo-backup-incremental.png)

- `using parent snapshot 9a66d653`: Restic compara con la copia anterior.
- **0 ficheros nuevos, 2 modificados (`index.html` y `tienda.sql`) y 579 sin cambios.**
- Solo se añadieron **6,075 KiB** (3,293 KiB almacenados) frente a los 22 MiB de la primera copia. Snapshot `042f62cb`.


### 6.3 Evidencias

```bash
restic -r /var/backups/restic-local snapshots
restic -r /var/backups/restic-local diff ID1 ID2
restic -r /var/backups/restic-local stats --mode raw-data
```

- `snapshots`: lista los snapshots (ID, fecha, equipo, etiqueta, rutas).
- `diff ID1 ID2`: muestra qué ficheros se añadieron, modificaron o borraron entre dos snapshots (sustituye por los ID reales).
- `stats --mode raw-data`: espacio real ocupado en el repositorio tras deduplicar y comprimir.
**Evidencia — Listado de snapshots y diferencias entre ellos**

![Listado de snapshots y diferencias entre ellos](img/03-snapshots-y-diff.png)

- `snapshots` muestra los dos snapshots (`9a66d653` y `042f62cb`) del equipo `srv-web`, con la etiqueta `proyecto` y las tres rutas respaldadas.
- `diff` confirma que **solo cambiaron dos ficheros** (`M` = modified): `/var/backups/db/tienda.sql` y `/var/www/html/index.html`. Añadido: 6,075 KiB.


---

## 7. El script de backup, explicado

Se instala con los permisos de la diapositiva *"El sistema de archivos como firewall local"*:

```bash
git clone https://github.com/misteralva/ASIR.git /root/practica-backup
install -o root -g root -m 700 "/root/practica-backup/Administració de Sistemes Operatius/Actividades/Plan de Respaldos, Recuperación e Inmutabilidad/proyecto-backup.sh" /usr/local/sbin/proyecto-backup.sh
```

- Las comillas son necesarias porque la ruta del repositorio contiene espacios.
- `install -o root -g root -m 700`: copia el fichero fijando dueño `root` y permisos 700 (solo root lo lee, escribe o ejecuta). Un script que maneja secretos no debe ser legible ni modificable por otros usuarios.

El script ([`proyecto-backup.sh`](proyecto-backup.sh)) está organizado en bloques:

### 7.1 Cabecera defensiva

| Línea | Qué hace | Para qué sirve |
|---|---|---|
| `#!/usr/bin/env bash` | Busca `bash` en el `PATH` del sistema | Portabilidad entre distribuciones |
| `set -Eeuo pipefail` | Activa el modo estricto: `-e` aborta ante cualquier error, `-u` falla si se usa una variable sin definir, `-o pipefail` hace fallar una tubería si falla cualquiera de sus comandos, `-E` hace que el `trap ERR` funcione también dentro de funciones | Evita el "efecto dominó": que un paso fallido (p. ej. no se pudo montar el disco) provoque otros pasos peligrosos o copias vacías dadas por buenas |
| `export PATH=...` | Fija explícitamente los directorios donde buscar programas | `cron` y `systemd` arrancan con un `PATH` mínimo; sin esto, `restic: command not found` |

### 7.2 Configuración y secretos

- `RESTIC_PASSWORD_FILE="/etc/restic.key"`: la passphrase se lee de un fichero con permisos 600, nunca escrita en el script (que podría acabar en GitHub o verse con `ps`).
- Variables `REPO_LOCAL`, `REPO_NAS`, `REPO_OFFSITE`, `BACKUP_PATHS`, `KEEP_*`: toda la configuración está arriba, en un solo sitio, para cambiarla sin tocar la lógica.

### 7.3 Funciones

| Función | Qué hace | Para qué |
|---|---|---|
| `log` | Imprime fecha, nivel (INFO/WARN/ERROR) y mensaje | Trazabilidad: systemd guarda esta salida en el journal |
| `trap ... ERR` | Si algo falla, registra línea y comando | Saber exactamente dónde y por qué abortó |
| `preflight` | Comprueba: root, `restic` instalado, clave existe **con permisos 600**, repo local existe | "Validar el entorno antes de actuar": falla pronto y con un mensaje claro |
| `dump_db` | Vuelca MariaDB a un fichero `.tmp`, comprueba que no está vacío y solo entonces lo mueve a su nombre definitivo | Si el volcado falla, **no se sobreescribe el último volcado bueno** con un fichero vacío (el "falso positivo" del PDF) |
| `prune_repo` | `restic forget --keep-daily 7 --keep-weekly 4 --keep-monthly 6 --prune` | Aplica la retención: borra snapshots viejos y libera el espacio |
| `sync_repo` | `restic copy` desde el repo local a otro repo + retención allí | Replica los snapshots al NAS y al offsite |

### 7.4 Flujo principal (`main`)

1. `flock -n 9`: bloqueo para impedir dos backups a la vez (por ejemplo timer + ejecución manual).
2. `preflight` → `dump_db`: validar entorno y obtener un volcado fiable.
3. `restic backup`: copia 1 en el repo **local**.
4. `prune_repo` + `restic check`: retención y comprobación de integridad del repo local.
5. `sync_repo` al **NAS** (copia 2).
6. Si el disco offsite está montado (`mountpoint -q`), `sync_repo` al **offsite** (copia 3); si no, avisa con `WARN` y continúa.
7. Termina con código `0` si todo fue bien o `1` si falló alguna réplica.

**Decisión de diseño:** el backup local aborta ante cualquier error (modo estricto), pero **las réplicas son independientes**: si el NAS está apagado, la copia local ya está hecha y se intenta igualmente el offsite. El script termina con código ≠ 0 y systemd marca el servicio como fallido, de modo que el problema **no pasa desapercibido**.

Prueba manual: `/usr/local/sbin/proyecto-backup.sh`

**Evidencia — Clonado del repositorio, instalación y primera ejecución del script**

![Clonado del repositorio, instalación y primera ejecución del script](img/04-instalacion-y-ejecucion-script.png)

- `git clone` descarga la práctica desde `github.com/misteralva/ASIR`.
- `install -o root -g root -m 700` instala el script con los permisos de la teoría.
- El script escribe en el log con fecha y nivel (`[INFO]`): volcado de MariaDB, backup al repositorio local (solo **4,593 KiB añadidos**, `1 changed`) y aplicación de la política *keep 7 daily, 4 weekly, 6 monthly*.
- La retención deja **2 snapshots**: como los dos anteriores eran del mismo día, `keep-daily` conserva solo el último de cada día; es el comportamiento esperado.

**Evidencia — Retención (forget + prune) y comprobación del repositorio local**

![Retención (forget + prune) y comprobación del repositorio local](img/05-retencion-y-check-local.png)

- `remove 1 snapshots`: se elimina el snapshot `042f62cb` y se ejecuta `prune`, que libera los bloques que ya no usa nadie.
- `restic check` termina con **`no errors were found`**: la integridad del repositorio local está verificada tras cada backup.

**Evidencia — Réplica al NAS y omisión controlada del disco offsite**

![Réplica al NAS y omisión controlada del disco offsite](img/06-replicacion-nas-y-offsite-omitido.png)

- `restic copy` replica los snapshots `9a66d653` y `2d475931` al repositorio del NAS (`022527bd`), donde quedan como `cf6d264b` y `e2c8eee7`; allí también se aplica la retención.
- Como el disco offsite no está conectado, el script **no falla**: emite `[WARN] Disco offsite no conectado: se omite la 3ª copia`.
- Termina con `[INFO] === Fin del backup (estado: 0) ===`.


---

## 8. Automatización con systemd timers

**Por qué systemd timers y no cron:** si el equipo está apagado a la hora programada, cron pierde la tarea; el timer con `Persistent=true` la ejecuta al arrancar. Además integra los logs en `journalctl` y gestiona dependencias.

Dos ficheros: [`proyecto-backup.service`](proyecto-backup.service) (qué ejecutar) y [`proyecto-backup.timer`](proyecto-backup.timer) (cuándo).

**`.service`**

| Directiva | Significado |
|---|---|
| `Wants=` / `After=network-online.target mariadb.service` | Esperar a que haya red y a que MariaDB esté arriba antes de empezar |
| `Type=oneshot` | El servicio es una tarea que termina; systemd espera y registra su código de salida |
| `ExecStart=` | Ruta **absoluta** del script (evita el problema del PATH) |
| `Nice=10`, `IOSchedulingClass=idle` | El backup cede prioridad de CPU y disco para no ralentizar la web |

**`.timer`**

| Directiva | Significado |
|---|---|
| `OnCalendar=*-*-* 02:00:00` | Todos los días a las 02:00 |
| `Persistent=true` | Si estaba apagado a esa hora, ejecuta la tarea pendiente al arrancar |
| `WantedBy=timers.target` | Se activa junto con los demás timers del sistema |

```bash
install -m 644 "/root/practica-backup/Administració de Sistemes Operatius/Actividades/Plan de Respaldos, Recuperación e Inmutabilidad/proyecto-backup.service" /etc/systemd/system/
install -m 644 "/root/practica-backup/Administració de Sistemes Operatius/Actividades/Plan de Respaldos, Recuperación e Inmutabilidad/proyecto-backup.timer" /etc/systemd/system/
systemctl daemon-reload
systemctl enable --now proyecto-backup.timer
systemctl list-timers proyecto-backup.timer
```

- `install -m 644 ... /etc/systemd/system/`: copia las unidades con permisos de lectura general y escritura solo de root.
- `daemon-reload`: obliga a systemd a leer las unidades nuevas.
- `enable --now` sobre el **timer** (no el service): lo activa ahora y en cada arranque.
- `list-timers`: muestra cuándo será la próxima ejecución.

```bash
systemctl start proyecto-backup.service
journalctl -u proyecto-backup.service -n 40 --no-pager
systemctl status proyecto-backup.service
```

- `systemctl start`: ejecuta el servicio ya, para probar sin esperar a las 02:00.
- `journalctl -u ... -n 40`: últimas 40 líneas del log de ese servicio.
- `status`: estado final (`SUCCESS` o `failed`) y código de salida.
**Evidencia — Instalación de las unidades y próxima ejecución del timer**

![Instalación de las unidades y próxima ejecución del timer](img/07-instalacion-timer-y-list-timers.png)

- `systemctl enable --now` crea el enlace en `timers.target.wants`.
- `systemctl list-timers` muestra la **próxima ejecución: sábado 2026-12-12 a las 02:00 CET**, que activará `proyecto-backup.service`.

**Evidencia — Ejecución manual del servicio y log en el journal**

![Ejecución manual del servicio y log en el journal](img/08-ejecucion-servicio-y-journal.png)

- `systemctl start proyecto-backup.service` lanza el backup a petición.
- `journalctl -u proyecto-backup.service` muestra la salida del script **centralizada en el journal de systemd**, con retención, `prune` y el aviso del disco offsite.

**Evidencia — Estado final del servicio**

![Estado final del servicio](img/09-status-servicio.png)

- `Process: ... (code=exited, status=0/SUCCESS)`: el backup terminó correctamente.
- `TriggeredBy: ● proyecto-backup.timer`: el servicio está vinculado al timer.
- El servicio es `inactive (dead)` porque es `Type=oneshot`: hace su trabajo y termina. Consumió 3,967 s de CPU y 75,8 MB de memoria.


**Alternativa con cron** (no usada): `/etc/cron.d/proyecto-backup`

```
0 2 * * * root /usr/local/sbin/proyecto-backup.sh >> /var/log/backup-cron.log 2>&1
```

- `0 2 * * *`: minuto 0, hora 2, todos los días. `root`: usuario que lo ejecuta.
- Ruta absoluta para evitar el problema del PATH.
- `>> fichero 2>&1`: añade la salida estándar y los errores a un log propio.

---

## 9. La tercera copia: offsite (air-gapped)

1. En el anfitrión: conectar el disco (`storageattach ... --medium offsite.vdi`).
2. En `srv-web`: `mount /dev/sdb /mnt/offsite` y `systemctl start proyecto-backup.service`. El script detecta el disco y replica.
3. Comprobar: `restic -r /mnt/offsite/restic-offsite snapshots`

<!-- PENDIENTE (opcional): captura de los snapshots del repo offsite
![Snapshots offsite](img/10-offsite-snapshots.png) -->

4. `umount /mnt/offsite` y desconectar el disco desde el anfitrión.

**Por qué:** mientras el disco está desconectado, un atacante con `root` en `srv-web` no puede borrarlo ni cifrarlo. Es la defensa frente a un ransomware que destruye también las copias accesibles.

---

## 10. Prueba de recuperación ante desastres

> Una copia de seguridad que no se ha probado no se considera válida.

### a) Estado previo y simulación del desastre

```bash
find /var/www/html -type f -exec sha256sum {} + | sort -k2 > /root/web.sha256
```

- `find ... -exec sha256sum {} +`: calcula la huella SHA-256 de cada fichero de la web.
- `sort -k2`: las ordena por nombre. Se guarda como referencia de cómo era la web **sana**.

```bash
rm -rf /var/www/html/*
mariadb -e "DROP DATABASE tienda;"
curl -s localhost | head -3
```

- `rm -rf` borra la web (borrado accidental). `DROP DATABASE` elimina la base de datos.
- `curl -s localhost`: comprueba que la web ya no responde con la tienda.

<!-- PENDIENTE: captura del desastre simulado
![Desastre simulado](img/11-desastre-simulado.png) -->


### b) Restauración a una ubicación temporal aislada

```bash
export RESTIC_PASSWORD_FILE=/etc/restic.key
restic -r sftp:nas:/srv/backups/restic-web snapshots
restic -r sftp:nas:/srv/backups/restic-web restore latest --target /tmp/restore_test
ls -R /tmp/restore_test | head -30
```

- `restore latest`: recupera el snapshot más reciente.
- `--target /tmp/restore_test`: lo deja en una carpeta **aislada**, no sobre producción. Así se **valida el contenido antes de sobreescribir nada**.
- Restic mantiene las rutas originales dentro del destino (`/tmp/restore_test/var/www/html`, etc.).

<!-- PENDIENTE: captura de la restauración en /tmp/restore_test
![Restauración en /tmp/restore_test](img/12-restauracion-restore_test.png) -->


Validación:

```bash
head -20 /tmp/restore_test/var/backups/db/tienda.sql
cd /tmp/restore_test/var/www/html && sha256sum -c <(sed 's#  /var/www/html#  .#' /root/web.sha256)
```

- `head`: comprueba que el volcado SQL contiene datos reales.
- `sha256sum -c`: compara las huellas de lo restaurado con las guardadas antes del desastre (el `sed` solo adapta las rutas). Todo debe salir `OK`.

Restauración definitiva:

```bash
cp -a /tmp/restore_test/var/www/html/. /var/www/html/
mariadb < /tmp/restore_test/var/backups/db/tienda.sql
mariadb -e "SELECT * FROM tienda.productos;"
curl -s localhost
```

- `cp -a`: copia conservando permisos, dueños y fechas.
- `mariadb < fichero.sql`: reimporta el volcado (crea de nuevo la base y los datos).
- `SELECT` y `curl`: demuestran que los datos y la web han vuelto.

<!-- PENDIENTE: captura de los datos recuperados
![Datos recuperados](img/13-datos-recuperados.png) -->


### c) Verificación de integridad de los repositorios

```bash
restic -r /var/backups/restic-local check --read-data
restic -r sftp:nas:/srv/backups/restic-web check --read-data
```

- `check`: revisa la estructura del repositorio.
- `--read-data`: además **lee y verifica criptográficamente todos los datos**. Es la comprobación más exhaustiva.
- Resultado esperado: `no errors were found`.

<!-- PENDIENTE: captura de restic check --read-data
![restic check --read-data](img/14-restic-check-read-data.png) -->


---

## 11. Extra: copia de la cabecera LUKS2

**Por qué:** en un volumen LUKS2 la cabecera contiene las claves cifradas. Si se corrompe, **los datos se pierden aunque se conozca la contraseña**, y el ransomware moderno la busca expresamente. Guardar su copia en el mismo servidor no sirve: debe ir a un medio desconectado.

Como `srv-web` no usa LUKS, se simula con un fichero:

```bash
truncate -s 300M /root/datos-luks.img
cryptsetup luksFormat --type luks2 /root/datos-luks.img
cryptsetup open /root/datos-luks.img datos
mkfs.ext4 /dev/mapper/datos && mkdir -p /mnt/datos && mount /dev/mapper/datos /mnt/datos
```

- `truncate -s 300M`: crea un fichero de 300 MB que hará de "disco".
- `luksFormat --type luks2`: lo cifra (pide una passphrase).
- `cryptsetup open ... datos`: lo abre como dispositivo `/dev/mapper/datos`.
- `mkfs.ext4` + `mount`: le da sistema de ficheros y lo monta para usarlo.

```bash
cryptsetup luksHeaderBackup /root/datos-luks.img \
  --header-backup-file /mnt/offsite/luks-header-$(hostname).img
chmod 600 /mnt/offsite/luks-header-$(hostname).img
umount /mnt/offsite
```

- `luksHeaderBackup`: extrae la cabecera a un fichero. Se guarda directamente en el disco offsite.
- `$(hostname)`: añade el nombre de la máquina al fichero para identificarlo.
- `chmod 600` y desmontar/desconectar: la cabecera es material sensible y debe quedar offline.
- **Restauración:** `cryptsetup luksHeaderRestore /root/datos-luks.img --header-backup-file /mnt/offsite/luks-header-<host>.img`

---

## 12. Checklist de evidencias

- [x] Primera copia completa y segunda incremental (`img/01`, `img/02`)
- [x] `restic snapshots` y `restic diff` (`img/03`)
- [x] Script instalado y ejecutado; retención y `restic check` (`img/04`, `img/05`)
- [x] Réplica al NAS y comportamiento ante el disco offsite ausente (`img/06`)
- [x] `systemctl list-timers` con la próxima ejecución (`img/07`)
- [x] `journalctl` y `systemctl status` del servicio (`img/08`, `img/09`)
- [ ] Prueba de restauración en `/tmp/restore_test/` con datos recuperados
- [ ] `restic check --read-data` sin errores
- [ ] Capturas de las VMs, del disco offsite y (extra) de la cabecera LUKS

---

## 13. Incidencias encontradas y solución

| Problema | Causa | Solución |
|---|---|---|
| `Permiso denegado` al escribir en `/etc/network/...` | Se ejecutaba como usuario normal; `sudo cat > fichero` no sirve porque la redirección la hace el shell del usuario | Entrar como root con `su -`, o usar `sudo tee` |
| `adduser: orden no encontrada` | `su` sin guion conserva el `PATH` del usuario, sin `/usr/sbin` | Usar `su -` |
| `adduser backup`: el usuario ya existe | `backup` es una cuenta de sistema de Debian | Usar un nombre propio (`resticbak`) |
| `ssh-keygen: too many arguments` | Las comillas vacías `""` del `-N` se perdieron al pegar | Ejecutar sin `-N` y pulsar Intro en las preguntas de passphrase |
| `Bad configuration option: identifyfile` | Errata en `/root/.ssh/config` (`IdentifyFile`) | Corregir a `IdentityFile` |
| `sftp: invalid format, hostname or path not found` | Faltaba un `:` en `sftp:nas/srv/...` | El formato es `sftp:host:/ruta` |
| `wrong password or no key found` en el primer backup | No estaba exportada `RESTIC_PASSWORD_FILE` en esa sesión y Restic pidió la passphrase por teclado | Ejecutar `export RESTIC_PASSWORD_FILE=/etc/restic.key` (el script ya la define internamente) |
| Tras el backup desaparece uno de los dos snapshots | `--keep-daily 7` conserva un snapshot por día; los dos eran del mismo día | Comportamiento esperado de la retención; con ejecuciones diarias se acumulan 7 diarios |
| `ssh nas hostname` responde *"This service allows sftp connections only"* | La clave está restringida a SFTP (endurecimiento) | Es correcto; probar con `sftp nas` |

---

## 14. Mejoras futuras

- Repo NAS *append-only* con `rest-server` para inmutabilidad real en red.
- Alertas ante fallo (código de salida ≠ 0) hacia Zabbix (*trapper*) o correo.
- Passphrases distintas por repositorio y prueba de restauración automatizada periódica.
- Destino cloud S3/Backblaze como copia offsite real.
