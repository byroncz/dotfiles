#!/usr/bin/env bash
# Bucle del contenedor. Cada 2 min mira los PRs cuyo título empieza por una
# Clave del proyecto (CODIGO-n), o es `tipo(CODIGO-n): ...`, y lanza la skill
# que toca, en modo headless:
#
#   PR abierto, head sin marcador devkit-review            -> pr-review
#   último marcador CAMBIOS para el head, sin respuesta     -> task-fix
#   último marcador CAMBIOS para el head, respuesta sin push -> pr-review de nuevo
#   último marcador OK y comentario humano posterior        -> task-fix "<texto>"
#   último marcador OK para el head, sin devkit-doc del head -> task-document.sh
#                                                                (o la skill, si el PR trae "Tipo: decisión")
#   último marcador OK para el head                         -> cola.sh
#   3 ciclos respondidos y CAMBIOS otra vez en el head      -> task-block.sh
#   PR mergeado, sin marcador devkit-closed                 -> task-close.sh
#   sin PR: Épica en Lista sin hijas (cola.sh --planificar) -> epic-plan
#   sin PR: la misma Épica tras DEVKIT_WATCH_PLAN_INTENTOS   -> task-block.sh
#   sin PR: Tarea En progreso sin nadie encima (--varada)   -> task-start (retoma, DEVKIT-551)
#   sin PR: la misma Tarea tras DEVKIT_WATCH_RETOMAR_INTENTOS -> task-block.sh
#   sin PR: Épica Hecha sin entrada de Documentación        -> task-document
#
# PR marcado draft en GitHub                                -> nada (DEVKIT-250)
# título sin Clave reconocible (no draft, no -0)            -> nada, un aviso en watch.log (DEVKIT-273)
# mergeable=CONFLICTING en GitHub (con main)                -> task-fix "mezcla origin/main..."
#                                                                (DEVKIT-262, antes que cualquier otra
#                                                                salvo bloqueado)
# aprobado y mergeable sin auto-merge (DEVKIT-274)          -> no lanza nada:
#                                                                avisa una vez por head
#
# Un PR en conflicto con main (DEVKIT-262) es un caso del ciclo automático, no
# un silencio: aprobado y "Lista para merge" en la card, pero GitHub lo
# mantiene `dirty` y el auto-merge nunca dispara. `procesar_pr` pide
# `mergeable` junto con el resto del JSON del PR; `decide` lo traduce en la
# acción `mezclar`, con prioridad sobre cualquier otra salvo un bloqueo ya
# vigente -no importa en qué punto del ciclo (revisar, fix, documentar) esté
# el PR, un conflicto contra main hay que resolverlo primero-. `mezclar`
# lanza `task-fix` con un texto fijo (`MEZCLAR_TEXTO`, más abajo): mezcla
# `origin/main` con un commit de merge, resuelve conservando ambos lados,
# corre las pruebas y empuja. `GitHub` tarda un momento en calcular
# `mergeable` tras un push (`UNKNOWN`): se trata como si no hubiera
# conflicto y la siguiente vuelta lo vuelve a consultar, cuando GitHub ya
# haya terminado el cálculo.
#
# Un PR draft queda fuera de esta tabla por completo, sin importar qué
# marcadores traiga: es la señal estándar de "todavía no" y GitHub tampoco lo
# deja mergear. `pasada` y `procesar_pr` lo detectan con `isDraft` (del mismo
# `gh pr list`/`gh pr view` que ya hacían) y `atender_draft` corta antes de
# llamar a `decide`: ni revisa, ni corrige, ni documenta, ni bloquea, y no
# toca la card. Al dejar de ser draft (`gh pr ready`), la siguiente pasada lo
# toma como un head cualquiera sin informe. Ver `atender_draft`, más abajo.
#
# Una card en `Lista para merge` retiene solo a las que dependen de ella
# (DEVKIT-474): cola.sh las entrega cuando queda `Hecha`, y el resto sigue
# corriendo mientras tanto. Se llama al merge
# (`task-close.sh`), tras el OK del revisor y, desde DEVKIT-120, en cada
# pasada del sondeo sin nada en curso, así que cualquier card libre en Lista
# arranca sola, no solo las hijas de una Épica en curso: `lanzar_cola`, más
# abajo, es el punto del bucle que lo hace. Es idempotente (la guarda de "algo en curso"
# vive dentro de cola.sh), así que repetirlo tras un rebuild, o dos pasadas
# seguidas, no lanza nada dos veces.
#
# En ese mismo punto, antes de pedir una Tarea, se pregunta a
# `cola.sh --planificar` qué Épica en Lista no tiene hijas y se lanza
# `epic-plan` sobre ella (DEVKIT-517): sus hijas van primero en la cola, así que
# tomar antes una Tarea gastaría la reserva de Backlog. Si termina sin crear
# hijas, se relanza hasta `DEVKIT_WATCH_PLAN_INTENTOS` veces (2 por defecto) y
# después se bloquea la Épica (DEVKIT-519); las que no tienen Criterios de
# aceptación solo dejan un aviso en watch.log. Ver `planificar_epica`.
#
# El bucle también lanza `task-start` para retomar una card varada (DEVKIT-551):
# una `En progreso` sin PR y sin agente, por ejemplo tras la expulsión de una VM
# Spot, que detendría la cola entera. Cuando la cola no entrega nada, pregunta
# lo mismo que `--varada`; si la card sigue `varada` durante
# `DEVKIT_WATCH_RETOMAR_ESPERA` segundos (600 por defecto; `0` no espera), la
# relanza y task-begin.sh la reanuda sobre su rama. Tras
# `DEVKIT_WATCH_RETOMAR_INTENTOS` retomas (2 por defecto) sin entregar, bloquea
# la card (DEVKIT-552). La cuenta vive en `.devkit/retomas.local` del workspace
# para que sobreviva a un reinicio. Ver `retomar_varada`.
#
# Antes de eso, cada pasada también corre `arrastrar_hijas` (DEVKIT-121): una
# Épica en Lista o En progreso con hijas en Backlog -creadas a mano, o antes
# de aprobar la Épica- las pasa a Lista, así cola.sh ya las ve en esa misma
# vuelta. Una hija con Criterios de aceptación pendientes de definir no se
# mueve; el comentario que deja en la Épica dice qué se movió y qué quedó.
#
# task-block.sh y task-close.sh son bash contra la API de Notion (DEVKIT-55),
# no skills: no gastan modelo ni esperan el candado de `claude -p`. Los PRs
# mergeados los atiende un segundo bucle, cada DEVKIT_WATCH_MERGED_INTERVAL
# segundos (30 por defecto), para que una card quede cerrada y la siguiente
# hija lanzada en menos de un minuto desde el merge, en vez de esperar el
# intervalo del bucle principal y la skill que esté corriendo.
#
# Decisión inmediata (DEVKIT-108): `procesar_pr` no lanza una sola skill por
# vuelta, encadena. Apenas `run_skill` termina una skill lanzada por el
# bucle sobre un PR (pr-review, task-fix, el task-document agente), vuelve a
# consultar `decide` sobre ese mismo PR ahí mismo, sin dormir: un CAMBIOS
# lanza task-fix, una respuesta sin push lanza pr-review otra vez, un OK
# dispara task-document.sh y lanzar_cola, todo en la misma pasada. La cadena
# solo para cuando `decide` repite la misma tupla que la vuelta anterior (ya
# no hay nada nuevo que lanzar, `launched` lo confirma) o llega a un estado
# terminal (nada, bloqueado). Antes, cada transición del ciclo esperaba el
# resto del intervalo completo aunque la skill hubiera terminado en
# segundos (evidencia del PR 75/DEVKIT-78: informe CAMBIOS a las 11:40:05,
# task-fix lanzado a las 11:45:14, con `DEVKIT_WATCH_INTERVAL` en 300).
#
# El estado del ciclo vive en GitHub, en los marcadores de reviews y
# comentarios del PR (<!-- devkit-review -->, <!-- devkit-fix -->,
# <!-- devkit-doc -->, <!-- devkit-block -->, <!-- devkit-resume -->,
# <!-- devkit-closed -->): un rebuild no lo pierde.
# /run/devkit/launched (tmpfs) solo evita relanzar lo mismo dentro de una vida
# del contenedor; cada skill es idempotente, así que repetir tras un rebuild no
# daña, pero cuesta dinero y tiempo: por eso el cierre también deja marcador.
#
# Si un `claude -p` muere porque se agotó la cuota de la suscripción, el bucle
# lo anota, espera a que la ventana se reinicie y relanza la misma skill con el
# mismo prompt, en segundo plano. Ver "Cuota agotada" más abajo.
#
# Si en cambio muere por un error transitorio del proveedor antes de que el
# agente alcance a trabajar -529 Overloaded, otro 5xx, "overloaded" o
# timeout, con turnos <= 1 y costo = 0 en la respuesta-, el bucle reintenta
# hasta tres veces con espera creciente (2, 5 y 15 min) y, a diferencia de la
# cuota, no deja el sha marcado como lanzado mientras reintenta: la
# ejecución no llegó a trabajar de verdad. Al cuarto fallo seguido deja la
# ALARMA de siempre y no reintenta más (DEVKIT-124: un 529 en el turno 1
# dejaba la card en Revisión automática sin que nadie la retomara). Ver
# "Error transitorio de la API" más abajo.
#
# /run/devkit/poke: `task-submit.sh`, `review-publish.sh` y `devkit-run.sh
# --worker` lo tocan (`touch`) como último paso de cualquier lanzamiento
# humano (task-fix ya lo hacía a mano, en el paso final de su SKILL.md). Con
# la decisión inmediata de arriba, un pr-review o task-fix que lanza el
# propio bucle (`--sync`) ya no necesita poke: `procesar_pr` reacciona sin
# dormir. Poke sigue haciendo falta para lo que el bucle no ve venir: un
# `pr-review`/`task-fix` que corre el humano a mano con `devkit-run`, fuera
# del ciclo automático. El bucle duerme en tramos de 5 s y sale antes si el
# archivo aparece; al despertar lo borra y sigue con la consulta a GitHub.
# Quien lo toca no decide nada, solo adelanta el reloj.
#
# Uso de prueba: `bash watch.sh --decide < pr.json` imprime la decisión para
# el JSON de `gh pr view <N> --json headRefOid,reviews,comments,mergeable`, y
# `bash watch.sh --decide-merged < pr.json` la del PR mergeado, para el JSON
# de `gh pr view <N> --json comments`. Los hooks `--quota-hit`, `--quota-reset`
# y `--run-skill` prueban el relanzamiento por cuota agotada y por error
# transitorio; ver watch-test.sh. Sin argumentos arranca el bucle; un primer
# argumento que no sea una de las opciones sale con 64 y la nombra en stderr.
#
# `bash watch.sh --pendiente` (DEVKIT-532) responde qué haría el bucle en su
# siguiente pasada, sin hacerlo: solo lee, no necesita que exista RUN_DIR y
# sirve fuera del contenedor. Imprime las líneas `vuelo` o `cola` de
# `cola.sh --pendiente` y ahí termina; con Notion en `nada`, una línea
# `pr<TAB>Clave<TAB>acción #N` por cada PR mergeado que cerraría (`cerrar`) y
# por cada PR abierto con algo que hacer (la acción de `decide`, salvo `nada` y
# `bloqueado`); sin nada de eso, `nada`. Sale con 1, sin imprimir nada en
# stdout, si Notion o GitHub no responden o no se sabe el login de la cuenta
# máquina (DEVKIT_WATCH_BOT o `gh api user`); también si, con Notion en `nada`,
# no puede mirar los PRs porque falta GH_TOKEN o el workspace no tiene el
# directorio `.git`. No mira el modo, la sesión ni `launched`: dice qué hay
# pendiente, no si el bucle puede atenderlo ahora.
#
# Monitoreo mínimo sin modelo (DEVKIT-46): cinco alarmas en bash, todas como
# líneas "ALARMA: ..." en watch.log, sin costo de tokens. Las cuatro primeras
# son estas (la quinta, más abajo): skill que terminó
# con error, skill de más de `DEVKIT_WATCH_SKILL_TIMEOUT` segundos corriendo
# (1200 por defecto), `result` que termina en pregunta en vez de un estado
# observable (`devkit-run --pregunta-abierta`, no solo cuando termina en "?"),
# y rama de una card sin entregar y sin `claude -p` vivo hace más de
# `DEVKIT_WATCH_ORPHAN_AGE` segundos (1800 por defecto): sin PR, o con el PR
# en borrador y la card En progreso (DEVKIT-510). La actividad es el último
# commit o la última vez que una skill tomó `skill.lock`, y avisa una vez por
# episodio (DEVKIT-555). `bash watch.sh
# --agentes-vivos` lista PID, Clave y paso de cada skill en curso. Los hooks
# `--orphan-branch <edad> <PR: si|no|borrador> <skill viva: si|no>` (la
# decisión, sin git ni gh) y `--rama-huerfana` (la comprobación entera, una
# vez) prueban la cuarta alarma; ver watch-test.sh.
#
# Quinta alarma (DEVKIT-57): task-fix que responde "nada que corregir" o
# "informe desactualizado" con el último informe CAMBIOS sobre el mismo head.
# Se relanza una vez con el siguiente modelo de `frontera` y, si repite, se
# bloquea la card. Cada lanzamiento deja antes una línea "<nombre> lanzando
# (origen=bucle): ..." que `devkit-run --estado` usa para mostrarlo en curso
# aunque su `claude -p` todavía no exista.
#
# Sexta alarma y aviso al humano (DEVKIT-470): una card en `Lista para merge`
# y las que dependen de ella (DEVKIT-474) no avanzan sin una persona. En cada
# pasada en modo trabajo, `avisar_espera_aprobacion` comenta
# en el PR mencionando al revisor -GitHub lo notifica fuera de la VM- una sola
# vez por episodio, y pasados `DEVKIT_WATCH_APPROVAL_AGE` segundos (1800 por
# defecto) deja "ALARMA: <Clave> lleva N min esperando aprobación".
# Un episodio es un informe `devkit-review` sin aprobar: el marcador
# `devkit-espera` posterior a él dice que ya se avisó.
#
# Séptima alarma (DEVKIT-612): una Épica `Hecha` sin entrada de Documentación
# que ningún agente está escribiendo. El bucle además relanza `task-document`
# para escribirla (DEVKIT-613): uno por pasada y hasta
# `DEVKIT_WATCH_CONSOLIDAR_INTENTOS` veces (2 por defecto) por Épica, con la
# cuenta en `.devkit/consolidar.local`. Ver `avisar_epicas_sin_documentar`.
#
# Tope duro de tiempo (DEVKIT-185): a diferencia de SKILL_TIMEOUT, que solo
# avisa, `DEVKIT_WATCH_SKILL_KILL` (3600s por defecto, 3x SKILL_TIMEOUT) sí
# corta -matar tarde es mejor que no matar-. `watch_long_running` mata el
# árbol con `detener_arbol` (el mismo mecanismo del modo alto, DEVKIT-137),
# deja "ALARMA: <nombre> matada a los N min" en watch.log y, al volver de
# `wait`, `run_skill` avisa a la card con la causa y la duración vía
# `devkit-run --skill-matada` y relanza la misma skill una sola vez, como
# `<nombre>-tope` (DEVKIT-380). Si el reintento también muere, ese mismo
# subcomando bloquea la card: sin esto quedaba en Revisión automática con la
# cola vacía. Un corte por tope no entra en la pausa por cuota ni en el
# reintento por error transitorio. `devkit-run.sh --worker` repite el mismo
# mecanismo para task-start, epic-plan y los lanzamientos manuales.
#
# Interruptor de tres posiciones (DEVKIT-136/DEVKIT-137), leído de MODO_FILE
# con `devkit-run --pausa/--alto/--reanudar`: en pausa, `pasada` (el cuerpo
# de cada vuelta) deja de llamar a `intentar_lanzar_cola` -no toma la
# siguiente card- pero sigue encadenando pr-review/task-fix/task-document de
# las cards ya en curso; en alto, `pasada` ni siquiera consulta GitHub, y un
# vigilante aparte (`vigilar_alto_once`, en su propio proceso porque el
# principal queda bloqueado en `wait` durante una skill síncrona) mata la
# skill que `run_skill` tenga corriendo -SIGTERM y, a los 10 s, SIGKILL-,
# libera skill.lock y bloquea su card con `task-block.sh <Clave> "alto del
# humano"`. Los hooks `--modo-actual`, `--intentar-lanzar-cola`,
# `--vigilar-alto-once`, `--pasada` y `--pasada-n` prueban cada pieza sin
# tocar GitHub; ver watch-test.sh.
set -u

# Una opción que no está en la lista se rechaza antes de tocar nada
# (DEVKIT-557): si sigue de largo, arranca un segundo bucle real junto al del
# contenedor. No basta un `*)` en el despacho del final: para entonces el
# `case` de entorno ya creó RUN_DIR, o ya salió con 0 por falta de workspace.
# Quien agregue una opción la escribe en esta lista y también donde se atiende
# (el `case` de despacho, al final del archivo).
opcion_desconocida() {
  printf 'watch.sh: opción desconocida: %s\n' "$1" >&2
  exit 64
}
if [ "$#" -gt 0 ]; then
  case "$1" in
    --decide|--decide-merged|--pendiente|--varada|--key-of) ;;
    --quota-hit|--quota-reset|--sleep-or-poke|--run-skill|--cycle-cost) ;;
    --orphan-branch|--rama-huerfana|--agentes-vivos|--merged-once|--block-pr) ;;
    --lanzar-cola|--lanzar-cola-n|--intentar-lanzar-cola|--modo-actual) ;;
    --vigilar-alto-once|--pasada|--pasada-n|--espera-aprobacion) ;;
    --arrastrar-hijas|--documentar|--fix|--caso-fix|--caso-revisar) ;;
    --caso-fix-humano|--caso-mezclar|--procesar-pr) ;;
    *) opcion_desconocida "$1" ;;
  esac
fi

