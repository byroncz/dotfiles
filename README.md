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

| Herramienta | Para qué se usa aquí | Versión |
|---|---|---|
| Docker + Compose | Única dependencia del host. Dos contenedores por proyecto: `dev` (trabajo, sin salida directa) y `proxy` (única salida, con lista blanca). | — |
| Debian | Imagen base sin lenguaje. Usuario `dev` sin `sudo`. | debian:trixie-slim |
| tinyproxy | Proxy de salida con lista blanca de dominios (`allowlist.base` más `domains` de `.devkit/devkit.toml`). | alpine 3.22 |
| zsh + starship | Shell y prompt de una sola línea: proyecto, rama, cambios, agentes vivos y alarmas. | starship 1.24.2 |
| Claude Code | Agente principal. Lee `AGENTS.md`, ejecuta las skills, abre PRs y actualiza Notion. | — |
| Codex | Segundo agente, preparado pero no instalado: mismo `AGENTS.md` y skills. | — |
| GitHub + gh | Código, PRs y la compuerta humana: `main` exige PR con una aprobación; auto-merge activado. | gh 2.100.0 |
| Git | Una rama por card, Conventional Commits con la Clave como ámbito. | — |
| Notion | Centro de tareas: bases Proyectos, Tareas y Documentación. | — |
| Bitwarden Secrets Manager | Único lugar de los secretos del proyecto. | bws 2.1.0 |
| Terminal del host | cualquier terminal con bash; ahí corre el comando `devkit`. | — |

## Comandos

### En el host: `devkit`

| Comando | Qué hace |
|---|---|
| `devkit up <proyecto>` | Levanta los contenedores (construye la imagen si falta). Antes de actuar muestra la lista de `domains`/`apt` que ya hay en `.env` y va a usar compose (no la sincroniza: eso solo lo hace recrear) y dice de qué `origin/<rama>` saldrían al recrear. `/workspace` es un volumen y se conserva. |
| `devkit shell <proyecto>` | Espera el arranque, hasta 10 min mostrando el avance, y abre una shell dentro del contenedor. Úsalo para el trabajo del día a día, depurar o correr un comando suelto. |
| `devkit stop <proyecto>` | Detiene sin perder nada. |
| `devkit down <proyecto>` | Destruye el contenedor. `/workspace` es un volumen y se conserva, con lo no commiteado incluido. |
| `devkit recreate <proyecto>` | Recrea los contenedores, reconstruyendo solo las capas que cambiaron. Úsalo tras tocar `.devkit/devkit.toml` o, en modo dev, el propio `devkit/`. Se niega si hay un agente en curso; `--force` salta la guarda. `/workspace` es un volumen por proyecto y sobrevive, así que no trae lo último de `origin`: en modo dev, haz `git pull` antes. `domains` y `apt` salen de `origin/<rama>`, y avisa si el `.devkit/devkit.toml` del contenedor difiere. Si el contenedor aún no monta el volumen (primer recrear tras actualizar `compose.yaml`), lo no commiteado se pierde y lo dice antes de confirmar. |
| `devkit rebuild <proyecto>` | Reconstruye las imágenes desde cero y recrea. Úsalo cuando cambies el Dockerfile o sospeches que la imagen quedó corrupta; `recreate` no alcanza. Sumar un dominio o un paquete apt no lo necesita: se declara con `dk --declarar` y basta `recreate`. Misma guarda de agentes en curso y mismo aviso de `.devkit/devkit.toml` que `recreate`. |
| `devkit update <proyecto>` | Sube a la versión de template que pide `.devkit/devkit.toml`. También recrea el contenedor (mismo aviso que `recreate` si el toml vivo difiere del de `origin/<rama>`) y, si quedó desincronizado, refresca el propio comando `devkit` del host a esa versión. |
| `devkit reset-workspace <proyecto>` | Vacía el volumen de `/workspace` y el arranque vuelve a clonar desde `origin/<rama>`. Úsalo cuando el workspace quedó roto (rama equivocada, merge a medias, basura). Destructivo: lista lo que se pierde y pide "si". Se niega si hay un agente vivo o una card En progreso; `--force` solo salta lo que no se pueda comprobar (contenedor apagado o workspace roto). |
| `devkit logs <proyecto>` | Arranque y bucles del contenedor. |
| `devkit net-open <proyecto>` | Red abierta en esta sesión, solo para depurar. |
| `devkit proxy <proyecto> [--ref <rama>]` | Aplica al proxy los `domains` de una rama (o del checkout actual, sin `--ref`) unidos con los de `main`, sin esperar el merge; recrea solo el proxy. Úsalo cuando una card bloqueada pida un dominio nuevo. |
| `devkit awake <proyecto>` | Solo macOS: evita que el host se suspenda mientras el contenedor esté vivo (`caffeinate`); en otro host avisa y no hace nada. Úsalo antes de un lanzamiento largo sin supervisión. |
| `devkit ls` | Lista los proyectos instanciados. |

