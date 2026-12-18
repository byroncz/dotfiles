# devkit

Entorno de desarrollo reproducible para proyectos de datos, pensado para que
lo operen agentes de IA con un humano como única compuerta. El host solo
necesita Docker; todo lo demás vive en un contenedor que se reconstruye desde
este repo, y las tareas se gestionan en Notion.

## Instalación en el host

El host necesita bash y Docker Compose. macOS y Linux corren tal cual; en
Windows, con WSL. `devkit awake` solo funciona en macOS (usa `caffeinate`);
`devkit code` abre el navegador con `open` y, donde no existe, imprime la
URL para pegarla a mano.

```sh
curl -fsSL https://raw.githubusercontent.com/byroncz/dotfiles/main/new-project.sh | sh -s -- <proyecto> --version X.Y.Z
devkit up <proyecto>
devkit code <proyecto>
```

El primer comando instala `~/.devkit/bin/devkit` y deja el proyecto listo en
`~/.devkit/<proyecto>/`. El segundo levanta los contenedores y construye la
imagen la primera vez. El tercero abre el editor en el navegador, ya
autenticado con un token por proyecto.

Si el editor responde `403 Forbidden` en vez de abrir, no es que el token se
haya perdido ni que el contenedor falle: la cookie de sesión de
openvscode-server vence a los 7 días sin una carga real de la página (una
pestaña ya abierta no cuenta, sigue por websocket). `devkit code <proyecto>`
vuelve a inyectar el token y renueva la cookie por otros 7 días.

Cada proyecto recibe su propio par de puertos de host (editor y retorno
OAuth), asignado por `new-project.sh` al instalarlo: para verlos, `cat
~/.devkit/<proyecto>/.env`.

El editor VS Code no guarda su sesión (la de GitHub Pull Requests, entre
otras) del lado del servidor: no hay volumen para eso. El shim del proxy le
agrega al editor la clave que necesita para cifrar su almacén de secretos en
el navegador, así que la sesión sobrevive a `devkit recreate` mientras uses
el mismo navegador y el mismo puerto de host; cambiar cualquiera de los dos
la pierde. Tampoco guarda las extensiones: esas vienen en la imagen. La
vista de Extensiones no tiene tienda en vivo: el build baja las extensiones
con la red del host, pero el proxy en vivo del contenedor solo deja pasar lo
que está en `allowlist.base` más `domains` de `.devkit/devkit.toml`, así que
buscar ahí solo muestra el aviso nativo de que no hay galería configurada,
sin botón "Instalar". Para sumar una, corre dentro del contenedor `dk
--declarar extensions ms-python.python`: abre un PR con auto-merge que la
suma a `extensions` de `.devkit/devkit.toml` (se suma a las del template),
sin card ni revisión de agentes. Tras aprobarlo y mergearlo, corre `devkit
recreate <proyecto>` en el host: reconstruye con caché solo la capa de
extensiones, `rebuild` no hace falta. `apt` sigue el mismo camino (`dk
--declarar apt jq`). `domains` (`dk --declarar domains pypi.org`) es la
excepción: el PR sale sin auto-merge y espera a que un humano lo apruebe y lo
mergee, porque la lista blanca es lo que contiene al agente y no puede
ampliarla él mismo. Si una card quedó bloqueada por ese dominio, `devkit proxy
<proyecto> --ref <rama>` en el host lo aplica ya, sin esperar el merge.

## Verificación local: `.devkit/verify.sh`

Qué se verifica dentro del contenedor antes de abrir el PR, y qué se deja a
GitHub Actions, lo decide cada proyecto, no el devkit. La decisión es un
script en el repo del proyecto: `.devkit/verify.sh`.

- `task-submit.sh` lo ejecuta con `bash`, desde la raíz de `/workspace`, antes
  de comitear, a través de `verify-run.sh` y bajo un timeout (ver abajo). Una
  salida distinta de cero detiene la entrega: no comitea, no sube la rama ni
  abre el PR, y muestra la salida del script.
- Si el archivo no existe, no se verifica nada del proyecto y `task-submit.sh`
  lo dice en su salida.
- Un proyecto nuevo no nace sin verificación (DEVKIT-447): al crear su
  `.devkit/devkit.toml`, el arranque deja un `.devkit/verify.sh` por defecto,
  ejecutable y comentado (plantilla `devkit/agents/verify.template.sh`), con
  un `bash -n` sobre los `.sh` del repo y ejemplos comentados de linters y
  pruebas. Desde ese momento es del proyecto: nunca se vuelve a pisar. Un
  proyecto que ya existía no lo recibe solo; debe escribirlo antes de pasar a
  2.0.0.
- Es código del proyecto: se revisa en el diff del PR como cualquier otro.
  `dk --declarar` no lo acepta (solo suma a `extensions`, `domains` y `apt`),
  así que no se puede colar por un PR `<CÓDIGO>-0` sin revisión.
