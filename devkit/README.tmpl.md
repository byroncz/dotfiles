# devkit

Entorno de desarrollo reproducible para proyectos de datos, pensado para que
lo operen agentes de IA con un humano como única compuerta. El host solo
necesita Docker; todo lo demás vive en un contenedor que se reconstruye desde
este repo, y las tareas se gestionan en Notion.

## Instalación en el host

El host necesita bash y Docker Compose. macOS y Linux corren tal cual; en
Windows, con WSL. `devkit awake` solo funciona en macOS (usa `caffeinate`).

```sh
curl -fsSL https://raw.githubusercontent.com/byroncz/dotfiles/main/new-project.sh | sh -s -- <proyecto> --version X.Y.Z
devkit up <proyecto>
devkit shell <proyecto>
```

El primer comando instala `~/.devkit/bin/devkit` y deja el proyecto listo en
`~/.devkit/<proyecto>/`. El segundo levanta los contenedores y construye la
imagen la primera vez. El tercero abre una shell dentro del contenedor.

Cada proyecto recibe su propio puerto de host para el retorno OAuth, asignado
por `new-project.sh` al instalarlo: para verlo, `cat ~/.devkit/<proyecto>/.env`.

Para sumar un paquete de sistema, corre dentro del contenedor `dk --declarar
apt jq`: abre un PR con auto-merge que lo suma a `apt` de
`.devkit/devkit.toml`, sin card ni revisión de agentes. Tras aprobarlo y
mergearlo, corre `devkit recreate <proyecto>` en el host: reconstruye con caché
desde la capa de paquetes, `rebuild` no hace falta. `domains` (`dk --declarar
domains pypi.org`) es la excepción: el PR sale sin auto-merge y espera a que un
humano lo apruebe y lo mergee, porque la lista blanca es lo que contiene al
agente y no puede ampliarla él mismo. Si una card quedó bloqueada por ese
dominio, `devkit proxy <proyecto> --ref <rama>` en el host lo aplica ya, sin
esperar el merge.

## Retomar una card bloqueada con PR abierto

Al bloquear, `task-block.sh` deja en el PR un comentario con el marcador
`devkit-block`, y el bucle no toca ese PR hasta que alguien lo levante. El
comentario dice cuál de estas dos vías aplica.

Si el PR está en borrador (por ejemplo, porque CI no quedó en verde al
entregar), el bucle no lee sus comentarios: escribe en la card qué hacer,
muévela a En progreso y relanza con `dk task-start <Clave>`. Al volver a
entregar, `task-submit` publica `devkit-resume` y, con CI en verde, marca el PR
listo.

Si el PR está listo para revisión:

1. Mueve la card a Revisión automática y comenta en el PR qué hacer, en
   cualquier orden. El bucle lanza `task-fix` con tu comentario en el sondeo
   siguiente (cada 2 min) y después sigue el ciclo. Vale también si la card se
   bloqueó antes del primer informe de `pr-review`; si solo quieres que se
   revise, escríbelo así.
2. Lo que levanta el bloqueo es el comentario, no mover la card. Si la mueves y
   no comentas, `dk --estado` muestra "esperando comentario en el PR".
3. Comenta en la conversación del PR: el bucle no lee los comentarios de línea
   sobre el diff.

Si el bloqueo te pide mover la card a En progreso y relanzar `dk task-start`
(por ejemplo, un dominio nuevo), no hace falta comentar: al volver a entregar,
`task-submit` publica `devkit-resume` y el PR vuelve al ciclo.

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
  `dk --declarar` no lo acepta (solo suma a `domains` y `apt`),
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
  lanzar los bucles. Corre como el usuario `devsetup`, sin `sudo`, desde la
  raíz de `/workspace` y sin stdin.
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
- **Está aislado de los secretos** (DEVKIT-452): `devsetup` no puede leer
  `/run/devkit`, `/run/secrets`, el HOME de `dev` ni el entorno de los procesos
  del arranque (`/proc/<pid>/environ`), y tampoco hereda sus tokens. Así, un
  `postinstall` de `npm ci` o un build de `uv sync` de un paquete comprometido
  no los ve. Si la imagen no puede garantizarlo, `setup.sh` no corre y el
  arranque lo avisa.
- Al terminar se mata todo proceso que `setup.sh` haya dejado en segundo plano:
  no sirve para arrancar un servicio.
- El aislamiento cubre la instalación, no lo instalado: las dependencias las
  ejecuta después `dev` (en `verify.sh`, por ejemplo), con los secretos a su
  alcance. Instala solo lo fijado en un lockfile con hash.