### Dentro del contenedor

| Comando | Qué hace |
|---|---|
| `claude` | Abre Claude Code en el workspace. |
| `devkit-net-denied` | Lista los dominios que el proxy rechazó recientemente. Úsalo cuando una conexión falle con "connection refused", para saber qué dominio falta en la lista blanca. |
| `g` | Alias de `git`. |
| `gs` | Alias de `git status -sb`. |
| `gl` | Alias de `git log` gráfico. |
| `ll` | Alias de `ls -lah`. |
| `c` | Alias de `clear`. |
| `dk <skill> <Clave>` | Lanza una skill en segundo plano y se queda mostrando su avance hasta que termina. Úsalo para lanzar cualquier skill a mano, fuera del ciclo automático del bucle. Alias largo: `devkit-run`, mismo script y mismos argumentos; los agentes lo invocan así. |
| `dk --estado [--foto]` | En una terminal se refresca cada 3 s hasta Ctrl-C (`--seguir` sigue aceptado como sinónimo); `--foto` (o sin tty, por ejemplo en un pipe) imprime una sola vez. Muestra todos los agentes del contenedor; Ctrl-C cierra solo el monitor. La columna PR muestra `#<número>`: en una terminal que soporte hipervínculos se abre con Ctrl/Cmd+clic. ESTADO se colorea: en curso y Lista para merge en verde y negrita, terminó en verde, Mergeado en morado y negrita, la bloqueada de un veredicto de pr-review en rojo y negrita, error/bloqueada genérica en rojo, no arrancó/no lanzó en gris y el resto en ámbar. `sin auto-merge` (ámbar) es un PR aprobado y mergeable sin auto-merge: nadie lo va a mergear; corre `gh pr merge <número> --auto --squash` o usa el botón del PR. La fila "(en espera)" dice en DETALLE por qué el bucle no toma la siguiente card: "workspace sucio: ..." u "otro agente: ..." (leído de watch.log, donde `watch.sh` lo avisa una sola vez, hasta que la cola lanza una card o el bucle reinicia), "modo pausa: ..." o "modo alto: ..." (leído del modo actual) en vez de "cola vacía"; si no hay nada que tomar y lo que falta es el merge de una card en Lista para merge, dice "cola detenida: esperando aprobación de <Clave>"; si nada en Lista es ejecutable dice cuántas hay retenidas por dependencia o excluidas por filtro ("cola vacía: 2 retenidas por dependencia (ver dk --cola)"); si el bucle está parado dice "bucle parado". Un PR abierto, no borrador, cuyo título no trae la Clave (`<Clave> ...` o `feat|fix|chore(<Clave>): ...`) sale como fila propia con ESTADO "sin Clave" en ámbar, su número en PR y el título en DETALLE: el bucle no lo toca hasta que se renombre. |
| `dk --tablero [--foto]` | En una terminal se refresca cada 30 s hasta Ctrl-C (`--seguir` sigue aceptado como sinónimo); `--foto` (o sin tty) imprime una sola vez. Muestra las cards activas del proyecto en una tabla. Úsalo para ver de un vistazo qué card está en progreso o bloqueada. En progreso y Revisión automática se pintan del mismo verde y negrita que "en curso" en `dk --estado`; la columna PR abre el PR igual que ahí. |
| `dk --cola` | Muestra las primeras diez cards de la cola, en el orden en que el bucle las va a tomar. Úsalo para ver qué sigue antes de que arranque. Muestra la cola aunque esté detenida esperando una aprobación. Debajo muestra, en «Por planificar», las Épicas en Lista sin hijas que esperan `epic-plan` (una Épica recién editada espera un periodo de gracia, 5 min, antes de planificarse sola, y mientras tanto dice `(gracia: faltan N min)`), y lista las cards en Lista que no corren: las retenidas por dependencia, con la Clave y el Estado de cada una que falta, y las excluidas, con el dato que les falta (Nivel, Agente, Padre o, en una Épica, Criterios de aceptación). |
| `dk --declarar <clave> <valor>...` | Formas: `dk --declarar domains pypi.org files.pythonhosted.org`, `dk --declarar apt jq`. Abre el PR `<CÓDIGO>-0`, sin card ni agentes, que suma el valor a `.devkit/devkit.toml`; `apt` lleva auto-merge, `domains` no: espera a que un humano lo apruebe y lo mergee. Tras el merge, `devkit recreate <proyecto>` en el host; si una card quedó bloqueada por el dominio, `devkit proxy <proyecto> --ref <rama>` lo aplica sin esperar. |
| `dk --restaurar-claude` | Sobrescribe las credenciales de Claude del volumen con el último respaldo de GCS, previa confirmación; las anteriores quedan con sufijo `.antes-de-restaurar`. Úsalo para recuperar una sesión rota: en un volumen nuevo el arranque ya restaura solo. Cierra antes las sesiones de Claude abiertas. |
| `dk --agentes-vivos` | Lista PID, Clave y paso de cada agente en curso en el contenedor, o dice que no hay ninguno. Úsalo antes de un `devkit recreate`/`devkit rebuild` a mano. |
| `dk --ocioso` | Dice en una línea si la máquina se puede apagar. Sale con 0 si está ociosa (sin agentes vivos, sin cards en vuelo, cola vacía y ningún PR por atender), 1 si hay trabajo (un PR con una acción pendiente del bucle cuenta como trabajo) y 2 si no lo pudo saber; solo un 0 autoriza apagar. No mueve ninguna card. |
| `dk --pausa` | Pone el interruptor en pausa: el bucle deja de tomar cards nuevas de la cola cuando la obedezca; un lanzamiento manual sigue permitido. |
| `dk --alto` | Pone el interruptor en alto: el bucle se detiene del todo cuando la obedezca y un lanzamiento manual se rechaza. Úsalo antes de una intervención que no debe cruzarse con ningún agente. |
| `dk --reanudar` | Vuelve el interruptor al modo trabajo. |
| `dk pr-review <N>` | Revisa el PR número `<N>` como revisor independiente y publica el veredicto. Úsalo para forzar una revisión sin esperar al bucle. |
| `dk task-fix <N>` | Corrige el PR número `<N>` según los hallazgos de la última revisión. Úsalo para forzar una corrección sin esperar al bucle. |
| `dk --otros-agentes` | Dice si otro agente ya ocupa el workspace. |
| `dk task-close <Clave> [PR]` | Cierra una card con el PR mergeado, en bash. |
| `dk task-block <Clave> <motivo>` | Bloquea una card con un motivo, en bash. |

