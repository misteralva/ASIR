# 🛡️ Informe Técnico y Guía Completa: Protección de Servicios Web en NGINX

**Servidor auditado:** `debiandragosmaster` (Debian GNU/Linux 13 Trixie — IP `192.168.6.123`)  
**Tecnologías implementadas:** `NGINX`, `ModSecurity v3`, `OWASP Core Rule Set (CRS) v4`, `Content-Security-Policy (CSP)`, `Nikto`

---

## 📋 Índice

1. [Diagrama de la infraestructura web desplegada](#1-diagrama-de-la-infraestructura-web-desplegada)
2. [Análisis inicial de amenazas y mecanismos de protección](#2-análisis-inicial-de-amenazas-y-mecanismos-de-protección)
3. [Instalación y configuración de ModSecurity y OWASP CRS](#3-instalación-y-configuración-de-modsecurity-y-owasp-crs)
4. [Pruebas del WAF: Modo DetectionOnly vs. Modo Bloqueo](#4-pruebas-del-waf-modo-detectiononly-vs-modo-bloqueo)
5. [Protección frente a XSS mediante Content Security Policy (CSP)](#5-protección-frente-a-xss-mediante-content-security-policy-csp)
6. [Auditoría automática con escáner de vulnerabilidades (Nikto)](#6-auditoría-automática-con-escáner-de-vulnerabilidades-nikto)
7. [Análisis de protección externa: Cloudflare vs. WAF local](#7-análisis-de-protección-externa-cloudflare-vs-waf-local)
8. [Conclusiones y limitaciones de la solución](#8-conclusiones-y-limitaciones-de-la-solución)

---

## 1. Diagrama de la infraestructura web desplegada

El objetivo de la práctica es proteger las aplicaciones web alojadas en el servidor **NGINX** (`192.168.6.123`) frente a ataques externos **sin modificar ni una sola línea del código fuente** de las páginas web. Para lograrlo, se ha aplicado una estrategia de **defensa en profundidad** en dos niveles: un cortafuegos de aplicaciones web (**WAF**) en el servidor y políticas de seguridad en el navegador del cliente (**CSP**).

```text
   [ CLIENTE / ATACANTE ]
   (Peticiones HTTP / curl / Nikto)
             |
             v
+-------------------------------------------------------------------+
|               SERVIDOR WEB (192.168.6.123 - NGINX)                |
|                                                                   |
|  1. Primera Barrera (Servidor): ModSecurity v3 + OWASP CRS v4     |
|     -> Analiza cada petición con 854 reglas de seguridad.         |
|     -> Si detecta un ataque, corta la conexión (403 Forbidden).   |
|                                                                   |
|  2. Aplicación Web (HTML / PHP)                                   |
|     -> Recibe únicamente las peticiones limpias y legítimas.      |
|                                                                   |
|  3. Segunda Barrera (Respuesta HTTP hacia el Navegador):          |
|     -> Añade cabeceras CSP, nosniff, Referrer y Permissions.      |
|     -> Impide que el navegador ejecute código malicioso (XSS).    |
+-------------------------------------------------------------------+
```

---

## 2. Análisis inicial de amenazas y mecanismos de protección

### 2.1. Identificación de amenazas detectadas en el escenario

| Amenaza detectada | ¿Qué podría conseguir un atacante? (Riesgo) | Medida de protección aplicada |
| :--- | :--- | :--- |
| **Inyección SQL (SQLi)** | Manipular las consultas a la base de datos para extraer información confidencial (usuarios, contraseñas), modificar datos o eludir el inicio de sesión. | Filtrado de firmas maliciosas mediante **ModSecurity + OWASP CRS** (reglas serie `942xxx`) y uso de consultas parametrizadas en el código. |
| **Cross-Site Scripting (XSS)** | Ejecutar código JavaScript malicioso en el navegador de otros usuarios para robar sus cookies de sesión, suplantar su identidad o modificar la web. | Reglas anti-XSS en el **WAF** (serie `941xxx`) junto con la cabecera HTTP **Content-Security-Policy (CSP)** en el navegador. |
| **Escaneo de directorios** | Descubrir de forma automática paneles de administración ocultos (`/admin`), rutas sin documentar o puntos de entrada vulnerables. | Detección de escáneres en **OWASP CRS** (regla `913100`) y restricción de acceso por IP a zonas administrativas. |
| **Exceso de peticiones (DoS)** | Saturar la CPU, la memoria RAM o las conexiones de NGINX y la base de datos enviando miles de visitas por segundo, dejando la web caída. | Limitación de tasa de peticiones en **NGINX**, uso de **CDN** y mitigación **Anti-DDoS** perimetral. |
| **Acceso a copias de seguridad y configuración** | Descargar archivos residuales olvidados (`.env`, `.bak`, `.sql`, `.log`, `.txt`) que revelan contraseñas de base de datos, claves API o código fuente. | Bloqueo de extensiones y ficheros restringidos en **OWASP CRS** (reglas `920440` y `930130`) y directivas `deny all` en **NGINX**. |

### 2.2. Función de los mecanismos de defensa

1. **CDN (Content Delivery Network):** Red distribuida de servidores proxy ubicados en todo el mundo que guardan una copia en caché de los archivos estáticos (imágenes, estilos CSS, JavaScript). Así, los usuarios descargan la web desde el servidor más cercano, reduciendo la latencia y descargando de trabajo al servidor principal.
2. **Protección Anti-DDoS:** Conjunto de técnicas de red y aplicación (enrutamiento *Anycast*, filtrado de paquetes anómalos y retos de verificación) diseñadas para absorber avalanchas masivas de tráfico falso antes de que saturen el enlace de Internet del servidor.
3. **Web Application Firewall (WAF):** Cortafuegos inteligente especializado en tráfico web (capa 7). Inspecciona el contenido de cada petición HTTP/HTTPS (cabeceras, rutas y parámetros) buscando patrones de ataque conocidos para bloquearlos antes de que lleguen a la aplicación.
4. **Content Security Policy (CSP):** Cabecera de respuesta HTTP mediante la cual el servidor le indica al navegador qué dominios están autorizados para cargar y ejecutar scripts, estilos o marcos (`iframes`), bloqueando la ejecución de código inyectado (XSS) en el equipo del usuario.
5. **WAF externo (Cloudflare) vs. WAF local (ModSecurity):**
   * **WAF externo (Cloudflare):** Filtra el tráfico en la nube *antes* de que llegue a la IP pública de nuestro servidor. Detiene ataques DDoS volumétricos, oculta nuestra IP real y no consume recursos de nuestra máquina, aunque el tráfico cifrado pasa por los servidores de un tercero.
   * **WAF local (ModSecurity):** Se ejecuta dentro de nuestro propio servidor NGINX. Nos da control total y privacidad absoluta sobre los datos inspeccionados, pero consume CPU/RAM de nuestra máquina y no puede evitar que un ataque DDoS sature el cable de red de entrada.
6. **¿Un WAF sustituye a las medidas de seguridad del desarrollador?** **No.** Un WAF actúa como una barrera externa y parche virtual (*virtual patching*), pero puede ser evadido mediante técnicas de ofuscación o fallos de lógica de negocio. La seguridad real exige corregir el código fuente (validando entradas, escapando salidas y usando consultas parametrizadas).

---

## 3. Instalación y configuración de ModSecurity y OWASP CRS

### 3.1. Comprobación de NGINX e instalación de ModSecurity y OWASP CRS

Se verificó el servicio NGINX y se instaló el módulo dinámico de **ModSecurity v3** junto con el repositorio oficial de **OWASP Core Rule Set (CRS) v4**:

```bash
# 1. Instalar NGINX, el módulo de ModSecurity y herramientas básicas
sudo apt update
sudo apt install -y nginx libnginx-mod-http-modsecurity git curl

# 2. Descargar las reglas de OWASP Core Rule Set (CRS)
sudo mkdir -p /etc/nginx/modsec
sudo git clone https://github.com/coreruleset/coreruleset.git /etc/nginx/modsec/coreruleset
sudo cp /etc/nginx/modsec/coreruleset/crs-setup.conf.example /etc/nginx/modsec/coreruleset/crs-setup.conf
```

### 3.2. Documentación de los archivos de configuración y su función

1. **`/etc/nginx/modsec/modsecurity.conf`:** Es el archivo de configuración principal del motor ModSecurity. Define si el WAF está en modo detección o bloqueo (`SecRuleEngine`), activa la inspección del cuerpo de las peticiones (`SecRequestBodyAccess On`) y configura el registro de auditoría en `/var/log/modsec_audit.log`:
   ```apache
   SecRuleEngine DetectionOnly
   SecRequestBodyAccess On
   SecRequestBodyLimit 13107200
   SecRequestBodyNoFilesLimit 131072
   SecResponseBodyAccess Off
   SecTmpDir /tmp/
   SecDataDir /tmp/
   SecAuditEngine RelevantOnly
   SecAuditLogRelevantStatus "^(?:5|4(?!04))"
   SecAuditLogParts ABIJDEFHZ
   SecAuditLogType Serial
   SecAuditLog /var/log/modsec_audit.log
   SecArgumentSeparator &
   SecCookieFormat 0
   ```
2. **`/etc/nginx/modsec/coreruleset/crs-setup.conf`:** Contiene los ajustes generales del conjunto de reglas OWASP CRS, como el nivel de sensibilidad (`Paranoia Level 1` por defecto) y el sistema de puntuación de anomalías (*Anomaly Scoring*, que bloquea cuando la suma de puntos alcanza o supera `5`).
3. **`/etc/nginx/modsec/coreruleset/rules/*.conf`:** Carpeta con los archivos individuales que contienen las **854 reglas** de detección (SQLi, XSS, LFI, RCE, escáneres, etc.).
4. **`/etc/nginx/modsec/main.conf`:** Archivo integrador que agrupa e incluye en orden `modsecurity.conf`, `crs-setup.conf` y todas las reglas de `rules/*.conf`.
5. **`/etc/nginx/nginx.conf`:** Archivo principal de NGINX donde se habilitó ModSecurity de forma global dentro del bloque `http { ... }` para proteger todos los sitios web alojados (`default`, `web1`, `web1.webdragos.local`, `web2`, `php`, `db`):
   ```nginx
   modsecurity on;
   modsecurity_rules_file /etc/nginx/modsec/main.conf;
   ```

**Evidencia de integración y carga de reglas (`sudo nginx -t`):**
```text
[notice] ModSecurity-nginx v1.0.3 (rules loaded inline/local/remote: 0/854/0)
nginx: the configuration file /etc/nginx/nginx.conf syntax is ok
nginx: configuration file /etc/nginx/nginx.conf test is successful
```

### 3.3. Configuración del modo `DetectionOnly` y por qué es recomendable

En primer lugar se configuró `SecRuleEngine DetectionOnly` y se reinició NGINX (`sudo systemctl restart nginx`). En este modo, ModSecurity analiza todas las peticiones y registra las alertas en `/var/log/modsec_audit.log`, pero **no bloquea ninguna conexión**.

**¿Por qué se recomienda probar antes de bloquear?** Porque las reglas genéricas pueden interpretar como ataques ciertas acciones normales de la aplicación (por ejemplo, un usuario enviando caracteres especiales en un formulario), generando **falsos positivos**. Probar primero en `DetectionOnly` permite revisar los registros y ajustar excepciones antes de activar el bloqueo y afectar a usuarios reales.

---

## 4. Pruebas del WAF: Modo DetectionOnly vs. Modo Bloqueo

Se enviaron peticiones de prueba mediante `curl` hacia `http://192.168.6.123/` primero con `SecRuleEngine DetectionOnly` y después activando el bloqueo (`SecRuleEngine On`).

### 4.1. Tabla comparativa de resultados

| Prueba | Petición enviada con `curl` | Modo `DetectionOnly` | Modo Bloqueo (`SecRuleEngine On`) | ¿Se ha bloqueado? | Explicación según registros |
| :--- | :--- | :---: | :---: | :---: | :--- |
| **1. Petición normal** | `http://192.168.6.123/` | `HTTP 200` | `HTTP 200` | **No** | Tráfico limpio y legítimo; no activa reglas de bloqueo. |
| **2. SQL Injection** | `http://192.168.6.123/?id=1%27%20OR%20%271%27=%271` | `HTTP 200` | `HTTP 403` | **Sí** | Detectada tautología SQL maliciosa (`1' OR '1'='1`, reglas serie `942xxx`). |
| **3. XSS** | `http://192.168.6.123/?q=%3Cscript%3Ealert(1)%3C/script%3E` | `HTTP 200` | `HTTP 403` | **Sí** | Detectada etiqueta `<script>` en los parámetros (reglas serie `941xxx`). |
| **4a. Ruta inexistente** | `http://192.168.6.123/admin` | `HTTP 404` | `HTTP 404` | **No** | Consultar `/admin` con `curl` sin cabecera de escáner no tiene firma de ataque; NGINX responde `404 Not Found`. |
| **4b. Archivo sensible** | `http://192.168.6.123/.env` | `HTTP 404` | `HTTP 403` | **Sí** | Bloqueada por intento de acceso a archivo restringido (`restricted-files.data`, regla `930130`). |
| **5. Parámetro sospechoso** | `http://192.168.6.123/?file=../../../../etc/passwd` | `HTTP 200` | `HTTP 403` | **Sí** | Detectado intento de recorrido de directorios (Path Traversal, regla `930100`). |

### 4.2. Fragmentos relevantes de los registros (`/var/log/modsec_audit.log`)

* **Detección y bloqueo de acceso a archivos de configuración y logs (Reglas `920440` y `930130`):**
  ```text
  ModSecurity: Warning. Matched "Operator `PmFromFile' with parameter `restricted-files.data' against variable `REQUEST_FILENAME' (Value: `/Arracorn/arrconfig.txt' ) [id "930130"] [msg "Restricted File Access Attempt"] [data "Matched Data: config.txt found within REQUEST_FILENAME: /Arracorn/arrconfig.txt"]
  ModSecurity: Access denied with code 403 (phase 2). [id "949110"] [msg "Inbound Anomaly Score Exceeded (Total Score: 8)"]
  ```

* **Detección y bloqueo de Cross-Site Scripting (Reglas `941120`, `941160`, `941180`, `941390`):**
  ```text
  ModSecurity: Warning. [id "941120"] [msg "XSS Filter - Category 2: Event Handler Vector"] [data "Matched Data:  onerror=a found within REQUEST_FILENAME: /3ea4dgae\x22><img src=a onerror=alert(document.cookie)>..."]
  ModSecurity: Warning. [id "941180"] [msg "Node-Validator Deny List Keywords"] [data "Matched Data: document.cookie..."]
  ModSecurity: Access denied with code 403 (phase 2). [id "949110"] [msg "Inbound Anomaly Score Exceeded (Total Score: 23)"]
  ```

* **Detección y bloqueo de ejecución remota de comandos (Reglas `932130` y `932250`):**
  ```text
  ModSecurity: Warning. [id "932130"] [msg "Remote Command Execution: Unix Shell Expression Found"] [data "Matched Data: $(ls/etc/) found within ARGS:country: $(ls /etc/)"]
  ModSecurity: Access denied with code 403 (phase 2). [id "949110"] [msg "Inbound Anomaly Score Exceeded (Total Score: 18)"]
  ```

### 4.3. Respuestas a las preguntas de control

1. **¿Qué diferencia habéis observado entre los dos modos?** En `DetectionOnly`, ModSecurity evalúa las reglas y deja constancia en el log, pero permite que NGINX responda normalmente (`200 OK` o `404 Not Found`). Con `SecRuleEngine On`, cuando la puntuación de anomalía alcanza o supera `5`, corta inmediatamente la petición devolviendo `403 Forbidden`.
2. **¿Todas las peticiones sospechosas han sido bloqueadas?** No todas. Una petición aislada a una ruta inexistente como `/admin` lanzada con `curl` estándar no contiene patrones maliciosos ni firmas de escáner, por lo que pasa al servidor web y devuelve `404 Not Found`.
3. **¿Podría una petición legítima ser bloqueada por error?** Sí (falso positivo). Por ejemplo, un usuario que introduzca un apellido con apóstrofo (`O'Connor`) o un comentario que incluya términos técnicos de SQL/HTML puede disparar una regla del WAF.
4. **¿Qué consecuencias tendría un falso positivo en una empresa?** Bloquearía operaciones legítimas de los clientes (inicios de sesión, pagos en una tienda online, envío de formularios), provocando pérdida directa de ventas, mala experiencia de usuario y aumento de llamadas a soporte técnico.

---

## 5. Protección frente a XSS mediante Content Security Policy (CSP)

### 5.1. Configuración aplicada en NGINX (`/etc/nginx/nginx.conf`)

Para añadir una segunda capa de defensa en el navegador del usuario, se configuró la cabecera `Content-Security-Policy` junto con otras cabeceras de endurecimiento HTTP dentro del bloque `http { ... }` de NGINX:

```nginx
add_header Content-Security-Policy "default-src 'self'; script-src 'self'; style-src 'self'; img-src 'self' data:; object-src 'none'; base-uri 'self'; frame-ancestors 'self';" always;
add_header X-Content-Type-Options "nosniff" always;
add_header Referrer-Policy "strict-origin-when-cross-origin" always;
add_header Permissions-Policy "geolocation=(), microphone=(), camera=()" always;
```

* **Orígenes autorizados:** La directiva `'self'` autoriza únicamente la carga de scripts, estilos e imágenes alojados en el propio servidor. Se prohíbe ejecutar scripts en línea (*inline scripts*), cargar JavaScript desde dominios externos e incrustar la página en marcos (`frame-ancestors 'self'`).

### 5.2. Comprobación de la cabecera en la respuesta HTTP (`curl -s -I`)

```http
HTTP/1.1 200 OK
Server: nginx
Content-Type: text/html
Content-Security-Policy: default-src 'self'; script-src 'self'; style-src 'self'; img-src 'self' data:; object-src 'none'; base-uri 'self'; frame-ancestors 'self';
X-Content-Type-Options: nosniff
Referrer-Policy: strict-origin-when-cross-origin
Permissions-Policy: geolocation=(), microphone=(), camera=()
```

### 5.3. Comportamiento del navegador y preguntas de control

* **Comportamiento ante un origen no autorizado:** Si se intenta cargar un `<script>` externo o ejecutar JavaScript en línea dentro del HTML, el navegador bloquea la ejecución y muestra un aviso de seguridad en la consola (`Refused to execute inline script / load script because it violates the Content Security Policy directive`).
* **Respuestas a las preguntas:**
  1. **Función de CSP frente a XSS:** Restringe las fuentes de código JavaScript permitidas y bloquea scripts en línea o `eval()`, impidiendo que el navegador ejecute código inyectado por un atacante.
  2. **¿CSP elimina la vulnerabilidad XSS de la aplicación?** No. El fallo de programación en el servidor sigue existiendo; CSP solo mitiga su impacto impidiendo su ejecución en el cliente.
  3. **Diferencia entre ModSecurity y CSP:** ModSecurity actúa en el **servidor** analizando la petición entrante antes de procesarla; CSP actúa en el **navegador del cliente** controlando qué recursos se ejecutan al mostrar la página.
  4. **¿Por qué es una capa de defensa adicional?** Porque si un atacante logra esquivar ModSecurity mediante una técnica de ofuscación desconocida e inyecta código JavaScript, CSP seguirá bloqueando su ejecución en el navegador de la víctima.

---

## 6. Auditoría automática con escáner de vulnerabilidades (Nikto)

Se instaló y ejecutó **Nikto v2.6.1** (herramienta de auditoría referenciada en los recursos de OWASP) contra el servidor web para comprobar si existían debilidades adicionales:

```bash
perl ~/nikto/program/nikto.pl -h http://192.168.6.123
```

### 6.1. Evidencia de ejecución

```text
- Nikto v2.6.1
+ Target IP:          192.168.6.123
+ Target Port:        80
+ Server: nginx
+ [013587] /: Suggested security header missing: referrer-policy.
+ [013587] /: Suggested security header missing: x-content-type-options.
+ [013587] /: Suggested security header missing: permissions-policy.
+ [013587] /: Suggested security header missing: strict-transport-security.
+ [007342] /: X-Frame-Options header is deprecated and was replaced with the Content-Security-Policy HTTP header with the frame-ancestors directive.
+ [007352] /: The X-Content-Type-Options header is not set.
+ 8197 requests: 0 errors and 6 items reported on the remote host (17 seconds)
```

### 6.2. Informe de resultados del escaneo

* **Vulnerabilidades o problemas identificados:**
  1. Ausencia inicial de cabeceras de endurecimiento en el navegador (`X-Content-Type-Options`, `Referrer-Policy`, `Permissions-Policy`) y de la directiva `frame-ancestors` dentro de la política CSP.
  2. Servicio expuesto únicamente sobre HTTP sin cifrar (puerto 80) y ausencia de la cabecera `Strict-Transport-Security` (HSTS).
* **Evidencias obtenidas:** Tras lanzar **8.197 peticiones**, Nikto no encontró ninguna vulnerabilidad explotable ni ruta oculta gracias al bloqueo activo de ModSecurity (`403 Forbidden` registrado en `/var/log/modsec_audit.log`). Además, la cabecera `Server: nginx` oculta la versión exacta del software.
* **Posibles consecuencias:** Riesgo de ataques de *Clickjacking* (sin `frame-ancestors`), *MIME-sniffing* (sin `nosniff`) e interceptación de tráfico en texto plano al no utilizar HTTPS.
* **Medidas correctoras aplicadas y recomendadas:**
  * Se añadieron las cabeceras `X-Content-Type-Options: nosniff`, `Referrer-Policy`, `Permissions-Policy` y `frame-ancestors 'self'` en `/etc/nginx/nginx.conf`.
  * Para un entorno en producción, se recomienda habilitar HTTPS (puerto 443) con un certificado TLS válido, redirigir todo el tráfico HTTP a HTTPS y activar la cabecera `Strict-Transport-Security`.

---

## 7. Análisis de protección externa: Cloudflare vs. WAF local

### 7.1. Funciones y ventajas de Cloudflare

1. **CDN:** Almacena en caché el contenido estático de la web en cientos de nodos distribuidos globalmente, reduciendo el tiempo de carga para los usuarios y disminuyendo el consumo de recursos en el servidor de origen.
2. **Protección Anti-DDoS:** Utiliza redes *Anycast* para absorber ataques volumétricos en capas 3, 4 y 7 a nivel global, filtrando el tráfico malicioso antes de que alcance la conexión de nuestra infraestructura.
3. **WAF Perimetral:** Inspecciona las peticiones HTTP/HTTPS en el borde de Internet aplicando reglas gestionadas (OWASP Top 10, parches virtuales para vulnerabilidades *zero-day*) y reglas personalizadas.
4. **Ventajas de la protección externa:** Oculta la IP real del servidor de origen frente a ataques directos, mitiga ataques DDoS masivos que saturarían un enlace local y descarga de trabajo de CPU/RAM al servidor propio.

### 7.2. Comparativa entre Cloudflare y ModSecurity local

| Criterio | Cloudflare (WAF Perimetral en la Nube) | ModSecurity + OWASP CRS (WAF Local) |
| :--- | :--- | :--- |
| **Ubicación del filtrado** | En la red global de Cloudflare, antes de llegar a la IP pública del servidor. | Dentro del propio servidor NGINX, tras recibir los paquetes en la red local. |
| **Mitigación Anti-DDoS** | Muy alta; absorbe ataques volumétricos sin saturar el enlace de la empresa. | Limitada a capa 7; un ataque DDoS masivo satura la tarjeta de red y CPU de la VM. |
| **Privacidad del tráfico TLS** | El tráfico HTTPS se descifra en los nodos proxy de Cloudflare para su análisis. | Privacidad total; el descifrado ocurre únicamente en el servidor propio. |
| **Consumo de recursos locales** | Nulo en el servidor de origen. | Consume CPU y memoria RAM de la máquina al evaluar las 854 reglas por petición. |

### 7.3. Esquema del flujo de tráfico con Cloudflare

```text
[ Usuario / Atacante ]
         |  (HTTPS)
         v
+-------------------------------------------------------+
|                   RED CLOUDFLARE                      |
|  1. Resolución DNS (Proxy activo - Nube Naranja)      |
|  2. Absorción Anti-DDoS (Capas 3 / 4 / 7)             |
|  3. WAF Perimetral + Rate Limiting                    |
|  4. Entrega desde Caché CDN (archivos estáticos)      |
+-------------------------------------------------------+
         |                               |
  [Tráfico Malicioso]             [Tráfico Legítimo]
         |                               |
         v                               v
   (Bloqueado 403)            +---------------------+
                              |  Servidor NGINX     |
                              |  (+ ModSecurity/CSP)|
                              +---------------------+
```

---

## 8. Conclusiones y limitaciones de la solución

* **Nivel de protección conseguido:** Se ha logrado proteger eficazmente el servicio web sin modificar el código fuente de las aplicaciones alojadas, combinando un **WAF en el servidor (`ModSecurity v3 + OWASP CRS v4`)** con **políticas de seguridad en el cliente (`CSP`, `nosniff`, `frame-ancestors`, `Referrer-Policy` y `Permissions-Policy`)**. Las pruebas con `curl` y `Nikto` confirman el bloqueo activo (`403 Forbidden`) frente a SQL Injection, XSS, Path Traversal, RCE, acceso a ficheros sensibles y escáneres automáticos.
* **Limitaciones de nuestra solución:** Al desplegarse únicamente de forma local sobre HTTP (puerto 80), el sistema no puede detener ataques DDoS volumétricos que saturen el ancho de banda de entrada ni cifra las comunicaciones en tránsito (siendo imprescindible incorporar TLS/HTTPS en producción). Además, un WAF basado en firmas requiere mantenimiento y ajuste periódico para evitar falsos positivos y nunca sustituye la necesidad de programar de forma segura.