- Va en una ruta fija y no en una clave de `devkit.toml`, para no depender de
  si ese archivo se lee del checkout vivo o de `origin/<rama>`.

### Timeout obligatorio

Un `verify.sh` mal escrito o una red lenta no pueden dejar al agente esperando
sin límite, así que el timeout no es opcional (DEVKIT-449):

- El proyecto declara cuánto tarda su verificación con `verify_timeout =
  <segundos>` en `.devkit/devkit.toml` (un entero positivo; un comentario `#`
  al final de la línea se ignora). Ese número reemplaza el presupuesto de
  tiempo que antes se escribía a mano en cada card.
- Sin la clave rige el valor por defecto del template: 600 s. El template
  también impone un tope, 1800 s, que el proyecto no puede superar: si declara
  más, se usa el tope y la salida lo avisa. Un valor inválido (`0`, negativo,
  decimal, texto) se ignora con aviso y rige el valor por defecto; nunca
  equivale a "sin límite".
- El script corre sin stdin (un prompt no puede quedarse esperando) y todo su
  grupo de procesos bajo el timeout: al vencer, `SIGTERM` y, 10 s después,
  `SIGKILL`. No quedan hijos huérfanos.
- Al vencer, la entrega se detiene (salida 1, sin comitear ni subir nada) con
  una línea `verify-run: TIMEOUT:` que dice el límite, cuánto duró y muestra
  el final de la salida hasta el corte. Una verificación que falló de verdad
  dice `verify.sh falló (salida N tras X s)` y nunca menciona `TIMEOUT`: son
  problemas opuestos (un script que no terminó contra uno que terminó en rojo)
  y se arreglan distinto.
- La herramienta Bash de Claude Code tiene su propio corte (120 s por defecto)
  y daría un error genérico antes que `verify_timeout`. Por eso
  `devkit/agents/settings.json` fija `BASH_MAX_TIMEOUT_MS` en 2100000 ms
  (35 min): el tope de 1800 s, la gracia de 10 s y margen para el `push` y el
  PR. Es solo el techo de lo que el agente puede pedir; las skills
  `task-submit` y `task-fix` piden `timeout: 2100000` únicamente en la llamada
  que corre la verificación. `BASH_DEFAULT_TIMEOUT_MS` no se fija: el resto de
  los comandos conserva el corte de 120 s, para que una operación colgada
  (un `git push`, por ejemplo) muera pronto. `devkit-run.sh --test` comprueba
  que el techo siga por encima del tope de `verify-run.sh` y que no se defina
  un corte por defecto largo.

```toml
[devkit]
verify_timeout = 900   # esta verificación tarda ~12 min; tope del template: 1800
```

`verify-run.sh` es también lo que corre la skill `task-fix`, para que el
mismo límite aplique al corregir un PR.

Ejemplo mínimo, para un proyecto Python con `ruff` y `pytest` (el devkit no
trae Python ni `uv`: el proyecto los instala en `.devkit/setup.sh`, ver la
sección siguiente, o los declara en `apt`):

```sh
#!/usr/bin/env bash
set -e
ruff check .
ruff format --check .
pytest -q
```

## Arranque del proyecto: `.devkit/setup.sh`

El núcleo no sabe de ningún lenguaje. La secuencia completa de un proyecto es:
declara sus paquetes de sistema en `apt`, instala sus herramientas en
`.devkit/setup.sh` y decide qué verifica en `.devkit/verify.sh` (DEVKIT-451).

- `entrypoint.sh` lo ejecuta con `bash` en **cada** arranque del contenedor,
  a través de `setup-run.sh`: después de clonar el workspace y antes de
  lanzar los bucles. Corre como el usuario `dev`, sin `sudo`, desde la raíz de
  `/workspace` y sin stdin.
- No puede instalar paquetes de sistema. Para eso está `apt` de
  `.devkit/devkit.toml`, que necesita root y por eso entra en el build de la
  imagen. `apt` y `setup.sh` conviven: uno pone el sistema, el otro lo que el
  proyecto instala sin privilegios (por ejemplo `uv` y un Python fijado).
- Si el archivo no existe, el arranque sigue sin imprimir nada.
- **Debe ser idempotente.** Como corre en cada arranque, repetirlo no puede
  dañar nada: comprueba antes de instalar (`command -v uv`, `[ -d .venv ]`).
- Va bajo un timeout de 300 s, con el mismo patrón que `verify-run.sh`: sin
  stdin y con todo su grupo de procesos bajo el límite (`SIGTERM` y, 10 s
  después, `SIGKILL`). Un `setup.sh` colgado no puede dejar el contenedor
  sin arrancar. El límite queda por debajo de los 600 s que `devkit shell`
  espera al arranque, para que el humano pueda entrar a arreglarlo.