### Scripts de `devkit/scripts/`

| Comando | Qué hace |
|---|---|
| `gen-stack.sh` | Genera la tabla Stack del README. |
| `gen-readme.sh` | Genera y verifica `README.md` completo desde la plantilla. |
| `devkit-run.sh` | Único punto de lanzamiento de una skill (ver `devkit-run` más arriba). |
| `watch.sh` | Bucle que revisa PRs abiertos y cierra los mergeados, lanzando la skill que toca. |
| `watch-test.sh` | Prueba `watch.sh` sin GitHub y sin gastar cuota. |
| `notion.sh` | Cliente de la API de Notion para bash: leer y escribir cards y Documentación. |
| `doc-repair.sh [--seco] <código>...` | Repara las entradas de Documentación que quedaron con el Markdown literal (antes de DEVKIT-403): formato en línea y tablas. Una segunda pasada no cambia nada. Trae autoprueba con `--test`. |
| `task-close.sh <Clave> [PR]` | Cierra una card mergeada: `Estado` a `Hecha` y marcador en el PR. Úsalo tras mergear a mano, cuando el bucle no la alcanzó a cerrar solo. |
| `task-block.sh <Clave> <motivo>` | Bloquea una card y anota el motivo. Úsalo cuando falte algo del humano y no puedas seguir sin preguntar. |
| `claude-respaldo.sh <subir o restaurar>` | Respalda en GCS las credenciales de Claude (`subir`, lo hace `task-close.sh`) o repone las que falten en el volumen (`restaurar`, lo hace el arranque). Fuera de la VM de GCP avisa y sale sin tocar nada. Trae autoprueba con `--test`. |
| `declarar.sh <clave> <valor>...` | Abre el PR `<CÓDIGO>-0` que suma valores a `domains` o `apt` (lo que invoca `dk --declarar`); trae su propia autoprueba con `--test`. |
| `cola.sh [--lista]` | Imprime la Clave de la siguiente card de la cola (nada si hay una en desarrollo o en revisión; una en Lista para merge frena solo a las que dependen de ella), o con `--lista`, las primeras diez. |
| `prompt-status.sh` | Arma la línea dinámica del prompt de starship. |
| `slugify.sh` | Convierte un texto libre en el slug de una rama. |
| `image-drift.sh` | Lista qué del template solo entra por imagen y ya no coincide con ella. |
| `agents-sync.sh` | Funde el `AGENTS.md` de un proyecto con la plantilla destino. |
| `pr-guard.sh` | Hook que bloquea aprobar o mergear un PR, o exponer un token, desde `claude -p`. |

## Skills (comandos `/nombre` dentro de `claude`)