- Escribe en el workspace, salvo `.git`, `.claude`, `.devkit`, `.vscode`,
  `.mcp.json`, `CLAUDE.md`, `CLAUDE.local.md` y `AGENTS.md` de la raíz, que
  deciden qué ejecuta `dev`: si crea alguno, se borra al terminar y el arranque
  lo avisa. Por eso un `setup.sh` no puede, por ejemplo, instalar hooks de git.
  Tampoco renombra ni borra lo que `dev` ya tenía en la raíz: usa comandos que
  no reescriban el lockfile (`npm ci`, `uv sync --locked`) y, si existe un
  `.venv` anterior, bórralo una vez.
- Su HOME es `/home/devsetup`. `dev` ve lo instalado en
  `/home/devsetup/.local/bin` (al final de su `PATH`); lo que dependa de un rc
  de shell o del HOME de `dev` no llega a la sesión.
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
uv sync --locked
```

## Stack

{{STACK}}

## Comandos

{{COMANDOS}}

## Skills (comandos `/nombre` dentro de `claude`)

{{SKILLS}}

Detalle y convenciones de cada transición:
[`devkit/agents/skills/README.md`](devkit/agents/skills/README.md).

## Permisos de las skills headless

El bucle y `dk` corren cada skill con `claude -p`: nadie puede aprobar un
permiso, así que un comando fuera del perfil se rechaza al instante y el
agente sigue. La lista completa está en `perfil_de` (`devkit-run.sh`) más
`devkit/agents/settings.json`.

| Skill | Qué tiene preaprobado |
|---|---|
| `pr-review` | Leer y buscar archivos, Notion, `gh pr`, `gh api`, `gh run list`, `gh run view`, `git diff`/`log`/`show`, `review-prep.sh`, `review-publish.sh`, `notion.sh` y, sobre el worktree del PR, `git -C`, `bash -n` y `--check`. `ruff` y `pytest` vienen de `settings.json`. No ejecuta autopruebas: lee el resultado de CI. Sin `Edit`, `Write`, `commit` ni `push` |
| `task-document` | Lo mismo que `pr-review`, sin `gh run` ni el worktree |
| `task-start`, `task-fix`, `task-submit`, `epic-plan` | `Bash`, `Read`, `Edit`, `Write` y Notion, menos lo que niegan `settings.json` (`deny`) y `pr-guard.sh` |

## Tope de tiempo

- Cada comprobación mecánica de `pr-review` (`ruff`, `pytest`) corre bajo
  `DEVKIT_REVIEW_CHECK_TIMEOUT` (900 s). La que lo vence queda
  `No verificado (humano)` en el informe.
- Si el repo tiene un workflow de `pull_request`, `pr-review` espera a CI hasta
  `DEVKIT_REVIEW_CI_TIMEOUT` (1200 s). CI sin checks tras
  `DEVKIT_REVIEW_CI_GRACIA` (180 s), sin terminar o en rojo es `Falla`.
- En ese repo, `task-submit` abre el PR en borrador y espera a CI hasta
  `DEVKIT_CI_TIMEOUT` (1200 s): solo en verde lo marca listo para revisión.
  Esa espera consume el tope de la skill (siguiente viñeta): con los máximos,
  verificación (1800 s) más CI (1200 s) dejan 600 s para implementar. Un
  proyecto con CI lento debe subir `DEVKIT_WATCH_SKILL_KILL` en su `devkit.env`
  y correr `devkit recreate`.
- Una skill entera se mata a los `DEVKIT_WATCH_SKILL_KILL` segundos (3600). Se
  reintenta una vez; si vuelve a morir, la card pasa a Bloqueada con el motivo.
- Si el corte dejó cambios sin commit en la rama de la card, quedan en un
  commit `wip(<Clave>): ...`. Lo crea el siguiente `task-start` de esa card o,
  si el cortado fue un `task-fix`, se crea antes de reintentarlo.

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
## Documentación

Diseño, decisiones y la entrada de cada card: base
[Documentación](https://app.notion.com/p/8670f0a8753a4e798e7aa7ab5a9d207d) de
Notion, proyecto `DEVKIT`. Resumen de este README, para quien no tiene el
repo a mano: entrada
["Stack y comandos del devkit"](https://app.notion.com/p/3d427957d23d81c48debd29c70f68bcd).

Este README se genera con `devkit/scripts/gen-readme.sh`, nunca a mano: la
card que cambia una de sus fuentes lo regenera en el mismo PR, y el CI lo
comprueba (regla completa en [`AGENTS.md`](AGENTS.md)).