- Corre con un entorno mínimo (`HOME`, `PATH`, `LANG`, `TZ` y el proxy): no
  hereda `BWS_ACCESS_TOKEN`, `GH_TOKEN` ni `CLAUDE_CODE_OAUTH_TOKEN` en su
  entorno. **Esto es higiene, no aislamiento**: corre con el mismo usuario que
  el arranque, así que puede leer `/run/devkit`, `/run/secrets` y el entorno de
  sus procesos padre (`/proc/<pid>/environ`). Instala solo dependencias fijadas
  en un lockfile con hash: un `postinstall` de `npm ci` o un build de `uv sync`
  de un paquete comprometido vería esos secretos.
- **Un fallo o un timeout no cortan el arranque**: avisa y sigue, al revés que
  `verify.sh`. Un contenedor que no levanta deja al humano sin forma de entrar
  a arreglarlo; un `verify.sh` en rojo solo detiene una entrega, que es
  recuperable. Si el proyecto queda sin sus herramientas, su `verify.sh` lo
  caza en la primera entrega.
- Un proyecto nuevo recibe una plantilla comentada
  (`devkit/agents/setup.template.sh`) junto con su `verify.sh`, y
  `project-init` la commitea con el resto. Un proyecto que ya existía no la
  recibe solo: debe escribirla antes de pasar a 2.0.0 si necesita instalar algo.
- Es código del proyecto: su única revisión es la del diff del PR. `dk
  --declarar` no lo acepta, por la misma razón que `verify.sh`, y aquí pesa
  más: corre en cada arranque sin que nadie lo mire en ese momento.
- Los dominios de descarga (`pypi.org`, `astral.sh`...) deben estar en
  `domains`, o el proxy los rechaza.

Ejemplo, para Python con `uv`:

```sh
#!/usr/bin/env bash
set -eu
command -v uv >/dev/null 2>&1 || curl -LsSf https://astral.sh/uv/install.sh | sh
export PATH="$HOME/.local/bin:$PATH"
uv python install 3.14.7
uv sync
```

## Stack

{{STACK}}

## Comandos

{{COMANDOS}}

## Skills (comandos `/nombre` dentro de `claude`)

{{SKILLS}}

Detalle y convenciones de cada transición:
[`devkit/agents/skills/README.md`](devkit/agents/skills/README.md).

## Integraciones

- **Notion**: centro de tareas (bases Proyectos, Tareas y Documentación). Los
  agentes leen y escriben con el plugin oficial de Notion para Claude Code;
  los scripts bash (`notion.sh`, `task-close.sh`, `task-block.sh`) usan la
  API de Notion con el token del secreto `notion_token`. Identificadores de
  las bases en `.claude/devkit-notion.json`.
- **GitHub**: código, PRs y la compuerta humana (`main` exige PR con una
  aprobación, auto-merge activado). Los agentes actúan con la cuenta máquina
  `byroncz-bot`; su token llega como secreto de Bitwarden (`github_token`).
  Debe ser clásico con `repo` y `workflow`, o fine-grained con Contents,
  Pull requests y Workflows en Read and write sobre los repos de los
  proyectos: sin `workflow`, GitHub rechaza cualquier push que toque
  `.github/workflows/`. Se comprueba con `gh auth status`, que muestra los
  scopes de un token clásico.
- **Bitwarden Secrets Manager**: único lugar de los secretos del proyecto. Un
  token en `~/.devkit/bws-token` del host los trae al arrancar a un `tmpfs`
  que muere con el contenedor.
- **Dropbox**: respaldo continuo de `sandbox.local/`, vía `rclone`. Se
  autoriza una vez con `dropbox-setup.sh`, que genera el secreto
  `rclone_conf_b64`.
- **Open VSX**: registro de extensiones del editor. El template las declara
  en `devkit/vscode/extensions.toml`; un proyecto suma las suyas con
  `extensions` en `.devkit/devkit.toml`, que se declara con `dk --declarar
  extensions <ns.ext[@versión]>` (sin versión resuelve a la más reciente), y
  si un id se repite gana la del proyecto. Todas se resuelven contra Open
  VSX al construir la imagen, nunca desde el editor en vivo: `product.json`
  no trae `extensionsGallery`, así que la vista de Extensiones no ofrece una
  tienda que el proxy no dejaría usar.

## Documentación

Diseño, decisiones y la entrada de cada card: base
[Documentación](https://app.notion.com/p/8670f0a8753a4e798e7aa7ab5a9d207d) de
Notion, proyecto `DEVKIT`. Resumen de este README, para quien no tiene el
repo a mano: entrada
["Stack y comandos del devkit"](https://app.notion.com/p/3d427957d23d81c48debd29c70f68bcd).

Este README se genera con `devkit/scripts/gen-readme.sh` y solo cambia en la
card de release de cada versión; ninguna card ordinaria lo edita (regla
completa en [`AGENTS.md`](AGENTS.md)).
