# PoC de Arquitectura Zero Trust (open source, Docker Compose)

PoC funcional de una Zero Trust Architecture siguiendo los cuatro planos de
[NIST SP 800-207](https://csrc.nist.gov/pubs/sp/800/207/final): identidad,
PEP (Policy Enforcement Point), PDP (Policy Decision Point) y recursos
protegidos — con verificación explícita y consciente del contexto en cada
request, no sólo al iniciar sesión.

Para la teoría detrás de cada pieza (por qué es necesaria, fundamentos,
diagramas), ver [theory/00-zero-trust.md](theory/00-zero-trust.md).

## Componentes

| Plano                        | Componente                                | Rol                                                              |
| ----------------------------- | ------------------------------------------ | ----------------------------------------------------------------- |
| Identidad                    | [Keycloak](https://www.keycloak.org/)      | IdP OIDC. Fuente de verdad de usuarios, grupos, MFA (extensible). |
| PEP (gateway)                 | [Traefik](https://traefik.io/)             | Único punto de entrada. Nada llega a un backend sin pasar por acá.|
| Autenticación de sesión       | [oauth2-proxy](https://oauth2-proxy.github.io/oauth2-proxy/) | Valida la sesión OIDC, propaga identidad como headers.  |
| PDP (motor de políticas)      | [Open Policy Agent](https://www.openpolicyagent.org/) | Decide *qué* puede hacer una identidad ya autenticada, desacoplado del proxy. |
| Glue PEP↔PDP                  | `opa-gateway` (propio, Flask)              | Traduce el protocolo `forwardAuth` de Traefik al formato de OPA. Falla cerrado. |
| Recursos protegidos           | `traefik/whoami` × 2                       | "app-public" y "app-sensitive", con distinta política.          |

## Por qué esta arquitectura y no otra

Se evaluó usar [Pomerium](https://www.pomerium.com/) (proxy identity-aware
todo-en-uno, también open source) para colapsar PEP+PDP en un solo
componente. Se descartó porque adjuntar políticas Rego personalizadas por
ruta es una función de **Pomerium Enterprise**, no de la edición open
source — y el objetivo acá es que cada pieza sea reemplazable y 100% libre.
Separar PEP (Traefik) de PDP (OPA) explícitamente, aunque agrega un
componente (`opa-gateway`), es más fiel al modelo de NIST 800-207 y más
honesto sobre qué es realmente open source.

## Cómo fluye una request

```
Browser ──▶ Traefik (PEP, :80)
              │
              ├─▶ Host(auth.localhost)             ─▶ Keycloak (login OIDC)
              ├─▶ Host(app.localhost)/oauth2/*      ─▶ oauth2-proxy (callback)
              │
              └─▶ Host(app.localhost)/public|/sensitive
                     │
                     ├─▶ [1] forwardAuth ─▶ oauth2-proxy:4180/oauth2/auth
                     │        ¿hay sesión válida? si no, 302 a Keycloak.
                     │        Si sí, agrega headers X-Auth-Request-User/Email/Groups.
                     │
                     ├─▶ [2] forwardAuth ─▶ opa-gateway:4181/authorize
                     │        arma input {user, groups, method, path, host}
                     │        y consulta a OPA (opa:8181/v1/data/authz/allow).
                     │        Sin respuesta clara de OPA => 403 (fail closed).
                     │
                     └─▶ backend (app-public / app-sensitive)
```

Notá que **incluso el tráfico interno** (oauth2-proxy validando el issuer
contra Keycloak) resuelve `auth.localhost` hacia el propio contenedor de
Traefik (alias de red en `docker-compose.yml`), no directo al contenedor de
Keycloak. Es un detalle deliberado: en Zero Trust no hay un perímetro de
red "de confianza" ni siquiera para el tráfico este-oeste dentro del mismo
host Docker.

## Prerrequisitos

- Docker y Docker Compose.
- Resolución de `*.localhost` a `127.0.0.1`. En macOS y la mayoría de
  navegadores modernos esto funciona sin configurar nada. Si no,
  agregá a `/etc/hosts`:
  ```
  127.0.0.1 app.localhost auth.localhost
  ```

## Levantar el PoC

```bash
cd /Users/user/Documents/dev/zero-trust
cp .env.example .env
docker compose up -d ziti-controller
docker compose ps ziti-controller   # esperar a que diga "healthy"
./ziti-setup.sh                     # ver la salida: imprime un JWT
```

Pegá el JWT que imprimió `ziti-setup.sh` en `ZITI_OPA_GATEWAY_ENROLL_TOKEN`
dentro de `.env`, borrá `./opa-gateway-router.jwt`, y recién ahí:

```bash
docker compose up -d --build
```

**Importante:** este paso de Ziti no es opcional, aunque el overlay en sí
sea un experimento acotado a una sola arista — `opa-gateway` depende en
serio de `ziti-router-opa-gateway` (comparte su red vía `network_mode`),
así que sin esto **ni `/public` ni `/sensitive` van a responder**. Es una
tensión real de este diseño: en cuanto el overlay quedó conectado, dejó
de ser "opcional" para pasar a ser parte del camino crítico. Ver
[theory/components/openziti.md](theory/components/openziti.md) para el
porqué del mecanismo, y la sección de abajo para más detalle del overlay.

Esperá a que Keycloak reporte `healthy` (`docker compose ps`) antes de
probar — oauth2-proxy hace *OIDC discovery* al arrancar y falla si Keycloak
no está listo (por eso el `depends_on: condition: service_healthy`).

## Probar

Dos usuarios ya provisionados en el realm (`keycloak/realm-export.json`):

| Usuario | Password  | Grupos                          |
| ------- | --------- | -------------------------------- |
| alice   | alice123  | public-users, sensitive-users    |
| bob     | bob123    | public-users                     |

1. Abrí `http://app.localhost/public` → redirige a Keycloak → logueate
   como **bob** → deberías ver la respuesta de `whoami` (200 OK). El
   `whoami` te muestra los headers que llegaron, incluido
   `X-Auth-Request-Groups: public-users`.
2. Sin cerrar sesión, andá a `http://app.localhost/sensitive` → **403
   Forbidden by policy** (bob no está en `sensitive-users`).
3. Para probar como **alice**, cerrar sesión es en dos pasos: Keycloak
   mantiene su propia sesión SSO además de la cookie de oauth2-proxy, así
   que `http://app.localhost/oauth2/sign_out` solo no alcanza — te
   reautentica en silencio como el mismo usuario. Cerrá también la sesión
   de Keycloak (`http://auth.localhost/realms/zero-trust-poc/protocol/openid-connect/logout`,
   o simplemente usá una ventana/perfil de browser distinto) y entrá como
   alice. Tanto `/public` como `/sensitive` responden 200, siempre que sea
   entre las 6:00 y las 22:00 **UTC** (regla `business_hours` en
   `opa/policies/authz.rego` — usa UTC explícito a propósito; ver el
   comentario ahí para ajustar a tu zona horaria). Fuera de esa ventana,
   hasta alice recibe 403: es la verificación *consciente del contexto* en
   acción, no sólo "¿tenés sesión?".
4. Editá `opa/policies/authz.rego`, cambiá la ventana horaria o el nombre
   del grupo, y volvé a probar — no hace falta reiniciar OPA, corre con
   `--watch` y recarga el archivo automáticamente al guardarlo. Traefik en
   cambio no siempre toma cambios de `traefik/dynamic.yml` en caliente
   (depende del backend de eventos de filesystem del bind mount); si no
   ves el efecto, `docker compose restart traefik`.

Dashboard de Traefik (rutas/middlewares activos): `http://localhost:8081`.
Consola admin de Keycloak: `http://auth.localhost` → `/admin` (`admin` /
`admin`, ver `.env`).

## Overlay de identidad sobre `opa-gateway → opa` (OpenZiti)

Experimento de micro-segmentación por identidad de red (ver
[theory/05-microseg-identity-overlay.md](theory/05-microseg-identity-overlay.md))
sobre una sola arista: `opa` salió de la red compartida `ztna` y sólo es
alcanzable a través de un overlay [OpenZiti](https://openziti.io/) — sin
identidad válida, `opa:8181` no es "acceso denegado", directamente no
resuelve.

**Configurar el overlay (primera vez, o después de un `down -v`):**

```bash
docker compose up -d ziti-controller
docker compose ps ziti-controller   # esperar a que diga "healthy"
./ziti-setup.sh                     # crea configs, service, políticas y el router de opa-gateway
# pegar el JWT que imprime en ZITI_OPA_GATEWAY_ENROLL_TOKEN (.env), borrar ./opa-gateway-router.jwt
docker compose up -d
```

`ziti-setup.sh` corre exactamente los comandos descriptos en
[theory/components/openziti.md](theory/components/openziti.md) — configs
`intercept.v1`/`host.v1`, el service `opa-svc`, las políticas dial/bind,
y la identidad de router para el sidecar de `opa-gateway`. Es idempotente
sólo en el sentido de "para un controller vacío" — si el service u otras
políticas ya existen, va a fallar con un error de nombre duplicado (que
está bien: significa que ya está configurado).

**Verificar que el camino viejo está muerto** (desde cualquier contenedor
de `ztna`, `opa` ya no existe como nombre):

```bash
docker compose exec traefik wget -qO- http://opa:8181/health
# wget: bad address 'opa:8181'
```

**Verificar que el camino nuevo funciona** (llamando directo al
endpoint de `opa-gateway`, ahora sólo alcanzable por el nombre de su
sidecar tproxy — ver por qué en `traefik/dynamic.yml`):

```bash
docker compose exec traefik wget -qO- \
  --header="X-Auth-Request-User: bob" \
  --header="X-Auth-Request-Groups: public-users" \
  --header="X-Forwarded-Method: GET" \
  --header="X-Forwarded-Uri: /public/" \
  http://ziti-router-opa-gateway:4181/authorize -S
# HTTP/1.1 200 OK
```

Consola web de administración de Ziti (ZAC): `http://localhost:1280/zac/`
(`admin` / `admin`, ver `.env`).

**Gotcha de reproducibilidad:** `ziti-router-opa-gateway` se enrola una
única vez contra el controller usando `ZITI_OPA_GATEWAY_ENROLL_TOKEN`
(`.env`) — un JWT de un solo uso que expira. Una vez enrolado, la
identidad queda persistida en el volumen `ziti_router_opa_gateway` y los
reinicios normales (`docker compose restart`, `up -d`) la reusan sin
problema.

- Si hacés `docker compose down -v` (borra volúmenes, incluido el estado
  del controller): volvé a correr `./ziti-setup.sh` desde cero, como en
  "Configurar el overlay" más arriba.
- Si sólo el JWT expiró antes de usarse (el controller sigue teniendo el
  service/políticas configurados, sólo hace falta un token nuevo):

  ```bash
  docker compose exec ziti-controller ziti edge login ziti-controller:1280 -y -u admin -p admin
  docker compose exec ziti-controller ziti edge delete edge-router opa-gateway-router
  docker compose exec ziti-controller ziti edge create edge-router "opa-gateway-router" \
    --jwt-output-file=/home/ziggy/opa-gateway-router.jwt --tunneler-enabled
  docker compose exec ziti-controller ziti edge update identity opa-gateway-router --role-attributes=opa.clients
  docker compose cp ziti-controller:/home/ziggy/opa-gateway-router.jwt ./opa-gateway-router.jwt
  # pegar el contenido en ZITI_OPA_GATEWAY_ENROLL_TOKEN en .env, borrar el archivo
  ```

## Qué NO es este PoC (y cómo extenderlo)

Esto es una prueba de concepto para validar el patrón, no un despliegue
productivo. Cosas explícitamente fuera de alcance, con puntero a cómo
cerrarlas:

- **Sin TLS/mTLS.** Todo corre en HTTP plano dentro de Docker. Para
  producción: TLS en el borde (Traefik + Let's Encrypt o cert interno) y
  mTLS servicio-a-servicio con una CA propia, p. ej.
  [step-ca](https://smallstep.com/docs/step-ca/) emitiendo certificados de
  corta duración por workload — esto agrega el pilar de **identidad de
  carga de trabajo**, no sólo identidad de usuario.
- **Sin postura de dispositivo.** OPA sólo mira usuario/grupo/hora. En un
  ZTA real, `input` incluiría señales del dispositivo (gestionado o no,
  parcheado, con EDR) que normalmente llegan como header/certificado desde
  un agente o desde el propio IdP (Keycloak soporta step-up auth /
  conditional access vía extensiones).
- **Secretos hardcodeados.** `.env` y el `realm-export.json` tienen
  secretos en texto plano a propósito, para que el PoC levante sin pasos
  manuales. En cualquier entorno real: Vault, SOPS, o secrets del
  orquestador — nunca en el repo.
- **Sin observabilidad centralizada.** Traefik y OPA loguean a stdout.
  Para verificación continua real, esos logs (incluidas las decisiones de
  OPA, con `decision_logs`) deberían ir a algo tipo Loki+Grafana o
  Elastic, con alertas sobre denegaciones anómalas.
- **Micro-segmentación de red mínima, parcial.** La mayoría de los
  contenedores todavía comparten la red `ztna` (p. ej. no hay nada que
  impida a `app-sensitive` intentar alcanzar a `oauth2-proxy` a nivel de
  red). Se probó, sobre una sola arista (`opa-gateway → opa`), un overlay
  de identidad completo con [OpenZiti](https://openziti.io/) — ver la
  sección de arriba y [theory/05-microseg-identity-overlay.md](theory/05-microseg-identity-overlay.md).
  Extender ese patrón al resto de las aristas es el paso siguiente
  natural, no algo ya resuelto acá.

## Advertencias de seguridad (PoC, no producción)

- Todos los secretos en este repo (`.env`, `realm-export.json`) son de
  demostración. No los reutilices.
- El dashboard de Traefik corre en modo `insecure` (sin auth) en el puerto
  8081.
- `sslRequired: none` en el realm de Keycloak sólo tiene sentido para
  localhost.
- El controller de Ziti corre con `ZITI_PWD=admin` y publica su consola
  de administración (ZAC) sin restricciones en `localhost:1280`.
- El JWT de enrolamiento del router de `opa-gateway` vive en texto plano
  en `.env` (es de un solo uso y expira, pero no reutilizar el patrón
  fuera de este PoC).