WS="${DEVKIT_WS:-/workspace}"
RUN_DIR="${DEVKIT_RUN_DIR:-/run/devkit}"
LAUNCHED="$RUN_DIR/launched"
POKE="$RUN_DIR/poke"
LOCK="$RUN_DIR/skill.lock"
# Candado de "elegir y lanzar" la siguiente card (DEVKIT-472), compartido con
# task-close.sh. No es `skill.lock`: ese lo retiene la skill mientras corre.
COLA_LOCK="${DEVKIT_COLA_LOCK:-$RUN_DIR/cola.lock}"
WATCH_LOG_FILE="${DEVKIT_WATCH_LOG:-$RUN_DIR/watch.log}"
# Interruptor de tres posiciones (DEVKIT-136/DEVKIT-137): mismo archivo que
# escribe `devkit-run --pausa/--alto/--reanudar`. devkit-run.sh ya lo obedece
# para un lanzamiento manual (rechaza en alto); este bucle es quien de
# verdad lo hace parar -pausa deja terminar lo que ya está en curso y no toma
# la siguiente card, alto además mata la skill que esté corriendo-.
MODO_FILE="${DEVKIT_MODO_FILE:-$RUN_DIR/modo}"
# La skill que `run_skill` tiene en curso ahora mismo -nombre, Clave y pid
# del proceso que lanzó `devkit-run --sync`, con su `claude -p` como
# descendiente-, para que el vigilante de modo alto sepa a quién matar y qué
# card bloquear (DEVKIT-137). Vive en tmpfs, como skill.lock: sobra entre
# lanzamientos y un `devkit recreate` no necesita arrastrarla.
EN_CURSO="${DEVKIT_EN_CURSO_FILE:-$RUN_DIR/en-curso}"
# Marca de sesión de Claude caducada (DEVKIT-388), la misma que escribe
# devkit-run.sh: mientras exista, este bucle no lanza ninguna skill.
SESION_FILE="${DEVKIT_SESION_FILE:-$RUN_DIR/sesion-caducada}"
# Copia de las líneas `lanzando`/`terminado` fuera de tmpfs (DEVKIT-89): sin
# ella, la única evidencia de costo por card muere en cada `devkit recreate`.
# devkit-run.sh no se importa de este archivo: repite la misma variable y las
# mismas funciones (mismo patrón que INTERVALO_BUCLE en ese script).
COSTOS_LOG_FILE="${DEVKIT_COSTOS_LOG:-$WS/.devkit/costos.log}"
# 120 s por defecto (DEVKIT-108, bajado de 300): con la decisión inmediata de
# `procesar_pr`, este intervalo ya no gobierna las transiciones internas del
# ciclo (revisar -> fix -> revisar -> documentar), solo cuánto tarda en
# notarse algo que llega de fuera -un comentario humano en el PR- cuando
# nadie tocó /run/devkit/poke. Costo: una `gh pr list` más una `gh pr view`
# por PR abierto cada 2 min, muy por debajo del límite de 5000 peticiones por
# hora del token (con 30 PRs abiertos, 31 llamadas cada 120 s son ~930/h).
INTERVAL="${DEVKIT_WATCH_INTERVAL:-120}"
MAX_CYCLES="${DEVKIT_WATCH_MAX_CYCLES:-3}"
# `devkit-run.sh` es el único punto de lanzamiento (DEVKIT-45): resuelve
# modelo y esfuerzo por rol desde `devkit/agents/roles.toml` y corre
# `claude -p`; `run_skill` sigue dueño del candado, la cuota agotada y el
# registro en watch.log.
SCRIPTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEVKIT_RUN="${DEVKIT_RUN_BIN:-$SCRIPTS_DIR/devkit-run.sh}"
QUOTA_RETRIES="${DEVKIT_WATCH_QUOTA_RETRIES:-3}"
QUOTA_WAIT="${DEVKIT_WATCH_QUOTA_WAIT:-1800}"
QUOTA_MIN_WAIT="${DEVKIT_WATCH_QUOTA_MIN_WAIT:-60}"
QUOTA_MAX_WAIT="${DEVKIT_WATCH_QUOTA_MAX_WAIT:-86400}"
# Error transitorio de la API antes del primer turno (DEVKIT-124): espera
# creciente por intento, en segundos (2, 5 y 15 min por defecto). El tope de
# intentos es el tamaño de la lista, no un número aparte: tres esperas, tres
# reintentos.
IFS=',' read -r -a TRANSIENT_WAITS <<<"${DEVKIT_WATCH_TRANSIENT_WAITS:-120,300,900}"
TRANSIENT_RETRIES=${#TRANSIENT_WAITS[@]}
# Monitoreo mínimo sin modelo (DEVKIT-46): cinco alarmas en bash, todas como
# líneas "ALARMA: ..." en watch.log. `SKILL_TIMEOUT`/`SKILL_POLL` gobiernan la
# alarma de skill lenta; `ORPHAN_MAX_AGE`, la de rama huérfana.
SKILL_TIMEOUT="${DEVKIT_WATCH_SKILL_TIMEOUT:-1200}"
SKILL_POLL="${DEVKIT_WATCH_SKILL_POLL:-5}"
# Tope duro de tiempo (DEVKIT-185): a diferencia de SKILL_TIMEOUT, que solo
# avisa, superar este umbral mata la skill con `detener_arbol` -matar tarde
# es mejor que no matar-. 3x por defecto: deja margen a un task-start largo
# (presupuesto 120 turnos) sin dejar que una skill perdida corra toda la
# noche. `devkit-run.sh` repite la misma variable para `--worker`, mismo
# patrón que SKILL_TIMEOUT/SKILL_POLL: los dos scripts no se importan entre sí.
SKILL_KILL="${DEVKIT_WATCH_SKILL_KILL:-$((SKILL_TIMEOUT * 3))}"
ORPHAN_MAX_AGE="${DEVKIT_WATCH_ORPHAN_AGE:-1800}"
# Espera continua de una aprobación antes de la sexta alarma (DEVKIT-470).
APPROVAL_MAX_AGE="${DEVKIT_WATCH_APPROVAL_AGE:-1800}"
# Segundos sin cambios de una Épica `Hecha` antes de alarmar que le falta la
# Documentación (DEVKIT-612).
DOC_EPICA_GRACIA="${DEVKIT_WATCH_DOC_EPICA_GRACIA:-300}"
# Lanzamientos de `epic-plan` sobre una Épica que sigue sin hijas antes de
# bloquearla (DEVKIT-519). Dos: con uno solo, una caída pasajera la bloquearía.
PLAN_INTENTOS="${DEVKIT_WATCH_PLAN_INTENTOS:-2}"
# Cuánto debe llevar una card `varada` sin interrupción antes de retomarla.
# Un valor no numérico lo corrige `retomar_varada`.
RETOMAR_ESPERA="${DEVKIT_WATCH_RETOMAR_ESPERA:-600}"
# Retomas de una misma card antes de bloquearla (DEVKIT-552), y dónde se
# cuentan. No va en RUN_DIR, que es tmpfs: con la VM Spot que se reinicia sola,
# cada expulsión pondría la cuenta en cero. El nombre `*.local` lo deja fuera
# de git; con otro, `motivo_de_espera` vería el workspace sucio.
RETOMAR_INTENTOS="${DEVKIT_WATCH_RETOMAR_INTENTOS:-2}"
RETOMAS_FILE="${DEVKIT_WATCH_RETOMAS_FILE:-$WS/.devkit/retomas.local}"
# Relanzamientos de `task-document` sobre una Épica Hecha sin entrada antes de
# dejar de intentarlo (DEVKIT-613); la cuenta se guarda igual que la de retomas.
CONSOLIDAR_INTENTOS="${DEVKIT_WATCH_CONSOLIDAR_INTENTOS:-2}"
CONSOLIDAR_FILE="${DEVKIT_WATCH_CONSOLIDAR_FILE:-$WS/.devkit/consolidar.local}"
# Cierre y bloqueo en bash (DEVKIT-55). MERGED_INTERVAL es el tick del bucle de
# PRs mergeados: una consulta liviana a GitHub (una lista de PRs) cada 30 s
# cabe de sobra en el límite de 5000 peticiones por hora del token.
TASK_CLOSE="${DEVKIT_TASK_CLOSE_BIN:-$SCRIPTS_DIR/task-close.sh}"
TASK_BLOCK="${DEVKIT_TASK_BLOCK_BIN:-$SCRIPTS_DIR/task-block.sh}"
# La siguiente card de la cola del proyecto (DEVKIT-119/DEVKIT-120), que
# `lanzar_cola` usa en los tres momentos descritos en la cabecera. Sustituye
# a task-next.sh (DEVKIT-56): cola.sh ya trae su propia guarda de "algo en
# curso", así que `lanzar_cola` no necesita repetirla.
COLA_BIN="${DEVKIT_COLA_BIN:-$SCRIPTS_DIR/cola.sh}"
# task-document.sh escribe la entrada de tipo "cambio" en bash, sin agente
# (DEVKIT-92); el agente solo corre cuando el cuerpo del PR trae la marca
# "Tipo: decisión" (ver documentar_pr más abajo).
TASK_DOCUMENT="${DEVKIT_TASK_DOCUMENT_BIN:-$SCRIPTS_DIR/task-document.sh}"
MERGED_INTERVAL="${DEVKIT_WATCH_MERGED_INTERVAL:-30}"
# Arrastre de hijas de Backlog a Lista (DEVKIT-121): notion.sh directo, mismo
# trato que `bloqueos`/`epicas` en `devkit-run.sh`, no un script propio -no
# hay más lógica que una consulta y un `set` por hija.
NOTION_BIN="${DEVKIT_NOTION_BIN:-$SCRIPTS_DIR/notion.sh}"

# Decisión sobre un PR abierto. Entrada: el JSON de gh pr view. Salida: una
# línea con cinco campos separados por tabulador (acción, head, referencia,
# extra, informe), nunca vacíos ("-" si no aplica):
#   mezclar    <head> -                                -              <informe>
#   revisar    <head> <sha del marcador anterior o el propio head> - <informe>
#   fix        <head> <sha del marcador CAMBIOS>      -              <informe>
#   fix-humano <head> <fecha del último comentario>   <texto b64>    <informe>
#   documentar <head> OK                              -              <informe>
#   bloquear   <head> <ciclos respondidos sin OK>     -              <informe>
#   bloqueado  <head> <fecha del bloqueo>             -              <informe>
#   nada       <head> <veredicto vigente>             -              <informe>
# `mezclar` (DEVKIT-262) sale cuando `mergeable` del PR es `CONFLICTING`, con
# prioridad sobre cualquier otra acción salvo `bloqueado`: un conflicto contra
# main bloquea el auto-merge sin importar en qué punto del ciclo esté el PR
# (revisar, fix, documentar), así que se atiende antes que seguir con lo que
# `decide` hubiera resuelto de otro modo. `UNKNOWN` -GitHub todavía calculando
# tras un push reciente- no cuenta como conflicto: se trata igual que
# `MERGEABLE` y la siguiente vuelta vuelve a preguntar.
# `informe` es el submittedAt del último devkit-review (o "-" sin ninguno):
# dos rondas de `fix` o `revisar` sobre el mismo head, una tras otra, traen
# informes distintos y por lo tanto claves de `launched` distintas (DEVKIT-101:
# antes esas claves solo llevaban el sha, y una segunda ronda de CAMBIOS sobre
# el mismo head -el corrector respondió sin empujar commits, dos veces- se
# perdía porque `launched` ya tenía la clave de la primera).
# Los marcadores se reconocen por su texto, no por su autor: así valen aunque
# el informe lo haya publicado el humano desde otra sesión. Lo humano es todo
# lo que no lleva marcador, no lo firma la cuenta máquina y llega después del
# último devkit-fix, devkit-block o devkit-resume que lo haya atendido
# (DEVKIT-101, DEVKIT-288): un devkit-review posterior no cuenta para este
# corte, porque revisar no es atender un comentario -solo corregir o volver a
# entregar lo hacen-, y sin ninguno todavía se usa el primer devkit-review como
# corte, para no reabrir un comentario que ya quedó atrás cuando se cerró el
# primer ciclo (caso "comentario humano anterior al marcador" de
# watch-test.sh). Los approve no cuentan (los cierra el auto-merge).
# Un bloqueo manda hasta que aparece un devkit-fix posterior a él: esa
# respuesta del corrector (al comentario humano) reanuda el ciclo y el head
# nuevo vuelve a la rama normal (revisar). También lo levantan un devkit-review
# posterior (alguien lanzó pr-review a mano) y el `devkit-resume` que publica
# task-submit.sh al volver a entregar sobre el mismo PR. Vale igual sin ningún
# informe todavía (DEVKIT-288): antes, un bloqueo previo al primer
# devkit-review se ignoraba, el bucle gastaba la clave de `launched` en un
# pr-review que no publicaba nada y el comentario del humano ya no lo
# despertaba. Los casos están en watch-test.sh.
# `revisar` también sale cuando el último informe es CAMBIOS para el head
# vigente y el corrector ya respondió sin empujar commits (descartó todo o
# solo comentó, DEVKIT-22): la referencia es igual al head y le dice a
# `pr-review` que ese sha ya tiene respuesta y debe juzgarla, no responder
# "ya revisado" y salir. Sin esa respuesta, sigue siendo `fix` (pendiente).
# `documentar` sale cuando el último informe es OK para el head vigente y no
# hay marcador `devkit-doc` de ese mismo head (DEVKIT-55): la entrada de
# Documentación se escribe al aprobar, no al cerrar. Si la card vuelve atrás
# y un head nuevo recibe otro OK, falta el marcador de ese head y task-document
# corre de nuevo sobre la misma entrada. Un comentario humano manda sobre
# documentar y sobre corregir: con el head vigente (OK o CAMBIOS, con o sin
# respuesta), un comentario humano posterior siempre lanza `fix-humano`
# primero (DEVKIT-101, ampliación del 2026-09-18 18:20: antes solo mandaba
# sobre un OK, y con CAMBIOS vigente el comentario se ignoraba).
#
# Excepción a lo anterior (DEVKIT-142, respaldo desde DEVKIT-246): si el
# último devkit-fix sobre el head vigente descartó un hallazgo con la frase
# fija "necesita aprobación humana" (SKILL.md de task-fix) y no hay una
# revisión nueva todavía sin responder, el ciclo se corta igual que un
# bloqueo: sin comentario humano nuevo, `nada` (ni pr-review ni task-fix se
# relanzan sobre el mismo hallazgo); con uno, `fix-humano`, aunque el informe
# siga en CAMBIOS. `decide` no consulta Notion -task-block.sh deja la card
# Bloqueada ahí, no en el PR- así que antes se guiaba solo por esa frase en
# el propio PR. Desde DEVKIT-246, task-block.sh también deja el marcador
# `devkit-block` para este bloqueo (como para cualquier otro con PR), así
# que en la práctica $blocked ya lo cubre primero (más abajo); esta frase
# queda de respaldo para un marcador que por lo que sea no llegó a
# publicarse (el PR no existía todavía, un fallo de `gh`).
#
# La guarda de tres ciclos (DEVKIT-56). Un ciclo es un informe CAMBIOS que el
# corrector respondió con su `devkit-fix`. `bloquear` sale solo cuando ya hay
# `max` ciclos y el último informe es CAMBIOS sobre el head vigente: un
# CAMBIOS sobre un head que el corrector ya superó no dice nada del código
# actual, y ese head se revisa primero. El conteo vuelve a cero con un OK, un
# bloqueo o un `devkit-fix` con `manual=1`: lo publica un task-fix que no lanzó
# este bucle (un humano con `devkit-run`, a menudo con `--modelo`, que
# watch.log marca "anulación manual"). Antes, ese fix manual sobre un head nuevo
# completaba el tercer ciclo y el bucle bloqueaba sin revisarlo (PR 38).
DECIDE='
def markers($re; $ts):
  [ .[] | . as $x | ($x.body // "" | capture($re)) | . + {at: $x[$ts]} ];

.headRefOid as $head
# Conflicto contra main (DEVKIT-262): `mergeable` es `CONFLICTING`,
# `MERGEABLE` o `UNKNOWN` (GitHub todavía calculando, recién tras un push).
# Solo `CONFLICTING` cuenta como conflicto; `UNKNOWN` se trata como si no lo
# hubiera y la siguiente vuelta vuelve a preguntar, cuando GitHub ya haya
# terminado.
| (.mergeable == "CONFLICTING") as $conflicting
| (.reviews | markers("<!-- devkit-review sha=(?<sha>[0-9a-f]+) verdict=(?<verdict>OK|CAMBIOS) -->"; "submittedAt")
   | sort_by(.at)) as $reviews
| (.comments | markers("<!-- devkit-fix sha=(?<sha>[0-9a-f]+) review=(?<review>[0-9a-f]+)(?<manual> manual=1)?(?<merge> merge=1)? -->"; "createdAt")) as $fixes
# La respuesta H0 de una mezcla de main (DEVKIT-262, H1) lleva `merge=1`: no
# atiende ningún hallazgo ni ningún comentario humano, así que no debe pesar
# en $human_cutoff, $ciclos ni $resumed -contarla ahí adelantaría el corte
# sobre un comentario humano todavía sin responder, sumaría un ciclo que
# nadie resolvió, o reabriría un bloqueo que nadie levantó. Sigue sirviendo
# para $fix_after/$pending_fix/$fix_responded (atados a `.sha == $head`, que
# cambia con la mezcla) y para $manual_at (nunca lleva `manual=1`).
| ([$fixes[] | select(.merge == null)]) as $real_fixes
| (.comments | markers("<!-- devkit-block sha=(?<sha>[0-9a-f]+) -->"; "createdAt") | sort_by(.at)) as $blocks
| (.comments | markers("<!-- devkit-resume sha=(?<sha>[0-9a-f]+) -->"; "createdAt")) as $resumes
| (.comments | markers("<!-- devkit-doc sha=(?<sha>[0-9a-f]+) -->"; "createdAt")) as $docs
# Hallazgo descartado por necesitar aprobación humana (DEVKIT-142): task-fix lo
# marca con la frase fija "descartado | necesita aprobación humana" en la
# línea del hallazgo, dentro del bloque devkit-fixes (SKILL.md de task-fix),
# en vez de resolverlo o descartarlo en silencio. Se busca solo ahí -no en el
# cuerpo completo del comentario- para no confundir esa espera con otra línea
# que solo mencione la aprobación de pasada (por ejemplo, un hallazgo
# "atendido" tras resolverse la decisión). Se busca en el último devkit-fix de
# la cuenta máquina sobre el propio $head -no sobre el sha del último
# informe: un task-fix que sí empujó commits para otros hallazgos deja el
# head vigente distinto del sha que revisó pr-review, y aun así el hallazgo
# sigue pendiente.
| ((.comments // [])
   | map(select(.author.login == $bot
                and ((.body // "") | test("<!-- devkit-fix sha=" + $head + " "))
                and ((.body // "") | test(" merge=1 -->") | not)))
   | sort_by(.createdAt) | last | .body // "") as $head_fix_body
| ($head_fix_body
   | test("<!-- devkit-fixes -->[\\s\\S]*?\\n\\S+ \\| descartado \\| necesita aprobaci[oó]n humana[\\s\\S]*?<!-- /devkit-fixes -->"; "i")
  ) as $needs_approval
| ($reviews | last) as $last
| (($blocks | last | .at) // "") as $block_at
| ($block_at != "" and ([($real_fixes + $resumes)[] | select(.at > $block_at)] | length) > 0) as $resumed
| ($block_at != "" and $block_at > ($last.at // "")) as $block_after_review
| ($block_after_review and ($resumed | not)) as $blocked
| (([$reviews[] | select(.verdict == "OK") | .at] | max) // "") as $ok_at
| (([$fixes[] | select(.manual != null) | .at] | max) // "") as $manual_at
| ([$ok_at, $block_at, $manual_at] | max) as $reset_at
| ([$reviews[] | select(.verdict == "CAMBIOS" and .at > $reset_at) | . as $r
    | select(any($real_fixes[]; .review == $r.sha and .at > $r.at))] | length) as $ciclos
# Corte para "qué comentario humano ya está atendido": solo un devkit-fix (que
# no sea la mezcla H0, DEVKIT-262 H1), un devkit-block o un devkit-resume lo
# atienden; un devkit-review no (DEVKIT-101). El devkit-resume entra porque la
# entrega nueva responde a lo dicho antes de ella (DEVKIT-288): sin él, un
# comentario hecho durante el bloqueo seguía pendiente tras reanudar y el PR
# quedaba en `fix-humano` para siempre. Sin ninguno todavía, se usa el primer
# devkit-review como corte -no el último-: así un comentario anterior al
# primer informe, ya cerrado con OK y documentado, no reabre el ciclo (caso
# "comentario humano anterior al marcador" de watch-test.sh), pero uno
# posterior al primer informe sigue pendiente aunque una mezcla de main, sin
# ningún fix real de por medio, traiga después otro informe sobre un head
# nuevo.
| (([$real_fixes[].at, $blocks[].at, $resumes[].at] | max)
   // ($reviews | map(.at) | min)
   // "") as $human_cutoff
| ([ (.reviews[] | select(.state != "APPROVED" and .state != "DISMISSED")
       | {body, at: .submittedAt, login: .author.login}),
     (.comments[] | {body, at: .createdAt, login: .author.login}) ]
   | map(select(.login != $bot
                and ((.body // "") | test("<!-- devkit-") | not)
                and ((.body // "") | gsub("\\s"; "") != "")
                and .at > $human_cutoff))
   | sort_by(.at)) as $human
| (if $last != null then
     [$fixes[] | select(.review == $last.sha and .at > $last.at)] | length
   else 0 end) as $fix_after
| ($last != null and $last.verdict == "CAMBIOS" and $last.sha == $head
   and $fix_after == 0) as $pending_fix
| ($last != null and $last.verdict == "CAMBIOS" and $last.sha == $head
   and $fix_after > 0) as $fix_responded
# Ciclo cortado en espera de una decisión humana (DEVKIT-142), sin marcador
# devkit-block: mientras $needs_approval siga vigente y no haya una revisión
# nueva sin responder ($pending_fix manda sobre esto, no al revés: un informe
# fresco sí hay que corregirlo), el bucle no relanza pr-review ni task-fix
# sobre el mismo hallazgo. Se resuelve solo: el próximo devkit-fix sobre el
# head vigente (la respuesta de fix-humano a la decisión, o un push nuevo)
# reemplaza a $head_fix_body y, si ya no repite la frase, $needs_approval cae
# sola en la siguiente vuelta.
| ($needs_approval and ($pending_fix | not)) as $approval_pending
| ($human | map(.body) | join("\n\n") | @base64) as $human_text
| (($human | last | .at) // "-") as $human_at
# Un bloqueo posterior al informe (o sin informe) entra en $informe, que es
# parte de las claves de `launched`: al reanudar, `revisar` o `fix` son
# lanzamientos nuevos aunque el head y el informe no hayan cambiado.
| (($last.at // "-") + (if $block_after_review then "+" + $block_at else "" end)) as $informe
| if $blocked then
    (if ($human | length) > 0 then ["fix-humano", $head, $human_at, $human_text, $informe]
     else ["bloqueado", $head, $block_at, "-", $informe] end)
  elif $conflicting then
    ["mezclar", $head, "-", "-", $informe]
  elif $approval_pending then
    (if ($human | length) > 0 then ["fix-humano", $head, $human_at, $human_text, $informe]
     else ["nada", $head, ($last.verdict // "-"), "-", $informe] end)
  elif ($human | length) > 0 and $last != null and $last.sha == $head then
    ["fix-humano", $head, $human_at, $human_text, $informe]
  elif $ciclos >= $max and $last != null and $last.verdict == "CAMBIOS" and $last.sha == $head then
    ["bloquear", $head, ($ciclos | tostring), "-", $informe]
  elif $last == null or $last.sha != $head then
    ["revisar", $head, ($last.sha // "-"), "-", $informe]
  elif $pending_fix then
    ["fix", $head, $last.sha, "-", $informe]
  elif $fix_responded then
    ["revisar", $head, $last.sha, "-", $informe]
  elif $last.verdict == "OK" and ([$docs[] | select(.sha == $head)] | length) == 0 then
    ["documentar", $head, "OK", "-", $informe]
  else
    ["nada", $head, $last.verdict, "-", $informe]
  end
| @tsv
'

decide() {  # decide <login de la cuenta máquina>  (JSON por stdin)
  jq -r --arg bot "$1" --argjson max "$MAX_CYCLES" "$DECIDE"
}

# Decisión sobre un PR ya mergeado. Entrada: el JSON de
# `gh pr view <N> --json comments`. Salida: una línea con dos campos separados
# por tabulador, nunca vacíos:
#   cerrar  -                       (no hay marcador: hay que lanzar task-close)
#   cerrada <sha del merge commit>  (task-close ya terminó sobre este PR)
# El marcador es lo que sobrevive a un `devkit recreate`: `launched` vive en
# tmpfs y nace vacío, así que sin él el bucle relanzaba task-close sobre cada
# PR mergeado en las últimas 48 h, con card ya en Hecha (DEVKIT-24). Como el
# resto de la familia, se reconoce por su texto y no por su autor.
DECIDE_MERGED='
[ (.comments // [])[]
  | (.body // "" | capture("<!-- devkit-closed sha=(?<sha>[0-9a-f]+) -->")) ]
| if length > 0 then ["cerrada", (last | .sha)] else ["cerrar", "-"] end
| @tsv
'

decide_merged() {  # (JSON por stdin)
  jq -r "$DECIDE_MERGED"
}

if [ "${1:-}" = "--decide" ]; then
  decide "${DEVKIT_WATCH_BOT:-$(gh api user --jq .login 2>/dev/null)}"
  exit $?
fi

if [ "${1:-}" = "--decide-merged" ]; then
  decide_merged
  exit $?
fi

# `--pendiente` (DEVKIT-532) y `--varada` (DEVKIT-550) solo leen: no crean
# RUN_DIR ni `launched`, y sin workspace no salen con 0 (sería un "nada" falso).
case "${1:-}" in
  --pendiente|--varada) ;;
  *)
    cd "$WS" 2>/dev/null || exit 0
    mkdir -p "$RUN_DIR"
    touch "$LAUNCHED"
    ;;
esac

# ¿La línea (ya con fecha) es un lanzamiento o un cierre -exitoso o con
# error- de una de las seis skills que mide `devkit-run --costos` (DEVKIT-89:
# task-start, pr-review, task-fix, task-document, task-close, epic-plan)? Un
# cierre con error también gastó turnos y costo, así que cuenta igual que uno
# exitoso (H2 de pr-review en DEVKIT-89): "ALARMA: <id> terminó con error" es
# el formato de `run_skill` de aquí mismo, "falló (rc=" el de `devkit-run.sh`
# y el de `task-close-N`. Sin este filtro, costos.log arrastraría también
# las líneas narrativas ("PR #31 ... lanzando pr-review") y las de
# task-block/cola, que no aportan costo/turnos y solo inflarían un archivo
# que vive fuera de tmpfs y no se rota nunca.
costos_log_candidata() {  # costos_log_candidata <línea con fecha>
  case "$1" in
    *" lanzando "*|*" terminado"*|*" terminó con error"*|*" falló (rc="*|*" no lanzó: "*) ;;
    *) return 1 ;;
  esac
  printf '%s' "$1" | grep -qE '[ \[](task-start|pr-review|task-fix|task-document|task-close|epic-plan)-'
}

# Copia a costos.log, si corresponde (DEVKIT-89). devkit-run.sh tiene su
# propia copia de esta función: los dos scripts no se importan entre sí.
costos_log() {  # costos_log <línea completa, con fecha>
  costos_log_candidata "$1" || return 0
  mkdir -p "$(dirname "$COSTOS_LOG_FILE")" 2>/dev/null
  printf '%s\n' "$1" >> "$COSTOS_LOG_FILE" 2>/dev/null
}

log() {
  local linea
  linea="$(date +%FT%T%:z) $*"
  printf '%s\n' "$linea"
  costos_log "$linea"
}

# Copia de `modo_actual()` de devkit-run.sh (DEVKIT-137): los dos scripts no
# se importan entre sí, mismo patrón que `costos_log`/`INTERVALO_BUCLE`. Lee
# MODO_FILE y responde "trabajo" (por defecto, sin archivo o con un valor que
# no reconoce), "pausa" o "alto".
modo_actual() {
  local m
  m=$(tr -d '[:space:]' 2>/dev/null < "$MODO_FILE")
  case "$m" in
    pausa|alto) printf '%s' "$m" ;;
    *) printf trabajo ;;
  esac
}

# `cuota:<clave>` es la misma entrada, reescrita mientras la skill espera a que
# se reinicie la cuota (DEVKIT-27): para el bucle cuenta como lanzada, así que
# no nace una segunda copia en paralelo, y el relanzamiento la restituye al
# despertar. La carrera entre el bucle y el relanzamiento al reescribir el
# archivo es inocua: lo peor que pasa es repetir o perder una línea, y toda
# skill es idempotente.
launched() { grep -qxF "$1" "$LAUNCHED" || grep -qxF "cuota:$1" "$LAUNCHED" || grep -qxF "transitorio:$1" "$LAUNCHED"; }
paused() { grep -qxF "cuota:$1" "$LAUNCHED"; }
mark() { echo "$1" >> "$LAUNCHED"; }
unmark() { grep -vxF "$1" "$LAUNCHED" > "$LAUNCHED.tmp" 2>/dev/null; mv "$LAUNCHED.tmp" "$LAUNCHED"; }

# Duerme hasta completar $1 segundos, en tramos de 5, o hasta que aparezca
# $POKE. Lo borra al despertar, antes de que el bucle vuelva a consultar
# GitHub, para que un aviso llegado durante la consulta no se pierda.
sleep_or_poke() {
  local total=$1 waited=0 step
  while [ "$waited" -lt "$total" ]; do
    [ -e "$POKE" ] && break
    step=$(( total - waited < 5 ? total - waited : 5 ))
    sleep "$step"
    waited=$((waited + step))
  done
  rm -f "$POKE"
}

# Estado en el que quedó el trabajo tras un `claude -p`. Notion no se consulta
# desde bash, así que se registra solo lo observable en git y GitHub: la rama en
# la que quedó el workspace, sus commits sobre main y su PR. La línea no afirma
# en qué Estado quedó la card, que solo lo sabe Notion; "rama de card sin PR" es
# la señal de que la ejecución pudo cortarse, y quien lea el log decide.
work_state() {
  local branch key ahead pr prs
  branch=$(git -C "$WS" rev-parse --abbrev-ref HEAD 2>/dev/null)
  # HEAD desprendido va aparte: no se sabe qué rama se estaba trabajando, así
  # que tampoco se puede afirmar que no haya card en progreso.
  if [ "$branch" = "HEAD" ]; then
    log "  estado: workspace en HEAD desprendido, estado desconocido"
    return
  fi
  if [ -z "$branch" ] || [ "$branch" = "main" ]; then
    log "  estado: workspace en '${branch:-?}', ninguna card en progreso"
    return
  fi
  key=$(printf '%s' "$branch" | grep -oE '[A-Z][A-Z0-9]+-[0-9]+' | head -1)
  ahead=$(git -C "$WS" rev-list --count "main..$branch" 2>/dev/null) || ahead="?"
  # El código de salida distingue "gh no respondió" de "no hay PR": sin esa
  # comprobación, un fallo de token o de red se leería como una rama sin PR.
  if prs=$(gh pr list --head "$branch" --state all --limit 1 --json number,state \
             --jq '.[] | "PR #\(.number) \(.state)"' 2>/dev/null); then
    pr="${prs:-rama de card sin PR}"
  else
    pr="PR desconocido: gh no respondió"
  fi
  log "  estado: ${key:-sin Clave} en $branch, $ahead commits sobre main, $pr"
}

# --- Cuota agotada de la suscripción (DEVKIT-27) ----------------------------
# Un `claude -p` que se queda sin cuota muere con rc distinto de cero y deja el
# aviso del límite en su log. El agente ya no puede reaccionar (sin cuota no
# habla con el modelo, así que ninguna skill sirve, `task-block` incluida);
# quien reacciona es este bucle, que es bash y sobrevive: anota la pausa, espera
# a que la ventana se reinicie y relanza la misma skill con el mismo prompt y
# los mismos flags. No se toca Notion ni el PR: una card puede morir antes de
# tener PR y el mecanismo debe valer igual para todas.

# Formas conocidas del aviso. Claude Code no ofrece comando ni endpoint para
# consultar la cuota desde un script, ni hook para este fallo: el texto del log
# es lo único legible. Si aparece una forma nueva, se añade aquí y se cubre con
# un caso en watch-test.sh.
QUOTA_RE='usage limit reached|limit will reset|(hit|reached) your (usage |session |weekly |5-hour )*limit|(session|weekly|5-hour|five-hour|opus) limit reached'

quota_hit() { grep -qiE "$QUOTA_RE" "$1" 2>/dev/null; }

# Hora en que se reinicia la cuota. Lee el texto del log por stdin e imprime el
# epoch en segundos; no imprime nada si no encuentra ninguna hora, y entonces
# quien llama usa la espera fija.
quota_reset_epoch() {
  local text stamp frag tz day hhmm hh mm ampm spec now target
  text=$(tr '\n' ' ' | tr -s ' ')

  # 1. Forma legible por máquina: `Claude AI usage limit reached|1757558400`,
  #    el epoch en segundos (o en milisegundos, de ahí los 13 dígitos).
  stamp=$(printf '%s' "$text" | grep -oiE 'usage limit reached\|[0-9]{9,13}' | head -1)
  if [ -n "$stamp" ]; then
    stamp=${stamp##*|}
    [ "${#stamp}" -ge 12 ] && stamp=$((stamp / 1000))
    printf '%s' "$stamp"
    return 0
  fi

  # 2. Forma para el humano: "resets 3pm (America/Los_Angeles)", "your limit
  #    will reset at 10:30am", "weekly limit reached ∙ resets Feb 3 at 10am".
  frag=$(printf '%s' "$text" | grep -oiE 'reset[s]?[^.;]{0,60}' | head -1)
  [ -n "$frag" ] || return 1
  tz=$(printf '%s' "$frag" | grep -oE '[A-Za-z]+/[A-Za-z_]+' | head -1)
  day=$(printf '%s' "$frag" | grep -oiE '(Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec)[a-z]* [0-9]{1,2}' | head -1)
  hhmm=$(printf '%s' "$frag" | grep -oiE '[0-9]{1,2}(:[0-9]{2})? ?(am|pm)' | head -1)
  if [ -n "$hhmm" ]; then
    ampm=$(printf '%s' "$hhmm" | grep -oiE 'am|pm' | tr '[:upper:]' '[:lower:]')
    mm=$(printf '%s' "$hhmm" | grep -oE ':[0-9]{2}' | tr -d ':')
    hh=$(printf '%s' "$hhmm" | grep -oE '^[0-9]{1,2}')
    hh=$((10#$hh % 12))
    [ "$ampm" = "pm" ] && hh=$((hh + 12))
  else
    hhmm=$(printf '%s' "$frag" | grep -oE '[0-9]{1,2}:[0-9]{2}' | head -1)
    [ -n "$hhmm" ] || return 1
    hh=${hhmm%%:*}
    mm=${hhmm##*:}
  fi
  spec=$(printf '%02d:%02d' "$((10#$hh))" "$((10#${mm:-0}))")
  [ -n "$day" ] && spec="$day $spec"
  # Sin zona en el mensaje se usa la del contenedor: es la única disponible y
  # una hora mal interpretada solo alarga o acorta la espera, nunca pierde el
  # relanzamiento, que además está acotado por QUOTA_MIN_WAIT y QUOTA_MAX_WAIT.
  if [ -n "$tz" ]; then
    target=$(TZ="$tz" date -d "$spec" +%s 2>/dev/null) || return 1
  else
    target=$(date -d "$spec" +%s 2>/dev/null) || return 1
  fi
  [ -n "$target" ] || return 1
  now=$(date +%s)
  # "3pm" sin fecha y ya pasado es el de mañana.
  if [ -z "$day" ] && [ "$target" -le "$now" ]; then
    target=$((target + 86400))
  fi
  printf '%s' "$target"
}

# Pausa por cuota agotada: anota hasta cuándo y relanza al reanudarse. La
# espera corre en segundo plano para que el bucle siga atendiendo otros PRs; el
# candado de run_skill impide que el relanzamiento coincida con otra skill.
quota_pause() {  # quota_pause <nombre> <prompt> <clave de launched o -> <intento> <log> [modelo forzado] [Clave de Notion]
  local name=$1 prompt=$2 key=$3 attempt=$4 logf=$5 forzado=${6:-} clave=${7:-} epoch now wait until
  if [ "$key" != "-" ] && paused "$key"; then
    log "cuota agotada: $name ya tiene un relanzamiento programado; no se duplica"
    return
  fi
  if [ "$attempt" -ge "$QUOTA_RETRIES" ]; then
    log "cuota agotada: $name sin más intentos (tope de $QUOTA_RETRIES); no se relanza, ver $logf"
    return
  fi
  now=$(date +%s)
  epoch=$(quota_reset_epoch < "$logf")
  if [ -n "$epoch" ]; then
    wait=$((epoch - now))
  else
    wait=$QUOTA_WAIT
    log "cuota agotada: $name sin hora de reinicio legible en el aviso; espera fija de ${QUOTA_WAIT}s"
  fi
  [ "$wait" -lt "$QUOTA_MIN_WAIT" ] && wait=$QUOTA_MIN_WAIT
  [ "$wait" -gt "$QUOTA_MAX_WAIT" ] && wait=$QUOTA_MAX_WAIT
  until=$(date -d "@$((now + wait))" +%FT%T%:z)
  if [ "$key" != "-" ]; then unmark "$key"; mark "cuota:$key"; fi
  log "cuota agotada: $name en pausa hasta $until (intento $((attempt + 1)) de $QUOTA_RETRIES)"
  (
    sleep "$wait"
    if [ "$key" != "-" ]; then unmark "cuota:$key"; mark "$key"; fi
    log "cuota reanudada: relanzando $name"
    run_skill "$name" "$prompt" "$key" "$((attempt + 1))" "$forzado" "$clave"
  ) &
}

# --- Error transitorio de la API antes del primer turno (DEVKIT-124) --------
# Un `claude -p` puede morir con un 529 Overloaded, otro 5xx, un "overloaded"
# genérico o un timeout de conexión antes de que el agente alcance a hacer
# nada: la evidencia es la misma respuesta de siempre (JSON con `result`,
# `num_turns` y `total_cost_usd`), pero con turnos <= 1 y costo = 0 -no llegó
# a trabajar-. Un turno con más trabajo o algún costo ya no cuenta: ahí el
# agente sí llegó a hacer algo y un reintento automático pisaría ese trabajo.

TRANSIENT_RE='API [Ee]rror:[[:space:]]*5[0-9]{2}|[Oo]verloaded|[Tt]imed? ?out'

# ¿La respuesta de <logf> es un error transitorio de la API? Turnos y costo
# se leen del mismo JSON que ya usa `--resumen`.
transient_hit() {  # transient_hit <logf>
  local logf=$1 resultado turnos costo
  resultado=$(tail -1 "$logf" 2>/dev/null | jq -r '.result // ""' 2>/dev/null)
  printf '%s' "$resultado" | grep -qE "$TRANSIENT_RE" || return 1
  turnos=$(tail -1 "$logf" 2>/dev/null | jq -r '.num_turns // empty' 2>/dev/null)
  [ -n "$turnos" ] || return 1
  [ "$turnos" -le 1 ] 2>/dev/null || return 1
  costo=$(tail -1 "$logf" 2>/dev/null | jq -r '.total_cost_usd // empty' 2>/dev/null)
  [ -n "$costo" ] || return 1
  awk -v c="$costo" 'BEGIN { exit !(c == 0) }'
}

# Reintento con espera creciente (DEVKIT_WATCH_TRANSIENT_WAITS, 2/5/15 min por
# defecto) y tope de $TRANSIENT_RETRIES intentos. Igual que `quota_pause`, la
# entrada de `launched` se reescribe como `transitorio:<clave>` mientras el
# reintento espera -el bucle principal no debe relanzar la misma skill por su
# cuenta durante la espera- y vuelve a su forma normal justo antes de correr
# `run_skill` de nuevo. Al cuarto fallo seguido no hace nada más: la ALARMA ya
# quedó en watch.log (la registra `run_skill`, igual que cualquier otro
# error) y el sha queda marcado como hoy, sin relanzarse solo.
transient_retry() {  # transient_retry <nombre> <prompt> <clave de launched o -> <intento> <log> [modelo forzado] [Clave]
  local name=$1 prompt=$2 key=$3 attempt=$4 logf=$5 forzado=${6:-} clave=${7:-} wait idx
  if [ "$attempt" -gt "$TRANSIENT_RETRIES" ]; then
    log "$name sin más reintentos por error transitorio de la API (tope de $TRANSIENT_RETRIES); ver $logf"
    return
  fi
  if [ "$key" != "-" ]; then unmark "$key"; mark "transitorio:$key"; fi
  idx=$((attempt - 1))
  wait=${TRANSIENT_WAITS[$idx]}
  log "$name reintento $attempt/$TRANSIENT_RETRIES por error transitorio de la API, en ${wait}s: ver $logf"
  (
    sleep "$wait"
    if [ "$key" != "-" ]; then unmark "transitorio:$key"; mark "$key"; fi
    run_skill "$name" "$prompt" "$key" "$((attempt + 1))" "$forzado" "$clave"
  ) &
}

# Alarma 1 de 4 (DEVKIT-46): mientras el `claude -p` de un skill corre en
# segundo plano, avisa una sola vez si supera SKILL_TIMEOUT segundos. Sondea
# cada SKILL_POLL segundos con `kill -0`; ambos son configurables para que la
# prueba no tenga que esperar 20 minutos de verdad.
#
# Tope duro (DEVKIT-185): a los SKILL_KILL segundos ya no solo avisa, mata el
# árbol completo con `detener_arbol` -mismo mecanismo que el vigilante de
# modo alto, DEVKIT-137- y deja una marca en `$RUN_DIR/$name.matada` con los
# segundos corridos, antes de matar: `run_skill` la lee al volver de `wait`
# para saber que el corte fue el tope de tiempo, no un error cualquiera:
# comenta en la card y reintenta una vez; al segundo corte la bloquea
# (DEVKIT-380).
watch_long_running() {  # watch_long_running <nombre> <pid>
  local name=$1 pid=$2 waited=0 alarmed=0
  while kill -0 "$pid" 2>/dev/null; do
    sleep "$SKILL_POLL"
    waited=$((waited + SKILL_POLL))
    if [ "$alarmed" -eq 0 ] && [ "$waited" -ge "$SKILL_TIMEOUT" ]; then
      log "ALARMA: $name lleva $((waited / 60)) min corriendo (límite ${SKILL_TIMEOUT}s)"
      alarmed=1
    fi
    if [ "$waited" -ge "$SKILL_KILL" ]; then
      echo "$waited" > "$RUN_DIR/$name.matada" 2>/dev/null
      detener_arbol "$pid"
      log "ALARMA: $name matada a los $((waited / 60)) min (tope de tiempo, límite ${SKILL_KILL}s)"
      break
    fi
  done
}

# --- Modo alto: terminar la skill en curso (DEVKIT-137) --------------------
# `run_skill` lanza `devkit-run --sync` en segundo plano y espera con `wait`
# (más abajo): un SIGTERM al pid que guarda no basta, bash no lo reenvía a
# sus hijos, y el `claude -p` real es descendiente de ese proceso, no el
# proceso mismo. `matar_arbol` baja por `pgrep -P` antes de matar cada nivel,
# de las hojas hacia la raíz, para no perder de vista a un hijo cuyo padre ya
# murió.
matar_arbol() {  # matar_arbol <pid> <señal>
  local pid=$1 senal=$2 hijo
  for hijo in $(pgrep -P "$pid" 2>/dev/null); do
    matar_arbol "$hijo" "$senal"
  done
  kill -s "$senal" "$pid" 2>/dev/null
}

# SIGTERM al árbol completo y, si sigue vivo a los ALTO_KILL_WAIT segundos
# (10 por defecto, criterio de aceptación de DEVKIT-137), SIGKILL.
ALTO_KILL_WAIT="${DEVKIT_WATCH_ALTO_KILL_WAIT:-10}"
detener_arbol() {  # detener_arbol <pid raíz>
  local pid=$1 esperado=0
  matar_arbol "$pid" TERM
  while [ "$esperado" -lt "$ALTO_KILL_WAIT" ] && kill -0 "$pid" 2>/dev/null; do
    sleep 1
    esperado=$((esperado + 1))
  done
  kill -0 "$pid" 2>/dev/null && matar_arbol "$pid" KILL
  return 0
}

# Una pasada del vigilante de modo alto: si hay una skill en curso (EN_CURSO,
# que `run_skill` escribe y borra) y el modo es alto, la mata, libera
# skill.lock -al morir el pid que `run_skill` espera con `wait`, ese mismo
# proceso sigue su curso normal y suelta el candado él solo, sin que este
# vigilante lo toque- y bloquea la card con el motivo del humano. Corre en un
# proceso aparte del bucle principal (más abajo, junto a MERGED_PID): el
# bucle está bloqueado en `wait` durante toda la skill, así que nada dentro
# de él puede notar el cambio de modo a tiempo.
vigilar_alto_once() {
  [ "$(modo_actual)" = alto ] || return 0
  [ -f "$EN_CURSO" ] || return 0
  local name clave pid
  IFS=$'\t' read -r name clave pid < "$EN_CURSO"
  if [ -z "${pid:-}" ] || ! kill -0 "$pid" 2>/dev/null; then
    rm -f "$EN_CURSO"
    return 0
  fi
  detener_arbol "$pid"
  log "modo alto: detenido $name ${clave:--}"
  if [ -n "$clave" ] && [ "$clave" != - ]; then
    "$TASK_BLOCK" "$clave" "alto del humano" >/dev/null 2>&1
  fi
  rm -f "$EN_CURSO"
}

# run_skill <nombre del log> <prompt> [clave de launched] [intento]. Lanza el
# prompt con `devkit-run.sh --sync`, que resuelve modelo y esfuerzo por rol y
# corre `claude -p`; la última línea de su JSON trae costo, tokens y turnos,
# que es la medida de cada ciclo. Al terminar se registra el estado del
# trabajo, para que un corte sea visible, y si el corte fue por cuota se
# programa el relanzamiento.
#
# <modelo forzado> (quinto argumento, opcional) reemplaza al modelo del rol:
# lo usa el relanzamiento de un task-fix vacío (DEVKIT-57). El modelo con el
# que corrió queda en ULTIMO_MODELO para quien llama.
#
# <clave> (sexto argumento, opcional): la Clave de Notion, para el corte por
# presupuesto (DEVKIT-94). task-fix y task-document ya la traen en `prompt`
# ("/task-fix DEVKIT-94 ..."); pr-review no ("/pr-review 68"), así que quien
# la conoce por el título del PR la pasa aparte.
#
# TOPE_INTENTO lo pone esta misma función al reintentar tras el tope de
# tiempo (DEVKIT-380); quien llama desde fuera no la usa. ULTIMO_LOG queda con
# el log del último intento, para quien lee el resultado.
run_skill() {
  local name=$1 prompt=$2 key=${3:--} attempt=${4:-1} forzado=${5:-} clave=${6:-} logf rc summary modelo esfuerzo presupuesto ronda skill_pid watcher_pid resultado en_linea turnos_reales clave_en_curso matada_min
  # Guarda de modo (DEVKIT-137, H3 de la revisión sobre el PR #103): en alto
  # no se lanza nada, ni siquiera un relanzamiento ya programado por
  # `quota_pause`/`transient_retry` que despierta después del corte. Se
  # comprueba antes de resolver modelo/candado (para no gastar la sonda de
  # `--rol` en vano) y otra vez justo después de tomar el candado, porque la
  # espera de `flock` puede tardar y el modo cambiar mientras tanto.
  #
  # `unmark`: quien llama (`caso_fix`/`caso_revisar`/`caso_fix_humano`,
  # `quota_pause`/`transient_retry`) ya marcó `$key` en `launched` antes de
  # este `run_skill` que corta sin lanzar nada. Sin desmarcarla, la próxima
  # pasada en trabajo la ve marcada y `avisar_si_lanzada` deja el PR "ya
  # lanzada; esperando" para siempre (H6 de la revisión sobre el PR #103).
  if [ "$(modo_actual)" = alto ]; then
    log "$name no se lanza: modo alto"
    [ "$key" = - ] || unmark "$key"
    return 76
  fi
  # Sesión de Claude caducada (DEVKIT-388): mismo trato, con 77. La marca la
  # quita la sonda de `pasada` o una skill lanzada a mano que termine bien.
  if [ -f "$SESION_FILE" ]; then
    log "$name no se lanza: sesión de Claude caducada"
    [ "$key" = - ] || unmark "$key"
    return 77
  fi
  logf="$RUN_DIR/$name.log"
  ULTIMO_LOG=$logf
  # `--rol` antes de la línea "lanzando" (DEVKIT-81): la fila de --estado
  # muestra modelo y esfuerzo desde que aparece, no solo al terminar. Costo:
  # mientras `--rol` espera la sonda de modelo (`modelo_disponible`), hasta
  # `MODEL_CHECK_TIMEOUT` por modelo de `frontera`, el lanzamiento no tiene
  # ninguna línea en watch.log -la de la sonda recién se escribe cuando esta
  # termina, no mientras corre- y por lo tanto no aparece en `--estado`. Es la
  # misma espera que ya describía la ampliación de DEVKIT-57 ("aunque
  # espere ... a la sonda de modelos"), sin cubrirla.
  read -r modelo esfuerzo presupuesto ronda < <("$DEVKIT_RUN" --rol "$prompt")
  [ -z "$forzado" ] || modelo=$forzado
  ULTIMO_MODELO=$modelo
  # Se corta por caracteres, como `prompt_en_linea` de devkit-run.sh: `cut -c`
  # corta por bytes y partiría un acento, y --estado ya no reconocería la
  # línea.
  en_linea=$(printf '%s' "$prompt" | tr '\n"' '  ')
  log "$(printf '%s lanzando (origen=bucle) modelo=%s esfuerzo=%s ronda=%s: "%s" log=%s' \
    "$name" "${modelo:--}" "${esfuerzo:--}" "${ronda:--}" "${en_linea:0:120}" "$logf")"
  # Un solo `claude -p` a la vez: desde DEVKIT-27 un relanzamiento por cuota
  # puede despertar mientras el bucle atiende otro PR, y dos agentes sobre el
  # mismo workspace se pisarían la rama.
  exec 9>"$LOCK"
  if ! flock -n 9; then
    log "$name espera: otra skill ocupa el workspace"
    flock 9
  fi
  if [ "$(modo_actual)" = alto ]; then
    log "$name no se lanza: modo alto (tras esperar el candado)"
    [ "$key" = - ] || unmark "$key"
    flock -u 9
    exec 9>&-
    return 76
  fi
  if [ -f "$SESION_FILE" ]; then
    log "$name no se lanza: sesión de Claude caducada (tras esperar el candado)"
    [ "$key" = - ] || unmark "$key"
    flock -u 9
    exec 9>&-
    return 77
  fi
  # Con el candado tomado: task-block.sh, llamado por la skill o por --sync,
  # lo sabe por DEVKIT_LOCK_HELD y guarda el wip sin pedirlo otra vez.
  # DEVKIT_LANZADOR=watch le dice a task-fix que lo lanzó el bucle: sin ella,
  # su `devkit-fix` lleva `manual=1` y reinicia la guarda (DEVKIT-56).
  # DEVKIT_RONDA pasa la ronda que ya leyó `--rol`: `--sync` no vuelve a
  # consultar el PR ni repite sus avisos (DEVKIT-61).
  DEVKIT_LOCK_HELD=1 DEVKIT_LANZADOR=watch DEVKIT_MODELO_FORZADO="$forzado" DEVKIT_RONDA="${ronda:-}" \
    "$DEVKIT_RUN" --sync "$prompt" >"$logf" 2>&1 &
  skill_pid=$!
  # Clave del EN_CURSO: la que ya nos pasaron (pr-review, que no la trae en
  # su propio prompt) o la que aparece en el prompt (task-fix/task-document,
  # que sí la traen, DEVKIT-137). El vigilante de modo alto la usa para
  # bloquear la card correcta.
  clave_en_curso=${clave:-$(printf '%s' "$prompt" | grep -oE '[A-Z][A-Z0-9]+-[0-9]+' | head -1)}
  printf '%s\t%s\t%s\n' "$name" "${clave_en_curso:--}" "$skill_pid" > "$EN_CURSO" 2>/dev/null
  # Limpia una marca vieja del mismo nombre antes de vigilar de nuevo: si
  # watch.sh murió entre una matada anterior y su lectura, un relanzamiento
  # con el mismo nombre (mismo PR y sha) heredaba esa marca vieja y el corte
  # nuevo se leía como tope de tiempo aunque terminara por su cuenta.
  rm -f "$RUN_DIR/$name.matada"
  watch_long_running "$name" "$skill_pid" &
  watcher_pid=$!
  wait "$skill_pid"
  rc=$?
  rm -f "$EN_CURSO"
  # DEVKIT-185: si el corte fue el tope de tiempo, `watch_long_running` es
  # quien mató a `$skill_pid` y todavía le falta dejar su propia ALARMA antes
  # de volver -la marca ya existe para entonces, escrita antes de matar-.
  # Matarlo también, como el resto de los casos, es una carrera real que
  # puede cortarle esa línea a medias: alcanza con esperarlo, ya rompió su
  # propio bucle y va a terminar solo, apenas un instante más tarde.
  if [ -f "$RUN_DIR/$name.matada" ]; then
    wait "$watcher_pid" 2>/dev/null
  else
    kill "$watcher_pid" 2>/dev/null; wait "$watcher_pid" 2>/dev/null
  fi
  flock -u 9
  exec 9>&-
  matada_min=""
  if [ -f "$RUN_DIR/$name.matada" ]; then
    matada_min=$(( $(cat "$RUN_DIR/$name.matada" 2>/dev/null || echo 0) / 60 ))
    rm -f "$RUN_DIR/$name.matada"
  fi
  summary=$("$DEVKIT_RUN" --resumen "$logf" "$modelo" "$esfuerzo" "$presupuesto" "${ronda:--}")
  # rc=3 (DEVKIT-93, "nada que revisar") corta antes de cualquier `claude -p`
  # real: no hay session_id que buscar. `guardar_transcripcion` vive en
  # devkit-run.sh (DEVKIT-102): así también cubre `--worker` (task-start,
  # task-close, epic-plan y los lanzamientos manuales), no solo el bucle.
  [ "$rc" -eq 3 ] || "$DEVKIT_RUN" --guardar-transcripcion "$logf" "$RUN_DIR/$name-transcript.jsonl"
  # DEVKIT-388: la credencial vencida no es culpa de la card ni del PR. Sin
  # reintentos por cuota o error transitorio y sin bloqueo: se desmarca para
  # que el bucle lo relance cuando la sesión vuelva.
  # El `grep` evita arrancar devkit-run.sh en los cortes que no son de la API.
  if [ $rc -ne 3 ] && [ -z "$matada_min" ] && tail -1 "$logf" 2>/dev/null | grep -q api_error \
     && "$DEVKIT_RUN" --fallo-sesion "$prompt" "$logf"; then
    [ $rc -ne 0 ] || rc=1
    log "ALARMA: $name terminó con error (rc=$rc): sesión de Claude caducada: ejecuta claude y /login; $summary"
    [ "$key" = - ] || unmark "$key"
    work_state
    return 77
  fi
  if [ $rc -eq 0 ]; then
    if [ -f "$SESION_FILE" ]; then
      rm -f "$SESION_FILE"
      log "sesión de Claude recuperada; vuelven los lanzamientos"
    fi
    log "$name terminado: $summary"
    # Alarma 2 de 4: un `result` que termina en pregunta es la card en curso
    # cortando en seco en vez de resolver en un estado observable (AGENTS.md).
    resultado=$(tail -1 "$logf" 2>/dev/null | jq -r '.result // ""' 2>/dev/null)
    if "$DEVKIT_RUN" --pregunta-abierta "$resultado"; then
      log "ALARMA: $name terminó con una pregunta abierta en vez de un estado observable"
    fi
  elif [ $rc -eq 3 ]; then
    # DEVKIT-93: review-prep.sh (dentro de `run_claude`) decidió que no había
    # nada que revisar antes de gastar un turno de Opus; no es un error, así
    # que no hay ALARMA. El motivo va en texto plano en $logf, no JSON.
    log "$name no lanzó: nada que revisar ($(tr '\n' ' ' < "$logf" 2>/dev/null | sed -E 's/[[:space:]]+$//'))"
  elif [ -n "$matada_min" ]; then
    # DEVKIT-185: `watch_long_running` ya dejó su propia ALARMA en el momento
    # del corte; esta repite el formato de la alarma 3 de 4 -mismo prefijo
    # que reconoce `estado_filas` en devkit-run.sh para el cierre de la fila-
    # con "tope de tiempo" para que la tabla de `--estado` distinga este
    # corte de un error cualquiera. `--skill-matada` es quien de verdad avisa
    # a la card (Notion): comenta en el primer corte y la bloquea en el
    # segundo (DEVKIT-380). El reintento va más abajo.
    log "ALARMA: $name terminó con error (rc=$rc): tope de tiempo, matada a los $matada_min min; ver $logf"
    "$DEVKIT_RUN" --skill-matada "$prompt" "$logf" "$matada_min" "$clave" "${TOPE_INTENTO:-1}"
  else
    # Alarma 3 de 4: cualquier skill que termina con error.
    log "ALARMA: $name terminó con error (rc=$rc): $summary; ver $logf"
  fi
  # DEVKIT-94, H1 del informe sobre el PR #68: antes esto solo quedaba como
  # aviso dentro de `summary` ("excede el presupuesto..."); pr-review,
  # task-fix y task-document del ciclo automático corren por acá (`--sync`).
  # DEVKIT-105: el presupuesto de `presupuesto.<skill>` es una meta de
  # optimización, no un límite -exceder el presupuesto nunca bloquea la
  # card, en ningún camino (`--sync` ni `--worker`)-, así que
  # `--presupuesto-corte` solo avisa: ALARMA en watch.log y un comentario en
  # la card.
  turnos_reales=$(tail -1 "$logf" 2>/dev/null | jq -r '.num_turns // empty' 2>/dev/null)
  if [ -n "$presupuesto" ] && [ "$presupuesto" != - ] && [ -n "$turnos_reales" ] \
     && [ "$turnos_reales" -gt "$presupuesto" ] 2>/dev/null; then
    "$DEVKIT_RUN" --presupuesto-corte "$prompt" "$logf" "$presupuesto" "$turnos_reales" "$clave"
  fi
  work_state
  # `$attempt` es el mismo contador para `quota_pause` y `transient_retry`
  # (DEVKIT-124, H3): si una cuota agotada alterna con un 529 sobre el mismo
  # lanzamiento, ambos gastan del mismo presupuesto de reintentos en vez de
  # tener el suyo propio. Es un caso raro -las dos causas de corte son
  # distintas- y no vale la pena separar los contadores para eso.
  # DEVKIT-380: una skill matada por tope de tiempo se reintenta una sola
  # vez, aquí mismo y no por las vías de cuota o error transitorio, aunque su
  # log truncado calzara por casualidad con uno de esos textos.
  if [ -n "$matada_min" ] && [ "${TOPE_INTENTO:-1}" -lt 2 ] && [ "$(modo_actual)" != alto ]; then
    # `local`, no `TOPE_INTENTO=2 run_skill`: ese prefijo la exporta, y las
    # autopruebas que corra el reintento la heredarían. Así la ven las
    # llamadas anidadas de este shell y ningún proceso hijo.
    local TOPE_INTENTO=2
    run_skill "$name-tope" "$prompt" "$key" "$attempt" "$forzado" "$clave"
    return $?
  fi
  if [ $rc -ne 0 ] && [ $rc -ne 3 ] && [ -z "$matada_min" ]; then
    if quota_hit "$logf"; then
      quota_pause "$name" "$prompt" "$key" "$attempt" "$logf" "$forzado" "$clave"
    elif transient_hit "$logf"; then
      transient_retry "$name" "$prompt" "$key" "$attempt" "$logf" "$forzado" "$clave"
    elif [ "$(modo_actual)" = alto ]; then
      : # DEVKIT-137: `vigilar_alto_once` ya mató este árbol y bloqueó la card
        # con "alto del humano", en un proceso aparte; el `rc` que queda acá
        # es el de ese SIGTERM/SIGKILL, no un corte mudo que nadie explicó.
        # Un segundo `task-block.sh` de `--skill-crash` pisaría ese motivo
        # real con uno genérico.
    else
      # DEVKIT-247: un corte real, mudo, que no es cuota, ni un 5xx/timeout
      # transitorio, ni el tope de tiempo -el caso de origen: `env`/`claude`
      # muriendo con "Argument list too long" antes de escribir una sola
      # línea de JSON-. Sin este aviso la ALARMA de arriba quedaba solo en
      # watch.log y la card seguía en Revisión automática esperando un
      # veredicto que pr-review/task-fix nunca llegaron a publicar.
      # `--skill-crash` bloquea con el motivo: qué skill falló y la última
      # línea real del log, no solo el rc.
      "$DEVKIT_RUN" --skill-crash "$prompt" "$logf" "$rc" "$clave_en_curso"
    fi
  fi
  return $rc
}

# Costo total del ciclo de un PR: suma "costo=" de todas sus líneas en
# watch.log (pr-review-<n>-*, task-fix-<n>-*, task-document-<n>-*, task-block-<n>,
# task-close-<n>), no solo el último task-close, porque el mismo PR pudo
# pasar por varias rondas de revisión y corrección. Se imprime al cerrar.
cycle_cost() {  # cycle_cost <num> [archivo de log, para la prueba]
  local num=$1 file=${2:-$WATCH_LOG_FILE}
  # `(-[0-9A-Za-z]+)*` en vez de `?`: task-fix-<n>-humano-<fecha> tiene dos
  # segmentos de sufijo, no uno.
  grep -E " (pr-review|task-fix|task-document|task-block|task-close)-$num(-[0-9A-Za-z]+)* (terminado|falló)" "$file" 2>/dev/null \
    | grep -oE 'costo=[0-9.]+' | cut -d= -f2 \
    | awk '{s+=$1} END{printf "%.4f", s+0}'
}

# Clave del título del PR, solo si es de este proyecto y no es la -0. El título
# empieza por la Clave (task-submit) o es `feat|fix|chore(<Clave>): ...`
# (DEVKIT-273). review-prep.sh, review-publish.sh, fix-publish.sh y
# devkit-run.sh reconocen las mismas dos formas.
key_of() {  # key_of <título> <código>
  local key
  key=$(printf '%s\n' "$1" | sed -nE 's/^((feat|fix|chore)\(([A-Z][A-Z0-9]+-[0-9]+)\):|([A-Z][A-Z0-9]+-[0-9]+)).*/\3\4/p')
  [ -n "$key" ] || return 1
  [ -z "$2" ] || [ "${key%%-*}" = "$2" ] || return 1
  [ "${key##*-}" != "0" ] || return 1
  printf '%s' "$key"
}

# Un PR abierto cuyo título no da Clave queda fuera del ciclo: se avisa una vez
# (DEVKIT-273). `dk --estado` arma sus filas `sin Clave` con estas dos líneas,
# así que quien cambie el texto cambia también `filas_sin_clave`. Un draft o
# una Clave -0 (declarar.sh, template-propagate) quedan fuera a propósito.
atender_sin_clave() {  # atender_sin_clave <num> <título> <draft: true|false>
  local num=$1 title=$2 draft=$3 lkey="sinclave:$1"
  if [ "$draft" = true ] || [[ $title =~ ^((feat|fix|chore)\()?[A-Z][A-Z0-9]+-0([^0-9]|$) ]]; then
    olvidar_sin_clave "$num" "borrador o Clave -0"
    return 0
  fi
  launched "$lkey" && return 0
  mark "$lkey"
  log "PR #$num sin Clave reconocible en el título; el bucle no lo toca: $(printf '%s' "$title" | tr -d '[:cntrl:]')"
}

olvidar_sin_clave() {  # olvidar_sin_clave <num> <motivo>
  launched "sinclave:$1" || return 0
  unmark "sinclave:$1"
  log "PR #$1 deja de estar sin Clave: $2"
}

# Los PRs avisados que ya no están abiertos (cerrados o mergeados).
limpiar_sin_clave() {  # limpiar_sin_clave <números de PR abiertos, uno por línea>
  local num
  while read -r -u 4 num; do
    grep -qxF "$num" <<<"$1" || olvidar_sin_clave "$num" "ya no está abierto"
  done 4< <(sed -n 's/^sinclave://p' "$LAUNCHED" 2>/dev/null)
}

# Alarma 4 de 4 (DEVKIT-46): decisión pura, sin git ni gh, para que
# watch-test.sh la pruebe con datos sintéticos. `check_orphan_branch` reúne
# los tres datos (edad de la última actividad, en qué quedó el PR, si una skill
# sigue viva) y llama a esta función. `borrador` es un PR abierto en draft: la
# entrega no terminó (task-submit.sh lo marca listo al final, DEVKIT-506).
orphan_branch_alarm() {  # orphan_branch_alarm <edad en segundos> <PR: si|no|borrador> <skill viva: si|no>
  local age=$1 has_pr=$2 skill_alive=$3
  [ "$age" -ge "$ORPHAN_MAX_AGE" ] || return 1
  [ "$has_pr" != "si" ] || return 1
  [ "$skill_alive" = "no" ] || return 1
  return 0
}

# Sesión interactiva viva sobre este workspace (DEVKIT-46, H4 de la revisión):
# un humano trabajando a mano sobre una card `En progreso` (permitido por
# AGENTS.md) no toca `skill.lock` -ese candado es solo de `run_skill`-, así
# que sin esta señal la rama se ve huérfana aunque alguien la esté usando. Se
# reconoce por un `claude` sin `-p` (la TUI, no un `claude -p` headless) cuyo
# `cwd` es este mismo workspace: el host puede tener sesiones abiertas sobre
# otros proyectos, que no cuentan.
interactive_session_alive() {
  local pid cwd
  for pid in $(ps -eo pid=,comm= 2>/dev/null | awk '$2 == "claude" {print $1}'); do
    # `-ww`: sin ancho ilimitado, `ps` recorta la línea al COLUMNS del
    # entorno (una terminal integrada lo exporta,
    # DEVKIT-79) y una sesión interactiva con argumentos largos se vería sin
    # `-p`, como si fuera headless.
    ps -p "$pid" -o args= -ww 2>/dev/null | grep -qE '(^| )-p( |$)' && continue
    cwd=$(readlink -f "/proc/$pid/cwd" 2>/dev/null) || continue
    [ "$cwd" = "$WS" ] || continue
    return 0
  done
  return 1
}

# Rama en la que quedó el workspace, sin PR -o con el PR en borrador y su card
# En progreso (DEVKIT-510)- y sin ningún `claude -p` vivo hace más de
# ORPHAN_MAX_AGE segundos: la señal de que una ejecución se cortó a medias y
# nadie la está retomando. Un borrador sobre una card en otro estado no avisa;
# a Notion solo se le pregunta cuando lo demás ya se cumple. "Skill viva" se lee del candado de
# run_skill, no de la lista de procesos: si nadie tiene `skill.lock`, no hay
# un `claude -p` en curso sobre este workspace. Una sesión interactiva viva
# (ver interactive_session_alive) cuenta igual, aunque no toque el candado.
#
# La edad se mide desde la última señal de actividad, no solo desde el
# último commit: una rama recién creada por task-start hereda el timestamp
# del último commit de main (que puede ser viejo) y `exec >"$LOCK"` en
# run_skill actualiza el mtime del candado cada vez que una skill lo toma,
# así que sirve de proxy de "hace cuánto corrió algo aquí". Por eso esta
# función solo lo abre para lectura y no lo crea: con `>` reiniciaría su propio
# reloj en cada pasada (DEVKIT-555). Si la rama todavía no tiene commits
# propios sobre main, es demasiado pronto para medir: se sale sin evaluar la
# alarma (DEVKIT-46, H3 de la revisión).
#
# Un episodio es la rama más su última actividad: avisa una vez y la marca en
# `launched`; un commit o una skill que toma el candado abren otro.
check_orphan_branch() {
  local branch key committed lock_mtime last_activity now age has_pr skill_alive head_commit merge_base detalle estado lkey
  branch=$(git -C "$WS" rev-parse --abbrev-ref HEAD 2>/dev/null) || return
  case "$branch" in HEAD|main|"") return ;; esac
  head_commit=$(git -C "$WS" rev-parse HEAD 2>/dev/null) || return
  merge_base=$(git -C "$WS" merge-base HEAD main 2>/dev/null) || merge_base=""
  [ "$head_commit" != "$merge_base" ] || return
  committed=$(git -C "$WS" log -1 --format=%ct 2>/dev/null) || return
  last_activity=$committed
  if [ -f "$LOCK" ]; then
    lock_mtime=$(stat -c %Y "$LOCK" 2>/dev/null || stat -f %m "$LOCK" 2>/dev/null) || lock_mtime=0
    [ "$lock_mtime" -le "$last_activity" ] || last_activity=$lock_mtime
  fi
  now=$(date +%s)
  age=$((now - last_activity))
  skill_alive=no
  if [ -e "$LOCK" ] && exec 8<"$LOCK"; then
    flock -n 8 || skill_alive=si
    exec 8<&-
  fi
  if [ "$skill_alive" = no ] && interactive_session_alive; then skill_alive=si; fi
  # gh no respondió: se reintenta en la vuelta siguiente.
  has_pr=$(gh pr list --head "$branch" --state all --limit 1 --json state,isDraft \
    --jq 'if length == 0 then "no" elif .[0].state == "OPEN" and .[0].isDraft then "borrador" else "si" end' \
    2>/dev/null) || return
  key=$(printf '%s' "$branch" | grep -oE '[A-Z][A-Z0-9]+-[0-9]+' | head -1)
  orphan_branch_alarm "$age" "$has_pr" "$skill_alive" || return 0
  lkey="huerfana:$branch:$last_activity"
  launched "$lkey" && return 0
  detalle="sin PR y sin skill viva"
  if [ "$has_pr" = borrador ]; then
    [ -n "$key" ] || return 0
    estado=$("$NOTION_BIN" card "$key" 2>/dev/null | jq -r '.estado // ""' 2>/dev/null)
    [ "$estado" = "En progreso" ] || return 0
    detalle="con el PR en borrador y sin skill viva"
  fi
  mark "$lkey"
  log "ALARMA: rama $branch (${key:-sin Clave}) $detalle hace $((age / 60)) min"
}

# --- Aviso de card esperando aprobación (DEVKIT-470) -------------------------

# A quién mencionar: `reviewer` de .devkit/devkit.toml o el dueño del repo si
# es una persona, la misma regla con la que review-publish.sh pide el review.
# Vacío si no hay ninguno o si es la propia cuenta máquina.
revisor_humano() {
  local revisor
  revisor=$(sed -n 's/^reviewer[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' "$WS/.devkit/devkit.toml" 2>/dev/null | head -1)
  if [ -z "$revisor" ] && [ "$(gh api "repos/{owner}/{repo}" --jq .owner.type 2>/dev/null)" = User ]; then
    revisor=$(gh api "repos/{owner}/{repo}" --jq .owner.login 2>/dev/null)
  fi
  [ "$revisor" = "$BOT" ] || printf '%s' "$revisor"
}

# Entrada: `gh pr view` del PR de una card en Lista para merge. Salida: si
# todavía espera al humano (si|no), la fecha del último informe devkit-review
# -identifica el episodio- y la del aviso ya publicado para él, o "-". No
# espera nada quien ya está aprobado o mergeado, ni un draft o un PR en
# conflicto: aprobarlos no destrabaría la cola.
ESPERA_APROBACION='
([ .reviews[]? | select((.body // "") | test("<!-- devkit-review sha=")) | .submittedAt ] | max // "") as $informe
| (.state != "OPEN" or .isDraft == true or .mergeable == "CONFLICTING"
   or .reviewDecision == "APPROVED"
   or ((.reviewDecision // "") == ""
       and any(.reviews[]?; .state == "APPROVED" and .author.login != $bot))) as $resuelto
| ([ .comments[]? | select(((.body // "") | contains("<!-- devkit-espera -->")) and .createdAt >= $informe)
     | .createdAt ] | first // "-") as $aviso
| [ (if $resuelto then "no" else "si" end), (if $informe == "" then "-" else $informe end), $aviso ]
| @tsv
'

# Una card en Lista para merge con PR sin aprobar: comenta una vez por
# episodio y, pasado APPROVAL_MAX_AGE, deja la alarma. El aviso vive en el PR,
# así sobrevive a un `devkit recreate`; la espera se mide desde el informe, o
# desde el aviso si la card llegó sin informe.
atender_espera() {  # atender_espera <Clave> <url del PR>
  local clave=$1 url=$2 espera informe aviso revisor cuerpo desde edad lkey
  IFS=$'\t' read -r espera informe aviso < <(
    gh pr view "$url" --json state,isDraft,mergeable,reviewDecision,reviews,comments 2>/dev/null \
      | jq -r --arg bot "$BOT" "$ESPERA_APROBACION" 2>/dev/null
  )
  # Sin respuesta de gh no se sabe nada: se reintenta en la pasada siguiente.
  [ "${espera:-}" = si ] || return 0

  if [ "$aviso" = - ]; then
    revisor=$(revisor_humano)
    cuerpo="${revisor:+@$revisor }El devkit espera tu aprobación de **$clave**.

Aprueba el PR: $url
Las cards que dependen de ella no arrancan hasta que se mergee.

<!-- devkit-espera -->"
    if gh pr comment "$url" --body "$cuerpo" >/dev/null 2>&1; then
      log "espera: $clave espera aprobación, avisado en $url${revisor:+ a $revisor}"
      [ -n "$revisor" ] || log "ALARMA: aviso de $clave sin revisor a quién mencionar; declara reviewer en .devkit/devkit.toml"
    else
      lkey="espera-fallo:$url:$informe"
      launched "$lkey" || { mark "$lkey"; log "ALARMA: no pude comentar en $url que $clave espera aprobación; reintento en cada pasada"; }
    fi
  fi

  desde=$informe
  [ "$desde" != - ] || desde=$aviso
  [ "$desde" != - ] || return 0
  desde=$(date -d "$desde" +%s 2>/dev/null) || return 0
  edad=$(( $(date +%s) - desde ))
  [ "$edad" -ge "$APPROVAL_MAX_AGE" ] || return 0
  lkey="espera-alarma:$url:$informe"
  launched "$lkey" && return 0
  mark "$lkey"
  log "ALARMA: $clave lleva $((edad / 60)) min esperando aprobación"
}

# Cada card en Lista para merge del proyecto. Solo en modo trabajo: en pausa o
# en alto la cola está detenida por decisión del humano. Sin Notion no avisa;
# cola.sh ya deja su alarma por lo mismo en esta pasada.
avisar_espera_aprobacion() {
  local codigo activas clave url
  [ "$(modo_actual)" = trabajo ] && [ -n "$BOT" ] || return 0
  codigo=$(project_code)
  [ -n "$codigo" ] || return 0
  activas=$("$NOTION_BIN" activas "$codigo" 2>/dev/null) || return 0
  while IFS=$'\t' read -r -u 3 clave url; do
    atender_espera "$clave" "$url"
  done 3< <(jq -r '.[] | select(.nivel == "Tarea" and .estado == "Lista para merge" and (.pr // "") != "")
                   | [.clave, .pr] | @tsv' <<<"$activas" 2>/dev/null)
}

# Comando que lista los agentes vivos con su Clave y su paso (DEVKIT-46,
# contenido de DEVKIT-19). Un agente vivo es un `devkit-run.sh --worker` o
# `--sync` en curso: su línea de proceso trae "--worker /<skill> <Clave> ..."
# o "--sync /<skill> ...". Hasta DEVKIT-57 solo miraba `--worker`, y no veía
# nada de lo que lanza el bucle. Solo ve procesos: un lanzamiento que todavía
# no tiene proceso lo muestra `devkit-run --estado`.
agentes_vivos() {
  local lineas
  # `-ww`: mismo motivo que en interactive_session_alive (DEVKIT-79); sin
  # ella, una ruta de log larga queda fuera de la línea y el agente parece
  # no tener `--worker`/`--sync`.
  lineas=$(ps -eo pid=,args= -ww 2>/dev/null | grep -E -- '--(worker|sync) /' | grep -v grep)
  if [ -z "$lineas" ]; then
    echo "sin agentes vivos"
    return 0
  fi
  printf '%s\n' "$lineas" | while IFS= read -r linea; do
    local pid args paso clave
    pid=$(printf '%s' "$linea" | awk '{print $1}')
    args=$(printf '%s' "$linea" | cut -d' ' -f2-)
    paso=$(printf '%s' "$args" | grep -oE -- '--(worker|sync)[[:space:]]+/[a-zA-Z-]+' | grep -oE '/[a-zA-Z-]+$' | tr -d '/')
    clave=$(printf '%s' "$args" | grep -oE '[A-Z][A-Z0-9]+-[0-9]+' | head -1)
    printf '%s\t%s\t%s\n' "$pid" "${clave:-?}" "${paso:-?}"
  done
  return 0
}

# Código del proyecto. Se relee en cada vuelta: en un proyecto nuevo,
# .devkit/devkit.toml arranca con `project = "PROJ"` y project-init lo corrige
# después, sin reiniciar el contenedor.
project_code() {
  [ -f "$WS/.devkit/devkit.toml" ] || return 0
  sed -n 's/^project[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' "$WS/.devkit/devkit.toml" | head -1
}

# --- Card varada En progreso (DEVKIT-550) ------------------------------------
# Una Tarea `En progreso` con `PR` vacío nunca terminó de entregarse:
# task-submit.sh escribe `PR` junto con `Revisión automática`. Imprime
# `varada<TAB>Clave` por cada una, o `ocupada<TAB>Clave` si alguien tiene
# `skill.lock` o hay una sesión interactiva sobre el workspace. Las de
# `Agente` = `humano` no salen: solo una persona puede hacerlas. Solo lee.
# Sale con 1, sin nada en stdout, si no puede saberlo: un "no sé" no es
# "ninguna".
cards_varadas() {
  local codigo activas claves clave estado=varada
  codigo=$(project_code)
  [ -n "$codigo" ] || { echo "watch.sh: sin código de proyecto en $WS/.devkit/devkit.toml" >&2; return 1; }
  activas=$("$NOTION_BIN" activas "$codigo") || return 1
  # Con la respuesta vacía `jq` sale con 0, así que se comprueba la forma antes.
  jq -es 'length == 1 and (.[0] | type == "array")' >/dev/null 2>&1 <<<"$activas" \
    || { echo "watch.sh: Notion no respondió una lista de cards" >&2; return 1; }
  claves=$(jq -r '.[] | select(.nivel == "Tarea" and .estado == "En progreso"
                              and (.pr // "") == "" and .agente != "humano") | .clave' <<<"$activas") || return 1
  [ -n "$claves" ] || return 0
  # Lectura, no escritura: abrir el candado con `>` le cambiaría la fecha, que
  # es el reloj de actividad de la alarma de rama huérfana.
  if [ -e "$LOCK" ] && exec 8<"$LOCK"; then
    flock -n 8 || estado=ocupada
    exec 8<&-
  fi
  [ "$estado" = ocupada ] || ! interactive_session_alive || estado=ocupada
  while IFS= read -r clave; do
    printf '%s\t%s\n' "$estado" "$clave"
  done <<<"$claves"
}

# --- Retoma de la card varada (DEVKIT-551) -----------------------------------
# `cola.sh` no entrega nada mientras haya una Tarea `En progreso`, así que una
# que quedó sin nadie encima detiene el proyecto. `$RUN_DIR/varada-<Clave>`
# guarda desde cuándo el bucle la ve `varada`; se borra en cuanto deja de
# estarlo y en pausa, en alto o sin sesión, así que la espera empieza de nuevo.
olvidar_varadas() { rm -f "$RUN_DIR"/varada-*; }

# La cuenta de retomas (DEVKIT-552) es `Clave<TAB>n` por línea en
# `$RETOMAS_FILE`. A diferencia de la espera, pausa, alto y la sesión caducada
# la conservan: solo se olvida cuando la pregunta deja de nombrar la card, o
# tras bloquearla. No cuenta lo que `devkit-run` cortó antes de correr (65, 69
# y 71). Un corte de sesión a mitad de la retoma sí gasta un intento, a
# propósito y a diferencia de DEVKIT-519: con la sesión caducada el humano ya
# tiene que entrar a hacer `/login`.
olvidar_retomas() { rm -f "$RETOMAS_FILE"; }

# Las cuatro funciones que siguen reciben el archivo: las usan también los
# relanzamientos de `task-document` (DEVKIT-613).
cuenta_de() {  # cuenta_de <archivo> <Clave>
  local n=""
  [ ! -f "$1" ] \
    || n=$(awk -F'\t' -v c="$2" '$1 == c && $2 ~ /^[0-9]+$/ {n = $2} END {print n + 0}' "$1")
  printf '%s\n' "${n:-0}"
}

# Reemplaza el archivo entero con `mv` y lo fuerza a disco: un apagado brusco
# deja la cuenta anterior o la nueva, no un archivo a medias.
reescribir_cuentas() {  # reescribir_cuentas <archivo> <contenido>
  local tmp="$1.tmp.local"
  [ -n "$2" ] || { rm -f "$1"; return; }
  mkdir -p "$(dirname "$1")" && printf '%s\n' "$2" >"$tmp" || return 1
  sync "$tmp" 2>/dev/null
  mv -f "$tmp" "$1" || return 1
  sync "$(dirname "$1")" 2>/dev/null
  return 0
}

guardar_cuenta() {  # guardar_cuenta <archivo> <Clave> <n>; con 0 borra la card
  local resto=""
  [ ! -f "$1" ] || resto=$(awk -F'\t' -v c="$2" '$1 != c' "$1") || return 1
  [ "$3" -eq 0 ] || resto+="${resto:+$'\n'}$2"$'\t'"$3"
  reescribir_cuentas "$1" "$resto"
}

# Deja solo las cards que <filas> todavía nombra, en líneas `algo<TAB>Clave`.
podar_cuentas() {  # podar_cuentas <archivo> <filas>
  local clave n quedan=""
  [ -f "$1" ] || return 0
  while IFS=$'\t' read -r clave n; do
    ! grep -q $'\t'"$clave\$" <<<"$2" || quedan+="${quedan:+$'\n'}$clave"$'\t'"$n"
  done <"$1"
  reescribir_cuentas "$1" "$quedan"
}

# La card agotó sus retomas. Si task-block.sh falla, la cuenta y la espera
# quedan y la pasada siguiente lo repite; si sale bien, se olvidan, así que una
# card que el humano devuelve a `En progreso` empieza de cero.
bloquear_varada() {  # bloquear_varada <n> <Clave> <retomas>
  local n=$1 clave=$2 intentos=$3 logf out rc
  # Tras un reinicio watch.log nace vacío; costos.log conserva la línea.
  logf=$(sed -n "s|.* lanzando (origen=.*: \"/task-start $clave\" log=\([^ ]*\)\$|\1|p" \
    "$WATCH_LOG_FILE" 2>/dev/null | tail -1)
  out=$("$TASK_BLOCK" "$clave" "Qué intenté: retomar la card $intentos veces con task-start y sigue En progreso sin PR; log del último task-start: ${logf:-no está en watch.log, busca la línea en $COSTOS_LOG_FILE}. Qué necesito: revisa ese log, ajusta la card si hace falta y muévela a En progreso para que el bucle la retome desde cero." 2>&1)
  rc=$?
  printf '%s\n' "$out" >"$RUN_DIR/task-block-$clave.log"
  if [ "$rc" -ne 0 ]; then
    log "ALARMA: cola-$n: $clave sigue varada tras $intentos retomas y task-block.sh falló (rc=$rc), reintento en la pasada siguiente: $(printf '%s' "$out" | tail -1 | cut -c1-160)"
    return
  fi
  rm -f "$RUN_DIR/varada-$clave"
  guardar_cuenta "$RETOMAS_FILE" "$clave" 0
  log "ALARMA: cola-$n: $clave sigue varada tras $intentos retomas; bloqueada"
}

# Sale con 0 si la pasada ya dijo o lanzó algo y con 1 si no hay qué retomar
# todavía, o no se pudo saber.
retomar_varada() {  # retomar_varada <n>
  local n=$1 filas estado clave marca desde ahora vistas=" " lista="" motivo intentos otros
  # Sin esto, un valor como `10m` hace fallar el `-lt` de abajo y la card se
  # retoma sin esperar. Se corrige aquí, y no al asignarlo, para que el aviso
  # salga una vez en watch.log y no en `--varada` ni `--pendiente`.
  if [[ ! $RETOMAR_ESPERA =~ ^[0-9]{1,9}$ ]]; then
    log "cola-$n: DEVKIT_WATCH_RETOMAR_ESPERA='$RETOMAR_ESPERA' no es un número entero de segundos; se ignora y rigen 600 s"
    RETOMAR_ESPERA=600
  fi
  if [[ ! $RETOMAR_INTENTOS =~ ^[0-9]{1,9}$ ]]; then
    log "cola-$n: DEVKIT_WATCH_RETOMAR_INTENTOS='$RETOMAR_INTENTOS' no es un número entero; se ignora y rigen 2"
    RETOMAR_INTENTOS=2
  fi
  filas=$(cards_varadas 2>/dev/null) || return 1
  podar_cuentas "$RETOMAS_FILE" "$filas"
  ahora=$(date +%s)
  while IFS=$'\t' read -r estado clave; do
    [ "$estado" = varada ] || continue
    vistas+="$clave "
    marca="$RUN_DIR/varada-$clave"
    if [ ! -f "$marca" ]; then
      printf '%s\n' "$ahora" >"$marca"
      [ "$RETOMAR_ESPERA" -eq 0 ] \
        || log "cola-$n: $clave varada En progreso sin nadie trabajándola; si sigue así, se retoma en $RETOMAR_ESPERA s"
    fi
    desde=$(<"$marca")
    [ -n "$lista" ] || [ $((ahora - desde)) -lt "$RETOMAR_ESPERA" ] || lista=$clave
  done <<<"$filas"
  for marca in "$RUN_DIR"/varada-*; do
    [[ $vistas == *" ${marca##*/varada-} "* ]] || rm -f "$marca"
  done
  [ -n "$lista" ] || return 1
  intentos=$(cuenta_de "$RETOMAS_FILE" "$lista")
  if [ "$intentos" -ge "$RETOMAR_INTENTOS" ]; then
    # Bloquear no necesita el workspace limpio, pero sí que nadie más corra.
    if otros=$("$DEVKIT_RUN" --otros-agentes 2>&1); then
      bloquear_varada "$n" "$lista" "$intentos"
    else
      avisar_espera_cola "$n" "otro agente: $(printf '%s' "$otros" | tr '\n' ' ')"
    fi
    return 0
  fi
  motivo=$(motivo_de_espera "$lista")
  if [ -n "$motivo" ]; then
    avisar_espera_cola "$n" "$motivo"
    return 0
  fi
  # Se lance o falle, la próxima retoma vuelve a esperar el plazo entero.
  rm -f "$RUN_DIR/varada-$lista"
  # La retoma se anota antes de lanzar: un apagado a mitad no la pierde. Sin
  # poder anotarla no se lanza, o el tope no regiría.
  if ! guardar_cuenta "$RETOMAS_FILE" "$lista" $((intentos + 1)); then
    log "ALARMA: cola-$n: no se pudo anotar la retoma de $lista en $RETOMAS_FILE; no se retoma"
    return 0
  fi
  lanzar_de_cola "$n" task-start "$lista" "retomada la card varada"
  case $? in
    65|69|71) guardar_cuenta "$RETOMAS_FILE" "$lista" "$intentos" ;;
    *) log "cola-$n: retoma $((intentos + 1)) de $RETOMAR_INTENTOS de $lista" ;;
  esac
  return 0
}

# --- Card desbloqueada en Notion sin comentario (DEVKIT-288) -----------------
# `decide` solo lee el PR: mover la card a `Revisión automática` no levanta el
# bloqueo, lo levanta el comentario. Mientras falte, queda un archivo por
# Clave en ESPERA_COMENTARIO_DIR con el número de PR, que `devkit-run --estado`
# muestra como "esperando comentario en el PR". Sin respuesta de Notion no se
# toca nada: se reintenta en la pasada siguiente.
ESPERA_COMENTARIO_DIR="$RUN_DIR/esperando-comentario"

atender_bloqueado() {  # atender_bloqueado <num> <Clave> <fecha del bloqueo>
  local num=$1 key=$2 block_at=$3 estado lkey
  estado=$("$NOTION_BIN" card "$key" 2>/dev/null | jq -r '.estado // ""' 2>/dev/null)
  [ -n "$estado" ] || return 0
  if [ "$estado" != "Revisión automática" ]; then
    rm -f "$ESPERA_COMENTARIO_DIR/$key"
    return 0
  fi
  mkdir -p "$ESPERA_COMENTARIO_DIR"
  printf '%s\n' "$num" >"$ESPERA_COMENTARIO_DIR/$key"
  lkey="espera-comentario:$num:$block_at"
  launched "$lkey" && return 0
  mark "$lkey"
  log "PR #$num ($key) card en Revisión automática con el PR bloqueado: esperando comentario en el PR"
}

# Borra la espera de las Claves cuyo PR ya no está abierto (mergeado o
# cerrado): `procesar_pr` no vuelve a pasar por ellas.
limpiar_espera_comentario() {  # limpiar_espera_comentario <números de PR abiertos>
  local abiertos=" $1 " f num
  for f in "$ESPERA_COMENTARIO_DIR"/*; do
    [ -f "$f" ] || continue
    read -r num <"$f"
    case "$abiertos" in *" $num "*) ;; *) rm -f "$f" ;; esac
  done
}

# Bloqueo por tres ciclos sin OK, en bash (DEVKIT-55). task-block.sh publica
# el marcador en el PR antes de tocar Notion -es lo que detiene al bucle
# aunque falle Notion- y luego cambia la card (DEVKIT-246: una sola
# implementación del marcador, la misma que usa cualquier otro bloqueo con
# PR: aprobación humana de task-fix, dominio bloqueado, pregunta abierta).
# `$url` se le pasa con `--pr` (H1 de pr-review #133): ya lo tenemos del
# propio ciclo, sin depender de que Notion responda o de que la card ya
# tenga la propiedad PR, así que task-block.sh publica el marcador antes de
# tocar Notion también en este caso, no solo cuando ya tiene la card leída.
#
# [motivo] (sexto argumento, opcional) reemplaza la causa por defecto, "tres
# ciclos sin OK": lo usa el bloqueo por task-fix vacío (DEVKIT-57).
block_pr() {  # block_pr <num> <Clave> <url> <head> <ciclos> [motivo]
  local num=$1 key=$2 url=$3 head=$4 ciclos=$5 motivo=${6:-} out rc estado
  if [ -n "$motivo" ]; then
    log "PR #$num ($key) $motivo: bloqueando con task-block.sh"
  else
    motivo="Tres ciclos de revisión y corrección sin veredicto OK"
    log "PR #$num ($key) $ciclos ciclos sin OK: bloqueando con task-block.sh"
  fi
  out=$("$TASK_BLOCK" --pr "$url" "$key" "$motivo en el PR $url; el bucle no lo toca hasta que decidas." 2>&1)
  rc=$?
  printf '%s\n' "$out" >"$RUN_DIR/task-block-$num.log"
  estado=terminado
  [ "$rc" -eq 0 ] || estado="falló (rc=$rc)"
  log "task-block-$num $estado: bash :: $(printf '%s' "$out" | tail -1 | cut -c1-160)"
  [ "$rc" -eq 0 ] || log "ALARMA: task-block-$num terminó con error (rc=$rc); ver $RUN_DIR/task-block-$num.log"
}

# --- task-fix vacío con CAMBIOS vigente (DEVKIT-57) --------------------------
# Un task-fix que responde "nada que corregir" o "informe desactualizado"
# mientras el último informe sobre ese mismo head sigue siendo CAMBIOS no
# corrigió nada, y el ciclo queda quieto: no hay `devkit-fix` que dispare otra
# revisión, y `launched` impide relanzar el mismo fix. Pasó con un task-fix en
# Haiku (entrada de Documentación de DEVKIT-54). El bucle lo detecta, lo
# registra como ALARMA y relanza una vez con el siguiente modelo de
# `frontera`; si el segundo responde igual, bloquea la card.
FIX_VACIO_RE='nada que corregir|informe desactualizado'

# Decisión pura, para watch-test.sh: verdadero si <log> es un task-fix vacío
# y la decisión fresca del PR sigue siendo `fix` sobre el mismo <head>.
fix_vacio() {  # fix_vacio <log> <acción fresca> <head fresco> <head atendido>
  local resultado
  resultado=$(tail -1 "$1" 2>/dev/null | jq -r '.result // ""' 2>/dev/null)
  printf '%s' "$resultado" | grep -qiE "$FIX_VACIO_RE" || return 1
  [ "$2" = fix ] && [ "$3" = "$4" ]
}

frase_fix_vacio() {  # frase_fix_vacio <log>
  tail -1 "$1" 2>/dev/null | jq -r '.result // ""' 2>/dev/null | grep -oiE "$FIX_VACIO_RE" | head -1
}

# Acción y head frescos del PR, tras la skill: el informe pudo cambiar mientras
# corría.
decision_fresca() {  # decision_fresca <num>
  gh pr view "$1" --json headRefOid,reviews,comments,mergeable 2>/dev/null | decide "$BOT" | cut -f1,2
}

# Caso `fix` del bucle: task-fix y, si respondió vacío, la alarma.
#
# [clave de launched] (sexto argumento, opcional) es la que ya marcó quien
# llama; por defecto "fix:$num:$ref", la forma anterior a DEVKIT-101, para no
# romper al hook `--fix` de watch-test.sh, que no la pasa. `caso_fix` sí la
# pasa siempre, con el informe incluido: sin ese mismo valor, una pausa por
# cuota (quota_pause) reescribiría una clave que no coincide con la que
# `caso_fix` marcó en `launched`, y la reanudación se perdería.
atender_fix() {  # atender_fix <num> <Clave> <url> <head> <ref> [clave de launched]
  local num=$1 key=$2 url=$3 head=$4 ref=$5 lkey=${6:-} name accion head_ahora siguiente rc
  [ -n "$lkey" ] || lkey="fix:$num:$ref"
  name="task-fix-$num-${head:0:7}"
  run_skill "$name" "/task-fix $key" "$lkey"
  rc=$?
  # rc=76 (DEVKIT-137, H6 de la revisión sobre el PR #103): modo alto, no
  # corrió nada. `run_skill` ya desmarcó `$lkey` para que la próxima pasada
  # en trabajo lo relance; seguir con `decision_fresca`/`fix_vacio` sobre un
  # log vacío gastaría un `gh pr view` en vano y, peor, podría relanzar
  # task-fix con otro modelo como si el primero hubiera respondido vacío.
  # 77 (DEVKIT-388), sesión caducada: tampoco hay respuesta que juzgar.
  case "$rc" in 76|77) return 0 ;; esac
  IFS=$'\t' read -r accion head_ahora < <(decision_fresca "$num")
  fix_vacio "$ULTIMO_LOG" "${accion:-}" "${head_ahora:-}" "$head" || return 0
  siguiente=$("$DEVKIT_RUN" --siguiente-modelo "$ULTIMO_MODELO")
  log "ALARMA: $name terminó con \"$(frase_fix_vacio "$ULTIMO_LOG")\" con CAMBIOS vigente sobre ${head:0:7}; relanzo task-fix con ${siguiente:-el modelo del rol} (antes $ULTIMO_MODELO)"
  run_skill "$name-reintento" "/task-fix $key" "$lkey" 1 "$siguiente"
  IFS=$'\t' read -r accion head_ahora < <(decision_fresca "$num")
  fix_vacio "$ULTIMO_LOG" "${accion:-}" "${head_ahora:-}" "$head" || return 0
  log "ALARMA: $name-reintento también terminó con \"$(frase_fix_vacio "$ULTIMO_LOG")\" con CAMBIOS vigente sobre ${head:0:7}"
  block_pr "$num" "$key" "$url" "$head" "-" \
    "task-fix respondió sin corregir con dos modelos ($ULTIMO_MODELO el último) mientras el informe CAMBIOS sobre ${head:0:7} sigue vigente"
}

# Aviso de una sola vez cuando `decide` repite la misma acción ya lanzada
# para el mismo informe (DEVKIT-101): sin él, un lanzamiento que `launched`
# descarta queda mudo y el humano solo lo nota mirando `--estado` mucho
# después (pasó con el PR 68: quince minutos quieto sin que nadie avisara).
# La marca `aviso:<clave>` es aparte de la propia clave: existe solo para no
# repetir la línea en cada vuelta del bucle mientras siga sin haber un
# informe nuevo.
avisar_si_lanzada() {  # avisar_si_lanzada <num> <Clave> <acción> <clave de launched>
  local num=$1 key=$2 accion=$3 lkey=$4
  launched "$lkey" || return 1
  if ! launched "aviso:$lkey"; then
    mark "aviso:$lkey"
    log "PR #$num ($key) $accion ya lanzada para este informe; esperando"
  fi
  return 0
}

# Caso `fix`: la clave de `launched` incluye el informe (DEVKIT-101), así que
# un segundo CAMBIOS sobre el mismo head, tras una respuesta sin commits,
# vuelve a lanzar task-fix en vez de quedar atascado en la clave de la
# primera ronda.
caso_fix() {  # caso_fix <num> <Clave> <url> <head> <ref> <informe>
  local num=$1 key=$2 url=$3 head=$4 ref=$5 informe=$6 lkey
  lkey="fix:$num:$ref:$informe"
  avisar_si_lanzada "$num" "$key" fix "$lkey" && return
  mark "$lkey"
  log "PR #$num ($key) CAMBIOS en ${head:0:7}: lanzando task-fix"
  atender_fix "$num" "$key" "$url" "$head" "$ref" "$lkey"
}

# Caso `revisar`: misma guarda que `caso_fix`. El mensaje sigue distinguiendo
# "respuesta sin push" (ref == head, DEVKIT-22) de "sin informe" (head nuevo).
caso_revisar() {  # caso_revisar <num> <Clave> <head> <ref> <informe>
  local num=$1 key=$2 head=$3 ref=$4 informe=$5 lkey short
  short=${head:0:7}
  lkey="revisar:$num:$head:$ref:$informe"
  avisar_si_lanzada "$num" "$key" revisar "$lkey" && return
  mark "$lkey"
  if [ "$ref" = "$head" ]; then
    log "PR #$num ($key) head $short con respuesta sin push: lanzando pr-review otra vez"
  else
    log "PR #$num ($key) head $short sin informe: lanzando pr-review"
  fi
  run_skill "pr-review-$num-$short" "/pr-review $num" "$lkey" 1 "" "$key"
}

# Caso `fix-humano`: misma guarda que `caso_fix`/`caso_revisar` (DEVKIT-101
# H1). Antes marcaba `fix-humano:$num:$ref` directo y salía mudo si ya estaba
# lanzada: un task-fix que termina sin publicar nada para ese comentario
# (error, cuota) dejaba el comentario atascado para siempre, porque $ref no
# cambia hasta el próximo comentario humano. Con `avisar_si_lanzada`, al
# menos avisa una vez en vez de quedar en silencio.
caso_fix_humano() {  # caso_fix_humano <num> <Clave> <ref> <texto b64>
  local num=$1 key=$2 ref=$3 extra=$4 lkey text
  lkey="fix-humano:$num:$ref"
  avisar_si_lanzada "$num" "$key" fix-humano "$lkey" && return
  mark "$lkey"
  text=$(printf '%s' "$extra" | base64 -d 2>/dev/null)
  log "PR #$num ($key) comentario humano de $ref: lanzando task-fix"
  # La fecha del comentario en el nombre: un PR puede recibir varios
  # comentarios humanos y cada ejecución conserva su log.
  run_skill "task-fix-$num-humano-${ref//[^0-9A-Za-z]/}" "/task-fix $key $text" "$lkey"
}

# Texto fijo que decide() de más arriba condiciona (DEVKIT-262): task-fix lo
# reconoce como argumento y sigue la sección "Mezclar origin/main" de su
# SKILL.md en vez del flujo normal de hallazgos.
MEZCLAR_TEXTO='mezcla origin/main en la rama con un commit de merge, resuelve los conflictos conservando ambos lados, corre las pruebas y haz push; nunca --force ni rebase'

# Caso `mezclar` (DEVKIT-262): el PR está en conflicto con main
# (`mergeable=CONFLICTING`). Misma guarda `avisar_si_lanzada` que el resto,
# con clave `mezclar:$num:$head`: mientras el head no cambie -un push nuevo,
# el propio merge que task-fix hace- no se repite. `UNKNOWN` (GitHub todavía
# calculando el mergeable tras un push) nunca llega acá: `decide` ya lo trata
# como sin conflicto.
caso_mezclar() {  # caso_mezclar <num> <Clave> <head>
  local num=$1 key=$2 head=$3 lkey short
  short=${head:0:7}
  lkey="mezclar:$num:$head"
  avisar_si_lanzada "$num" "$key" mezclar "$lkey" && return
  mark "$lkey"
  log "PR #$num ($key) en conflicto con main sobre $short: lanzando task-fix a mezclar"
  run_skill "task-fix-$num-mezclar-$short" "/task-fix $key $MEZCLAR_TEXTO" "$lkey"
}

# Arrastre de hijas de Backlog a Lista (DEVKIT-121): una Épica movida a
# Lista o En progreso no debería quedarse a medias porque una hija -creada a
# mano, o antes de aprobar la Épica- se quedó en Backlog y nadie la arranca.
# `epic-plan` ya crea sus hijas en Lista (paso 6 de su SKILL.md); esto cubre
# las que no pasaron por ahí. Cada pasada del bucle principal (más abajo)
# revisa las Épicas del proyecto en esos dos Estados, mueve a Lista sus
# hijas en Backlog y deja un comentario en la Épica con las Claves movidas.
# Una hija con Criterios de aceptación vacíos o "pendientes de definir"
# (misma regla de cierre de Épica que DEVKIT-44, en task-close.sh) no se
# mueve y se nombra igual en el comentario, para que no quede perdida en
# silencio.
#
# Sin script propio, a diferencia de `lanzar_cola`/`cola.sh`: no hay más
# lógica que una consulta a Notion y un `set` por hija, así que habla con
# `notion.sh` directo, igual que `devkit-run.sh` con `bloqueos`/`epicas`.
#
# Guardado en `launched`, con el conjunto de Claves movidas y pendientes de
# cada Épica: si nada cambió desde la última pasada, no repite el
# comentario. Una hija que ya se movió sale de la siguiente lectura de
# Backlog -ya no aparece-, así que la guarda solo hace falta para la hija
# que se queda pendiente pasada tras pasada.
join_coma() {  # join_coma <elemento>...
  local out="" x
  for x in "$@"; do
    if [ -z "$out" ]; then out="$x"; else out="$out, $x"; fi
  done
  printf '%s' "$out"
}

arrastrar_hijas() {  # arrastrar_hijas <n>
  local n=$1 codigo epicas epica_id epica_clave hijas backlog item hid clave criterios
  local movidas=() pendientes=() lkey comentario
  codigo=$(project_code)
  [ -n "$codigo" ] || return 0
  if ! epicas=$("$NOTION_BIN" epicas-abiertas "$codigo" 2>&1); then
    log "ALARMA: arrastre-$n no pudo leer Épicas abiertas: $(printf '%s' "$epicas" | tail -1 | cut -c1-160)"
    return
  fi
  while IFS=$'\t' read -r epica_id epica_clave; do
    [ -n "$epica_id" ] || continue
    if ! hijas=$("$NOTION_BIN" hijas "$epica_id" 2>&1); then
      log "ALARMA: arrastre-$n ($epica_clave) no pudo leer sus hijas: $(printf '%s' "$hijas" | tail -1 | cut -c1-160)"
      continue
    fi
    backlog=$(jq -c '[.[] | select(.nivel == "Tarea" and .estado == "Backlog")]' <<<"$hijas")
    [ "$(jq 'length' <<<"$backlog")" -gt 0 ] || continue
    movidas=() pendientes=()
    while IFS= read -r item; do
      [ -n "$item" ] || continue
      hid=$(jq -r .id <<<"$item")
      clave=$(jq -r .clave <<<"$item")
      criterios=$("$NOTION_BIN" criterios "$hid" 2>&1) || criterios=""
      if [ -z "$criterios" ] || printf '%s' "$criterios" | grep -qiE 'pendientes? de definir'; then
        pendientes+=("$clave")
      elif "$NOTION_BIN" set "$hid" Estado=Lista >/dev/null 2>&1; then
        movidas+=("$clave")
      else
        log "ALARMA: arrastre-$n no pudo mover $clave (hija de $epica_clave) a Lista"
      fi
    done < <(jq -c '.[]' <<<"$backlog")
    [ "${#movidas[@]}" -gt 0 ] || [ "${#pendientes[@]}" -gt 0 ] || continue
    lkey="arrastre:$epica_clave:$(join_coma "${movidas[@]}")/$(join_coma "${pendientes[@]}")"
    launched "$lkey" && continue
    mark "$lkey"
    comentario=""
    [ "${#movidas[@]}" -eq 0 ] || comentario="Arrastradas de Backlog a Lista: $(join_coma "${movidas[@]}")."
    if [ "${#pendientes[@]}" -gt 0 ]; then
      [ -z "$comentario" ] || comentario="$comentario "
      comentario="${comentario}Con Criterios de aceptación pendientes de definir, sin mover: $(join_coma "${pendientes[@]}")."
    fi
    "$NOTION_BIN" comentar "$epica_id" "$comentario" >/dev/null 2>&1
    log "arrastre-$n ($epica_clave): $comentario"
  done < <(jq -r '.[] | [.id, .clave] | @tsv' <<<"$epicas")
}

# --- Épica Hecha sin entrada de Documentación (DEVKIT-612, DEVKIT-613) -------
# task-close.sh lanza el agente `task-document` de una Épica una sola vez, y si
# el contenedor se apaga con el agente a medias no escribe nada (DEVKIT-595).
# Lo único que sobrevive es Notion: cada pasada busca las Épicas `Hecha` con la
# relación Documentación vacía y sin agente que la esté escribiendo, deja la
# ALARMA, una por Épica y por vida del contenedor, y relanza `task-document`.
# Lanza uno por pasada y ninguno mientras haya otro `task-document` vivo: varios
# se encolan sobre `skill.lock` y frenan el resto del ciclo. En pausa sí lanza,
# como el cierre de un PR mergeado; en alto y sin sesión, no.
# Tras `CONSOLIDAR_INTENTOS` relanzamientos sin entrada deja de intentarlo. La
# cuenta está en `$CONSOLIDAR_FILE`, que sobrevive a un reinicio, y se olvida
# cuando la Épica ya tiene su entrada.
# Un relanzamiento que muere con la sesión de Claude caducada no cuenta
# (DEVKIT-491): ver `descontar_corte`.
# `DOC_EPICA_GRACIA` cubre los segundos entre que task-close.sh pasa la Épica a
# `Hecha` y el agente aparece en `--agentes-vivos`; `editado` tiene resolución
# de un minuto.

# La cuenta se anota antes de lanzar: un apagado a mitad no la pierde. Sin
# poder anotarla no se lanza, o el tope no regiría. No cuenta lo que
# `devkit-run` cortó antes de correr (65, 69 y 71).
relanzar_documentacion() {  # relanzar_documentacion <Clave> <relanzamientos previos>
  local clave=$1 previos=$2 n=$(($2 + 1)) logf="$RUN_DIR/consolidar-$1.log" rc antes
  local marca="$RUN_DIR/consolidar-$1.marca"
  if ! guardar_cuenta "$CONSOLIDAR_FILE" "$clave" "$n"; then
    log "ALARMA: no se pudo anotar el relanzamiento de $clave en $CONSOLIDAR_FILE; no se relanza"
    return
  fi
  rm -f "$marca"
  antes=$(wc -l 2>/dev/null <"$WATCH_LOG_FILE") || antes=0
  DEVKIT_ORIGEN=bucle "$DEVKIT_RUN" task-document "$clave" >"$logf" 2>&1 </dev/null 3<&-
  rc=$?
  # Solo lo que gasta intento deja marca, para que `descontar_corte` no lo
  # devuelva dos veces.
  case "$rc" in 65|69|71) ;; *) printf '%s\n' "$((antes))" >"$marca" ;; esac
  case "$rc" in
    0) log "doc-epica $clave: relanzado task-document (intento $n de $CONSOLIDAR_INTENTOS)" ;;
    65|69|71)
      guardar_cuenta "$CONSOLIDAR_FILE" "$clave" "$previos"
      launched "doc-epica-fallo:$clave:$rc" && return
      mark "doc-epica-fallo:$clave:$rc"
      log "ALARMA: no pude relanzar task-document de $clave (rc=$rc), no cuenta como intento; ver $logf" ;;
    *) log "ALARMA: el relanzamiento $n de $CONSOLIDAR_INTENTOS de task-document de $clave falló (rc=$rc); ver $logf" ;;
  esac
}

# Un relanzamiento que muere con la sesión de Claude caducada no gasta intento
# (DEVKIT-491). Sin devolverlo, dos reinicios sin sesión -la marca de sesión
# vive en tmpfs, así que cada uno vuelve a lanzar- agotarían el tope y la
# entrada no se escribiría al volver la sesión. Se llama sin agente vivo para
# <Clave>: su log ya está completo.
descontar_corte() {  # descontar_corte <Clave>
  local clave=$1 marca="$RUN_DIR/consolidar-$1.marca" antes logf n
  read -r antes 2>/dev/null <"$marca" || return 0
  logf=$(log_de_lanzamiento task-document "$clave" "$antes")
  [ -n "$logf" ] && corte_de_sesion "$logf" || return 0
  n=$(cuenta_de "$CONSOLIDAR_FILE" "$clave")
  [ "$n" -gt 0 ] && guardar_cuenta "$CONSOLIDAR_FILE" "$clave" "$((n - 1))" || return 0
  rm -f "$marca"
  log "doc-epica $clave: el task-document se cortó con la sesión de Claude caducada; no cuenta como intento"
}

avisar_epicas_sin_documentar() {
  local codigo=$CODE epicas filas vivos vencida clave intentos libre=si
  [ -n "$codigo" ] || return 0
  if [[ ! $CONSOLIDAR_INTENTOS =~ ^[0-9]{1,9}$ ]]; then
    log "DEVKIT_WATCH_CONSOLIDAR_INTENTOS='$CONSOLIDAR_INTENTOS' no es un número entero; se ignora y rigen 2"
    CONSOLIDAR_INTENTOS=2
  fi
  # Sin respuesta de Notion no se sabe qué Épicas tienen entrada: no se alarma ni
  # se toca la cuenta. `filas` es `<pasó el margen: si|no><TAB>Clave` por cada
  # Épica sin entrada.
  if ! epicas=$("$NOTION_BIN" epicas-hechas "$codigo" 2>/dev/null) \
     || ! jq -es 'length == 1 and (.[0] | type == "array")' >/dev/null 2>&1 <<<"$epicas" \
     || ! filas=$(jq -r --argjson gracia "$DOC_EPICA_GRACIA" '
          .[] | select((.documentacion | length) == 0)
          | [(if now - (.editado | sub("\\.[0-9]+"; "") | fromdateiso8601) >= $gracia
              then "si" else "no" end), .clave] | @tsv' 2>/dev/null <<<"$epicas"); then
    launched "doc-epica:sin-respuesta" && return 0
    mark "doc-epica:sin-respuesta"
    log "no pude leer las Épicas Hechas: sin revisar cuáles quedaron sin Documentación"
    return 0
  fi
  unmark "doc-epica:sin-respuesta"
  podar_cuentas "$CONSOLIDAR_FILE" "$filas"
  grep -q '^si' <<<"$filas" || return 0
  # Sin la lista de agentes vivos tampoco se sabe si alguien la está escribiendo.
  vivos=$("$DEVKIT_RUN" --agentes-vivos 2>/dev/null) || return 0
  if [ "$(modo_actual)" = alto ] || [ -f "$SESION_FILE" ] \
     || awk -F'\t' '$3 == "task-document" { f = 1 } END { exit !f }' <<<"$vivos"; then
    libre=no
  fi
  while IFS=$'\t' read -r -u 3 vencida clave; do
    [ "$vencida" = si ] || continue
    awk -F'\t' -v c="$clave" '$2 == c && $3 == "task-document" { f = 1 } END { exit !f }' <<<"$vivos" && continue
    descontar_corte "$clave"
    intentos=$(cuenta_de "$CONSOLIDAR_FILE" "$clave")
    if [ "$intentos" -ge "$CONSOLIDAR_INTENTOS" ]; then
      launched "doc-epica-tope:$clave" && continue
      mark "doc-epica-tope:$clave"
      log "ALARMA: $clave es una Épica Hecha sin entrada de Documentación y se agotó el tope de $CONSOLIDAR_INTENTOS relanzamientos de task-document; corre devkit-run task-document $clave"
      continue
    fi
    if ! launched "doc-epica:$clave"; then
      mark "doc-epica:$clave"
      log "ALARMA: $clave es una Épica Hecha sin entrada de Documentación y nadie la está escribiendo; el bucle relanza task-document"
    fi
    [ "$libre" = si ] || continue
    relanzar_documentacion "$clave" "$intentos"
    libre=no
  done 3<<<"$filas"
}

# La siguiente card de la cola del proyecto, en bash (DEVKIT-120). Sustituye
# a chain_next/task-next.sh (DEVKIT-56): antes solo miraba las hermanas de
# una Épica, y solo se llamaba al OK del revisor y al merge. cola.sh mira el
# proyecto entero, y esta misma función también se llama en cada pasada del
# sondeo sin nada en curso (bucle principal, más abajo): así cualquier card
# libre en Lista arranca sola, no solo las hijas de una Épica en curso.
# `<n>` solo identifica la línea en watch.log: el número de PR que disparó
# la llamada, o la hora de la llamada del bucle principal, sin PR de por
# medio.
#
# Idempotente: `cola.sh` (sin argumento) no devuelve nada si ya hay una card
# `En progreso` o `Revisión automática` en el proyecto, o
# un `task-start` vivo para una card en `Lista` -la guarda vive en cola.sh, no
# aquí-, así que dos llamadas seguidas no lanzan dos veces. Dos llamadas
# simultáneas -esta pasada y task-close.sh al cerrar un PR- las separa
# `$COLA_LOCK` (ver `lanzar_cola`, DEVKIT-472).
#
# Persiste entre pasadas del bucle principal, que vive en este mismo proceso
# (DEVKIT-120, H1): guarda el último motivo por el que no se lanzó, para
# avisar una sola vez por motivo y no en cada pasada del sondeo.
LANZAR_COLA_ULTIMO_MOTIVO=""
# Cuando la cola queda sin nada que lanzar y había un motivo avisado, se
# escribe una línea `cola-<n> sin cards` y se olvida el motivo (DEVKIT-269,
# H3): `devkit-run --estado` la lee como el fin de esa espera
# (`motivo_espera_cola`); sin ella, el "cola-<n> espera: ..." quedaría pegado
# en DETALLE aunque la cola ya se hubiera vaciado. Sin motivo pendiente no
# escribe nada: una cola vacía de por sí no deja rastro en watch.log.

# Por qué no se puede lanzar ahora, o nada si el workspace está libre. Mismo
# chequeo que task-begin.sh antes de tocar el workspace (DEVKIT-120, H1): sin
# él, un archivo sin commit o un `claude -p` ajeno hacía fallar `task-start` en
# cada pasada, y `task_begin_fallo` bloqueaba la cola entera card por card,
# minuto a minuto. Excepción (DEVKIT-380): con <Clave>, los cambios sin commit
# sobre la rama de esa card, sin conflictos, no detienen nada: task-begin.sh los
# adopta. Una Épica no tiene rama, así que se llama sin Clave.
motivo_de_espera() {  # motivo_de_espera [Clave de la Tarea]
  local clave=${1:-} sucio otros
  sucio=$(git -C "$WS" status --porcelain --untracked-files=all 2>/dev/null)
  if [ -n "$sucio" ] && [ -n "$clave" ] \
     && [[ $(git -C "$WS" branch --show-current 2>/dev/null) =~ ^(feat|fix|chore)/"$clave"(-|$) ]] \
     && [ -z "$(git -C "$WS" ls-files --unmerged 2>/dev/null)" ]; then
    sucio=""
  fi
  if [ -n "$sucio" ]; then
    printf 'workspace sucio: %s' "$(printf '%s' "$sucio" | tr '\n' ' ')"
  elif ! otros=$("$DEVKIT_RUN" --otros-agentes 2>&1); then
    printf 'otro agente: %s' "$(printf '%s' "$otros" | tr '\n' ' ')"
  fi
}

avisar_espera_cola() {  # avisar_espera_cola <n> <motivo>
  [ "$2" != "$LANZAR_COLA_ULTIMO_MOTIVO" ] || return 0
  log "cola-$1 espera: $2"
  LANZAR_COLA_ULTIMO_MOTIVO=$2
}

lanzar_de_cola() {  # lanzar_de_cola <n> <skill> <Clave> <qué se lanzó>
  local n=$1 skill=$2 clave=$3 que=$4 out rc estado
  LANZAR_COLA_ULTIMO_MOTIVO=""
  # `7>&-`: el worker sobrevive a esta función y no debe heredar `$COLA_LOCK`.
  out=$(DEVKIT_ORIGEN=bucle "$DEVKIT_RUN" "$skill" "$clave" 2>&1 7>&-)
  rc=$?
  printf '%s\n' "$out" >"$RUN_DIR/cola-$n.log"
  estado=terminado
  [ "$rc" -eq 0 ] || estado="falló (rc=$rc)"
  log "cola-$n $estado: bash, $que: $skill $clave :: $(printf '%s' "$out" | tail -1 | cut -c1-160)"
  [ "$rc" -eq 0 ] || log "ALARMA: cola-$n terminó con error (rc=$rc); ver $RUN_DIR/cola-$n.log"
  return "$rc"
}

# La cuenta de lanzamientos por Épica vive en `$RUN_DIR/plan-<Clave>`, como
# "<intentos><TAB><marca><TAB><visto>" (DEVKIT-519). <marca> es cuántas líneas
# tenía watch.log antes del último intento contado, para hallar su log; `-` si no
# hay intento que revisar. <visto> es lo mismo antes del último lanzamiento, haya
# contado o no: un bloqueo posterior pone la cuenta en cero. No cuenta lo que `devkit-run` cortó antes de correr -65
# sin modelo, 69 arranque sin terminar, 71 no lanzó o sesión caducada-: ahí no
# hubo gasto. Que la cola vuelva a ofrecer la Épica ya implica que el intento
# anterior terminó.

# El log del último `/<skill> <Clave>` lanzado después de la línea <marca> de
# watch.log; incluye el reintento del worker tras el tope de tiempo. Lo usan
# `epic-plan` y el relanzamiento de `task-document`.
log_de_lanzamiento() {  # log_de_lanzamiento <skill> <Clave> <marca>
  [ "$3" != - ] || return 0
  tail -n +"$(($3 + 1))" "$WATCH_LOG_FILE" 2>/dev/null \
    | sed -n "s|.* lanzando (origen=.*: \"/$1 $2\" log=\([^ ]*\)\$|\1|p" | tail -1
}

# ¿`task-block.sh` bloqueó <Clave> después de la línea <visto> de watch.log? Lo
# llaman también `epic-plan` y el worker, no solo este bucle.
bloqueada_desde() {  # bloqueada_desde <Clave> <visto>
  tail -n +"$(($2 + 1))" "$WATCH_LOG_FILE" 2>/dev/null \
    | grep -q "^[^ ]* task-block\.sh $1 Bloqueada desde "
}

# Copia de `fallo_de_sesion` de devkit-run.sh. No sirve `--fallo-sesion`: ese
# además pone la marca de sesión caducada, y aquí el log puede ser de antes del
# último /login.
corte_de_sesion() {  # corte_de_sesion <log>
  tail -1 "$1" 2>/dev/null | jq -e '
    .is_error == true and .terminal_reason == "api_error"
    and ((.result // "") | test("failed to authenticate|oauth|\\b401\\b"; "i"))' \
    >/dev/null 2>&1
}

# La Épica agotó sus intentos. Si task-block.sh falla, la cuenta queda y la
# pasada siguiente lo repite; si sale bien, se olvida, así que una Épica que el
# humano devuelve a `Lista` empieza de nuevo.
bloquear_epica() {  # bloquear_epica <n> <Clave> <intentos> <log del último>
  local n=$1 epica=$2 intentos=$3 logf=$4 out rc
  out=$("$TASK_BLOCK" "$epica" "Qué intenté: lanzar epic-plan $intentos veces y la Épica sigue sin hijas; log del último intento: $logf. Qué necesito: revisa ese log, ajusta la Épica si hace falta y muévela a Lista para que el bucle la planifique otra vez." 2>&1)
  rc=$?
  printf '%s\n' "$out" >"$RUN_DIR/task-block-$epica.log"
  if [ "$rc" -ne 0 ]; then
    log "ALARMA: cola-$n: $epica sigue sin hijas tras $intentos intentos de epic-plan y task-block.sh falló (rc=$rc), reintento en la pasada siguiente: $(printf '%s' "$out" | tail -1 | cut -c1-160)"
    return
  fi
  rm -f "$RUN_DIR/plan-$epica"
  log "ALARMA: cola-$n: $epica sigue sin hijas tras $intentos intentos de epic-plan; bloqueada, log del último: $logf"
}

# La Épica en Lista sin hijas, antes que la siguiente Tarea (DEVKIT-517). Sale
# con 0 si la pasada termina aquí y con 1 si debe seguir con la cola de Tareas.
# Toda línea que no sea `planificar` o `sin-criterios` se ignora.
planificar_epica() {  # planificar_epica <n>
  local n=$1 plan rc tipo clave epica="" motivo tarea intentos=0 marca=- visto=0 logf antes
  plan=$("$COLA_BIN" --planificar 2>&1)
  rc=$?
  if [ "$rc" -ne 0 ]; then
    log "ALARMA: cola-$n no pudo leer qué Épica planificar (rc=$rc): $(printf '%s' "$plan" | tail -1 | cut -c1-160)"
    return 0
  fi
  while IFS=$'\t' read -r tipo clave; do
    case "$tipo" in
      planificar) epica=$clave ;;
      sin-criterios)
        launched "sin-criterios:$clave" && continue
        mark "sin-criterios:$clave"
        log "cola-$n: $clave sin Criterios de aceptación; no se planifica hasta que los tenga" ;;
    esac
  done <<<"$plan"
  [ -n "$epica" ] || return 1
  # La cola solo ofrece una Épica sin ninguna Tarea En progreso.
  olvidar_varadas
  olvidar_retomas
  if [ -f "$RUN_DIR/plan-$epica" ]; then
    IFS=$'\t' read -r intentos marca visto <"$RUN_DIR/plan-$epica"
    # La cola solo ofrece lo que está en Lista: si la bloquearon, ya volvió.
    if bloqueada_desde "$epica" "$visto"; then
      intentos=0 marca=-
      rm -f "$RUN_DIR/plan-$epica"
      log "cola-$n: $epica estuvo bloqueada y volvió a Lista; la cuenta de epic-plan empieza de cero"
    fi
  fi
  logf=$(log_de_lanzamiento epic-plan "$epica" "$marca")
  if [ -n "$logf" ] && corte_de_sesion "$logf"; then
    intentos=$((intentos - 1))
    marca=-
    printf '%s\t%s\t%s\n' "$intentos" "$marca" "$visto" >"$RUN_DIR/plan-$epica"
    log "cola-$n: el epic-plan de $epica se cortó con la sesión de Claude caducada; no cuenta como intento"
  fi
  if [ "$intentos" -ge "$PLAN_INTENTOS" ]; then
    bloquear_epica "$n" "$epica" "$intentos" "${logf:-$WATCH_LOG_FILE}"
    return 1
  fi
  motivo=$(motivo_de_espera)
  if [ -n "$motivo" ]; then
    avisar_espera_cola "$n" "$motivo"
    # Si lo sucio es de la rama de la Tarea que sigue, solo ella puede limpiar
    # el workspace (DEVKIT-380): cortar aquí detendría la cola entera. En
    # cualquier otra espera no se consulta `cola.sh`: puede mover cards de
    # Backlog a Lista y nada se lanzaría.
    if [[ $motivo == "workspace sucio: "* ]] \
       && [[ $(git -C "$WS" branch --show-current 2>/dev/null) =~ ^(feat|fix|chore)/[A-Z][A-Z0-9]*-[0-9]+(-|$) ]]; then
      tarea=$("$COLA_BIN" 2>/dev/null) && [ -n "$tarea" ] && [ -z "$(motivo_de_espera "$tarea")" ] && return 1
    fi
    return 0
  fi
  antes=$(wc -l 2>/dev/null <"$WATCH_LOG_FILE") || antes=0
  lanzar_de_cola "$n" epic-plan "$epica" "lanzada la planificación de la Épica"
  case $? in
    65|69|71) marca=- ;;
    *)
      intentos=$((intentos + 1))
      marca=$((antes))
      log "cola-$n: intento $intentos de $PLAN_INTENTOS de planificar $epica" ;;
  esac
  printf '%s\t%s\t%s\n' "$intentos" "$marca" "$((antes))" >"$RUN_DIR/plan-$epica"
  return 0
}

elegir_y_lanzar() {  # elegir_y_lanzar <n>; solo desde `lanzar_cola`
  local n=$1 siguiente rc motivo
  planificar_epica "$n" && return
  siguiente=$("$COLA_BIN" 2>&1)
  rc=$?
  if [ "$rc" -ne 0 ]; then
    log "ALARMA: cola-$n no pudo leer la cola (rc=$rc): $(printf '%s' "$siguiente" | tail -1 | cut -c1-160)"
    return
  fi
  if [ -z "$siguiente" ]; then
    # Con una Tarea En progreso la cola sale vacía: aquí se ve si quedó varada.
    retomar_varada "$n" && return 0
    if [ -n "$LANZAR_COLA_ULTIMO_MOTIVO" ]; then
      log "cola-$n sin cards: la cola no tiene qué lanzar, ya no rige el motivo de espera anterior"
      LANZAR_COLA_ULTIMO_MOTIVO=""
    fi
    return 0
  fi
  olvidar_varadas
  olvidar_retomas
  motivo=$(motivo_de_espera "$siguiente")
  if [ -n "$motivo" ]; then
    avisar_espera_cola "$n" "$motivo"
    return 0
  fi
  lanzar_de_cola "$n" task-start "$siguiente" "lanzada la siguiente card"
}

# Entre que cola.sh mira si hay un `task-start` vivo y que el worker nuevo
# aparece en `ps` pasan varios segundos (consultas a Notion, sonda de modelo).
# Sin candado, el bucle y task-close.sh elegían en ese rato la misma card y
# nacían dos workers (DEVKIT-472, PR #171). Quien no consigue `$COLA_LOCK`
# cede sin esperar: el otro está lanzando y, si no lanzó nada porque miró
# Notion antes del cierre, la pasada siguiente del sondeo lo vuelve a intentar.
# Grupo `{ }` y no `( )`: `LANZAR_COLA_ULTIMO_MOTIVO` debe sobrevivir.
lanzar_cola() {  # lanzar_cola <n>
  {
    if flock -n 7; then
      elegir_y_lanzar "$1"
      flock -u 7
    else
      log "cola-$1 cede: otro proceso ya está eligiendo y lanzando la siguiente card"
    fi
  } 7>"$COLA_LOCK"
}

# Guarda de modo sobre `lanzar_cola` (DEVKIT-137): ni en pausa ni en alto se
# toma la siguiente card, ni desde el sondeo sin nada en curso ni desde el
# encadenamiento tras documentar -en alto, `pasada` ya no llega a este punto
# desde el sondeo de PRs (corta antes de consultar GitHub), pero el
# encadenamiento tras documentar sigue viniendo de un `procesar_pr` que
# arrancó en modo trabajo y todavía no notó el cambio, así que la guarda
# también hace falta aquí. El aviso de "no se toma la siguiente" no vive
# aquí -se repetiría en cada llamada, una por PR documentado y otra por
# pasada del sondeo- sino en `registrar_cambio_modo`, una sola vez por
# cambio de modo.
#
# Devuelve 75 (pausa) o 76 (alto) -códigos propios, sin relación con el de
# `lanzar_cola`- cuando se saltó: `procesar_pr` los usa para no marcar
# "encadenar" como intentado, así que al volver a trabajo la próxima pasada
# lo vuelve a intentar en vez de darlo por hecho para siempre (DEVKIT-137,
# H1 de la revisión).
intentar_lanzar_cola() {  # intentar_lanzar_cola <n>
  case "$(modo_actual)" in
    pausa) olvidar_varadas; return 75 ;;
    alto) olvidar_varadas; return 76 ;;
  esac
  [ ! -f "$SESION_FILE" ] || { olvidar_varadas; return 77; }
  lanzar_cola "$1"
  return 0
}

# ¿El cuerpo del PR trae la marca "Tipo: decisión" (DEVKIT-92)? La escribe el
# agente de `task-submit` cuando la card cambió una decisión de diseño, no
# solo la implementó; sin ella, la entrada de Documentación es mecánica.
es_decision() {  # es_decision <cuerpo del PR>
  printf '%s\n' "$1" | tr -d '\r' | grep -qx 'Tipo: decisión'
}

# OK del revisor sin documentar (DEVKIT-92): una entrada "decisión" todavía
# necesita al agente (razona el porqué, no lo copia de ningún lado); una
# entrada "cambio" la arma task-document.sh, en bash y sin modelo -por eso ya
# no hay ronda ni modelo que escalar en ella (DEVKIT-83), ni un segundo
# lanzamiento al cerrar (DEVKIT-84): el propio script decide si hay algo que
# escribir.
documentar_pr() {  # documentar_pr <num> <Clave> <head> <cuerpo del PR>
  local num=$1 key=$2 head=$3 cuerpo=$4 name out rc estado
  local short=${head:0:7}
  if es_decision "$cuerpo"; then
    log "PR #$num ($key) OK en $short, marcado Tipo: decisión: lanzando el agente task-document"
    run_skill "task-document-$num-$short" "/task-document $key $num" "documentar:$num:$head"
    return
  fi
  name="task-document-$num-$short"
  log "PR #$num ($key) OK en $short: task-document.sh"
  out=$("$TASK_DOCUMENT" "$key" "$num" 2>&1)
  rc=$?
  printf '%s\n' "$out" >"$RUN_DIR/$name.log"
  estado=terminado
  [ "$rc" -eq 0 ] || estado="falló (rc=$rc)"
  log "$name $estado: bash :: $(printf '%s' "$out" | tail -1 | cut -c1-160)"
  [ "$rc" -eq 0 ] || log "ALARMA: $name terminó con error (rc=$rc); ver $RUN_DIR/$name.log"
}

# Reacción inmediata (DEVKIT-108): decide y actúa sobre un PR, y en cuanto
# termina vuelve a decidir sobre el mismo PR ahí mismo, sin esperar al
# siguiente tick de sleep_or_poke. `caso_revisar`/`caso_fix`/`caso_fix_humano`
# corren `run_skill` de forma síncrona (esperan a que el `claude -p` termine),
# así que apenas vuelven, el estado en GitHub ya cambió (nuevo informe,
# nuevo devkit-fix) y una nueva vuelta de `decide` lo ve. La cadena para
# sola en un estado terminal (nada, bloqueado, una acción sin reconocer) o
# cuando `decide` repite la misma tupla (acción, head, ref, informe) que la
# vuelta anterior: eso significa que `launched` ya la tenía marcada -el aviso
# de `avisar_si_lanzada` ya lo dijo una vez- y no hay nada nuevo que lanzar.
# `MAX_CHAIN_ITER` es solo una cota de seguridad, no la guarda real: esa
# sigue siendo `launched` y la guarda de tres ciclos, ya dentro de `decide` y
# de cada `caso_*`.
# Un PR draft queda fuera del ciclo automático (DEVKIT-250): es la señal
# estándar de GitHub para "todavía no" y además no se puede mergear. Se avisa
# una sola vez al notarlo -`launched` guarda la marca "draft:<num>", el mismo
# mecanismo que evita repetir cualquier otro lanzamiento- y otra vez cuando
# deja de serlo, justo al pie de `procesar_pr`, antes de decidir nada con
# `decide`. Sin marcador propio en el PR (a diferencia de devkit-review o
# devkit-block) porque no hace falta sobrevivir a un `devkit recreate`: en
# cuanto el contenedor se reconstruye, la primera pasada vuelve a ver el PR
# en draft y avisa de nuevo, que es inocuo (una línea en watch.log, nada más).
atender_draft() {  # atender_draft <num> <Clave>
  local num=$1 key=$2 lkey="draft:$num"
  # Mientras sea draft el bucle no atiende comentarios: el monitor no debe
  # pedir uno (DEVKIT-288).
  rm -f "$ESPERA_COMENTARIO_DIR/$key" "$SIN_AUTOMERGE_DIR/$num"
  launched "$lkey" && return 0
  mark "$lkey"
  log "PR #$num ($key) en draft; el bucle no lo toca"
}

# Un PR aprobado y mergeable sin auto-merge no lo cierra nadie (DEVKIT-274):
# el humano lee "aprobado" como "listo". La marca en SIN_AUTOMERGE_DIR es lo
# que lee `devkit-run --estado`, sin consultar GitHub. Con `mergeStateStatus`
# en UNKNOWN (GitHub calculando) o sin respuesta de gh no se sabe nada: la
# marca queda como estaba.
SIN_AUTOMERGE_DIR="$RUN_DIR/sin-automerge"
SIN_AUTOMERGE='
(.reviewDecision // "") as $decision
| if .mergeStateStatus == "UNKNOWN" then empty else
  [ (($decision == "APPROVED"
      or ($decision == "" and any(.reviews[]?; .state == "APPROVED" and .author.login != $bot)))
     and .autoMergeRequest == null
     and (.mergeStateStatus | IN("CLEAN", "HAS_HOOKS", "UNSTABLE"))),
    .headRefOid ] | @tsv end
'

atender_sin_automerge() {  # atender_sin_automerge <num> <Clave> <JSON de gh pr view>
  local num=$1 key=$2 sin head lkey
  IFS=$'\t' read -r sin head < <(jq -r --arg bot "$BOT" "$SIN_AUTOMERGE" <<<"$3" 2>/dev/null)
  case "${sin:-}" in
    true) ;;
    false) rm -f "$SIN_AUTOMERGE_DIR/$num"; return 0 ;;
    *) return 0 ;;
  esac
  mkdir -p "$SIN_AUTOMERGE_DIR"
  : >"$SIN_AUTOMERGE_DIR/$num"
  lkey="sin-automerge:$num:$head"
  launched "$lkey" && return 0
  mark "$lkey"
  log "PR #$num ($key) aprobado y mergeable sin auto-merge: corre \`gh pr merge $num --auto --squash\` o usa el botón del PR"
}

# Borra las marcas de los PR que ya no están abiertos.
limpiar_sin_automerge() {  # limpiar_sin_automerge <números de PR abiertos>
  local abiertos=" $1 " f
  for f in "$SIN_AUTOMERGE_DIR"/*; do
    [ -f "$f" ] || continue
    case "$abiertos" in *" ${f##*/} "*) ;; *) rm -f "$f" ;; esac
  done
}

MAX_CHAIN_ITER=10

procesar_pr() {  # procesar_pr <num> <url> <title> [draft de gh pr list: true|false]
  local num=$1 url=$2 title=$3 draft_lista=${4:-false} key pr_full action head ref extra informe short cur prev="" intentos=0
  if ! key=$(key_of "$title" "$CODE"); then
    atender_sin_clave "$num" "$title" "$draft_lista"
    return 0
  fi
  olvidar_sin_clave "$num" "el título ya trae la Clave $key"
  if [ -z "$BOT" ]; then
    log "PR #$num: sin login de la cuenta máquina; se omite"
    return 0
  fi
  # Atajo barato (DEVKIT-250): `pasada` ya trae `isDraft` del mismo `gh pr
  # list` que arma esta lista de PRs, así que un draft que sigue siéndolo no
  # gasta el `gh pr view` de más abajo en cada pasada.
  if [ "$draft_lista" = true ]; then
    atender_draft "$num" "$key"
    return 0
  fi
  if launched "draft:$num"; then
    unmark "draft:$num"
    log "PR #$num ($key) ya no está en draft: el bucle lo toma como cualquier head sin informe"
  fi
  while [ "$intentos" -lt "$MAX_CHAIN_ITER" ]; do
    # Guarda de modo (DEVKIT-137, H3): un alto llegado a mitad de la cadena
    # (`run_skill` tarda minutos) corta antes del siguiente `caso_*` en vez
    # de seguir revisando, corrigiendo o documentando otros PRs.
    [ "$(modo_actual)" != alto ] || return 0
    [ ! -f "$SESION_FILE" ] || return 0
    intentos=$((intentos + 1))
    # `body` viaja en la misma consulta que decide() ya hacía (DEVKIT-92): es
    # lo único que necesita el caso `documentar` para saber si el PR trae la
    # marca "Tipo: decisión"; decide() la ignora, sin cambios. `isDraft`
    # (DEVKIT-250) cubre el caso en que un humano marca el PR como draft a
    # mitad de una cadena ya en curso (`run_skill` tarda minutos): el chequeo
    # de `draft_lista`, arriba, solo vio el estado al empezar esta llamada.
    # `mergeable` (DEVKIT-262) es lo que decide() usa para la acción `mezclar`.
    pr_full=$(gh pr view "$num" --json headRefOid,reviews,comments,body,isDraft,mergeable,autoMergeRequest,reviewDecision,mergeStateStatus 2>/dev/null)
    if [ "$(jq -r '.isDraft // false' <<<"$pr_full" 2>/dev/null)" = true ]; then
      atender_draft "$num" "$key"
      return 0
    fi
    atender_sin_automerge "$num" "$key" "$pr_full"
    IFS=$'\t' read -r action head ref extra informe < <(printf '%s' "$pr_full" | decide "$BOT")
    [ -n "${action:-}" ] || return 0
    short=${head:0:7}
    cur="$action|$head|$ref|$informe"
    [ "$action" = bloqueado ] || rm -f "$ESPERA_COMENTARIO_DIR/$key"
    case "$action" in
      mezclar)
        caso_mezclar "$num" "$key" "$head"
        ;;
      revisar)
        # La clave incluye $ref y $informe (DEVKIT-101): ver el comentario
        # junto a caso_revisar.
        caso_revisar "$num" "$key" "$head" "$ref" "$informe"
        ;;
      fix)
        caso_fix "$num" "$key" "$url" "$head" "$ref" "$informe"
        ;;
      fix-humano)
        caso_fix_humano "$num" "$key" "$ref" "$extra"
        ;;
      documentar)
        if ! launched "documentar:$num:$head"; then
          mark "documentar:$num:$head"
          documentar_pr "$num" "$key" "$head" "$(jq -r '.body // ""' <<<"$pr_full")"
        fi
        # Después de documentar: la hija nueva hace `git switch` y espera el
        # candado, así que no le quita el turno a la entrada.
        if ! launched "encadenar:$num:$head" && intentar_lanzar_cola "$num"; then
          mark "encadenar:$num:$head"
        fi
        ;;
      nada)
        # OK ya documentado (por ejemplo, en una vida anterior del
        # contenedor): el encadenamiento se intenta igual una vez.
        if [ "$ref" = OK ] && ! launched "encadenar:$num:$head" && intentar_lanzar_cola "$num"; then
          mark "encadenar:$num:$head"
        fi
        return 0
        ;;
      bloquear)
        launched "bloquear:$num:$head" && return 0
        mark "bloquear:$num:$head"
        block_pr "$num" "$key" "$url" "$head" "$ref"
        return 0
        ;;
      bloqueado)
        atender_bloqueado "$num" "$key" "$ref"
        return 0
        ;;
      *) log "PR #$num: decisión desconocida '$action'"; return 0 ;;
    esac
    [ "$cur" != "$prev" ] || return 0
    prev="$cur"
  done
}

# Cierre de un PR mergeado, en bash (DEVKIT-55). La línea de resumen dice
# cuántos segundos pasaron desde el merge hasta que la card quedó cerrada:
# es la medida del criterio "menos de un minuto".
close_pr() {  # close_pr <num> <Clave> <url> <mergedAt>
  local num=$1 key=$2 url=$3 merged_at=$4 out rc estado desde
  log "PR #$num mergeado ($key): cerrando con task-close.sh"
  out=$("$TASK_CLOSE" "$key" "$url" 2>&1)
  rc=$?
  printf '%s\n' "$out" >"$RUN_DIR/task-close-$num.log"
  desde=$(( $(date +%s) - $(date -d "$merged_at" +%s 2>/dev/null || date +%s) ))
  estado=terminado
  [ "$rc" -eq 0 ] || estado="falló (rc=$rc)"
  log "task-close-$num $estado: bash, cerrado ${desde}s después del merge :: $(printf '%s' "$out" | tail -1 | cut -c1-160)"
  [ "$rc" -eq 0 ] || log "ALARMA: task-close-$num terminó con error (rc=$rc); ver $RUN_DIR/task-close-$num.log"
  log "PR #$num ($key) costo total del ciclo: \$$(cycle_cost "$num") USD"
}

# Qué PRs mira el bucle. `pasada`, `check_merged_prs` y `--pendiente` usan estas
# funciones: si filtraran distinto, `--pendiente` anunciaría trabajo que el
# bucle no atiende (DEVKIT-532).
hay_github() { [ -d .git ] && [ -n "${GH_TOKEN:-}" ]; }

listar_prs_abiertos() {  # líneas: número, url, título, isDraft
  gh pr list --state open --limit 30 --json number,title,url,isDraft \
    --jq '.[] | "\(.number)\t\(.url)\t\(.title)\t\(.isDraft)"'
}

listar_prs_mergeados() {  # líneas: número, url, mergedAt, título; últimas 48 h
  gh pr list --state merged --limit 30 --json number,title,url,mergedAt \
    --jq '[.[] | select(.mergedAt > (now - 172800 | todate))] | sort_by(.mergedAt)
          | .[] | "\(.number)\t\(.url)\t\(.mergedAt)\t\(.title)"'
}

# Una pasada sobre los PRs mergeados en las últimas 48 h.
#
# En alto no hace nada (DEVKIT-137, H4 de la revisión sobre el PR #103):
# cerrar un PR mergeado puede lanzar el agente task-document (la consolidada de
# una Épica, o la entrada de decisión que faltaba, DEVKIT-486) o la siguiente
# card de la cola (task-close.sh), y en alto no debe nacer ninguna skill nueva.
# No marca `cerrar:<n>`, así que el cierre se hace al reanudar, en la siguiente
# pasada de este mismo bucle.
#
# Con la sesión de Claude caducada (DEVKIT-388), mismo trato: ese task-document,
# sea el de una Épica o el de una decisión, moriría por autenticación y, con la
# card ya Hecha y `cerrar:<n>` marcado, nadie lo reintentaría. La marca se
# vuelve a mirar antes de cada PR porque el cierre anterior puede haberla dejado.
check_merged_prs() {
  local code
  [ "$(modo_actual)" != alto ] || return 0
  [ ! -f "$SESION_FILE" ] || return 0
  code=$(project_code)
  # `-u 3`/`3< <(...)` (DEVKIT-102, H4), no `gh pr list | while ...`: con la
  # tubería, el `while` toma la entrada estándar del bucle entero, así que
  # cualquier hijo lanzado dentro del cuerpo (task-close.sh, y lo que este
  # lance a su vez) la hereda y se come la siguiente fila en vez de leer la
  # suya. Un descriptor propio dejo la entrada estándar real intacta.
  while IFS=$'\t' read -r -u 3 num url merged_at title; do
      [ ! -f "$SESION_FILE" ] || break
      key=$(key_of "$title" "$code") || continue
      launched "cerrar:$num" && continue
      IFS=$'\t' read -r action ref < <(
        gh pr view "$num" --json comments 2>/dev/null | decide_merged
      )
      # Sin decisión, gh no respondió: no se registra nada y se reintenta en
      # la vuelta siguiente. Registrarlo aquí perdería el cierre.
      [ -n "${action:-}" ] || continue
      if [ "$action" = "cerrada" ]; then
        # Se registra igual: evita una consulta a GitHub cada vuelta.
        mark "cerrar:$num"
        log "PR #$num mergeado ($key) ya cerrado en ${ref:0:7}: se omite"
        continue
      fi
      # Se registra antes de cerrar: si falla, el humano lo repite con
      # `devkit-run task-close <Clave>`; task-close.sh es idempotente.
      mark "cerrar:$num"
      close_pr "$num" "$key" "$url" "$merged_at"
  done 3< <(listar_prs_mergeados 2>/dev/null)
}

# ULTIMO_MODO_REGISTRADO recuerda el último modo que ya se anunció en
# watch.log, para avisar "no se toma la siguiente" una sola vez por cambio de
# modo (DEVKIT-137, criterio de aceptación 1), no en cada pasada ni en cada
# card que hubiera encadenado la cola.
ULTIMO_MODO_REGISTRADO=""
registrar_cambio_modo() {  # registrar_cambio_modo <modo>
  [ "$1" != "$ULTIMO_MODO_REGISTRADO" ] || return 0
  [ "$1" != pausa ] || log "modo pausa: no se toma la siguiente card de la cola hasta reanudar"
  ULTIMO_MODO_REGISTRADO=$1
}

# Una pasada del sondeo (DEVKIT-137). En pausa sigue atendiendo
# pr-review/task-fix/task-document/task-close de las cards ya en curso -por
# eso solo `intentar_lanzar_cola` se salta, no todo el bloque de GitHub-; en
# alto no consulta PRs ni lanza nada nuevo, el vigilante de modo alto
# (`vigilar_alto_once`, en un proceso aparte) es quien atiende lo que ya
# estaba corriendo. El bucle principal, al final del archivo, solo la llama
# en un `while true`; el hook `--pasada` la prueba suelta.
pasada() {
  local modo
  modo=$(modo_actual)
  registrar_cambio_modo "$modo"
  # Con la sesión caducada (DEVKIT-388), una llamada de prueba por pasada, en
  # cualquier modo, y no nace ninguna skill.
  [ ! -f "$SESION_FILE" ] || "$DEVKIT_RUN" --sonda-sesion || true

  CODE=$(project_code)
  # Cada pasada, antes de drenar la cola: una Épica en Lista o En progreso
  # puede tener hijas nuevas en Backlog -DEVKIT-121- que arrastrar_hijas pasa
  # a Lista, así cola.sh ya las ve en esta misma vuelta.
  [ -z "$CODE" ] || arrastrar_hijas "$(date +%s)"
  # Antes del corte por modo alto: ahí solo escribe la ALARMA (DEVKIT-612).
  avisar_epicas_sin_documentar
  # Cada pasada sin nada en curso, la cola drena sola (DEVKIT-120): no hace
  # falta comprobar aquí si hay una card activa, esa guarda ya vive dentro de
  # cola.sh. Antes de la consulta a GitHub: si el proyecto no tiene nada que
  # revisar en PRs abiertos, la card recién lanzada aparece igual en el
  # siguiente `--estado` sin esperar el resto del intervalo.
  [ -z "$CODE" ] || intentar_lanzar_cola "$(date +%s)"

  # Toda pasada deja un tick, consulte o no GitHub (DEVKIT-494): `senal_bucle`
  # corre en otro proceso y solo por watch.log sabe que el bucle sigue vivo.
  # Sin el de alto, `--reanudar` mostraba SIN SEÑAL hasta la pasada siguiente.
  [ "$modo" != alto ] || { log "sin consultar GitHub: modo alto"; return 0; }

  if hay_github; then
    BOT="$(gh api user --jq .login 2>/dev/null)"
    log "consultando GitHub"
    check_orphan_branch

    # --- PRs abiertos: revisar, corregir, documentar o bloquear ------------
    # `-u 3`/`3< <(...)` (DEVKIT-102, H4): mismo motivo que check_merged_prs.
    # `procesar_pr` corre `run_skill` de forma síncrona, que a su vez corre
    # `claude -p` -el caso real del PR 68, donde ese `claude -p` se comió la
    # fila de otro PR de esta misma tubería- y también cola.sh,
    # task-document.sh y task-block.sh: con `cmd | while ...`, todos heredan
    # la tubería como entrada estándar.
    local abiertos="" lista lista_rc
    lista=$(listar_prs_abiertos 2>/dev/null); lista_rc=$?
    while IFS=$'\t' read -r -u 3 num url title draft; do
        [ -n "$num" ] || continue
        abiertos="$abiertos $num"
        # Guarda de modo (DEVKIT-137, H3): un alto llegado a mitad de esta
        # tubería (cada `procesar_pr` puede tardar minutos) corta antes del
        # siguiente PR en vez de lanzar pr-review/task-fix sobre los que
        # faltan por leer.
        [ "$(modo_actual)" != alto ] || break
        [ ! -f "$SESION_FILE" ] || break
        procesar_pr "$num" "$url" "$title" "$draft"
    done 3<<<"$lista"
    if [ "$(modo_actual)" != alto ]; then
      limpiar_espera_comentario "$abiertos"
      limpiar_sin_automerge "$abiertos"
    fi
    # Con la lista completa y solo si gh respondió: una respuesta vacía por
    # fallo borraría las marcas y repetiría cada aviso (DEVKIT-273).
    [ "$lista_rc" -ne 0 ] || limpiar_sin_clave "$(cut -f1 <<<"$lista")"

    # Al final (DEVKIT-470): una card que quedó en Lista para merge en esta
    # misma pasada se avisa sin esperar el intervalo siguiente.
    avisar_espera_aprobacion
  else
    log "sin consultar GitHub: falta GH_TOKEN o .git"
  fi
}

# La respuesta de `--pendiente` (DEVKIT-532, ver la cabecera). Las líneas de los
# PRs salen juntas al final: si GitHub falla a mitad, no queda trabajo impreso
# junto a un código de error. Cualquier consulta sin respuesta sale con 1,
# porque un `nada` en falso apagaría la VM con trabajo sin ver.
modo_pendiente() {
  local notion bot code abiertos mergeados num url title draft merged_at key pr accion lineas=()
  notion=$(DEVKIT_WS="$WS" "$COLA_BIN" --pendiente) || return 1
  if [ "$notion" != nada ]; then
    printf '%s\n' "$notion"
    return 0
  fi
  cd "$WS" || return 1
  # El bucle sin GitHub sigue con lo demás; aquí, `nada` sin mirar los PRs
  # sería falso.
  hay_github || { echo "watch.sh: sin GH_TOKEN o sin .git en $WS: no puedo mirar los PRs" >&2; return 1; }
  bot="${DEVKIT_WATCH_BOT:-}"
  # Si `gh api user` falla puede imprimir el cuerpo del error: no es un login.
  [ -n "$bot" ] || bot=$(gh api user --jq .login) || bot=""
  [ -n "$bot" ] || { echo "watch.sh: sin login de la cuenta máquina" >&2; return 1; }
  code=$(project_code)
  mergeados=$(listar_prs_mergeados) || return 1
  abiertos=$(listar_prs_abiertos) || return 1

  while IFS=$'\t' read -r -u 3 num url merged_at title; do
    key=$(key_of "$title" "$code") || continue
    pr=$(gh pr view "$num" --json comments) || return 1
    accion=$(decide_merged <<<"$pr" | cut -f1)
    case "$accion" in
      cerrada) ;;
      cerrar) lineas+=("pr"$'\t'"$key"$'\t'"$accion #$num") ;;
      *) echo "watch.sh: PR #$num sin decisión" >&2; return 1 ;;
    esac
  done 3<<<"$mergeados"

  while IFS=$'\t' read -r -u 3 num url title draft; do
    key=$(key_of "$title" "$code") || continue
    [ "$draft" != true ] || continue
    pr=$(gh pr view "$num" --json headRefOid,reviews,comments,mergeable) || return 1
    accion=$(decide "$bot" <<<"$pr" | cut -f1)
    case "$accion" in
      nada|bloqueado) ;;
      ?*) lineas+=("pr"$'\t'"$key"$'\t'"$accion #$num") ;;
      *) echo "watch.sh: PR #$num sin decisión" >&2; return 1 ;;
    esac
  done 3<<<"$abiertos"

  if [ "${#lineas[@]}" -eq 0 ]; then
    echo nada
  else
    printf '%s\n' "${lineas[@]}"
  fi
}

# Hooks de prueba, sin GitHub y sin gastar cuota:
#   --key-of <título> <código>
#                           la Clave que `key_of` saca del título, o rc 1
#   --quota-hit             rc 0 si el texto por stdin es un aviso de límite
#   --quota-reset           imprime el epoch de reinicio que lee de ese texto
#   --sleep-or-poke <s>     milisegundos que duró sleep_or_poke <s>; prueba
#                           que tocar /run/devkit/poke la corta antes
#   --run-skill <n> <p> [clave de launched] [Clave]
#                           una ejecución de run_skill, esperando su
#                           relanzamiento; <Clave> es la de Notion, para el
#                           aviso por presupuesto excedido (DEVKIT-94,
#                           DEVKIT-105)
#   --cycle-cost <n> <log>  el costo total del ciclo de un PR, desde un log dado
#   --merged-once           una pasada del bucle de PRs mergeados
#   --block-pr <num> <Clave> <url> <head> <ciclos>
#                           el bloqueo por tres ciclos sin OK
#   --lanzar-cola <n>       la siguiente card de la cola del proyecto
#   --lanzar-cola-n <veces> `lanzar_cola` <veces> seguidas en el mismo proceso
#                           (DEVKIT-269), para probar lo que persiste entre
#                           llamadas
#   --fix <num> <Clave> <url> <head> <ref>
#                           el caso `fix` completo: task-fix, alarma de
#                           task-fix vacío, relanzamiento y bloqueo
#   --documentar <num> <Clave> <head> <cuerpo>
#                           el caso `documentar`: task-document.sh, o el
#                           agente si el cuerpo trae "Tipo: decisión"
#   --caso-fix <num> <Clave> <url> <head> <ref> <informe>
#   --caso-revisar <num> <Clave> <head> <ref> <informe>
#                           la guarda de `launched` con el informe incluido
#                           (DEVKIT-101): si la clave ya está lanzada, avisa
#                           una sola vez y sale; si no, marca y lanza
#   --caso-mezclar <num> <Clave> <head>
#                           el caso `mezclar` (DEVKIT-262): misma guarda que
#                           `--caso-fix`/`--caso-revisar`, con clave
#                           `mezclar:<num>:<head>` -no repite task-fix sobre
#                           el mismo head en conflicto
#   --procesar-pr <num> <url> <título> [código] [draft de gh pr list: true|false]
#                           la cadena de reacción inmediata completa
#                           (DEVKIT-108): decide, actúa y vuelve a decidir
#                           sobre el mismo PR hasta un estado terminal o sin
#                           progreso; es lo que el bucle principal llama por
#                           cada fila de `gh pr list`. El sexto argumento
#                           (DEVKIT-250) simula el `isDraft` de esa misma
#                           fila: "true" corta antes de llamar a `gh pr view`
#   --modo-actual           el modo del interruptor de tres posiciones
#                           (DEVKIT-136/137), leído de MODO_FILE
#   --intentar-lanzar-cola <n>
#                           `lanzar_cola`, salvo en pausa o en alto: ahí no
#                           hace nada y sale con 75 (pausa) o 76 (alto)
#                           (DEVKIT-137)
#   --vigilar-alto-once     una pasada del vigilante de modo alto: si hay una
#                           skill en curso (EN_CURSO) y el modo es alto, la
#                           mata, libera skill.lock y bloquea su card
#   --pasada                una pasada completa del sondeo (arrastre, cola,
#                           PRs abiertos), la misma que corre el bucle
#                           principal en cada vuelta, obedeciendo el modo
#   --pasada-n <n>          <n> pasadas seguidas en el mismo proceso, para
#                           probar que el aviso de modo pausa sale una sola
#                           vez y no en cada una (DEVKIT-137)
#   --espera-aprobacion     el aviso y la alarma de una card esperando una
#                           aprobación (DEVKIT-470), sin el resto de la pasada
#   --varada                las Tareas `En progreso` sin PR, como `varada` u
#                           `ocupada` (DEVKIT-550); solo lee
# Los tres primeros se apoyan en DEVKIT_CLAUDE_BIN y DEVKIT_RUN_DIR; los
# siguientes, en un `gh` de mentira en PATH y DEVKIT_TASK_CLOSE_BIN,
# DEVKIT_TASK_BLOCK_BIN o dobles de notion.sh y devkit-run.sh; `--fix`, en
# ambos; `--caso-fix`/`--caso-revisar`/`--procesar-pr`, en los mismos que
# `--fix`/`--run-skill` y en DEVKIT_RUN_DIR para `launched`. Ver
# watch-test.sh. Una opción nueva se agrega también a la lista del principio
# del archivo; sin eso se rechaza como desconocida (DEVKIT-557).
case "${1:-}" in
  --pendiente)
    modo_pendiente
    exit $?
    ;;
  --key-of)
    key_of "${2:-}" "${3:-}"
    exit $?
    ;;
  --quota-hit)
    QHIT_TMP=$(mktemp) && cat >"$QHIT_TMP"
    quota_hit "$QHIT_TMP"; QHIT_RC=$?
    rm -f "$QHIT_TMP"
    exit $QHIT_RC
    ;;
  --quota-reset)
    quota_reset_epoch
    exit 0
    ;;
  --sleep-or-poke)
    # --sleep-or-poke <segundos>: mide en milisegundos cuánto duró
    # sleep_or_poke (DEVKIT-108); la usa watch-test.sh para probar que tocar
    # /run/devkit/poke durante la espera la corta antes de los <segundos>
    # pedidos.
    ini=$(date +%s%N)
    sleep_or_poke "${2:-5}"
    fin=$(date +%s%N)
    echo $(( (fin - ini) / 1000000 ))
    exit 0
    ;;
  --run-skill)
    run_skill "${2:-prueba}" "${3:-/noop}" "${4:--}" 1 "" "${5:-}"
    wait
    exit 0
    ;;
  --cycle-cost)
    cycle_cost "${2:-}" "${3:-}"
    exit 0
    ;;
  --orphan-branch)
    if orphan_branch_alarm "${2:-0}" "${3:-no}" "${4:-si}"; then echo si; else echo no; fi
    exit 0
    ;;
  --rama-huerfana)
    check_orphan_branch
    exit 0
    ;;
  --agentes-vivos)
    agentes_vivos
    exit 0
    ;;
  --merged-once)
    check_merged_prs
    exit 0
    ;;
  --block-pr)
    block_pr "${2:-}" "${3:-}" "${4:-}" "${5:-}" "${6:-}"
    exit 0
    ;;
  --lanzar-cola)
    lanzar_cola "${2:-}"
    exit 0
    ;;
  --lanzar-cola-n)
    # --lanzar-cola-n <veces>: `lanzar_cola` <veces> seguidas en el mismo
    # proceso (DEVKIT-269, H3), como el bucle real: comparte
    # LANZAR_COLA_ULTIMO_MOTIVO entre llamadas. Con
    # `--lanzar-cola` suelto, cada proceso las arranca en blanco.
    for ((_lanzar_n_i = 1; _lanzar_n_i <= ${2:-1}; _lanzar_n_i++)); do lanzar_cola "$_lanzar_n_i"; done
    exit 0
    ;;
  --intentar-lanzar-cola)
    intentar_lanzar_cola "${2:-}"
    exit $?
    ;;
  --modo-actual)
    modo_actual
    exit 0
    ;;
  --vigilar-alto-once)
    vigilar_alto_once
    exit 0
    ;;
  --pasada)
    pasada
    exit 0
    ;;
  --pasada-n)
    # --pasada-n <n>: <n> pasadas seguidas en el mismo proceso, sin dormir
    # entre medio (DEVKIT-137): a diferencia de invocar `--pasada` <n> veces
    # por fuera, esto sí comparte ULTIMO_MODO_REGISTRADO entre pasadas -como
    # el bucle real, un solo proceso- y prueba que el aviso de modo pausa
    # sale una sola vez, no en cada una.
    for ((_pasada_n_i = 0; _pasada_n_i < ${2:-1}; _pasada_n_i++)); do pasada; done
    exit 0
    ;;
  --varada)
    cards_varadas
    exit $?
    ;;
  --espera-aprobacion)
    BOT="${DEVKIT_WATCH_BOT:-$(gh api user --jq .login 2>/dev/null)}"
    avisar_espera_aprobacion
    exit 0
    ;;
  --arrastrar-hijas)
    arrastrar_hijas "${2:-}"
    exit 0
    ;;
  --documentar)
    documentar_pr "${2:-}" "${3:-}" "${4:-}" "${5:-}"
    exit 0
    ;;
  --fix)
    BOT="${DEVKIT_WATCH_BOT:-$(gh api user --jq .login 2>/dev/null)}"
    atender_fix "${2:-}" "${3:-}" "${4:-}" "${5:-}" "${6:-}"
    exit 0
    ;;
  --caso-fix)
    BOT="${DEVKIT_WATCH_BOT:-$(gh api user --jq .login 2>/dev/null)}"
    caso_fix "${2:-}" "${3:-}" "${4:-}" "${5:-}" "${6:-}" "${7:-}"
    exit 0
    ;;
  --caso-revisar)
    BOT="${DEVKIT_WATCH_BOT:-$(gh api user --jq .login 2>/dev/null)}"
    caso_revisar "${2:-}" "${3:-}" "${4:-}" "${5:-}" "${6:-}"
    exit 0
    ;;
  --caso-fix-humano)
    BOT="${DEVKIT_WATCH_BOT:-$(gh api user --jq .login 2>/dev/null)}"
    caso_fix_humano "${2:-}" "${3:-}" "${4:-}" "${5:-}"
    exit 0
    ;;
  --caso-mezclar)
    BOT="${DEVKIT_WATCH_BOT:-$(gh api user --jq .login 2>/dev/null)}"
    caso_mezclar "${2:-}" "${3:-}" "${4:-}"
    exit 0
    ;;
  --procesar-pr)
    BOT="${DEVKIT_WATCH_BOT:-$(gh api user --jq .login 2>/dev/null)}"
    CODE="${5:-}"
    procesar_pr "${2:-}" "${3:-}" "${4:-}" "${6:-false}"
    exit 0
    ;;
  ?*)
    # Está en la lista del principio y no tiene rama aquí: tampoco arranca el
    # bucle.
    opcion_desconocida "$1"
    ;;