| Skill | Qué hace |
|---|---|
| `/project-init` | Registra un proyecto nuevo en Notion: fila en Proyectos y vistas filtradas de Tareas y Documentación en su página. Úsala una vez, al instanciar un proyecto con new-project.sh. Argumentos: código corto y URL del repo; el nombre se toma de AGENTS.md. |
| `/epic-plan` | Descompone una Épica aprobada (en Lista) en Tareas hijas ordenadas (de dos a ocho, sin relleno), las deja en Lista, publica el desglose como comentario; el bucle toma la primera. Si el diseño da un solo cambio, no crea hijas: convierte la Épica en Tarea, la deja en Lista y lo explica en un comentario. Si da más de ocho hijas, parte la Épica: la original sigue y lo que sobra va a una Épica nueva en Por refinar; si no se puede partir limpio, bloquea. Úsala cuando el humano mueva una Épica a Lista o pida planificarla. Argumento: la Clave de la Épica, por ejemplo DEVKIT-1. |
| `/task-create` | Crea una o varias cards en Notion en estado Por refinar para el proyecto actual, con la plantilla de objetivo, criterios de aceptación y notas. Úsala cuando el humano pida registrar trabajo pendiente o cuando descubras una necesidad fuera del alcance de la card activa. |
| `/task-start` | Toma una card en Lista, la pasa a En progreso, crea su rama desde main y registra la URL de la rama y un comentario con el plan. Úsala para empezar a trabajar una card. Argumento opcional: la Clave; sin argumento toma la siguiente hija libre del proyecto. |
| `/task-submit` | Entrega para revisión el trabajo de una card en progreso: verifica, sube la rama, abre el PR con auto-merge, registra la URL del PR y pasa la card a Revisión automática. No emite veredicto; quien revisa es pr-review, en otro proceso. Si la rama no tiene commits ni cambios, sale sin correr nada y remite a task-start para reanudarla. Úsala cuando los criterios de aceptación se cumplan o cuando el humano pida abrir el PR. Argumento opcional: la Clave; por defecto la card de la rama actual. |
| `/pr-review` | Revisa un PR como revisor independiente del autor. Comprueba cada criterio de aceptación de la card ejecutando algo, lee el diff de forma adversarial, publica el informe en el PR con el marcador devkit-review y, según el veredicto, mueve la card a Lista para merge y pide review al humano, o la deja en Revisión automática, o en Bloqueada si un criterio quedó sin verificar por permisos. La lanza el bucle del contenedor en modo headless, o el humano. Argumento: número de PR. |
| `/pr-verify` | Verifica un PR cuya card está en Lista para merge, antes de que el humano lo apruebe. Comprueba cada criterio de aceptación contra el código del head, rehace cada hallazgo de pr-review, corre la suite afectada con una mutación y publica un veredicto como comentario del PR con el marcador devkit-verify. No aprueba ni mezcla, la firma es del humano. La lanza el humano. Argumento: número de PR. |
| `/task-fix` | Corrige un PR dentro del ciclo automático. Lee el bloque devkit-findings del último informe de pr-review con veredicto CAMBIOS, o el comentario del humano sobre una card en Lista para merge, aplica los cambios en la rama de la card, hace push, responde en el PR con una línea por hallazgo y deja la card en Revisión automática, o en Lista para merge si no hubo commits y el último informe de ese head es OK. La lanza el bucle del contenedor en modo headless, o el humano. Argumento: la Clave; opcionalmente el texto de un comentario humano. |
| `/task-document` | Escribe la entrada de Documentación en los dos casos que necesitan criterio: una entrada "decisión" (la card cambió una decisión de diseño, marcada con "Tipo: decisión" en el cuerpo del PR) o la entrada consolidada de una Épica. La entrada "cambio" de una card ordinaria la escribe devkit/scripts/task-document.sh, sin agente (DEVKIT-92). watch.sh te lanza si el PR trae esa marca, o para una Épica Hecha que sigue sin entrada; task-close.sh, para una Épica o para un PR con la marca que se cerró sin entrada. Argumentos: la Clave; opcionalmente el número de PR. |
| `/project-status` | Reconcilia Notion con GitHub y resume el estado del proyecto: cierra cards en Revisión automática o Lista para merge cuyo PR ya se mergeó, señala cards huérfanas o inactivas y dice cuál es la siguiente card libre. Úsala al abrir la sesión en el proyecto o en cualquier momento en que el humano pregunte "en qué vamos". |
| `/template-update` | Sube la versión del template devkit que usa este proyecto: cambia `template` en devkit.toml, actualiza la fila del proyecto en Notion y explica qué cambia según las notas de la release. Úsala cuando el arranque avise de una versión nueva o el humano lo pida. Argumento: la versión destino, por ejemplo 1.4.0. |
| `/template-propagate` | Desde el proyecto DEVKIT, abre un PR de actualización de template en cada proyecto registrado en Notion que esté por debajo de la última etiqueta. Úsala después de publicar una etiqueta nueva de dotfiles. Sin argumentos. |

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