esac

log "vigilancia iniciada (cada ${INTERVAL}s, guardia de ${MAX_CYCLES} ciclos; PRs mergeados cada ${MERGED_INTERVAL}s)"

# Bucle de PRs mergeados, aparte del principal (DEVKIT-55): el principal
# queda esperando mientras corre una skill (pr-review, task-fix), que puede
# tardar veinte minutos, y un merge en ese rato no se cerraría hasta que
# terminara. Este no toma `skill.lock`: task-close.sh solo toca Notion y
# GitHub, y su limpieza de git espera a tener el workspace libre.
if hay_github; then
  ( while true; do check_merged_prs; sleep "$MERGED_INTERVAL"; done ) &
  MERGED_PID=$!
fi

# Vigilante de modo alto (DEVKIT-137), aparte del principal por el mismo
# motivo que el de PRs mergeados: el bucle principal está bloqueado en
# `wait` durante toda una skill síncrona (pr-review, task-fix, ...), así que
# nada dentro de él puede notar a tiempo que el modo cambió a alto. Corre
# siempre, con o sin GH_TOKEN: matar un proceso local no necesita GitHub.
( while true; do vigilar_alto_once; sleep "${DEVKIT_WATCH_ALTO_POLL:-3}"; done ) &
ALTO_PID=$!
trap 'kill "${MERGED_PID:-}" "$ALTO_PID" 2>/dev/null' EXIT

while true; do
  pasada
  sleep_or_poke "$INTERVAL"
done
