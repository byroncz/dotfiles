#!/usr/bin/env bash
# Único punto de lanzamiento de una skill de Claude Code, en primer o segundo
# plano (DEVKIT-45, absorbe DEVKIT-18). Antes, un lanzamiento fuera del ciclo
# de `watch.sh` era un `nohup claude -p ...` escrito a mano desde /workspace;
# ahora es un solo comando, y aplica la misma tabla de modelo/esfuerzo por rol
# que usa el bucle.
#
# Uso normal, para un humano o para task-close al tomar la siguiente hija:
#   devkit-run <skill> <Clave> [texto extra...]
#     Arma el prompt "/<skill> <Clave> [texto extra]", lo lanza con `nohup
#     setsid` desde /workspace y vuelve en cuanto confirma que arrancó. Log
#     en /run/devkit/<skill>-<n>.log (n crece si ya hay uno); al terminar,
#     agrega el resumen de costo a watch.log, igual que una skill lanzada por
#     el bucle.
#     Antes de lanzar espera el marcador /run/devkit/ready del arranque del
#     contenedor. Después espera hasta 5 s: si el worker muere en ese rato
#     sin resumen "terminado", imprime las últimas líneas del log y sale con
#     70 (DEVKIT-57). Un `task-start` lanzado con el contenedor recién abierto
#     imprimió su PID y nunca corrió, y nadie lo supo hasta ir a mirar.
#     Corte sin credencial (DEVKIT-576): si quien llama no tiene
#     CLAUDE_CODE_OAUTH_TOKEN -el Bash de una skill- y el contenedor sí tiene el
#     secreto $RUN_DIR/claude_oauth_token, no lanza: sale con 71, lo dice en una
#     línea por stderr y otra en watch.log, y no corre `claude` ni
#     task-begin.sh. La card la toma el bucle en su siguiente pasada.
#   devkit-run --seguir <skill> <Clave> [texto extra...]
#     Lanza igual que el uso normal y, en vez de devolver el prompt, se queda
#     mostrando `--estado` hasta que ESTE lanzamiento termine o hasta Ctrl-C
#     (DEVKIT-82). Ctrl-C no mata al lanzamiento -corre con `setsid` desde
#     antes de este bucle, en su propia sesión, fuera del alcance de una
#     señal de la terminal-: solo cierra el monitor, y lo dice en una línea.
#     La última línea al terminar es el resumen de watch.log de ese
#     lanzamiento (`terminado [...]: modelo=... costo=...`).
#
# Qué hace cada agente, sin lanzar otro agente (DEVKIT-57):
#   devkit-run --estado [--foto] [--todo]
#     Tabla de los últimos lanzamientos: skill (task-start en negrita, abre
#     una card; el resto la continúa, DEVKIT-134), card, "#<número>" del PR de
#     esa fila (DEVKIT-134, DEVKIT-156: el owner/repo real de `gh repo view`,
#     cacheado; "-" sin PR todavía, el caso de task-start) -en una TTY es un
#     hipervínculo OSC 8 al PR completo, se abre con Ctrl/Cmd+clic sin ocupar
#     el ancho de la URL entera-, quién lanzó, hace cuánto, cuánto duró (DURÓ:
#     `duracion=` de la línea terminado, o el tiempo desde "lanzando" mientras
#     sigue en curso, DEVKIT-107), estado (en curso, terminó, error, bloqueada,
#     no arrancó, no lanzó -un rc=3 de review-prep.sh o task-begin.sh, "nada
#     que revisar" no es un error-),
#     modelo/esfuerzo y turnos usados contra el presupuesto vigente de
#     roles.toml (TURNOS, con "!" si lo excede, misma cuenta que `--costos`).
#     DETALLE se recorta al ancho de la terminal, y la tabla a su alto -las
#     filas más recientes, con un resumen de cuántas quedaron afuera-; `--todo`
#     desactiva ese recorte de alto (DEVKIT-97). Debajo, un bloque `Consumo`:
#     en una sesión interactiva `claude -p "/usage"` (DEVKIT-62) sí trae el
#     porcentaje oficial de cuota del plan (sesión y semana); en modo headless
#     -que es como corre siempre este monitor- nunca lo trae (DEVKIT-255,
#     verificado el 2026-09-28), así que el bloque muestra en su lugar el
#     costo y los turnos de hoy y de la semana, estimados desde
#     `.devkit/costos.log` (los mismos que calcula `--costos`), con la
#     explicación de por qué no hay cifra oficial solo una vez, no en cada
#     refresco. En una tty, `--estado` a secas entra en seguimiento por
#     defecto (DEVKIT-256): refresca todo cada 3 s hasta Ctrl-C, con
#     `bucle: ...` en la cabecera. `--seguir` sigue aceptado como sinónimo
#     explícito del mismo seguimiento. `--foto` fuerza una sola foto (lo que
#     antes hacía `--estado` a secas); sin tty (pipe, `$(...)`, redirección)
#     siempre es foto, con o sin bandera. La cabecera de seguimiento trae
#     `bucle: ...`:
#     `vivo` (tick reciente; `vivo sin GitHub` si falta GH_TOKEN o .git),
#     `esperando <skill>-<n>` (una skill de origen bucle en curso explica la
#     falta de tick, sin alarma), `en modo alto` (no consulta GitHub; no exige
#     tick), `SIN SEÑAL` (nada de lo anterior) o `MUERTO` (watch.sh no está en
#     `ps`).
#   devkit-run --tablero [--foto]
#     Cards activas del proyecto (Lista, En progreso, Revisión automática,
#     Lista para merge, Bloqueada) en una tabla de consola: Clave, Estado,
#     Tipo, PR ("#<número>" con el mismo hipervínculo OSC 8 en una TTY que
#     `--estado`, DEVKIT-156) y "bloquea a" (columna de DEVKIT-63), agrupadas
#     por Épica de origen cuando hay más de una Épica En progreso (DEVKIT-80).
#     Una sola consulta a Notion por refresco (DEVKIT-82). Mismo cambio que
#     `--estado` (DEVKIT-256): sigue por defecto en una tty, cada 30 s, no 3,
#     para no gastar el límite de peticiones de Notion; `--seguir` sigue
#     aceptado como sinónimo y `--foto` fuerza la foto única.
#   devkit-run --cola
#     Las primeras diez cards de la cola (DEVKIT-119): Clave, grupo (Épica de
#     origen o "(sin Épica)") y título, en el mismo orden que decide "la
#     siguiente card" (`cola.sh`). No acepta `--foto` ni `--seguir`.
#   devkit-run --declarar <domains|apt> <valor>...
#     Abre el PR `<CÓDIGO>-0 declarar <clave>: <valores>` que suma esos
#     valores a `.devkit/devkit.toml` (DEVKIT-268), sin card ni agentes,
#     desde un worktree temporal: no toca /workspace ni el candado. Con
#     auto-merge, salvo `domains` (DEVKIT-450): ese espera aprobación humana.
#     Delega en `declarar.sh`, que trae su propia autoprueba (`--test`, corrida
#     también por la de este script).
#   devkit-run --agentes-vivos
#     PID, Clave y paso de cada `--worker`/`--sync` en curso en este
#     contenedor (DEVKIT-138), o "sin agentes vivos". La misma detección por
#     `ps` que `agentes_vivos` en watch.sh -no se importan entre sí, ver la
#     nota junto a ESTADO_GRACIA-, para que `devkit recreate`/`devkit
#     rebuild` (host/devkit.sh) sepan si hay una card a mitad de camino antes
#     de tumbar el contenedor.
#   devkit-run --ocioso
#     ¿Se puede apagar la máquina? (DEVKIT-459). Responde con el código de
#     salida y una sola línea con el porqué:
#       0  ocioso: sin agentes vivos, sin cards En progreso ni en Revisión
#          automática, cola vacía y ningún PR por atender. Una Épica En
#          progreso no cuenta: cuentan sus hijas (DEVKIT-511).
#       1  hay trabajo: un agente vivo, una card en vuelo sin agente (atascada),
#          una card en cola o un PR con una acción pendiente del bucle (cerrar,
#          corregir, revisar...).
#       2  no se pudo saber (Notion, GitHub o `ps` no respondieron).
#     Junta la detección de `--agentes-vivos` con `watch.sh --pendiente`, la
#     misma pregunta que hace el vigilante que enciende la VM: lo que la
#     enciende no la deja apagarse (DEVKIT-533). Sin GH_TOKEN o sin .git el
#     bucle no mira los PRs y la pregunta es `cola.sh --pendiente`. No mueve
#     ninguna card. Desde fuera del contenedor se invoca así, leyendo
#     /run/devkit/env para que en modo dev corra la versión del workspace:
#
#       docker exec "devkit-<proyecto>" sh -c '. /run/devkit/env 2>/dev/null; "${DEVKIT_SCRIPTS_DIR:-/opt/devkit/scripts}/devkit-run.sh" --ocioso'
#
#     Solo un 0 explícito autoriza apagar. Otro código, un `docker exec` que
#     no llegó a correr el comando (contenedor caído, Docker sin responder:
#     sale distinto de 0 y sin la línea) o una salida vacía significan no
#     apagar.
#   devkit-run --costos [<Clave>]
#     Costo por card, leído de /workspace/.devkit/costos.log (DEVKIT-89), que
#     sobrevive a `devkit recreate` a diferencia de watch.log. Con Clave: una
#     fila por lanzamiento (skill, fecha, modelo/esfuerzo/ronda, turnos,
#     costo, minutos) y una fila TOTAL. Sin Clave: una fila por card cerrada
#     en los últimos 30 días, más el promedio. Solo suma lo que ya está en el
#     log; nunca estima. "Card cerrada" se detecta solo por la línea
#     `task-close-N terminado` que deja el bucle (`watch.sh`): un
#     `devkit-run task-close` manual o un cierre resuelto por
#     `project-status` no la dejan, así que esas cards no aparecen en la
#     tabla sin Clave (H6 de pr-review en DEVKIT-89), aunque sí en
#     `--costos <Clave>`.
#
# Interruptor de tres posiciones para el humano (DEVKIT-136), guardado en
# /run/devkit/modo -tmpfs, así que un `devkit recreate` siempre vuelve a
# trabajo, el modo por defecto sin archivo-. Cada uno responde con una línea
# que dice el modo nuevo y qué implica, y los tres quedan reflejados en la
# cabecera de `--estado`/`--tablero`, junto al punto de estado (trabajo
# verde, pausa ámbar, alto rojo y negrita):
#   devkit-run --pausa      el bucle deja de tomar cards nuevas de la cola
#                           cuando la obedezca; un lanzamiento manual
#                           (`devkit-run <skill> <Clave>`) sigue permitido.
#   devkit-run --alto       el bucle se detiene del todo cuando la obedezca;
#                           un lanzamiento manual se rechaza, con el motivo.
#   devkit-run --reanudar   vuelve al modo trabajo.
# Esta card solo define el modo, lo muestra y hace que `devkit-run <skill>
# <Clave>` a mano lo respete; que `watch.sh` también lo obedezca queda para
# otra card.
#
# Uso con anulación manual, para subir o bajar el rol de un lanzamiento
# concreto sin tocar roles.toml:
#   devkit-run [--modelo <alias>] [--esfuerzo <low|medium|high|xhigh|max>] <skill> <Clave> [texto extra...]
#     La línea de resumen en watch.log marca "(anulación manual)".
#
# Modos que usa `watch.sh` (no para uso manual):
#   devkit-run --rol "<prompt>"                     imprime "modelo esfuerzo presupuesto ronda"
#   devkit-run --sync "<prompt>"                    corre en primer plano, JSON por stdout
#   devkit-run --resumen <log> <modelo> <esfuerzo> <presupuesto> [ronda]
#                                                    imprime la línea de costo/tokens/turnos
#   devkit-run --otros-agentes                      lista los `claude -p` ajenos
#                                                    sobre este workspace; sale 0
#                                                    si está libre, 1 si no
#   devkit-run --pregunta-abierta "<resultado>"     sale 0 si el resultado es una
#                                                    pregunta abierta, 1 si no
#   devkit-run --presupuesto-corte <prompt> <log>
#     <presupuesto> <turnos> [clave]                si <turnos> excede <presupuesto>,
#                                                    avisa: ALARMA en watch.log y un
#                                                    comentario en la card, sin
#                                                    bloquear (DEVKIT-105); <clave> es
#                                                    obligatoria para pr-review, que no
#                                                    la trae en el prompt
#   devkit-run --skill-matada <prompt> <log>
#     <minutos> [clave] [intento]                   la skill que `watch_long_running`
#                                                    mató por tope de tiempo
#                                                    (DEVKIT-185/DEVKIT-380): en el
#                                                    intento 1 comenta en la card causa
#                                                    y duración (quien llama reintenta
#                                                    una vez); en el 2 la bloquea. Sin
#                                                    <clave>, la de pr-review sale del
#                                                    título del PR
#   devkit-run --skill-crash <prompt> <log>
#     <rc> [clave]                                   bloquea la card con la última
#                                                      línea del log (DEVKIT-247): un
#                                                      corte real sin veredicto, ni
#                                                      cuota, transitorio ni tope de
#                                                      tiempo. <clave> es obligatoria
#                                                      para pr-review, que no la trae
#                                                      en el prompt
#   devkit-run --siguiente-modelo <alias>           imprime el modelo disponible
#                                                    que sigue a <alias> en
#                                                    `frontera` (vuelve al primero
#                                                    tras el último)
#   devkit-run --costos-totales <Clave>             "turnos costo minutos revisiones" de
#                                                    la card (DEVKIT-89); la usa
#                                                    task-close.sh para la línea
#                                                    "Costo: ..." del comentario de cierre
#   devkit-run --test                               autoprueba
#
# `--sync` usa DEVKIT_MODELO_FORZADO en vez del modelo del rol cuando viene no
# vacía: así relanza watch.sh un task-fix con otro modelo (DEVKIT-57). Usa
# DEVKIT_RONDA, si viene, en vez de volver a leer el PR (DEVKIT-61).
#
# La tabla rol -> modelo/esfuerzo/turnos vive en devkit/agents/roles.toml.
# Desde DEVKIT-54, el modelo no se elige por Tipo de la card sino por el papel
# de la skill en el flujo: `roles.toml` declara una lista `frontera` ordenada
# de alias de modelo y cada rol un `model_index` (posición 1-based desde la
# que empieza a buscar). El Tipo sigue eligiendo prefijo de rama, pero ya no
# modelo. Desde DEVKIT-61, `implementacion.rondas`
# cambia modelo y esfuerzo según cuántas veces se corrigió el PR (ver
# `model_effort_of`).
# Los permisos (qué puede correr una skill sin pedir permiso) siguen en
# `devkit/agents/settings.json`: este script no los toca ni los reemplaza.
# La entrada de Documentación "Arquitectura del devkit" (Notion), sección 8.2,
# documenta que la lista `allow` de ese archivo no restringe nada en modo
# `-p`/headless (se probó con `claude -p` real:
# comandos fuera de `allow` corren igual); lo que sí bloquea es la lista
# `deny` y el hook `pr-guard.sh`, que ya registra en
# `/run/devkit/denials.log` cada comando que rechaza, para ampliar sus
# reglas cuando bloquee algo legítimo. Ver la entrada de Documentación de
# DEVKIT-45 para la evidencia completa.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WS="${DEVKIT_WS:-/workspace}"
RUN_DIR="${DEVKIT_RUN_DIR:-/run/devkit}"
# Interruptor de tres posiciones del humano (DEVKIT-136): trabajo (el valor
# por defecto, sin archivo), pausa o alto. Vive en RUN_DIR -tmpfs, así que un
# `devkit recreate` siempre vuelve a trabajo-, y lo escriben
# --pausa/--alto/--reanudar (`escribir_modo`, más abajo, y el `case
# "${1:-}"` final de este archivo).
MODO_FILE="${DEVKIT_MODO_FILE:-$RUN_DIR/modo}"
# Donde watch.sh anota las cards que esperan un comentario en el PR
# (DEVKIT-288). Variable propia para que la autoprueba no lea las del
# contenedor.
ESPERA_COMENTARIO_DIR="$RUN_DIR/esperando-comentario"
# Donde watch.sh marca, por número, los PR aprobados sin auto-merge
# (DEVKIT-274).
SIN_AUTOMERGE_DIR="$RUN_DIR/sin-automerge"
CLAUDE_BIN="${DEVKIT_CLAUDE_BIN:-claude}"
# Transcripción de cada `claude -p` real, junto a su log (DEVKIT-102): sin
# ella, diagnosticar un caso como el del PR 68 -task-fix leyó una fila ajena
# colada en su propio prompt- exige rastrear a mano los .jsonl de sesión bajo
# `~/.claude/projects/`, que no llevan el nombre del lanzamiento y viven fuera
# de /run/devkit. Configurable para que la autoprueba no toque el directorio
# real.
CLAUDE_PROJECTS_DIR="${DEVKIT_CLAUDE_PROJECTS_DIR:-$HOME/.claude/projects}"
ROLES_FILE="${DEVKIT_ROLES_FILE:-}"
if [ -z "$ROLES_FILE" ]; then
  if [ -f "$WS/.devkit/roles.toml" ]; then
    # Anulación por proyecto: $WS/.devkit/roles.toml sobrescribe la tabla del
    # template (DEVKIT-53, H5 de pr-review). Se prueba primero, así gana cuando
    # existe, incluso en modo dev donde también existe ../agents/roles.toml.
    ROLES_FILE="$WS/.devkit/roles.toml"
  elif [ -f "$HERE/../agents/roles.toml" ]; then
    ROLES_FILE="$HERE/../agents/roles.toml"
  else
    # $HERE es /opt/devkit/scripts cuando corre desde el alias de la imagen
    # (o SCRIPTS_DIR fuera de dev): el Dockerfile solo copia scripts/, así
    # que ../agents no existe ahí. TEMPLATE_DIR sí tiene agents/roles.toml
    # siempre: en dev es el symlink a $WS/devkit, y en un proyecto
    # instanciado es el clon del template que hace entrypoint.sh (DEVKIT-50,
    # hallazgo H1 de pr-review).
    ROLES_FILE="${DEVKIT_ROLES_FILE_FALLBACK:-/opt/devkit/template/agents/roles.toml}"
  fi
fi
WATCH_LOG="${DEVKIT_WATCH_LOG:-$RUN_DIR/watch.log}"
# Copia de las líneas `lanzando`/`terminado` de watch.log, fuera de tmpfs
# (DEVKIT-89): $RUN_DIR muere en cada `devkit recreate`, y sin esta copia no
# hay serie histórica de costo por card. $WS es un bind mount al host, así que
# sobrevive. watch.sh no se importa de este archivo, así que repite la misma
# variable y las mismas funciones (mismo patrón que INTERVALO_BUCLE, abajo).
COSTOS_LOG="${DEVKIT_COSTOS_LOG:-$WS/.devkit/costos.log}"
# Cache de disponibilidad de modelo, una vez por arranque: /run/devkit es
# tmpfs y nace vacío en cada `devkit recreate`, igual que /run/devkit/launched
# (DEVKIT-24), así que el resultado no sobrevive a un rebuild y se vuelve a
# comprobar entonces.
FRONTERA_CACHE_DIR="${DEVKIT_FRONTERA_CACHE_DIR:-$RUN_DIR/frontera}"
MODEL_CHECK_TIMEOUT="${DEVKIT_MODEL_CHECK_TIMEOUT:-30}"
# Segundos que vale un `no` en la caché antes de volver a sondear. Un `si` vale
# todo el arranque; un `no` no, porque la sonda no distingue un modelo que no
# existe de una cuota agotada o un corte de red, y la cuota vuelve (DEVKIT-27).
# Cachear el `no` para siempre dejaba `fable` y `opus` fuera hasta el próximo
# `devkit recreate` (DEVKIT-54, H1 de pr-review).
MODEL_RETRY="${DEVKIT_MODEL_RETRY:-600}"
# Mismo candado que `run_skill` en watch.sh: un solo `claude -p` a la vez
# sobre /workspace (DEVKIT-27), para que un `devkit-run` a mano no se pise
# con el bucle. `--sync` no lo toma: lo llama `run_skill`, que ya lo tiene.
LOCK="${DEVKIT_LOCK:-$RUN_DIR/skill.lock}"
# Mismo archivo que `run_skill` en watch.sh (DEVKIT-137, H2 de la revisión
# sobre el PR #103): un `--worker` (task-start, task-close, epic-plan o un
# lanzamiento manual) también toma `$LOCK` antes de correr `claude -p`, así
# que a lo sumo uno de los dos -un `--sync` del bucle o un `--worker`- lo
# tiene tomado a la vez. Escribir aquí el mismo `EN_CURSO` deja que el
# vigilante de modo alto de watch.sh (`vigilar_alto_once`) también encuentre
# y mate un `--worker`, sin lógica nueva de su lado: antes solo veía lo que
# `run_skill` anotaba, y un `--worker` corre siempre fuera de ese camino,
# nace con `setsid` en su propia sesión y sigue vivo en alto.
EN_CURSO="${DEVKIT_EN_CURSO_FILE:-$RUN_DIR/en-curso}"
# Sesión OAuth de Claude caducada (DEVKIT-388). La marca existe mientras la
# credencial no sirva: la deja `atender_sesion_caducada`, la quitan la sonda
# (`sonda_sesion`) o cualquier skill que termine bien, y watch.sh y
# task-close.sh no lanzan nada mientras exista. Guarda "<epoch>\t<error>", más un
# tercer campo `otra` si la última sonda falló por algo que no es autenticación.
SESION_FILE="${DEVKIT_SESION_FILE:-$RUN_DIR/sesion-caducada}"
SESION_AVISO="sesión de Claude caducada: ejecuta claude y /login"
# Mismas alarmas de DEVKIT-46 que `run_skill` en watch.sh, para que un
# lanzamiento por `--worker` (manual o desde task-close/epic-plan) avise
# igual que el bucle: skill lenta, con el mismo umbral y sondeo.
SKILL_TIMEOUT="${DEVKIT_WATCH_SKILL_TIMEOUT:-1200}"
SKILL_POLL="${DEVKIT_WATCH_SKILL_POLL:-5}"
# Mismo tope duro de tiempo que `run_skill` en watch.sh (DEVKIT-185): a los
# SKILL_KILL segundos, `watch_long_running` ya no solo avisa, mata el árbol
# con `detener_arbol`. Repetida, no importada -mismo patrón que SKILL_TIMEOUT
# arriba-.
SKILL_KILL="${DEVKIT_WATCH_SKILL_KILL:-$((SKILL_TIMEOUT * 3))}"
# Scripts bash que reemplazan a las skills task-close y task-block (DEVKIT-55).
# Se pueden sustituir por un doble en la autoprueba, para no tocar Notion.
TASK_BLOCK_BIN="${DEVKIT_TASK_BLOCK_BIN:-$HERE/task-block.sh}"
TASK_CLOSE_BIN="${DEVKIT_TASK_CLOSE_BIN:-$HERE/task-close.sh}"
# Pasos mecánicos de task-start, en bash (DEVKIT-90). Sustituible por un doble
# en la autoprueba: las pruebas que no giran alrededor de él no necesitan un
# workspace git + Notion completos solo para que task-start arranque.
TASK_BEGIN_BIN="${DEVKIT_TASK_BEGIN_BIN:-$HERE/task-begin.sh}"
# Pasos 1 a 5 de pr-review y sus comprobaciones mecánicas, en bash (DEVKIT-93):
# `run_claude` lo corre antes de cualquier `claude -p` de pr-review, para que
# un PR sin nada nuevo que juzgar no gaste un lanzamiento en Opus. Sustituible
# por un doble en la autoprueba.
REVIEW_PREP_BIN="${DEVKIT_REVIEW_PREP_BIN:-$HERE/review-prep.sh}"
# Para leer la ronda de un lanzamiento (DEVKIT-61): la card en Notion trae la
# URL del PR, y gh cuenta sus comentarios devkit-fix. Sustituibles por dobles.
NOTION_BIN="${DEVKIT_NOTION_BIN:-$HERE/notion.sh}"
GH_BIN="${DEVKIT_GH_BIN:-gh}"
# La siguiente card por la estrategia fija de la cola (DEVKIT-119). Sustituible
# por un doble en la autoprueba, mismo motivo que NOTION_BIN.
COLA_BIN="${DEVKIT_COLA_BIN:-$HERE/cola.sh}"
WATCH_BIN="${DEVKIT_WATCH_BIN:-$HERE/watch.sh}"
# El worker (`nohup ... &`) nace en el mismo grupo de proceso que este script
# (comprobado: sin `set -m`, un `&` no crea grupo propio), así que una señal
# real de la terminal -Ctrl-C- lo alcanzaría igual que a este proceso, aunque
# `nohup` solo ignora SIGHUP. Antes eso no importaba: el script confirmaba el
# arranque y salía en segundos. `--seguir <skill> <Clave>` (DEVKIT-82) lo deja
# corriendo minutos, así que el worker nace con `setsid` en su propia sesión,
# fuera del grupo de la terminal, y una señal a este proceso ya no lo toca.
SETSID_BIN="${DEVKIT_SETSID_BIN:-setsid}"
# Arranque y estado de los lanzamientos (DEVKIT-57). READY lo escribe
# entrypoint.sh como último paso del arranque; `devkit shell` ya lo
# espera desde el host, y ahora también `devkit-run`.
READY_FILE="${DEVKIT_READY_FILE:-$RUN_DIR/ready}"
READY_TIMEOUT="${DEVKIT_READY_TIMEOUT:-120}"
# Segundos que espera tras lanzar para confirmar que el worker sigue vivo.
ARRANQUE_ESPERA="${DEVKIT_ARRANQUE_ESPERA:-5}"
# Un lanzamiento sin proceso visible ni resumen cuenta como `en curso` durante
# este margen, contado desde su línea "lanzando": entre esa línea y el
# `claude -p` pasan la sonda de modelos (hasta 30 s por modelo) y el `nohup`.
# El 2026-09-16, `watch.sh --agentes-vivos` dijo "sin agentes vivos" dos
# segundos después de "lanzando pr-review" por mirar solo los procesos.
ESTADO_GRACIA="${DEVKIT_ESTADO_GRACIA:-120}"
ESTADO_FILAS="${DEVKIT_ESTADO_FILAS:-20}"
ESTADO_INTERVALO="${DEVKIT_ESTADO_INTERVALO:-3}"
# Líneas reservadas al calcular cuánta tabla entra en la terminal (DEVKIT-97,
# corregido en H4): el banner + `bucle: ...` + línea en blanco de `--seguir`
# (3), la fila de títulos de la tabla (1), la línea "… N filas más antiguas"
# cuando la tabla se recorta (1) y el bloque `Consumo` que sigue a la tabla
# -en blanco, título, sesión y semana (`mostrar_consumo`): 4 con la cuota
# oficial legible, o 5 la primera vez de una sesión en modo headless (con el
# aviso de una sola línea de "sin cuota oficial...", H4 de pr-review en el
# PR#142); menos si falla o no hay lectura todavía, pero contar de menos
# desborda y de más solo achica un poco la tabla. Una foto de `--estado`
# (`--foto`, o sin tty) no imprime las primeras tres, pero reservarlas de más
# solo achica un poco la tabla, nunca la desborda -al revés de no reservar
# nada.
RESERVA_LINEAS_TABLA="${DEVKIT_RESERVA_LINEAS_TABLA:-10}"
# Intervalo del bucle de watch.sh, para juzgar si su último tick "consultando
# GitHub" está viejo (DEVKIT-81, señal de vida de `--estado --seguir`). Mismo
# valor por defecto y misma variable que INTERVAL en watch.sh: los dos
# scripts no se importan entre sí, así que el valor se repite a propósito.
INTERVALO_BUCLE="${DEVKIT_WATCH_INTERVAL:-120}"
# Refresco de `--tablero --seguir` (DEVKIT-82): 30 s, no los 3 s de `--estado
# --seguir`, para no gastar el límite de peticiones por minuto de la API de
# Notion -cada vuelta hace al menos una consulta real, a diferencia de
# `--estado`, que solo toca Notion para "bloquea a"/Épica, cacheado 30 s.
TABLERO_INTERVALO="${DEVKIT_TABLERO_INTERVALO:-30}"
# Margen de `seguir_lanzamiento` (H3, DEVKIT-82) entre que el worker deja de
# responder a `kill -0` y se da por muerto sin resumen: `watch.log` puede
# tardar un instante en terminar de escribirse, así que no basta con un solo
# chequeo fallido.
MARGEN_LANZAMIENTO_MUERTO="${DEVKIT_MARGEN_LANZAMIENTO_MUERTO:-10}"
# `-ww` en todo `ps` que lee argumentos (`args=`), acá y en watch.sh: sin
# ella, `ps` corta cada línea al ancho de COLUMNS/LINES del entorno aunque la
# salida vaya a una tubería, y una terminal integrada los
# exporta. El 2026-09-17 eso dejó la ruta del log fuera de la línea y
# `estado_filas` vio "no arrancó" con el agente vivo; el humano relanzó la
# misma card tres veces sin saberlo (DEVKIT-79). `-ww` (ancho ilimitado)
# ignora esas variables.
PS_BIN="${DEVKIT_PS_BIN:-ps}"
# Marcador de alarmas vistas (DEVKIT-63): `--estado` guarda ahí cuántas líneas
# de watch.log tenía al mostrarlas, y el segmento `!<k>` del prompt cuenta las
# `ALARMA:` posteriores a esa marca en vez de recorrer todo el log cada vez.
ALARMAS_VISTAS="${DEVKIT_ALARMAS_VISTAS:-$RUN_DIR/alarmas-vistas}"
# Timeout de `leer_cuota` (DEVKIT-62): `claude -p "/usage"` es un comando
# local que no llama al modelo (mide bajo 1.5 s aislado), pero un margen
# generoso evita que --estado se cuelgue si la CLI no responde.
CUOTA_TIMEOUT="${DEVKIT_CUOTA_TIMEOUT:-20}"
# La lectura en sí tarda ~1.3 s: --estado nunca la espera en línea (H1 de
# pr-review en DEVKIT-62). CUOTA_TTL es cuánto se muestra una lectura antes de
# refrescarla en segundo plano; CUOTA_CACHE guarda la última lectura con su
# hora, y CUOTA_LOCK evita que dos refrescos corran a la vez. 60 s no es un
# número arbitrario: es la cadencia real con la que el propio `claude -p
# "/usage"` renueva su snapshot, medida con `--debug-file` el 2026-09-19
# (`Usage read answered from a snapshot Ns old`, N subiendo de 0 a ~60 en
# cada lectura sucesiva) — refrescar más seguido no trae un dato más nuevo,
# solo gasta la llamada.
CUOTA_TTL="${DEVKIT_CUOTA_TTL:-60}"
# Espera propia para una lectura fallida (H1, pr-review DEVKIT-78): CUOTA_TTL
# mide la cadencia de una lectura buena, pero un fallo -el binario confirma
# que el de la card fue un 429- reintentado a esa misma cadencia golpea el
# endpoint con el ritmo del propio incidente. No se pudo medir a qué
# intervalo el endpoint vuelve a responder tras un 429 (el fallo no se
# reprodujo), así que se usa 1800 s: el extremo alto del rango 5/15/30 min
# que pedía medir el criterio de la card, el valor más conservador posible
# sin esa medición.
CUOTA_TTL_FALLO="${DEVKIT_CUOTA_TTL_FALLO:-1800}"
CUOTA_CACHE="${DEVKIT_CUOTA_CACHE:-$RUN_DIR/cuota.cache}"
CUOTA_LOCK="${DEVKIT_CUOTA_LOCK:-$RUN_DIR/cuota.lock}"
# Tope de refresco desatendido (DEVKIT-78): el incidente que abrió la card
# corrió `--estado --seguir` sin nadie mirando durante ~2 horas, refrescando
# la cuota cada 60 s (antes, cada 3 s con sesión persistente) cientos de
# veces seguidas. `seguir_estado` y `seguir_lanzamiento` dejan de disparar
# `refrescar_cuota_bg` -sin dejar de mostrar la última lectura buena- pasado
# este margen desde que arrancó el bucle; una foto de `--estado` (`--foto`, o
# sin tty; alguien mirando de verdad) siempre refresca si venció CUOTA_TTL,
# sin este tope.
CUOTA_DESATENDIDO="${DEVKIT_CUOTA_DESATENDIDO:-900}"
# Columna "bloquea a" de `--estado` (ampliación de DEVKIT-63): mismo patrón de
# caché que Consumo, una sola llamada a Notion por refresco. BLOQUEOS_TTL es
# más corto que CUOTA_TTL porque el Estado de una card cambia más seguido que
# la cuota del plan.
BLOQUEOS_TTL="${DEVKIT_BLOQUEOS_TTL:-30}"
BLOQUEOS_CACHE="${DEVKIT_BLOQUEOS_CACHE:-$RUN_DIR/bloqueos.cache}"
BLOQUEOS_LOCK="${DEVKIT_BLOQUEOS_LOCK:-$RUN_DIR/bloqueos.lock}"
# Agrupación por Épica de origen de `--estado` (DEVKIT-80, ampliación de
# DEVKIT-63 que quedó pendiente en el PR #53): mismo patrón de caché que
# Bloqueos, caché aparte porque `notion.sh epicas` trae todo el proyecto
# (Épicas y Tareas), no solo Lista/Lista para merge.
EPICAS_TTL="${DEVKIT_EPICAS_TTL:-30}"
EPICAS_CACHE="${DEVKIT_EPICAS_CACHE:-$RUN_DIR/epicas.cache}"
EPICAS_LOCK="${DEVKIT_EPICAS_LOCK:-$RUN_DIR/epicas.lock}"
# Owner/repo del remoto, para el enlace completo de la columna PR de
# `--estado` (DEVKIT-134). Sin TTL, a diferencia de Bloqueos/Épicas: el
# owner/repo de un proyecto no cambia en la vida de un contenedor, a
# diferencia del Estado de una card -mismo criterio de permanencia que
# CLAVE_DE_PR_CACHE-. Un archivo, no una variable: `estado_filas`/`url_de_pr`
# se llaman desde dentro de `$(...)` anidados (una fila, un `--seguir`), y una
# variable de shell no sobrevive a un subshell descartado -el mismo motivo
# por el que las demás cachés de este archivo son archivos, no variables.
REPO_NAME_WITH_OWNER_CACHE="${DEVKIT_REPO_NAME_WITH_OWNER_CACHE:-$RUN_DIR/repo-name-with-owner.cache}"
# Cuántas cards en Lista esperan o quedan fuera de la cola (DEVKIT-467), para
# la fila "(en espera)" (DEVKIT-133): sale de `cola.sh --espera`, que cuesta una
# llamada a Notion por dependencia, de ahí un TTL más largo que el de Bloqueos.
ESPERA_TTL="${DEVKIT_ESPERA_TTL:-60}"
ESPERA_CACHE="${DEVKIT_ESPERA_CACHE:-$RUN_DIR/espera.cache}"
ESPERA_LOCK="${DEVKIT_ESPERA_LOCK:-$RUN_DIR/espera.lock}"
# PR en draft (DEVKIT-250): mismo patrón de caché TTL que Bloqueos y Épicas,
# pero sobre `gh pr list`, no sobre Notion -es la única fuente de
# `isDraft`, watch.sh la usa para sacar al PR del ciclo automático y Notion no
# la guarda-. Un PR draft no debe verse como "en curso" ni como una alarma en
# `--estado`/`--tablero`: es la señal de "todavía no", no un paso pendiente.
DRAFT_TTL="${DEVKIT_DRAFT_TTL:-30}"
DRAFT_CACHE="${DEVKIT_DRAFT_CACHE:-$RUN_DIR/draft.cache}"
DRAFT_LOCK="${DEVKIT_DRAFT_LOCK:-$RUN_DIR/draft.lock}"
# PR en conflicto con main (DEVKIT-262): mismo patrón de caché TTL que Draft,
# sobre `gh pr list --json mergeable` -watch.sh usa el mismo campo para la
# acción `mezclar`, Notion no lo sabe-. Mientras dura, `--estado`/`--tablero`
# lo muestran en ámbar: un PR aprobado que el auto-merge no puede cerrar
# necesita destacarse, no perderse entre las filas ya terminadas.
CONFLICT_TTL="${DEVKIT_CONFLICT_TTL:-30}"
CONFLICT_CACHE="${DEVKIT_CONFLICT_CACHE:-$RUN_DIR/conflict.cache}"
CONFLICT_LOCK="${DEVKIT_CONFLICT_LOCK:-$RUN_DIR/conflict.lock}"
# Antes de lanzar, `run_claude` comprueba con `claude mcp list` que Notion está
# conectado (DEVKIT-65): todas las skills la necesitan (AGENTS.md), y sin ella
# piden autorizar el conector y no avanzan. En 0 en la autoprueba, que corre
# contra dobles de `claude` sin `mcp list`; las pruebas de esta comprobación
# la reactivan a mano.
NOTION_CHECK="${DEVKIT_NOTION_CHECK:-1}"
# H4 de pr-review (DEVKIT-65): un `task-start` lanzado por `epic-plan` -que a
# su vez corre dentro de otro `claude -p`- terminó tres veces montando el
# conector de Notion con otro nombre de servidor y sin cobertura de
# `--allowedTools` (incidentes reales del 2026-09-16). La hipótesis de que la
# causa son las marcas de sesión anidada que el hijo hereda del padre
# (CLAUDECODE, CLAUDE_CODE_ENTRYPOINT, ...) no quedó confirmada: en este
# contenedor, `claude mcp list` con esas marcas puestas a mano y con la lista
# blanca de abajo dio el mismo resultado (comentario de la card, 2026-09-17
# 04:11; repetido en la revisión de pr-review sobre el commit ef9a3fe). Como
# medida defensiva de todas formas, `run_claude` copia al hijo solo las
# variables que de verdad hace falta -identidad de Notion/GitHub, red de
# salida (compose.yaml la fija a nivel de contenedor, ver AGENTS.md) y hora
# local- y descarta todo lo demás con esta lista blanca en vez de con una
# lista negra de marcas de sesión anidada: una CLI nueva puede sumar una
# marca que hoy no conocemos, y una lista negra la dejaría pasar igual.
# H2 de pr-review (DEVKIT-65): revisado el bloque `ENV` del Dockerfile y el
# `environment:` de `compose.yaml` completos. Suman `DISABLE_AUTOUPDATER=1`
# (Dockerfile: sin ella la CLI intenta actualizarse sola, sin salida a
# internet desde `dev`) y `MCP_OAUTH_CALLBACK_PORT` (compose.yaml: vale
# `DEVKIT_OAUTH_PORT`, por defecto 54545; el plugin de Notion vuelve a ese
# puerto tras el OAuth, distinto por proyecto desde DEVKIT-155; sin la
# variable usa uno al azar que el proxy no espera). `TERM` queda fuera a propósito:
# `claude -p` no es interactivo y no consulta `TERM`. `DEVKIT_PROJECT` (compose.yaml)
# sí pasa: una skill puede correr `task-close.sh`, y `claude-respaldo.sh` nombra
# con ella la carpeta del bucket (DEVKIT-479). `DEVKIT_VERSION` queda fuera:
# ninguna skill ni este script la lee.
ENV_HEREDABLE="HOME PATH LANG LC_ALL TZ CLAUDE_CONFIG_DIR CLAUDE_CODE_OAUTH_TOKEN GH_TOKEN HTTP_PROXY HTTPS_PROXY NO_PROXY http_proxy https_proxy no_proxy DISABLE_AUTOUPDATER MCP_OAUTH_CALLBACK_PORT DEVKIT_PROJECT"
# En 0, `run_claude` vuelve al `claude -p` con el entorno completo heredado
# (el comportamiento previo a DEVKIT-65): lo usa la autoprueba de otro
# archivo (`watch-test.sh`) cuyos dobles de `claude` ya simulan estado propio
# con variables sueltas (contador de llamadas, `FIX_DIR`, ...) fuera de
# ENV_HEREDABLE, y no le corresponde conocer esta lista. La comprobación de
# la limpieza vive en la autoprueba de este archivo.
ENV_LIMPIO="${DEVKIT_ENV_LIMPIO:-1}"

# Última coincidencia de "<clave>.<campo> = valor" en roles.toml, sin
# comillas. La clave puede ser un rol (`revision`, `implementacion`) o el
# nombre de una skill puntual (`epic-plan`), para
# anular un campo del rol sin crear un rol nuevo. roles.toml usa claves
# punteadas (TOML válido) a propósito: este grep no necesita entender tablas
# ni tipos, solo esa forma fija.
role_field() {  # role_field <clave> <campo>
  grep -E "^${1}\.${2}[[:space:]]*=" "$ROLES_FILE" 2>/dev/null | tail -1 \
    | sed -E 's/[[:space:]]*#.*$//' \
    | sed -E 's/^[^=]+=[[:space:]]*"?([^"]*)"?[[:space:]]*$/\1/'
}

# Lista `frontera = ["a", "b", "c"]` de roles.toml, un alias de modelo por
# línea de salida, en el orden declarado. Es un array, no un escalar, así que
# no usa role_field.
frontera_list() {
  toml_lista frontera
}

# Cualquier lista `<clave> = ["a", "b"]` de roles.toml, un elemento por línea.
# La usan `frontera` y `<rol>.rondas` (DEVKIT-61).
toml_lista() {  # toml_lista <clave>
  local clave=${1//./\\.}
  grep -E "^${clave}[[:space:]]*=" "$ROLES_FILE" 2>/dev/null | tail -1 \
    | sed -E 's/[[:space:]]*#.*$//' \
    | sed -E "s/^${clave}[[:space:]]*=[[:space:]]*\[(.*)\][[:space:]]*\$/\1/" \
    | tr ',' '\n' | sed -E 's/^[[:space:]"]+//; s/[[:space:]"]+$//' | grep -v '^$'
}

# Rol de una skill a partir del primer token del prompt ("/pr-review 31" ->
# "pr-review"). Grupos del criterio de aceptación de DEVKIT-45/DEVKIT-54:
# revisión (pr-review, epic-plan: un mal desglose o una revisión floja cuestan
# más que cualquier card) e implementación (el resto: task-start, task-fix,
# task-submit, task-document). El rol `contabilidad` (task-close, task-block)
# se retiró en DEVKIT-55: esos dos pasos ya no son skills sino scripts bash
# (`task-close.sh`, `task-block.sh`) que no gastan modelo.
role_of() {  # role_of <prompt>
  local skill
  skill=$(printf '%s' "$1" | sed -nE 's#^/([a-zA-Z-]+).*#\1#p')
  case "$skill" in
    pr-review|epic-plan) printf 'revision' ;;
    *) printf 'implementacion' ;;
  esac
}

# Presupuesto de turnos vigente en roles.toml para un skill (DEVKIT-94):
# `presupuesto.<skill>`, o el `max_turns` de su rol si no hay anulación.
# Misma regla que resuelve `model_effort_of` para un lanzamiento nuevo, pero
# a partir del nombre del skill solo, para marcar filas ya cerradas en
# `--costos`. Definida acá, junto a `role_field`/`role_of` de los que depende,
# y no más abajo con el resto de `--costos` (DEVKIT-131 H3): ANCHO_TURNOS la
# llama al cargar el script, antes de que existan las funciones que van
# después en el archivo.
presupuesto_de_skill() {  # presupuesto_de_skill <skill>
  local skill=$1 valor
  valor=$(role_field presupuesto "$skill")
  [ -n "$valor" ] || valor=$(role_field "$(role_of "/$skill")" max_turns)
  printf '%s' "$valor"
}

# ¿El JSON final de <log> es un fallo de autenticación de Claude? (DEVKIT-388).
# Es un fallo del entorno, no de la card: se exigen los tres datos -`is_error`,
# `terminal_reason=api_error` y un `result` de autenticación- para que un agente
# que solo habla de OAuth o de un 401 ajeno no cuente.
fallo_de_sesion() {  # fallo_de_sesion <log>
  tail -1 "$1" 2>/dev/null | jq -e '
    .is_error == true and .terminal_reason == "api_error"
    and ((.result // "") | test("failed to authenticate|oauth|\\b401\\b"; "i"))' \
    >/dev/null 2>&1
}

# Si el modelo <alias> responde, con el resultado cacheado en
# FRONTERA_CACHE_DIR para no repetir la llamada en cada lanzamiento (DEVKIT-54:
# "una llamada mínima por modelo", "una vez por arranque"). Devuelve
# verdadero/falso por código de salida.
#
# "Mínima" hay que forzarlo: una sonda lanzada tal cual desde /workspace hereda
# todo el contexto del proyecto (AGENTS.md, las skills, los servidores MCP) y
# deja de ser una sonda. Medido en DEVKIT-54 con `fable`: 41 s y USD 0.95 para
# responder "ok", con 243k tokens de caché leídos. Como el timeout por defecto
# son 30 s, el primer modelo de la lista se marcaba caído en cada arranque y
# todo el flujo caía al segundo sin que nada lo avisara. Aislada —desde un
# directorio vacío, sin MCP y sin herramientas— la misma sonda tarda 2 s y
# cuesta centavos, que es lo que se quería.
modelo_disponible() {  # modelo_disponible <alias>
  local modelo_id=$1 cache
  cache="$FRONTERA_CACHE_DIR/$modelo_id"
  mkdir -p "$FRONTERA_CACHE_DIR" 2>/dev/null
  if [ -f "$cache" ]; then
    [ "$(cat "$cache" 2>/dev/null)" = "si" ] && return 0
    local edad
    edad=$(( $(date +%s) - $(stat -c %Y "$cache" 2>/dev/null || echo 0) ))
    [ "$edad" -ge "$MODEL_RETRY" ] || return 1
  fi
  local resultado=no vacio rc err
  vacio=$(mktemp -d)
  # El stderr de la sonda queda junto a la caché para diagnosticar un fallo
  # sin repetir la llamada. Si el directorio no se puede escribir, se descarta:
  # la sonda no debe fallar por no poder guardar su diagnóstico.
  err="$FRONTERA_CACHE_DIR/$modelo_id.err"
  [ -w "$FRONTERA_CACHE_DIR" ] || err=/dev/null
  # `</dev/null` no es decorativo: `claude -p` lee stdin, y esta función se
  # llama desde el bucle de `resolver_modelo`. Sin esto, la primera sonda se
  # comía el resto de la lista de modelos y la resolución terminaba en el
  # último recurso en vez de en el siguiente modelo (DEVKIT-54).
  (cd "$vacio" && timeout "$MODEL_CHECK_TIMEOUT" "$CLAUDE_BIN" -p "ok" \
      --model "$modelo_id" --output-format json \
      --strict-mcp-config --mcp-config '{"mcpServers":{}}' \
      --disallowedTools "Bash" "Read" "Edit" "Write" "Grep" "Glob" "Skill" \
      </dev/null >salida.json 2>"$err")
  rc=$?
  [ "$rc" -eq 0 ] && resultado=si
  # Con la sesión caducada fallan todos los modelos: cachear ese `no` dejaría
  # el mejor fuera durante MODEL_RETRY después del /login (DEVKIT-388).
  if [ "$rc" -ne 0 ] && fallo_de_sesion "$vacio/salida.json"; then
    rm -rf "$vacio" "$cache"
    printf '%s devkit-run sonda de modelo: %s sin respuesta, %s\n' \
      "$(date +%FT%T%:z)" "$modelo_id" "$SESION_AVISO" >> "$WATCH_LOG" 2>/dev/null
    return 1
  fi
  rm -rf "$vacio"
  printf '%s' "$resultado" > "$cache" 2>/dev/null
  # Solo se registra la sonda que de verdad corrió, no las lecturas de caché:
  # así queda una línea por modelo y por arranque, y la caída al siguiente es
  # visible en watch.log sin tener que reproducirla (DEVKIT-54).
  if [ "$resultado" = "si" ]; then
    printf '%s devkit-run sonda de modelo: %s responde\n' \
      "$(date +%FT%T%:z)" "$modelo_id" >> "$WATCH_LOG" 2>/dev/null
  elif [ "$rc" -eq 124 ]; then
    # 124 es el código de `timeout`: el modelo no contestó a tiempo.
    printf '%s devkit-run sonda de modelo: %s no responde en %ss; cae al siguiente de la lista\n' \
      "$(date +%FT%T%:z)" "$modelo_id" "$MODEL_CHECK_TIMEOUT" >> "$WATCH_LOG" 2>/dev/null
  else
    # Cualquier otro código es un error de la CLI (alias desconocido, cuota,
    # red), casi siempre inmediato: decir "no responde en 30s" lo confundía
    # con un timeout (DEVKIT-54, H2 de pr-review).
    local detalle
    detalle=$(grep -m1 -v '^[[:space:]]*$' "$err" 2>/dev/null | cut -c1-160)
    printf '%s devkit-run sonda de modelo: %s falló (rc=%s): %s; cae al siguiente de la lista\n' \
      "$(date +%FT%T%:z)" "$modelo_id" "$rc" "${detalle:-sin detalle en stderr}" >> "$WATCH_LOG" 2>/dev/null
  fi
  [ "$resultado" = "si" ]
}

# Primer modelo disponible de `frontera`, buscando desde la posición
# <indice_inicial> (1-based) hacia el final de la lista. Si ninguno responde,
# devuelve el último de la lista completa como último recurso: lanzar con el
# modelo más débil vale más que no lanzar nada.
#
# La lista se carga entera en un array antes de sondear nada. Recorrerla con
# `while read` desde un heredoc parecía equivalente y no lo es: la sonda es un
# proceso que también lee stdin, así que se llevaba por delante los modelos que
# faltaban por probar.
resolver_modelo() {  # resolver_modelo <indice_inicial>
  local idx=${1:-1} modelo i=0
  local -a modelos=()
  while IFS= read -r modelo; do
    [ -n "$modelo" ] && modelos+=("$modelo")
  done < <(frontera_list)
  [ "${#modelos[@]}" -gt 0 ] || return 1
  [ -n "$idx" ] || idx=1
  for modelo in "${modelos[@]}"; do
    i=$((i + 1))
    [ "$i" -ge "$idx" ] || continue
    if modelo_disponible "$modelo"; then
      printf '%s' "$modelo"
      return 0
    fi
  done
  printf '%s' "${modelos[$(( ${#modelos[@]} - 1 ))]}"
}

# Modelo disponible que sigue a <alias> en `frontera` (DEVKIT-57). Lo usa
# watch.sh para relanzar un task-fix que respondió "nada que corregir" con un
# CAMBIOS vigente: otro modelo lee el mismo informe con otros ojos. Si <alias>
# es el último o no está en la lista, empieza por el primero; repetir el
# mismo modelo que ya falló no aporta otra lectura.
siguiente_modelo() {  # siguiente_modelo <alias>
  local actual=$1 modelo i=0 pos=0
  local -a modelos=()
  while IFS= read -r modelo; do
    [ -n "$modelo" ] && modelos+=("$modelo")
  done < <(frontera_list)
  [ "${#modelos[@]}" -gt 0 ] || return 1
  for modelo in "${modelos[@]}"; do
    i=$((i + 1))
    [ "$modelo" = "$actual" ] && pos=$i
  done
  [ "$pos" -lt "${#modelos[@]}" ] || pos=0
  resolver_modelo "$((pos + 1))"
}

# --- Escalera de modelos por ronda (DEVKIT-61) ------------------------------
# La ronda de un lanzamiento de implementación es cuántas veces se corrigió ya
# su PR, más uno: task-start y task-submit son siempre la 1 (todavía no hay
# PR); task-fix cuenta los comentarios `<!-- devkit-fix` del PR de la card.
# `implementacion.rondas` en roles.toml dice qué modelo y esfuerzo toca en
# cada ronda. Revisión no tiene ronda: imprime "-". task-document tampoco
# escala (DEVKIT-83, DEVKIT-92): siempre es la ronda 1, sin consultar el PR.

ronda_aviso() {  # ronda_aviso <prompt> <texto>
  printf '%s devkit-run ronda de "%s": %s\n' "$(date +%FT%T%:z)" "$(prompt_en_linea "$1")" "$2" \
    >> "$WATCH_LOG" 2>/dev/null
}

# PR de una card: la URL que guarda Notion; si falta, el PR de su rama. La
# rama sale de la card o, sin Notion, de las ramas locales y remotas cuyo
# nombre trae la Clave seguida de un guion (así DEVKIT-6 no toma DEVKIT-61).
pr_de_clave() {  # pr_de_clave <Clave>
  local clave=$1 card pr rama
  card=$("$NOTION_BIN" card "$clave" 2>/dev/null)
  pr=$(jq -r '.pr // empty' <<<"$card" 2>/dev/null)
  if [ -n "$pr" ]; then printf '%s' "$pr"; return 0; fi
  rama=$(jq -r '.rama // empty' <<<"$card" 2>/dev/null | sed -E 's#^.*/tree/##')
  [ -n "$rama" ] || rama=$(git -C "$WS" for-each-ref --format='%(refname:short)' refs/heads refs/remotes 2>/dev/null \
    | sed -E 's#^origin/##' | grep -E "^[a-z]+/$clave-" | head -1)
  [ -n "$rama" ] || return 1
  pr=$("$GH_BIN" pr list --head "$rama" --state all --limit 1 --json number 2>/dev/null \
    | jq -r '.[0].number // empty' 2>/dev/null)
  [ -n "$pr" ] || return 1
  printf '%s' "$pr"
}

# ¿Terminó un `task-start` sin entregar ni bloquear? (DEVKIT-77). Un buen
# final deja la card en `Revisión automática` (task-submit corrió) o
# `Bloqueada` (task-block.sh corrió, por esta u otra barrera); cualquier otra
# cosa con `task-start` de por medio y la card todavía `En progreso` es el
# corte silencioso que dejó DEVKIT-63. Solo mira `task-start`: es la única
# skill de este grupo que puede terminar "bien" sin haber tocado el Estado.
task_start_sin_entregar() {  # task_start_sin_entregar <prompt> <clave>
  local prompt=$1 clave=$2 skill estado
  skill=$(printf '%s' "$prompt" | sed -nE 's#^/([a-zA-Z-]+).*#\1#p')
  [ "$skill" = task-start ] || return 1
  [ -n "$clave" ] || return 1
  estado=$(jq -r '.estado // empty' <<<"$("$NOTION_BIN" card "$clave" 2>/dev/null)" 2>/dev/null)
  [ "$estado" = "En progreso" ]
}

ronda_de() {  # ronda_de <prompt>
  local prompt=$1 skill clave pr n
  skill=$(printf '%s' "$prompt" | sed -nE 's#^/([a-zA-Z-]+).*#\1#p')
  case "$skill" in
    pr-review|epic-plan) printf -- '-'; return 0 ;;
    # task-document ya no escala (DEVKIT-83): el bucle solo la lanza como
    # agente para una entrada "decisión" o una Épica, ninguna de las dos es
    # una corrección que deba costar más caro en la ronda siguiente.
    task-fix) ;;
    *) printf '1'; return 0 ;;
  esac
  clave=$(printf '%s' "$prompt" | grep -oE '[A-Z][A-Z0-9]+-[0-9]+' | head -1)
  if [ -z "$clave" ]; then
    ronda_aviso "$prompt" "sin Clave en el prompt; uso la ronda 1"
    printf '1'; return 0
  fi
  if ! pr=$(pr_de_clave "$clave"); then
    ronda_aviso "$prompt" "no encuentro el PR de $clave (ni en Notion ni por su rama); uso la ronda 1"
    printf '1'; return 0
  fi
  n=$("$GH_BIN" pr view "$pr" --json comments 2>/dev/null \
    | jq '[.comments[]? | select((.body // "") | contains("<!-- devkit-fix"))] | length' 2>/dev/null)
  case "$n" in
    ''|*[!0-9]*)
      ronda_aviso "$prompt" "no pude leer los comentarios del PR $pr de $clave; uso la ronda 1"
      printf '1' ;;
    *) printf '%s' "$((n + 1))" ;;
  esac
}

# "<modelo> <esfuerzo> <presupuesto de turnos> <ronda>" para un prompt.
#
# Modelo y esfuerzo: si el rol declara `rondas`, el elemento de la ronda
# (`<alias>:<esfuerzo>`, el último si la ronda pasa del largo de la lista),
# con su alias por la misma sonda de `frontera`; si el alias no responde, el
# modelo de `model_index` y una línea en watch.log. Sin `rondas`,
# `model_index` y `effort` del rol, como antes de DEVKIT-61. `revision` no
# escala: su `rondas` se ignora con aviso. Tanto el modelo como el esfuerzo
# admiten además una anulación por skill (por ejemplo `epic-plan.model_index`
# o `epic-plan.effort`, DEVKIT-72), que manda sobre el valor del rol.
#
# [ronda] viene cuando quien llama ya la resolvió (watch.sh la pasa de `--rol`
# a `--sync` en DEVKIT_RONDA): no se vuelve a consultar el PR ni se repiten
# los avisos en watch.log.
#
# El presupuesto de turnos sigue la misma regla que el esfuerzo: el
# `max_turns` del rol, anulado por `presupuesto.<skill>` si roles.toml trae
# una entrada (DEVKIT-94). `--worker` lo usa para cortar y bloquear la card
# cuando el lanzamiento se pasa, no solo para avisar.
model_effort_of() {  # model_effort_of <prompt> [ronda]
  local role skill idx modelo esfuerzo turnos ronda avisar=1 elem alias esf i
  local -a rondas=()
  skill=$(printf '%s' "$1" | sed -nE 's#^/([a-zA-Z-]+).*#\1#p')
  role=$(role_of "$1")
  if [ -n "${2:-}" ]; then ronda=$2; avisar=""; else ronda=$(ronda_de "$1"); fi
  idx=$(role_field "$role" model_index)
  i=$(role_field "$skill" model_index)
  [ -z "$i" ] || idx=$i
  esfuerzo=$(role_field "$role" effort)
  while IFS= read -r elem; do rondas+=("$elem"); done < <(toml_lista "$role.rondas")
  if [ "$role" = revision ]; then
    if [ "${#rondas[@]}" -gt 0 ] && [ -n "$avisar" ]; then
      printf '%s devkit-run "%s": revision.rondas se ignora; el revisor no escala (DEVKIT-61)\n' \
        "$(date +%FT%T%:z)" "$(prompt_en_linea "$1")" >> "$WATCH_LOG" 2>/dev/null
    fi
    ronda="-"
    modelo=$(resolver_modelo "$idx")
  elif [ "${#rondas[@]}" -gt 0 ] && [[ "$ronda" =~ ^[0-9]+$ ]] && [ "$ronda" -ge 1 ]; then
    i=$ronda
    [ "$i" -le "${#rondas[@]}" ] || i=${#rondas[@]}
    elem=${rondas[$((i - 1))]}
    alias=${elem%%:*}
    esf=""
    case "$elem" in *:*) esf=${elem#*:} ;; esac
    [ -z "$esf" ] || esfuerzo=$esf
    if [ -n "$alias" ] && modelo_disponible "$alias"; then
      modelo=$alias
    else
      modelo=$(resolver_modelo "$idx")
      [ -z "$avisar" ] || ronda_aviso "$1" "ronda $ronda pide ${alias:-un alias vacío}, que no responde; uso $modelo (model_index del rol)"
    fi
  else
    modelo=$(resolver_modelo "$idx")
  fi
  esf=$(role_field "$skill" effort)
  [ -z "$esf" ] || esfuerzo=$esf
  turnos=$(role_field "$role" max_turns)
  i=$(role_field presupuesto "$skill")
  [ -z "$i" ] || turnos=$i
  # Campos vacíos como "-": `read` parte por espacios y se salta los campos
  # vacíos, así que un modelo vacío se leía como si fuera el esfuerzo
  # (DEVKIT-55).
  printf '%s %s %s %s' "${modelo:--}" "${esfuerzo:--}" "${turnos:--}" "${ronda:--}"
}

# Ejecuta la skill en primer plano; deja el JSON de `claude -p` en stdout.
#
# DEVKIT_SCRIPTS_DIR y DEVKIT_RUN_DIR se exportan al `claude -p` (DEVKIT-55).
# Las skills invocan scripts por ruta,
# `"${DEVKIT_SCRIPTS_DIR:-/opt/devkit/scripts}/..."`, y la variable solo
# vivía en /run/devkit/env, que carga la shell del humano: ni watch.sh ni el
# agente la tenían. El respaldo /opt/devkit/scripts es la copia de la imagen,
# que en modo dev queda atrás del workspace; la del 2026-09-16 no entendía
# `frontera`, resolvió un modelo vacío y el `task-start DEVKIT-55` que lanzó
# `task-close` murió en el primer turno. El valor es $HERE y no lo que traiga
# el entorno: el script que resolvió este lanzamiento es el que deben usar
# los lanzamientos que salgan de él.
#
# DEVKIT_ORIGEN y DEVKIT_MODELO_FORZADO van vacías: describen este lanzamiento,
# no los que la skill haga después (DEVKIT-57). Un epic-plan que lanza
# task-start debe verse como origen `epic-plan`, no heredar el de su lanzador.
#
# DEVKIT_MODEL y DEVKIT_EFFORT son el modelo y el esfuerzo que recibe este
# `claude -p`, ya resueltos: rol, caída en `frontera`, `--modelo`/`--esfuerzo`
# o DEVKIT_MODELO_FORZADO (DEVKIT-58). Las skills los copian en la línea
# "<Verbo> con <modelo>, esfuerzo <x>" del PR, del informe de revisión y de
# la entrada de Documentación, para decidir con evidencia qué modelo alcanza
# para cada papel. Se leen de aquí y no de roles.toml porque solo este punto
# sabe qué se lanzó de verdad.
#
# DEVKIT_SKILL es el nombre de la skill de este lanzamiento, sin la barra
# (DEVKIT-91): `hook-stop.sh` lo lee para saber si corre dentro de un
# task-start o un task-fix -las dos skills que dejan la card a medio
# entregar si el agente termina de más- y quedarse fuera en cualquier otra.
# Vale lo mismo durante toda la sesión, aunque el agente invoque `task-submit`
# como sub-skill dentro de ella.
#
# DEVKIT_CLAVE es la Clave de la card de este lanzamiento, la primera de la
# primera línea del prompt (DEVKIT-644): `hook-stop.sh` juzga esa card y no la
# que diga la rama del workspace. Va vacía si el prompt no nombra ninguna
# (pr-review recibe un número de PR), para no heredar la de quien llama.
#
# Líneas "NOMBRE=valor" de ENV_HEREDABLE presentes en el entorno de quien
# llama, para copiarlas al `claude -p` hijo con `env -i` (DEVKIT-65). Función
# aparte para poder probarla sin lanzar nada de verdad.
entorno_hijo() {
  local nombre
  for nombre in $ENV_HEREDABLE; do
    [ -z "${!nombre:-}" ] || printf '%s=%s\n' "$nombre" "${!nombre}"
  done
}

# Aviso de DEVKIT-65: sin Notion conectado en el entorno del `claude -p`
# hijo, todas las skills piden autorizar el conector y no avanzan. Mejor
# avisarlo antes que dejarlo fallar a medias.
alarma_sin_notion() {  # alarma_sin_notion <prompt>
  printf 'dk: el servidor de Notion no está conectado en el entorno del lanzamiento ("%s mcp list"); no se lanza "%s".\n' \
    "$CLAUDE_BIN" "$1" >&2
  printf '%s devkit-run "%s" ALARMA: sin Notion conectado (claude mcp list); no se lanza\n' \
    "$(date +%FT%T%:z)" "$1" >> "$WATCH_LOG" 2>/dev/null
}

# Perfil de herramientas por skill (DEVKIT-125). pr-review y task-document no
# tocan la rama: revisar y documentar es leer más los scripts mecánicos que
# ya hacen la escritura que necesitan (review-publish.sh mueve la card y
# publica la review, notion.sh escribe la entrada de Documentación), así que
# reciben Bash acotado a patrones concretos, sin Edit ni Write, y
# `--permission-mode default` en vez de `acceptEdits`. Así, un agente
# confundido que responda a un hallazgo de otro PR (DEVKIT-102) puede a lo
# sumo leer, no empujar un cambio. task-start, task-fix y epic-plan sí
# escriben la rama de la card: siguen con el perfil amplio de siempre.
#
# Los patrones de Bash van con la ruta real de $HERE, nunca con la sintaxis
# `"${DEVKIT_SCRIPTS_DIR:-/opt/devkit/scripts}/..."` que usan las skills de
# perfil amplio: Claude Code rechaza con "Contains expansion" cualquier
# comando que traiga una expansión de variable, antes de mirar la lista
# allow, así que un patrón con esa sintaxis nunca hace match (DEVKIT-125,
# revisión del PR 92, H1). `run_claude` inyecta la misma ruta real como texto
# plano en la primera línea del prompt para que la skill arme el comando sin
# `$` de por medio.
#
# pr-review no ejecuta autopruebas: las corre CI y `review-prep.sh` le entrega
# el resultado en `## Material` (DEVKIT-488). Sobre los scripts que de verdad
# existen en el worktree que `review-prep.sh` ya dejó armado (DEVKIT-93)
# recibe solo `--check` y `bash -n`, que comprueban sin probar. Un patrón con un
# `*` a mitad de ruta (`.../*.sh`) tampoco hace match: la sintaxis `:*` de
# Claude Code es un prefijo literal seguido de comodín al final, no un glob de
# shell (H4), así que en vez de eso se expande la lista real de scripts del
# worktree aquí mismo, con el glob de bash, y se agrega un patrón literal por
# cada uno. Por el mismo motivo, la lectura de git queda acotada a ese
# worktree con `git -C <worktree>` en vez del `git diff`/`log`/`show` sin
# argumentos que solo sirve sobre /workspace (H7). `bash -n` también va con
# un patrón literal por script: `Bash(bash -n <worktree>:*)` no hacía match
# con `<worktree>/devkit/scripts/x.sh`, y un `Bash(bash -n:*)` genérico
# admitiría `bash -n +n x.sh`, que vuelve a activar la ejecución. `ruff
# check` y `pytest` no llevan patrón propio: ya los autoriza `settings.json`
# (`Bash(ruff:*)`, `Bash(pytest:*)`) sobre cualquier ruta.
#
# Imprime el modo de permiso en la primera línea y, una por línea, cada
# argumento de `--allowedTools`, para que `run_claude` los junte con
# `mapfile` sin depender de cómo separe espacios un array armado a mano.
perfil_de() {  # perfil_de <skill> [worktree de pr-review]
  local skill=$1 worktree=${2:-}
  case "$skill" in
    pr-review|task-document)
      printf '%s\n' default \
        Read Grep Glob Skill \
        mcp__plugin_Notion_notion mcp__claude_ai_Notion \
        'Bash(gh pr:*)' 'Bash(gh api:*)' \
        'Bash(git diff:*)' 'Bash(git log:*)' 'Bash(git show:*)' \
        "Bash($HERE/review-prep.sh:*)" \
        "Bash($HERE/review-publish.sh:*)" \
        "Bash($HERE/notion.sh:*)"
      # Lectura del CI (DEVKIT-380); `gh pr checks` ya entra en `gh pr:*`.
      [ "$skill" != pr-review ] || printf '%s\n' 'Bash(gh run list:*)' 'Bash(gh run view:*)'
      if [ "$skill" = pr-review ] && [ -n "$worktree" ]; then
        local script
        for script in "$worktree"/devkit/scripts/*.sh; do
          [ -e "$script" ] || continue
          printf 'Bash(bash %s --check:*)\n' "$script"
        done
        printf 'Bash(git -C %s diff:*)\n' "$worktree"
        printf 'Bash(git -C %s log:*)\n' "$worktree"
        printf 'Bash(git -C %s show:*)\n' "$worktree"
        printf 'Bash(git -C %s grep:*)\n' "$worktree"
        for script in "$worktree"/*.sh "$worktree"/devkit/*.sh \
                      "$worktree"/devkit/*/*.sh "$worktree"/infra/*/*.sh; do
          [ -e "$script" ] || continue
          printf 'Bash(bash -n %s:*)\n' "$script"
        done
      fi
      ;;
    *)
      printf '%s\n' acceptEdits \
        Bash Read Edit Write Grep Glob Skill \
        mcp__plugin_Notion_notion mcp__claude_ai_Notion
      ;;
  esac
}

# Complemento de `perfil_de` (DEVKIT-125, revisión del PR 92, H5 y H9):
# `--allowedTools` solo se suma a la lista `allow` de
# `devkit/agents/settings.json`, que sigue autorizando `git add`, `git
# commit`, `git push` a las ramas de card, `gh pr merge --auto`, `uv`/`uvx`
# (ejecutan cualquier cosa, incluido un `git push` como subproceso que el
# motor de permisos no ve), `git checkout`/`switch`/`pull`/`worktree`
# (reescriben `/workspace`), `find` (con `-delete` o `-exec`), `gh pr edit`,
# `gh issue`, `git branch` (incluido `-D` sobre ramas de card) y `git fetch`
# para el perfil amplio (H10: el `fetch` que necesita pr-review ya lo hace
# `review-prep.sh` por dentro). Sin negarlos aparte, pr-review y
# task-document podrían usarlos igual pese a que el perfil restringido no los
# incluye en su lista allow. `--disallowedTools` sí gana sobre cualquier
# `allow`, sea de `--allowedTools` o de `settings.json`, así que aquí se
# niegan explícitos. Vacío para el perfil amplio: task-start, task-fix y
# epic-plan sí necesitan escribir la rama.
#
# Riesgo residual, sin cerrar aquí (H9): `gh api` sigue permitido para que
# pr-review y task-document lean la API de GitHub, pero admite también un
# `PUT /pulls/N/merge` u otra escritura. Queda para la entrada de
# Documentación de esta card.
perfil_disallow_de() {  # perfil_disallow_de <skill>
  case "$1" in
    pr-review|task-document)
      printf '%s\n' Edit Write NotebookEdit \
        'Bash(git add:*)' 'Bash(git commit:*)' 'Bash(git push:*)' \
        'Bash(gh pr merge:*)' \
        'Bash(uv:*)' 'Bash(uvx:*)' \
        'Bash(git checkout:*)' 'Bash(git switch:*)' 'Bash(git pull:*)' \
        'Bash(git worktree:*)' 'Bash(find:*)' \
        'Bash(gh pr edit:*)' 'Bash(gh issue:*)' \
        'Bash(git branch:*)' 'Bash(git fetch:*)'
      ;;
  esac
}

run_claude() {  # run_claude <prompt> <modelo> <esfuerzo>
  local skill clave prompt=$1
  skill=$(printf '%s' "$1" | sed -nE 's#^/([a-zA-Z-]+).*#\1#p')
  clave=$(printf '%s' "$1" | head -1 | grep -oE '[A-Z][A-Z0-9]+-[0-9]+' | head -1)
  # Preparación mecánica de pr-review (DEVKIT-93): antes de gastar un solo
  # turno de Opus, `review-prep.sh` repite los pasos 1 a 5 de la skill y sus
  # comprobaciones de la rúbrica en bash. Salida 3: nada que revisar (PR
  # cerrado, sin card, o ya revisado sin respuesta del corrector, DEVKIT-74);
  # se corta aquí, sin `claude -p`, y el motivo queda en stdout para que quien
  # llama lo deje en watch.log sin ALARMA. Cualquier otra salida distinta de
  # cero es un fallo real (gh/Notion no respondieron) y se corta igual, con el
  # motivo en stderr.
  local worktree=""
  if [ "$skill" = pr-review ]; then
    local numero material prep_rc
    numero=$(printf '%s' "$1" | grep -oE '[0-9]+' | head -1)
    worktree="${DEVKIT_REVIEW_WORKTREE_DIR:-/tmp}/devkit-review-$numero"
    material=$("$REVIEW_PREP_BIN" "$numero" 2>&1)
    prep_rc=$?
    if [ "$prep_rc" -eq 3 ]; then
      printf '%s\n' "$material"
      return 3
    elif [ "$prep_rc" -ne 0 ]; then
      printf '%s\n' "$material" >&2
      return "$prep_rc"
    fi
    prompt="$1

## Material
$material"
  fi
  local -a extra=(
    "DEVKIT_ORIGEN=" "DEVKIT_MODELO_FORZADO=" "DEVKIT_RONDA="
    "DEVKIT_MODEL=$2" "DEVKIT_EFFORT=$3" "DEVKIT_SKILL=$skill" "DEVKIT_CLAVE=$clave"
    "DEVKIT_SCRIPTS_DIR=$HERE" "DEVKIT_RUN_DIR=$RUN_DIR"
  )
  [ -z "${DEVKIT_LOCK_HELD:-}" ] || extra+=("DEVKIT_LOCK_HELD=$DEVKIT_LOCK_HELD")
  [ -z "${DEVKIT_LANZADOR:-}" ] || extra+=("DEVKIT_LANZADOR=$DEVKIT_LANZADOR")

  local -a lanzador
  if [ "$ENV_LIMPIO" = 0 ]; then
    lanzador=(env "${extra[@]}")
  else
    local -a entorno
    mapfile -t entorno < <(entorno_hijo)
    entorno+=("${extra[@]}")
    lanzador=(env -i "${entorno[@]}")
  fi

  # La sonda usa el mismo entorno que el lanzamiento real: comprobar con el
  # entorno de quien llama (con marcas de sesión anidada de sobra) daría un
  # falso "no conectado" justo en el caso que la lista blanca de arriba
  # arregla.
  #
  # `</dev/null` en la llamada de acá abajo no es decorativo, mismo motivo
  # que en `modelo_disponible` (DEVKIT-54): `claude` lee stdin. Sin esto, un
  # lanzamiento hecho desde dentro de un `while read` sobre una tubería
  # (watch.sh:1061, `gh pr list | while read -r num url title; do ...
  # run_skill ...; done`) hereda esa tubería como su entrada estándar y se
  # come la fila que le tocaba a la siguiente vuelta del bucle, que termina
  # pegada al final del prompt real. Pasó con task-fix sobre el PR 68
  # (DEVKIT-94): se tragó la fila de PR #67/DEVKIT-93 de `gh pr list` y la
  # leyó como si fuera "texto recibido como argumento" (paso 3 de la skill),
  # así que respondió un hallazgo `C1` inventado y nunca llegó a los cinco
  # hallazgos reales del informe (DEVKIT-102). El `claude -p` real de más
  # abajo ya no necesita su propio `</dev/null` (DEVKIT-247): lee el prompt
  # de un archivo temporal, no de esta tubería.
  if [ "$NOTION_CHECK" != 0 ] \
     && ! "${lanzador[@]}" "$CLAUDE_BIN" mcp list </dev/null 2>/dev/null | grep -qiE 'notion.*(connected|✔)'; then
    alarma_sin_notion "$1"
    return 67
  fi
  local -a perfil perfil_disallow
  mapfile -t perfil < <(perfil_de "$skill" "$worktree")
  mapfile -t perfil_disallow < <(perfil_disallow_de "$skill")

  # Cabecera de metadatos (DEVKIT-125, revisión del PR 92, H1, H3 y H8):
  # pr-review y task-document arman comandos con la ruta de los scripts y con
  # la marca "Revisado/Documentado con <modelo>, esfuerzo <x>". Antes lo
  # hacían con `${DEVKIT_SCRIPTS_DIR:-...}` y `echo "...${DEVKIT_MODEL:-?}..."`,
  # pero Claude Code rechaza con "Contains expansion" cualquier comando de
  # Bash que traiga una expansión de variable, sea o no el patrón allow
  # correcto (H1, H3). La variable sigue exportada (extra[], abajo) para las
  # skills de perfil amplio que ya la usan así sin problema bajo
  # `acceptEdits`; esta cabecera es solo para las que corren en `default` y
  # no pueden depender de que el shell expanda nada. Una sola línea de texto
  # plano, sin `$`: la skill copia el valor tal cual, no lo evalúa.
  #
  # Va como segunda línea del prompt, después de la línea `/skill ...`, no
  # antes (H8): Claude Code solo interpreta un slash command cuando es lo
  # primero que trae el mensaje, así que anteponer la cabecera dejaba el
  # prompt entero como texto plano y la skill solo se cargaba si el modelo
  # decidía invocarla por su cuenta. Limitado a pr-review/task-document: son
  # las únicas que la necesitan (H8); task-start, task-fix y epic-plan corren
  # con `acceptEdits` y ya usan `$DEVKIT_MODEL`/`$DEVKIT_EFFORT` sin problema.
  case "$skill" in
    pr-review|task-document)
      local cabecera="(DEVKIT_SCRIPTS_DIR=$HERE DEVKIT_MODEL=$2 DEVKIT_EFFORT=$3)"
      if [[ $prompt == *$'\n'* ]]; then
        prompt="${prompt%%$'\n'*}
$cabecera
${prompt#*$'\n'}"
      else
        prompt="$prompt
$cabecera"
      fi
      ;;
  esac
  local -a claude_args=(
    -p
    --model "$2" --effort "$3" --output-format json
    --permission-mode "${perfil[0]}"
    --allowedTools "${perfil[@]:1}"
  )
  [ "${#perfil_disallow[@]}" -eq 0 ] || claude_args+=(--disallowedTools "${perfil_disallow[@]}")
  # DEVKIT-125, revisión del PR 92, H7 reabierto: Claude Code solo deja leer
  # archivos con `git`/`bash -n`/`ruff`/`pytest` dentro de los directorios de
  # trabajo de la sesión, y por defecto esa lista trae únicamente `/workspace`.
  # Los patrones de `perfil_de` que apuntan al worktree de `review-prep.sh`
  # (DEVKIT-93) nunca hacían match sin esto: `git -C <worktree> diff/log/show`
  # salía con "was blocked ... only access files ... allowed working
  # directories: /workspace". `--add-dir` es justo la vía que Claude Code
  # documenta para sumar un directorio a esa lista.
  [ "$skill" = pr-review ] && [ -n "$worktree" ] && claude_args+=(--add-dir "$worktree")
  # DEVKIT-247: el prompt viaja por stdin, nunca como argumento. Linux limita
  # tanto el total de `argv` (ARG_MAX) como cada argumento individual (128
  # KiB, MAX_ARG_STRLEN): un diff de PR con un fixture de texto de algunos
  # cientos de KB pasaba por encima de los dos límites y `env`/`exec` moría
  # con "Argument list too long" antes de que `claude` alcanzara a arrancar
  # -pr-review y task-fix quedaban sin publicar nada y la card se congelaba
  # esperando un veredicto que nunca llegaba-. Un archivo temporal (no un
  # pipe) conserva la misma garantía que pedía el `</dev/null` de la sonda de
  # arriba (DEVKIT-102): no depende de -ni consume- el stdin de quien llama,
  # así que un `run_claude` disparado desde dentro de un `while read` sobre
  # una tubería (watch.sh) sigue sin tragarse la fila que le tocaba a la
  # siguiente vuelta.
  # H5 de pr-review en el PR #135: si el árbol muere antes de este `rm -f`
  # (tope de tiempo, modo alto matando con SIGTERM/SIGKILL), el temporal
  # -con el diff completo de un PR, cientos de KB- queda huérfano en /tmp en
  # cada corte. Se abre un descriptor sobre el archivo y se borra la ruta de
  # inmediato: el inodo sigue vivo mientras el descriptor esté abierto (lo
  # que necesita `claude` para leer el prompt de su stdin), pero no queda
  # ningún archivo que barrer si el proceso muere a mitad de camino.
  local prompt_file rc prompt_fd
  prompt_file=$(mktemp)
  printf '%s' "$prompt" > "$prompt_file"
  exec {prompt_fd}<"$prompt_file"
  rm -f "$prompt_file"
  "${lanzador[@]}" "$CLAUDE_BIN" "${claude_args[@]}" <&"$prompt_fd"
  rc=$?
  exec {prompt_fd}<&-
  return "$rc"
}

# Copia recortada de la transcripción de un `claude -p` real, junto a su log
# (DEVKIT-102). `<logf>` ya trae el JSON de resultado en su última línea, con
# `session_id`: de ahí sale el nombre del `.jsonl` de sesión, bajo
# `$CLAUDE_PROJECTS_DIR/<cwd con / por ->/`, la misma regla que usa Claude
# Code para nombrar esa carpeta. Sin `session_id` (un log vacío o sin JSON,
# por ejemplo un rc=3 de "nada que revisar") no hay nada que copiar.
#
# Se queda solo con el primer turno de usuario -trae el argumento tal como
# llegó, `<command-args>` incluido: es lo que habría mostrado de inmediato que
# el PR 68 recibió una fila ajena de PR 67 en vez de su propio argumento- y el
# resultado ya presente en `<logf>`, no la sesión entera: una skill de quince
# turnos deja un archivo de un puñado de líneas, no un volcado completo.
#
# Vive aquí y no en watch.sh (mudanza de DEVKIT-102, H2): así también cubre
# `--worker` (task-start, task-close, epic-plan y `devkit-run <skill>
# <Clave>` manual), no solo el bucle. Watch.sh la llama con `--guardar-
# transcripcion` en vez de repetirla.
guardar_transcripcion() {  # guardar_transcripcion <logf> <destino>
  local logf=$1 destino=$2 session_id slug transcript primera
  session_id=$(tail -1 "$logf" 2>/dev/null | jq -r '.session_id // empty' 2>/dev/null)
  [ -n "$session_id" ] || return 0
  slug=$(printf '%s' "$WS" | tr '/' '-')
  transcript="$CLAUDE_PROJECTS_DIR/$slug/$session_id.jsonl"
  [ -f "$transcript" ] || return 0
  primera=$(jq -c 'select(.type == "user")' "$transcript" 2>/dev/null | head -1)
  [ -n "$primera" ] || return 0
  {
    printf '%s\n' "$primera"
    tail -1 "$logf"
  } > "$destino" 2>/dev/null
}

# Línea de costo/tokens/turnos/modelo/esfuerzo de un log ya terminado. La
# comparten `run_skill` (watch.sh) y el modo `--worker` de este script, para
# no repetir el `jq` en dos archivos. `ronda=` va justo después de `esfuerzo=`
# (DEVKIT-61): `cycle_cost` suma `costo=` y `--estado` lee el encabezado de la
# línea, así que ninguno de los dos depende de lo que hay entre medio.
resumen() {  # resumen <log> <modelo> <esfuerzo> <presupuesto> [ronda]
  local logf=$1 modelo=$2 esfuerzo=$3 presupuesto=$4 ronda=${5:--} linea turnos excedido=""
  # `duracion=` sale de `duration_ms` del propio JSON de `claude -p`, no del
  # reloj del monitor (DEVKIT-89, criterio 3): así un lanzamiento leído mucho
  # después de terminar (por ejemplo, al reconstruir costos.log) mide igual.
  linea=$(tail -1 "$logf" 2>/dev/null | jq -r '
    "costo=\(.total_cost_usd // "?") turnos=\(.num_turns // "?") duracion=\(if .duration_ms then ((.duration_ms / 1000 | floor) | tostring) else "?" end)s tokens: entrada=\(.usage.input_tokens // "?") cache=\(.usage.cache_read_input_tokens // "?") salida=\(.usage.output_tokens // "?") :: \((.result // "") | gsub("\n"; " ") | .[0:160])"' 2>/dev/null)
  # H8 de pr-review en el PR #135: recorte por caracteres en bash, no `cut
  # -c1-160` (corta por bytes y puede partir un acento), igual que
  # `ultima_linea_log`.
  if [ -z "$linea" ]; then
    linea="$(tail -1 "$logf" 2>/dev/null)"
    linea="${linea:0:160}"
  fi
  turnos=$(tail -1 "$logf" 2>/dev/null | jq -r '.num_turns // empty' 2>/dev/null)
  if [ -n "$presupuesto" ] && [ "$presupuesto" != "-" ] && [ -n "$turnos" ] \
     && [ "$turnos" -gt "$presupuesto" ] 2>/dev/null; then
    excedido=" (excede el presupuesto de $presupuesto turnos de roles.toml)"
  fi
  printf 'modelo=%s esfuerzo=%s ronda=%s %s%s' "$modelo" "$esfuerzo" "$ronda" "$linea" "$excedido"
}

# ¿La línea de watch.log (ya con fecha) es un lanzamiento o un cierre -exitoso
# o con error- de una de las seis skills que mide `--costos` (DEVKIT-89:
# task-start, pr-review, task-fix, task-document, task-close, epic-plan)? Un
# cierre con error también gastó turnos y costo, así que cuenta igual que uno
# exitoso (H2 de pr-review en DEVKIT-89): "ALARMA: <id> terminó con error" es
# el formato de `run_skill` en watch.sh, "falló (rc=" el de `devkit-run.sh` y
# el de `task-close-N` en bash. Sin este filtro, costos.log arrastraría
# también las líneas narrativas del bucle ("PR #31 ... lanzando pr-review")
# y las de task-block/cola, que no aportan costo/turnos y solo inflarían un
# archivo que vive fuera de tmpfs y no se rota nunca.
costos_log_candidata() {  # costos_log_candidata <línea con fecha>
  case "$1" in
    *" lanzando "*|*" terminado"*|*" terminó con error"*|*" falló (rc="*|*" no lanzó: "*) ;;
    *) return 1 ;;
  esac
  printf '%s' "$1" | grep -qE '[ \[](task-start|pr-review|task-fix|task-document|task-close|epic-plan)-'
}

# Copia a costos.log, si corresponde (DEVKIT-89). watch.sh tiene su propia
# copia de esta función: los dos scripts no se importan entre sí.
costos_log() {  # costos_log <línea completa, con fecha>
  costos_log_candidata "$1" || return 0
  mkdir -p "$(dirname "$COSTOS_LOG")" 2>/dev/null
  printf '%s\n' "$1" >> "$COSTOS_LOG" 2>/dev/null
}

# Cuota del plan, leída en vivo con `claude -p "/usage"` (DEVKIT-62). La
# compuerta de la card probó que la CLI responde con el mismo texto que
# `/usage` en una sesión interactiva, como comando local que no gasta turnos
# ni cuota (`duration_api_ms=0`, `total_cost_usd=0`) -pero DEVKIT-255
# encontró que en modo headless (`-p`, que es como corre siempre este
# monitor) ese texto nunca trae las líneas de porcentaje: `/usage` se
# resuelve ahí como `local_command` y el `.result` que llega es el resumen de
# costo de esa sesión vacía ("Total cost: $0.0000 / ..."), verificado con
# Claude Code 2.1.284 el 2026-09-28. No hay campo numérico estructurado para
# el porcentaje, así que cuando sí está se extrae del texto con una expresión
# regular sobre sus dos líneas fijas -si una versión futura de la CLI vuelve
# a traerlas en headless, esta extracción sigue funcionando sin cambios.
# Aislada igual que `modelo_disponible` (directorio vacío, sin MCP): --estado
# no necesita heredar el contexto de /workspace para esta lectura.
leer_cuota() {  # leer_cuota -> "sesion_pct<TAB>sesion_reset<TAB>semana_pct<TAB>semana_reset"; rc=1 sin respuesta o con un error de la CLI, rc=2 con el resumen de costo verificado de local_command (headless, sin porcentaje)
  local vacio salida es_error texto linea_sesion linea_semana sesion_pct sesion_reset semana_pct semana_reset
  vacio=$(mktemp -d)
  # --no-session-persistence (H2 de pr-review en DEVKIT-62): sin ella, cada
  # lectura deja una sesión de Claude Code en ~/.claude/projects/, que con
  # --estado --seguir son miles por hora y además inflan las cifras de
  # sesiones/requests que el propio /usage reporta.
  salida=$(cd "$vacio" && timeout "$CUOTA_TIMEOUT" "$CLAUDE_BIN" -p "/usage" --output-format json \
      --no-session-persistence \
      --strict-mcp-config --mcp-config '{"mcpServers":{}}' </dev/null 2>/dev/null)
  rm -rf "$vacio"
  es_error=$(printf '%s' "$salida" | jq -r 'if .is_error == true then "1" else "0" end' 2>/dev/null)
  texto=$(printf '%s' "$salida" | jq -r '.result // empty' 2>/dev/null)
  [ -n "$texto" ] || return 1
  linea_sesion=$(printf '%s\n' "$texto" | grep -E '^Current session: [0-9]+% used')
  linea_semana=$(printf '%s\n' "$texto" | grep -E '^Current week \(all models\): [0-9]+% used')
  if [ -z "$linea_sesion" ] || [ -z "$linea_semana" ]; then
    # H3 de pr-review en el PR#142 (DEVKIT-255): solo el resumen de costo
    # verificado de `local_command: usage` cuenta como "headless sin
    # porcentaje" (rc=2). Cualquier otro `.result` sin esas líneas -un error
    # de la CLI ("Not logged in", "API Error: 429", "Credit balance is too
    # low", etc.- sigue siendo un fallo pasajero (rc=1) que vale la pena
    # reintentar tras CUOTA_TTL_FALLO, no un estado `headless` permanente que
    # `refrescar_cuota_bg` deja de reintentar para siempre.
    if [ "$es_error" != 1 ] && printf '%s\n' "$texto" | grep -q '^Total cost:'; then
      return 2
    fi
    return 1
  fi
  sesion_pct=$(printf '%s' "$linea_sesion" | grep -oE '[0-9]+' | head -1)
  sesion_reset=$(printf '%s' "$linea_sesion" | sed -E 's/^Current session: [0-9]+% used · resets //')
  semana_pct=$(printf '%s' "$linea_semana" | grep -oE '[0-9]+' | head -1)
  semana_reset=$(printf '%s' "$linea_semana" | sed -E 's/^Current week \(all models\): [0-9]+% used · resets //')
  printf '%s\t%s\t%s\t%s' "$sesion_pct" "$sesion_reset" "$semana_pct" "$semana_reset"
}

# Refresca CUOTA_CACHE en segundo plano, sin bloquear a quien la llamó (H1 de
# pr-review en DEVKIT-62). El candado evita dos refrescos a la vez: si uno ya
# está en curso, este no espera ni relanza, simplemente no hace nada.
# La subshell cierra sus descriptores de entrada/salida (H3 de pr-review): si
# no, hereda los del llamador y quien lea `--estado` por pipe o `$(...)`
# queda atado a que termine el refresco, justo lo que H1 evitaba.
# Un fallo conserva la última lectura buena en vez de pisarla (DEVKIT-78,
# séptimo campo `ts_ok`): antes, una sola falla borraba el porcentaje que
# `mostrar_consumo` venía mostrando y lo cambiaba por "no se pudo leer", aun
# con una lectura buena de hace un minuto todavía útil.
# `leer_cuota` con rc=2 (DEVKIT-255) deja un estado `headless` aparte de
# `fail`: no es un fallo pasajero que valga la pena reintentar -en modo
# headless `/usage` nunca va a traer el porcentaje-, así que `mostrar_consumo`
# deja de llamar a esta función mientras la caché diga `headless`, y el
# `claude -p` deja de lanzarse hasta que se reinicia el contenedor (H8 de
# pr-review en el PR#142: RUN_DIR vive en tmpfs, así que CUOTA_CACHE no
# sobrevive a un `devkit recreate`, pero el arranque del monitor no la limpia
# por su cuenta).
refrescar_cuota_bg() {
  (
    mkdir -p "$(dirname "$CUOTA_CACHE")" 2>/dev/null
    exec 8>"$CUOTA_LOCK"
    flock -n 8 || exit 0
    # `local` sin asignar deja la variable sin definir, no vacía (gotcha de
    # bash): con `set -u`, "$prev_tsok" más abajo revienta la subshell entera
    # si nunca se llega al `read` (sin caché previa). Se inicializan vacías a
    # propósito.
    local cuota rc_cuota prev_ts='' prev_estado='' prev_sp='' prev_sr='' prev_wp='' prev_wr='' prev_tsok=''
    if [ -s "$CUOTA_CACHE" ]; then
      IFS=$'\t' read -r prev_ts prev_estado prev_sp prev_sr prev_wp prev_wr prev_tsok <"$CUOTA_CACHE"
      # Caché del formato viejo, de 6 campos sin `ts_ok` (H4, pr-review
      # DEVKIT-78): una lectura `ok` de ese formato es su propia lectura
      # buena. Sin esto, el primer fallo tras actualizar el devkit caía en la
      # rama sin `prev_tsok` de más abajo y borraba esa lectura, justo lo que
      # esta card quiere evitar.
      [ "$prev_estado" = ok ] && [ -z "$prev_tsok" ] && prev_tsok=$prev_ts
    fi
    if cuota=$(leer_cuota); then
      rc_cuota=0
    else
      rc_cuota=$?
    fi
    if [ "$rc_cuota" = 0 ]; then
      printf '%s\tok\t%s\t%s\n' "$(date +%s)" "$cuota" "$(date +%s)" >"$CUOTA_CACHE.tmp" && mv -f "$CUOTA_CACHE.tmp" "$CUOTA_CACHE"
    elif [ "$rc_cuota" = 2 ]; then
      printf '%s\theadless\n' "$(date +%s)" >"$CUOTA_CACHE.tmp" && mv -f "$CUOTA_CACHE.tmp" "$CUOTA_CACHE"
    elif [ -n "$prev_tsok" ]; then
      printf '%s\tfail\t%s\t%s\t%s\t%s\t%s\n' "$(date +%s)" "$prev_sp" "$prev_sr" "$prev_wp" "$prev_wr" "$prev_tsok" \
        >"$CUOTA_CACHE.tmp" && mv -f "$CUOTA_CACHE.tmp" "$CUOTA_CACHE"
    else
      printf '%s\tfail\n' "$(date +%s)" >"$CUOTA_CACHE.tmp" && mv -f "$CUOTA_CACHE.tmp" "$CUOTA_CACHE"
    fi
  ) </dev/null >/dev/null 2>&1 &
}

# Turnos y costo de hoy y de la semana, sumando todos los lanzamientos de
# costos.log sin filtrar por Clave (DEVKIT-255): lo que muestra el bloque
# `Consumo` cuando no hay cuota oficial (modo headless). "Hoy" y "semana" son
# ventanas móviles de 24 horas y 7 días desde ahora, no el calendario -mismo
# criterio que el corte de 30 días de `costos_resumen_proyecto`-, así se evita
# resolver zona horaria de inicio de semana. Respeta DEVKIT_AHORA, igual que
# `mostrar_estado`, para que las pruebas no dependan de la hora real.
# No pasa por `costos_filas` (H1 de pr-review en el PR#142, DEVKIT-255): sin
# Clave que filtrar, resolverla por fila no aporta nada, y `costos_filas`
# la resuelve siempre -vía `clave_de_lanzamiento`/`clave_de_pr`- con un
# `gh pr view` por cada fila pr-review/task-close del historial completo. Con
# `--seguir` refrescando cada `ESTADO_INTERVALO` (3 s por defecto), eso agota
# el límite de la API de GitHub y deja el cuadro colgado varios segundos. Se
# recorre `lanzamientos` directo -la misma primitiva de más bajo nivel que usa
# `costos_filas`- y se filtra por fecha antes de mirar el cierre de cada fila.
# Los cierres bare de `task-close-N` (sin su propia "lanzando") no traen
# turnos ni costo -por diseño, DEVKIT-55- así que da igual no leerlos aquí.
costos_periodo() {  # costos_periodo -> "turnos_dia<TAB>costo_dia<TAB>turnos_semana<TAB>costo_semana"
  local ahora corte_dia corte_semana ln ts id origen prompt logf modelo esfuerzo ronda epoch cierre t c tt cc
  local turnos_dia=0 costo_dia=0.0000 turnos_semana=0 costo_semana=0.0000
  ahora=${DEVKIT_AHORA:-$(date +%s)}
  corte_dia=$((ahora - 86400))
  corte_semana=$((ahora - 7 * 86400))
  if [ -f "$COSTOS_LOG" ]; then
    while IFS=$'\t' read -r ln ts id origen prompt logf modelo esfuerzo ronda; do
      [ -n "$id" ] || continue
      epoch=$(date -d "$ts" +%s 2>/dev/null) || continue
      [ "$epoch" -ge "$corte_semana" ] || continue
      cierre=$(costos_cierre_de "$COSTOS_LOG" "$ln" "$id")
      case "$cierre" in *" no lanzó: "*) continue ;; esac
      t=$(costos_campo "${cierre:-}" turnos); c=$(costos_campo "${cierre:-}" costo)
      tt=$t; [ -n "$tt" ] || tt=0
      cc=$c; [ -n "$cc" ] || cc=0
      turnos_semana=$((turnos_semana + tt))
      costo_semana=$(awk -v a="$costo_semana" -v b="$cc" 'BEGIN{printf "%.4f", a+b}')
      if [ "$epoch" -ge "$corte_dia" ]; then
        turnos_dia=$((turnos_dia + tt))
        costo_dia=$(awk -v a="$costo_dia" -v b="$cc" 'BEGIN{printf "%.4f", a+b}')
      fi
    done < <(lanzamientos "$COSTOS_LOG")
  fi
  printf '%s\t%s\t%s\t%s' "$turnos_dia" "$costo_dia" "$turnos_semana" "$costo_semana"
}

# Sustituto del porcentaje oficial en el bloque `Consumo` (DEVKIT-255): no es
# la cuota del plan -eso no se puede leer en headless-, así que se etiqueta
# como estimado, y se aclara de dónde sale, para no hacerlo pasar por una
# cifra que no es.
mostrar_consumo_local() {
  local turnos_dia costo_dia turnos_semana costo_semana
  IFS=$'\t' read -r turnos_dia costo_dia turnos_semana costo_semana < <(costos_periodo)
  # Sin la aclaración de "estimado..." al final de cada línea (H4 de
  # pr-review en el PR#142): ya la trae el título del bloque, y repetirla acá
  # pasaba de 80 columnas y partía la línea en una terminal angosta.
  printf '  hoy: %s turnos, $%s\n' "$turnos_dia" "$costo_dia"
  printf '  semana: %s turnos, $%s\n' "$turnos_semana" "$costo_semana"
}

# Bloque `Consumo` de `--estado`: porcentaje de cuota en vivo, con la hora de
# la lectura (DEVKIT-62). `claude -p "/usage"` tarda ~1.3 s; en vez de
# esperarlo en línea, se muestra la última lectura de CUOTA_CACHE (si hay) y
# se refresca en segundo plano cuando vence CUOTA_TTL o cuando no hay ninguna
# todavía. Así `--estado` nunca queda atado a esa lectura (H1 de pr-review).
# <permitir_refresco> en 0 (DEVKIT-78, lo pasan `seguir_estado` y
# `seguir_lanzamiento` pasado CUOTA_DESATENDIDO) muestra la caché igual pero
# no dispara un refresco nuevo: por defecto en 1, así que una foto de
# `--estado` (`--foto`, o sin tty) no cambia de comportamiento.
mostrar_consumo() {  # mostrar_consumo [permitir_refresco=1]
  local permitir_refresco=${1:-1}
  local ts estado sesion_pct sesion_reset semana_pct semana_reset ts_ok edad ttl_efectivo
  if [ -s "$CUOTA_CACHE" ]; then
    IFS=$'\t' read -r ts estado sesion_pct sesion_reset semana_pct semana_reset ts_ok <"$CUOTA_CACHE"
    edad=$(( $(date +%s) - ts ))
    if [ "$estado" = ok ]; then
      printf '\nConsumo (cuota oficial, leída %s)\n' "$(date -d "@$ts" +%T 2>/dev/null || date -r "$ts" +%T)"
      printf '  sesión: %s%% usada, reinicia %s\n' "$sesion_pct" "$sesion_reset"
      printf '  semana: %s%% usada, reinicia %s\n' "$semana_pct" "$semana_reset"
    elif [ "$estado" = headless ]; then
      # DEVKIT-255: en modo headless `claude -p "/usage"` nunca trae el
      # porcentaje del plan -siempre el resumen de costo de una sesión
      # vacía-, así que no tiene caso seguir relanzándolo (`refrescar_cuota_bg`
      # ya no reintenta este estado) ni repetir la explicación en cada
      # refresco de `--seguir`. "Una sola vez" es por sesión de `--seguir`,
      # no por arranque del monitor (H2 de pr-review en el PR#142):
      # `DEVKIT_CONSUMO_AVISO`, que exportan `seguir_estado`/`seguir_lanzamiento`
      # con una ruta propia de esa sesión (una ruta sin crear dentro de un
      # `mktemp -d`, borrado en su trap de salida), es la marca -no `$CUOTA_CACHE.headless-aviso`, que vive en
      # RUN_DIR y sobrevive a la sesión: `watch.sh` solo lo crea con
      # `mkdir -p`, nunca lo limpia, así que antes el aviso salía una sola vez
      # por vida del contenedor y un `--estado --seguir` posterior ya no lo
      # mostraba nunca. Una foto de `--estado` (`--foto`, o sin tty) no
      # exporta la variable, así que siempre lo muestra: no hay sesión que
      # recuerde nada de una vuelta a la otra.
      printf '\nConsumo (estimado desde los lanzamientos, no la cuota del plan)\n'
      if [ -z "${DEVKIT_CONSUMO_AVISO:-}" ] || [ ! -e "$DEVKIT_CONSUMO_AVISO" ]; then
        printf '  sin cuota oficial en headless (`claude -p "/usage"` no la trae)\n'
        # El directorio de la marca puede desaparecer a mitad de la sesión
        # (DEVKIT-302): se recrea, o el aviso volvería en cada refresco. El
        # `2>/dev/null` va en el grupo: junto a `>`, bash abre primero el
        # archivo y el error sale antes de que el silencio exista.
        [ -z "${DEVKIT_CONSUMO_AVISO:-}" ] ||
          { mkdir -p "$(dirname "$DEVKIT_CONSUMO_AVISO")" && : >"$DEVKIT_CONSUMO_AVISO"; } 2>/dev/null
      fi
      mostrar_consumo_local
    elif [ -n "$ts_ok" ]; then
      # Fallo con una lectura buena previa (DEVKIT-78): se sigue mostrando esa
      # lectura -no "no se pudo leer"-. El segundo dato es la hora del último
      # intento fallido, no la de la última lectura buena (H2, pr-review): con
      # fallos repetidos esa hora avanza cada intento, y "sin refrescar desde"
      # decía algo falso.
      printf '\nConsumo (última cuota oficial leída %s, último intento fallido %s)\n' \
        "$(date -d "@$ts_ok" +%T 2>/dev/null || date -r "$ts_ok" +%T)" \
        "$(date -d "@$ts" +%T 2>/dev/null || date -r "$ts" +%T)"
      printf '  sesión: %s%% usada, reinicia %s\n' "$sesion_pct" "$sesion_reset"
      printf '  semana: %s%% usada, reinicia %s\n' "$semana_pct" "$semana_reset"
    else
      printf '\nConsumo: no se pudo leer la cuota oficial con `claude -p "/usage"` ahora\n'
    fi
    # Un fallo espera CUOTA_TTL_FALLO, no CUOTA_TTL, antes de reintentar (H1,
    # pr-review): contra un 429 activo, CUOTA_TTL repite la cadencia del
    # propio incidente. `headless` (DEVKIT-255) no reintenta nunca: ver el
    # comentario de `refrescar_cuota_bg`.
    if [ "$estado" != headless ]; then
      ttl_efectivo=$CUOTA_TTL
      [ "$estado" = ok ] || ttl_efectivo=$CUOTA_TTL_FALLO
      if [ "$edad" -ge "$ttl_efectivo" ] && [ "$permitir_refresco" = 1 ]; then
        refrescar_cuota_bg
      fi
    fi
  elif [ "$permitir_refresco" = 1 ]; then
    printf '\nConsumo: todavía no hay una lectura de la cuota oficial, refrescando en segundo plano\n'
    refrescar_cuota_bg
  else
    printf '\nConsumo: todavía no hay una lectura de la cuota oficial y --seguir lleva desatendido más de %s sin refrescar\n' \
      "$(hace "$CUOTA_DESATENDIDO")"
  fi
}

# Código del proyecto activo, para `notion.sh bloqueos <código>`. Se relee
# cada vez: un proyecto nuevo arranca con `project = "PROJ"` en
# `.devkit/devkit.toml` y `project-init` lo corrige después, sin que haya que
# reiniciar el contenedor (mismo criterio que `project_code` en watch.sh).
project_code() {
  [ -f "$WS/.devkit/devkit.toml" ] || return 0
  sed -n 's/^project[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' "$WS/.devkit/devkit.toml" | head -1
}

# Trae `notion.sh bloqueos` y escribe BLOQUEOS_CACHE; la comparten el
# refresco en segundo plano de `--estado` y el síncrono de `--tablero` (H1,
# DEVKIT-82) para no duplicar la llamada a Notion.
_bloqueos_fetch_y_guardar() {
  local codigo bloqueos
  codigo=$(project_code)
  [ -n "$codigo" ] || return 1
  bloqueos=$("$NOTION_BIN" bloqueos "$codigo" 2>/dev/null) || return 1
  printf '%s\t%s\n' "$(date +%s)" "$bloqueos" >"$BLOQUEOS_CACHE.tmp" && mv -f "$BLOQUEOS_CACHE.tmp" "$BLOQUEOS_CACHE"
}

# Refresca BLOQUEOS_CACHE en segundo plano, mismo patrón que
# `refrescar_cuota_bg`: `notion.sh bloqueos` es una llamada a la red, y
# `--estado` no la espera en línea.
refrescar_bloqueos_bg() {
  (
    mkdir -p "$(dirname "$BLOQUEOS_CACHE")" 2>/dev/null
    exec 8>"$BLOQUEOS_LOCK"
    flock -n 8 || exit 0
    _bloqueos_fetch_y_guardar
  ) </dev/null >/dev/null 2>&1 &
}

# Igual que `refrescar_bloqueos_bg`, pero en primer plano y bloqueante: la usa
# `mostrar_tablero`, que ya paga una consulta síncrona a Notion por vuelta y,
# a diferencia de `--estado` (refrescada cada 3 s, puede esperar a la vuelta
# siguiente), necesita "bloquea a" listo desde la primera llamada (H1,
# DEVKIT-82: con la caché vacía, `--tablero` salía plano y sin agrupar).
asegurar_bloqueos_cache() {
  if [ -s "$BLOQUEOS_CACHE" ]; then
    local ts edad
    IFS=$'\t' read -r ts _ <"$BLOQUEOS_CACHE"
    edad=$(( $(date +%s) - ts ))
    [ "$edad" -lt "$BLOQUEOS_TTL" ] && return 0
  fi
  mkdir -p "$(dirname "$BLOQUEOS_CACHE")" 2>/dev/null
  { flock 8; _bloqueos_fetch_y_guardar; } 8>"$BLOQUEOS_LOCK"
}

# "bloquea a: <Claves>" para una fila de `--estado` cuya Clave frena a otras
# (ampliación de DEVKIT-63): vacío si no hay caché todavía, si no frena a
# nadie, o si la Clave de la fila ni siquiera aparece (no está Lista para
# merge). El refresco en segundo plano corre una sola vez por TTL, no por
# fila: `mostrar_estado` llama esta función varias veces por vuelta y todas
# comparten la misma caché.
bloquea_a() {  # bloquea_a <Clave>
  local ts bloqueos edad lista
  [ -s "$BLOQUEOS_CACHE" ] || { refrescar_bloqueos_bg; return 0; }
  IFS=$'\t' read -r ts bloqueos <"$BLOQUEOS_CACHE"
  edad=$(( $(date +%s) - ts ))
  [ "$edad" -lt "$BLOQUEOS_TTL" ] || refrescar_bloqueos_bg
  lista=$(jq -r --arg c "$1" '.[] | select(.clave == $c) | .bloquea_a | join(", ")' <<<"$bloqueos" 2>/dev/null)
  [ -n "$lista" ] && printf 'bloquea a: %s' "$lista"
}

# Trae `notion.sh epicas` y escribe EPICAS_CACHE; misma razón que
# `_bloqueos_fetch_y_guardar` para compartirla entre el refresco en segundo
# plano y el síncrono (H1, DEVKIT-82).
_epicas_fetch_y_guardar() {
  local codigo epicas
  codigo=$(project_code)
  [ -n "$codigo" ] || return 1
  epicas=$("$NOTION_BIN" epicas "$codigo" 2>/dev/null) || return 1
  printf '%s\t%s\n' "$(date +%s)" "$epicas" >"$EPICAS_CACHE.tmp" && mv -f "$EPICAS_CACHE.tmp" "$EPICAS_CACHE"
}

# Refresca EPICAS_CACHE en segundo plano, mismo patrón que
# `refrescar_bloqueos_bg`.
refrescar_epicas_bg() {
  (
    mkdir -p "$(dirname "$EPICAS_CACHE")" 2>/dev/null
    exec 9>"$EPICAS_LOCK"
    flock -n 9 || exit 0
    _epicas_fetch_y_guardar
  ) </dev/null >/dev/null 2>&1 &
}

# Igual que `asegurar_bloqueos_cache`, para EPICAS_CACHE (H1, DEVKIT-82).
asegurar_epicas_cache() {
  if [ -s "$EPICAS_CACHE" ]; then
    local ts edad
    IFS=$'\t' read -r ts _ <"$EPICAS_CACHE"
    edad=$(( $(date +%s) - ts ))
    [ "$edad" -lt "$EPICAS_TTL" ] && return 0
  fi
  mkdir -p "$(dirname "$EPICAS_CACHE")" 2>/dev/null
  { flock 9; _epicas_fetch_y_guardar; } 9>"$EPICAS_LOCK"
}

# "Épica <Clave>: <Título>" para una fila de `--estado` cuya Clave tiene una
# Épica (Padre) `En progreso` (DEVKIT-80); vacío si no hay caché todavía, si
# la Clave no tiene Épica activa, o si no aparece en `notion.sh epicas`.
# `mostrar_estado` la usa para decidir si agrupa la tabla y bajo qué
# encabezado va cada fila.
epica_de() {  # epica_de <Clave>
  local ts epicas edad linea
  [ -s "$EPICAS_CACHE" ] || { refrescar_epicas_bg; return 0; }
  IFS=$'\t' read -r ts epicas <"$EPICAS_CACHE"
  edad=$(( $(date +%s) - ts ))
  [ "$edad" -lt "$EPICAS_TTL" ] || refrescar_epicas_bg
  linea=$(jq -r --arg c "$1" '.[] | select(.clave == $c) | "Épica \(.epica): \(.epica_titulo)"' <<<"$epicas" 2>/dev/null)
  printf '%s' "$linea"
}

# Trae `cola.sh --espera` (ejecutables, retenidas, excluidas y la card sin
# mergear que detiene la cola, o `-`) y escribe ESPERA_CACHE; mismo patrón que
# `_epicas_fetch_y_guardar`.
_espera_fetch_y_guardar() {
  local cuentas
  cuentas=$(DEVKIT_WS="$WS" DEVKIT_NOTION_BIN="$NOTION_BIN" "$COLA_BIN" --espera 2>/dev/null) || return 1
  [[ "$cuentas" =~ ^[0-9]+$'\t'[0-9]+$'\t'[0-9]+$'\t'[^$'\t']+$ ]] || return 1
  printf '%s\t%s\n' "$(date +%s)" "$cuentas" >"$ESPERA_CACHE.tmp" && mv -f "$ESPERA_CACHE.tmp" "$ESPERA_CACHE"
}

refrescar_espera_bg() {
  (
    mkdir -p "$(dirname "$ESPERA_CACHE")" 2>/dev/null
    exec 8>"$ESPERA_LOCK"
    flock -n 8 || exit 0
    _espera_fetch_y_guardar
  ) </dev/null >/dev/null 2>&1 &
}

# Refresco síncrono, para que la primera pintura de `--estado` no diga "cola
# vacía" con la caché fría o vencida mientras la cola está detenida.
asegurar_espera_cache() {
  if [ -s "$ESPERA_CACHE" ]; then
    local ts edad
    IFS=$'\t' read -r ts _ <"$ESPERA_CACHE"
    edad=$(( $(date +%s) - ts ))
    [ "$edad" -lt "$ESPERA_TTL" ] && return 0
  fi
  mkdir -p "$(dirname "$ESPERA_CACHE")" 2>/dev/null
  { flock 8; _espera_fetch_y_guardar; } 8>"$ESPERA_LOCK"
}

# DETALLE de la fila "(en espera)" según la cola. "cola detenida: esperando
# aprobación de <Clave>" solo cuando no hay nada que tomar y lo que falta es el
# merge de esa card (DEVKIT-474). Si no, una cola vacía por falta de trabajo
# ("cola vacía") no es lo mismo que una vacía porque todo en Lista espera una
# dependencia o no pasa un filtro (DEVKIT-467). Con alguna card ejecutable, o
# sin caché todavía, queda "cola vacía" a secas. Mismo criterio de refresco en
# segundo plano que `bloquea_a`/`epica_de`: nunca espera en línea a Notion.
detalle_cola() {
  local ts ejecutables retenidas excluidas frena edad partes=""
  if [ ! -s "$ESPERA_CACHE" ]; then
    refrescar_espera_bg
    echo "cola vacía"
    return 0
  fi
  IFS=$'\t' read -r ts ejecutables retenidas excluidas frena <"$ESPERA_CACHE"
  edad=$(( $(date +%s) - ts ))
  [ "$edad" -lt "$ESPERA_TTL" ] || refrescar_espera_bg
  if [ -n "$frena" ] && [ "$frena" != - ]; then
    echo "cola detenida: esperando aprobación de $frena"
    return 0
  fi
  if [ "$ejecutables" -eq 0 ]; then
    case "$retenidas" in
      0) ;;
      1) partes="1 retenida por dependencia" ;;
      *) partes="$retenidas retenidas por dependencia" ;;
    esac
    case "$excluidas" in
      0) ;;
      1) partes="${partes:+$partes, }1 excluida por filtro" ;;
      *) partes="${partes:+$partes, }$excluidas excluidas por filtro" ;;
    esac
  fi
  if [ -n "$partes" ]; then
    echo "cola vacía: $partes (ver dk --cola)"
  else
    echo "cola vacía"
  fi
}

# Trae los números de todos los PR abiertos en draft y escribe DRAFT_CACHE
# (DEVKIT-250); mismo patrón que `_bloqueos_fetch_y_guardar` pero sobre `gh`,
# no sobre Notion.
_draft_fetch_y_guardar() {
  local drafts
  drafts=$("$GH_BIN" pr list --state open --limit 30 --json number,isDraft \
    --jq '[.[] | select(.isDraft) | .number]' 2>/dev/null) || return 1
  printf '%s\t%s\n' "$(date +%s)" "$drafts" >"$DRAFT_CACHE.tmp" && mv -f "$DRAFT_CACHE.tmp" "$DRAFT_CACHE"
}

# Refresca DRAFT_CACHE en segundo plano, mismo patrón que
# `refrescar_bloqueos_bg`/`refrescar_epicas_bg`.
refrescar_draft_bg() {
  (
    mkdir -p "$(dirname "$DRAFT_CACHE")" 2>/dev/null
    exec 8>"$DRAFT_LOCK"
    flock -n 8 || exit 0
    _draft_fetch_y_guardar
  ) </dev/null >/dev/null 2>&1 &
}

# Igual que `asegurar_bloqueos_cache`/`asegurar_epicas_cache`, para
# DRAFT_CACHE: la usa `mostrar_tablero` en primer plano, para que la primera
# vuelta ya distinga un PR draft sin esperar el refresco de fondo.
asegurar_draft_cache() {
  if [ -s "$DRAFT_CACHE" ]; then
    local ts edad
    IFS=$'\t' read -r ts _ <"$DRAFT_CACHE"
    edad=$(( $(date +%s) - ts ))
    [ "$edad" -lt "$DRAFT_TTL" ] && return 0
  fi
  mkdir -p "$(dirname "$DRAFT_CACHE")" 2>/dev/null
  { flock 8; _draft_fetch_y_guardar; } 8>"$DRAFT_LOCK"
}

# ¿El PR <num> está en draft? (DEVKIT-250) Falso si no hay caché todavía o
# `gh` no respondió -nunca bloquea la fila por eso, mismo criterio que
# `bloquea_a`/`epica_de`: el próximo refresco lo corrige solo-. `--estado` la
# llama por fila sin esperar en línea; `mostrar_tablero` ya aseguró la caché
# antes de la primera llamada.
pr_es_draft() {  # pr_es_draft <número de PR>
  local ts drafts edad
  [ -s "$DRAFT_CACHE" ] || { refrescar_draft_bg; return 1; }
  IFS=$'\t' read -r ts drafts <"$DRAFT_CACHE"
  edad=$(( $(date +%s) - ts ))
  [ "$edad" -lt "$DRAFT_TTL" ] || refrescar_draft_bg
  jq -e --argjson n "$1" 'index($n) != null' <<<"$drafts" >/dev/null 2>&1
}

# Trae los números de todos los PR abiertos con `mergeable=CONFLICTING` y
# escribe CONFLICT_CACHE (DEVKIT-262); mismo patrón que
# `_draft_fetch_y_guardar`.
_conflict_fetch_y_guardar() {
  local conflictivos
  conflictivos=$("$GH_BIN" pr list --state open --limit 30 --json number,mergeable \
    --jq '[.[] | select(.mergeable == "CONFLICTING") | .number]' 2>/dev/null) || return 1
  printf '%s\t%s\n' "$(date +%s)" "$conflictivos" >"$CONFLICT_CACHE.tmp" && mv -f "$CONFLICT_CACHE.tmp" "$CONFLICT_CACHE"
}

# Refresca CONFLICT_CACHE en segundo plano, mismo patrón que
# `refrescar_draft_bg`.
refrescar_conflict_bg() {
  (
    mkdir -p "$(dirname "$CONFLICT_CACHE")" 2>/dev/null
    exec 8>"$CONFLICT_LOCK"
    flock -n 8 || exit 0
    _conflict_fetch_y_guardar
  ) </dev/null >/dev/null 2>&1 &
}

# Igual que `asegurar_draft_cache`, para CONFLICT_CACHE: la usa
# `mostrar_tablero` en primer plano, para que la primera vuelta ya distinga
# un PR en conflicto sin esperar el refresco de fondo.
asegurar_conflict_cache() {
  if [ -s "$CONFLICT_CACHE" ]; then
    local ts edad
    IFS=$'\t' read -r ts _ <"$CONFLICT_CACHE"
    edad=$(( $(date +%s) - ts ))
    [ "$edad" -lt "$CONFLICT_TTL" ] && return 0
  fi
  mkdir -p "$(dirname "$CONFLICT_CACHE")" 2>/dev/null
  { flock 8; _conflict_fetch_y_guardar; } 8>"$CONFLICT_LOCK"
}

# ¿El PR <num> está en conflicto con main? (DEVKIT-262) Falso si no hay caché
# todavía o `gh` no respondió -nunca bloquea la fila por eso, mismo criterio
# que `pr_es_draft`-. `--estado` la llama por fila sin esperar en línea;
# `mostrar_tablero` ya aseguró la caché antes de la primera llamada.
pr_tiene_conflicto() {  # pr_tiene_conflicto <número de PR>
  local ts conflictivos edad
  [ -s "$CONFLICT_CACHE" ] || { refrescar_conflict_bg; return 1; }
  IFS=$'\t' read -r ts conflictivos <"$CONFLICT_CACHE"
  edad=$(( $(date +%s) - ts ))
  [ "$edad" -lt "$CONFLICT_TTL" ] || refrescar_conflict_bg
  jq -e --argjson n "$1" 'index($n) != null' <<<"$conflictivos" >/dev/null 2>&1
}

# Copia de `matar_arbol`/`detener_arbol` de watch.sh (DEVKIT-137/DEVKIT-185):
# los dos scripts no se importan entre sí, mismo patrón que SKILL_TIMEOUT de
# arriba. `--worker` nace con `setsid` en su propia sesión (ver más abajo), así
# que un SIGTERM al pid que guarda `watch_long_running` no basta: bash no lo
# reenvía a sus hijos, y `claude -p` es descendiente de ese pid, no el pid
# mismo. `matar_arbol` baja por `pgrep -P` antes de matar cada nivel, de las
# hojas hacia la raíz, para no perder de vista a un hijo cuyo padre ya murió.
matar_arbol() {  # matar_arbol <pid> <señal>
  local pid=$1 senal=$2 hijo
  for hijo in $(pgrep -P "$pid" 2>/dev/null); do
    matar_arbol "$hijo" "$senal"
  done
  kill -s "$senal" "$pid" 2>/dev/null
}

# SIGTERM al árbol completo y, si sigue vivo a los ALTO_KILL_WAIT segundos (10
# por defecto, mismo tope que el modo alto de watch.sh), SIGKILL.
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

# Alarma de skill lenta (DEVKIT-46), igual que `watch_long_running` en
# watch.sh pero escribiendo directo a watch.log: `--worker` no comparte
# proceso con el bucle, así que no puede reusar su función.
#
# Tope duro (DEVKIT-185): a los SKILL_KILL segundos mata el árbol con
# `detener_arbol` y deja los segundos corridos en <marca> justo antes de
# matar, para que quien llama (`--worker`, más abajo) sepa al volver de `wait`
# que el corte fue el tope de tiempo, no un error cualquiera.
watch_long_running() {  # watch_long_running <prompt> <pid> <archivo de marca>
  local prompt=$1 pid=$2 marca=$3 waited=0 alarmed=0
  while kill -0 "$pid" 2>/dev/null; do
    sleep "$SKILL_POLL"
    waited=$((waited + SKILL_POLL))
    if [ "$alarmed" -eq 0 ] && [ "$waited" -ge "$SKILL_TIMEOUT" ]; then
      printf '%s devkit-run "%s" ALARMA: lleva %s min corriendo (límite %ss)\n' \
        "$(date +%FT%T%:z)" "$prompt" "$((waited / 60))" "$SKILL_TIMEOUT" >> "$WATCH_LOG"
      alarmed=1
    fi
    if [ "$waited" -ge "$SKILL_KILL" ]; then
      echo "$waited" > "$marca" 2>/dev/null
      detener_arbol "$pid"
      printf '%s devkit-run "%s" ALARMA: matada a los %s min (tope de tiempo, límite %ss)\n' \
        "$(date +%FT%T%:z)" "$prompt" "$((waited / 60))" "$SKILL_KILL" >> "$WATCH_LOG"
      break
    fi
  done
}

# ¿El `result` de una skill es una pregunta abierta al humano, que nadie va a
# contestar en modo headless? La forma original (DEVKIT-50) solo miraba si el
# texto terminaba en "?". DEVKIT-77 mostró un cierre real que no la cumplía:
# "¿Cómo quieres que siga? Opciones: 1. [...] 2. [...] 3. [...] antes de
# decidir.", una pregunta con opciones que el agente cierra con una frase que
# no termina en "?". Puro, para poder probarlo con el texto real del
# incidente sin lanzar nada.
pregunta_abierta() {  # pregunta_abierta <resultado>
  local resultado=$1 parrafo
  # Regla original: el texto entero termina en pregunta.
  printf '%s' "$resultado" | grep -qE '\?[[:space:]]*$' && return 0
  # Último párrafo (el texto tras la última línea en blanco, o todo el
  # resultado si no hay ninguna): ahí es donde el agente suele dejar la
  # pregunta, aunque después la explique o la cierre sin "?".
  parrafo=$(printf '%s' "$resultado" | awk 'BEGIN{RS=""} {p=$0} END{print p}')
  [ -n "$parrafo" ] || parrafo=$resultado
  # Una línea que empieza por "¿" en ese párrafo.
  printf '%s\n' "$parrafo" | grep -qE '^¿' && return 0
  # Frases fijas del incidente, en cualquier parte del párrafo.
  printf '%s' "$parrafo" | grep -qiE '¿Cómo quieres que siga|¿Qué prefieres' && return 0
  # "Opciones:" seguida de líneas numeradas.
  printf '%s\n' "$parrafo" | grep -qE '^Opciones:' \
    && printf '%s\n' "$parrafo" | grep -qE '^[0-9]+\.' && return 0
  return 1
}

# Barrera mecánica de DEVKIT-50 sobre la regla de cierre de DEVKIT-44: un
# `result` que termina en pregunta es una card `En progreso` cortando en seco
# en vez de resolver en un estado observable (AGENTS.md), y DEVKIT-48 mostró
# que la regla escrita en las skills no basta. En vez de dejarla colgada, el
# lanzador mismo bloquea la card con un motivo forzado. Desde DEVKIT-55 el
# bloqueo es `task-block.sh`, bash contra la API de Notion: no gasta modelo
# y no puede, a su vez, terminar en pregunta, así que ya no hace falta
# excluir a nadie para evitar un bucle.
#
# DEVKIT-76: antes de bloquear, lee el Estado real de la card. Un
# relanzamiento por error sobre una card ya `Hecha` (DEVKIT-74: la card
# cerrada, mergeada y documentada, relanzada a mano) terminaba preguntando
# "¿tomo la siguiente card?" y esta barrera la mandaba a `Bloqueada` sin que
# hiciera falta: nadie iba a leer ese bloqueo, porque la card ya estaba
# resuelta. Deja la alarma en `watch.log` para que quede visible, pero no
# toca Notion ni corre `task-block.sh`. H4: esa alarma cita el motivo
# recibido en vez de asumir que siempre fue una pregunta, porque esta misma
# barrera también se dispara por falta de acceso a Notion (DEVKIT-65). H5:
# la alarma genérica del llamador se imprime aquí, después de saber si la
# card está Hecha, para no duplicarla con la de la card Hecha sobre el mismo
# evento.
# task-begin.sh no dejó la card lista: se registra el motivo y, si la card
# seguía tomable (Lista o En progreso: lo era antes de intentar, y si falló a
# mitad de camino sigue siéndolo, porque task-begin.sh solo pasa a Notion
# Estado=En progreso al final, con la rama ya creada y subida), se bloquea.
# Backlog/Hecha/Lista para merge/Revisión automática/Bloqueada no se tocan:
# ahí no hay nada que bloquear, y bloquear una card en pleno ciclo de
# revisión sería peor que no lanzar nada.
task_begin_fallo() {  # task_begin_fallo <prompt> <clave> <motivo>
  local prompt=$1 clave=$2 motivo=${3:-sin motivo} estado
  printf '%s devkit-run "%s" no lanza: %s\n' "$(date +%FT%T%:z)" "$prompt" "$motivo" >> "$WATCH_LOG" 2>/dev/null
  estado=$(jq -r '.estado // empty' <<<"$("$NOTION_BIN" card "$clave" 2>/dev/null)" 2>/dev/null)
  case "$estado" in
    Lista|"En progreso")
      printf '%s devkit-run "%s" bloquea la card con task-block.sh: %s\n' "$(date +%FT%T%:z)" "$prompt" "$clave" >> "$WATCH_LOG" 2>/dev/null
      "$TASK_BLOCK_BIN" "$clave" "devkit-run: task-begin.sh no la dejó lista: $motivo" >>"$WATCH_LOG" 2>&1
      ;;
  esac
}

forzar_task_block() {  # forzar_task_block <prompt> <logf> <motivo> <alarma> [clave]
  local prompt=$1 logf=$2 motivo=$3 alarma=$4 clave=${5:-} skill estado card_json pr
  skill=$(printf '%s' "$prompt" | sed -nE 's#^/([a-zA-Z-]+).*#\1#p')
  # `/pr-review <N>` no trae Clave en el prompt: quien la conoce (watch.sh,
  # por el título del PR) la pasa explícita en vez de que se pierda en el
  # regex de abajo (DEVKIT-94, H1 del informe sobre el PR #68).
  [ -n "$clave" ] || clave=$(printf '%s' "$prompt" | grep -oE '[A-Z][A-Z0-9]+-[0-9]+' | head -1)
  if [ -z "$clave" ]; then
    printf '%s devkit-run "%s" %s\n' "$(date +%FT%T%:z)" "$prompt" "$alarma" >> "$WATCH_LOG"
    return 0
  fi
  card_json=$("$NOTION_BIN" card "$clave" 2>/dev/null)
  estado=$(jq -r '.estado // empty' <<<"$card_json" 2>/dev/null)
  if [ "$estado" = "Hecha" ]; then
    printf '%s devkit-run "%s" ALARMA: terminó sin estado observable sobre una card ya Hecha; no se bloquea (%s)\n' \
      "$(date +%FT%T%:z)" "$prompt" "$motivo" >> "$WATCH_LOG"
    return 1
  fi
  printf '%s devkit-run "%s" %s\n' "$(date +%FT%T%:z)" "$prompt" "$alarma" >> "$WATCH_LOG"
  # H5 del informe sobre el PR #68: un corte puede llegar después de que la
  # skill ya entregó (task-start dejó el PR abierto y la card en Revisión
  # automática antes de pasarse del presupuesto). Sin el Estado y el PR de
  # ese momento en el motivo, el humano tenía que abrir el log para saber si
  # había algo entregado antes de desbloquear.
  pr=$(jq -r '.pr // empty' <<<"$card_json" 2>/dev/null)
  motivo="devkit-run: $skill $motivo (Estado antes del bloqueo: ${estado:-desconocido}${pr:+, PR: $pr}); ver $logf"
  printf '%s devkit-run "%s" bloquea la card con task-block.sh: %s\n' "$(date +%FT%T%:z)" "$prompt" "$clave" >> "$WATCH_LOG"
  "$TASK_BLOCK_BIN" "$clave" "$motivo" >>"$WATCH_LOG" 2>&1
}

# DEVKIT-105: el presupuesto de turnos de roles.toml es una meta de
# optimización, no un límite. Antes (DEVKIT-94) exceder el presupuesto
# llamaba a `forzar_task_block` como cualquier otro corte, y una skill que ya
# había entregado (PR abierto, card en Revisión automática o Lista para
# merge) quedaba Bloqueada por un aviso: la revisión que el bucle lanzaba
# segundos después salía sin revisar y consumía su intento, y el humano tenía
# que devolver la card a mano. Pasó cuatro veces en un día (97, 99, 101 y
# 102). Ahora exceder el presupuesto nunca bloquea, haya entregado o no: deja
# la ALARMA en watch.log y, si hay Clave, un comentario en la card; el ciclo
# sigue su curso sin tocar el Estado.
avisar_presupuesto_excedido() {  # avisar_presupuesto_excedido <prompt> <logf> <presupuesto> <turnos> [clave]
  local prompt=$1 logf=$2 presupuesto=$3 turnos=$4 clave=${5:-} skill card_json id
  skill=$(printf '%s' "$prompt" | sed -nE 's#^/([a-zA-Z-]+).*#\1#p')
  printf '%s devkit-run "%s" ALARMA: presupuesto excedido (%s turnos, presupuesto %s)\n' \
    "$(date +%FT%T%:z)" "$prompt" "$turnos" "$presupuesto" >> "$WATCH_LOG"
  [ -n "$clave" ] || clave=$(printf '%s' "$prompt" | grep -oE '[A-Z][A-Z0-9]+-[0-9]+' | head -1)
  [ -n "$clave" ] || return 0
  card_json=$("$NOTION_BIN" card "$clave" 2>/dev/null)
  id=$(jq -r '.id // empty' <<<"$card_json" 2>/dev/null)
  [ -n "$id" ] || return 0
  "$NOTION_BIN" comentar "$id" \
    "Presupuesto excedido: $turnos turnos contra $presupuesto en $skill; el ciclo sigue" \
    >/dev/null 2>&1
}

# Un `task-fix` cortado a mitad de una edición deja cambios sin commit en la
# rama de la card, en el workspace o en su copia `devkit-fix-<N>`. Así el
# reintento no puede avanzar: el paso 4 de la skill le manda detenerse, o `git
# worktree add` falla porque la copia ya existe. Guarda el avance en un commit
# wip y retira la copia (DEVKIT-380). En el primer corte no sube nada: el head
# remoto debe seguir siendo el que leyó el revisor, o el reintento saldría con
# "informe desactualizado"; el commit sube con el push del propio reintento. En
# el segundo ya no hay reintento, así que sí lo sube, como `task-block.sh`.
# Una mezcla de main a medias se aborta: el reintento la rehace entera.
guardar_wip_task_fix() {  # guardar_wip_task_fix <clave> <subir: si|no> [skill cortada]
  local clave=$1 subir=$2 skill=${3:-task-fix} principal
  principal=$(git -C "$WS" rev-parse --show-toplevel 2>/dev/null) || return 0
  (
    exec 9>"$LOCK"
    flock -w 60 9 || exit 1
    fallo=0
    while IFS=$'\t' read -r ruta rama; do
      [[ $rama =~ ^(feat|fix|chore)/"$clave"(-|$) ]] || continue
      [ "$ruta" = "$principal" ] || [[ $ruta == */devkit-fix-* ]] || continue
      if git -C "$ruta" rev-parse -q --verify MERGE_HEAD >/dev/null 2>&1; then
        git -C "$ruta" merge --abort || { fallo=1; continue; }
      fi
      if [ -n "$(git -C "$ruta" status --porcelain 2>/dev/null)" ]; then
        { git -C "$ruta" add -A \
          && git -C "$ruta" commit -q -m "wip($clave): guardar avance de un $skill cortado"; } \
          || { fallo=1; continue; }
      fi
      [ "$ruta" = "$principal" ] || git -C "$principal" worktree remove --force "$ruta" || fallo=1
    done < <(git -C "$principal" worktree list --porcelain 2>/dev/null \
      | awk '/^worktree /{w=substr($0,10)} /^branch refs\/heads\//{print w "\t" substr($0,19)}')
    # Por rama y no por copia: el wip del primer corte puede haber quedado en
    # una rama que ya no está activa en ningún directorio.
    if [ "$subir" = si ]; then
      while read -r rama; do
        [[ $rama =~ ^(feat|fix|chore)/"$clave"(-|$) ]] || continue
        git -C "$principal" push -q origin "$rama" || fallo=1
      done < <(git -C "$principal" for-each-ref --format='%(refname:short)' refs/heads)
    fi
    exit "$fallo"
  ) >/dev/null 2>&1 \
    || printf '%s devkit-run "/%s %s" ALARMA: no pude guardar el avance del %s cortado; revisa su rama a mano\n' \
      "$(date +%FT%T%:z)" "$skill" "$clave" "$skill" >>"$WATCH_LOG"
}

# DEVKIT-185: la ALARMA de la matada (`ALARMA: ... matada a los N min`) ya
# quedó en watch.log, escrita por `watch_long_running` en el momento del
# corte, en cualquiera de los dos scripts. Esta función decide qué pasa con la
# card (DEVKIT-380). En el primer corte comenta causa y duración: quien llama
# (`--skill-matada` desde watch.sh, o `--worker` acá mismo) reintenta una vez.
# En el segundo bloquea la card, para que no quede en Revisión automática o En
# progreso sin nadie que la trabaje.
avisar_skill_matada() {  # avisar_skill_matada <prompt> <logf> <minutos> [clave] [intento]
  local prompt=$1 logf=$2 minutos=$3 clave=${4:-} intento=${5:-1} skill card_json id comando
  skill=$(printf '%s' "$prompt" | sed -nE 's#^/([a-zA-Z-]+).*#\1#p')
  [ -n "$clave" ] || clave=$(printf '%s' "$prompt" | grep -oE '[A-Z][A-Z0-9]+-[0-9]+' | head -1)
  # `/pr-review <N>` lanzado a mano no trae Clave: sale del título del PR.
  if [ -z "$clave" ] && [ "$skill" = pr-review ]; then
    clave=$(clave_de_pr "$(printf '%s' "$prompt" | grep -oE '[0-9]+' | head -1)")
  fi
  [ -n "$clave" ] || return 0
  if [ "$skill" = task-fix ]; then
    if [ "$intento" -ge 2 ]; then
      guardar_wip_task_fix "$clave" si
    else
      guardar_wip_task_fix "$clave" no
    fi
  fi
  comando="dk $(prompt_en_linea "${prompt#/}")"
  if [ "$intento" -ge 2 ]; then
    forzar_task_block "$prompt" "$logf" \
      "murió dos veces por tope de tiempo (${SKILL_KILL}s, DEVKIT_WATCH_SKILL_KILL; el último corte a los $minutos min); para reintentar a mano: $comando" \
      "ALARMA: segundo corte por tope de tiempo; no se reintenta más" \
      "$clave"
    return 0
  fi
  card_json=$("$NOTION_BIN" card "$clave" 2>/dev/null)
  id=$(jq -r '.id // empty' <<<"$card_json" 2>/dev/null)
  [ -n "$id" ] || return 0
  "$NOTION_BIN" comentar "$id" \
    "Skill matada por tope de tiempo: $skill llevaba $minutos min corriendo (límite ${SKILL_KILL}s, DEVKIT_WATCH_SKILL_KILL). Se reintenta una vez; si vuelve a morir, la card pasa a Bloqueada." \
    >/dev/null 2>&1
}

# Reintento único de un `--worker` matado por tope de tiempo (DEVKIT-380): un
# worker nuevo, con su propia fila en --estado y los mismos modelo, esfuerzo y
# presupuesto. No pasa por el camino de lanzamiento normal: este proceso sigue
# vivo y `lanzamiento_duplicado` lo rechazaría. En un `task-start`,
# task-begin.sh adopta los cambios sin commit que dejó el corte.
relanzar_worker() {  # relanzar_worker <prompt> <modelo> <esfuerzo> <presupuesto> <manual> <ronda>
  local prompt=$1 skill n=1 logf linea
  skill=$(printf '%s' "$prompt" | sed -nE 's#^/([a-zA-Z-]+).*#\1#p')
  while [ -e "$RUN_DIR/$skill-$n.log" ]; do n=$((n + 1)); done
  logf="$RUN_DIR/$skill-$n.log"
  : >"$logf"
  linea=$(linea_lanzando "$skill-$n" reintento "$prompt" "$logf" "$2" "$3" "$6")
  printf '%s\n' "$linea" >>"$WATCH_LOG"
  costos_log "$linea"
  DEVKIT_TOPE_INTENTO=2 "$SETSID_BIN" nohup "$HERE/devkit-run.sh" --worker \
    "$prompt" "$logf" "$2" "$3" "$4" "$5" "$6" >/dev/null 2>&1 &
  disown
}

# Credencial vencida (DEVKIT-388). Devuelve 1 si <log> no es ese fallo. Si lo
# es: deja la marca y la ALARMA, guarda el avance sin commit -un workspace sucio
# detendría la cola-, y devuelve la card a <estado previo>, el que tenía antes
# de que task-begin.sh la pasara a En progreso. Nunca bloquea ni comenta.
atender_sesion_caducada() {  # atender_sesion_caducada <prompt> <log> [estado previo]
  local prompt=$1 logf=$2 previo=${3:-} skill clave error card_json id actual
  fallo_de_sesion "$logf" || return 1
  error=$(tail -1 "$logf" | jq -r '.result // ""' | tr '\t\n' '  ')
  mkdir -p "$RUN_DIR"
  [ -f "$SESION_FILE" ] || printf '%s\t%s\n' "$(date +%s)" "${error:0:160}" >"$SESION_FILE"
  printf '%s devkit-run "%s" ALARMA: %s (%s); la card no se bloquea\n' \
    "$(date +%FT%T%:z)" "$(prompt_en_linea "$prompt")" "$SESION_AVISO" "${error:0:160}" >>"$WATCH_LOG"
  skill=$(printf '%s' "$prompt" | sed -nE 's#^/([a-zA-Z-]+).*#\1#p')
  clave=$(printf '%s' "$prompt" | grep -oE '[A-Z][A-Z0-9]+-[0-9]+' | head -1)
  [ -n "$clave" ] || return 0
  case "$skill" in
    task-start|task-fix|task-submit) guardar_wip_task_fix "$clave" no "$skill" ;;
  esac
  [ -n "$previo" ] || return 0
  card_json=$("$NOTION_BIN" card "$clave" 2>/dev/null)
  id=$(jq -r '.id // empty' <<<"$card_json" 2>/dev/null)
  actual=$(jq -r '.estado // empty' <<<"$card_json" 2>/dev/null)
  # Reanudación, o reintento tras el tope de tiempo: no hay Estado al que
  # volver y cola.sh no lanza nada con una card En progreso, así que la cola
  # sigue detenida aunque la sesión vuelva y la alerta desaparezca.
  if [ "$previo" = "En progreso" ]; then
    if [ -z "$actual" ] || [ "$actual" = "En progreso" ]; then
      printf '%s devkit-run "%s" ALARMA: %s queda En progreso sin agente y detiene la cola; tras el /login relánzala con dk task-start %s\n' \
        "$(date +%FT%T%:z)" "$(prompt_en_linea "$prompt")" "$clave" "$clave" >>"$WATCH_LOG"
    fi
    return 0
  fi
  # Solo se deshace lo que hizo task-begin.sh: si la skill ya movió la card a
  # otro Estado antes de perder la sesión, ese avance manda.
  if [ -n "$id" ] && [ "$actual" != "En progreso" ]; then return 0; fi
  if [ -n "$id" ] && "$NOTION_BIN" set "$id" "Estado=$previo" >/dev/null 2>&1; then
    printf '%s devkit-run "%s" %s devuelta a %s\n' \
      "$(date +%FT%T%:z)" "$(prompt_en_linea "$prompt")" "$clave" "$previo" >>"$WATCH_LOG"
  else
    printf '%s devkit-run "%s" ALARMA: no pude devolver %s a %s; muévela a mano\n' \
      "$(date +%FT%T%:z)" "$(prompt_en_linea "$prompt")" "$clave" "$previo" >>"$WATCH_LOG"
  fi
  return 0
}

# Lo que --estado muestra mientras la marca exista: pide /login solo si el fallo
# es de autenticación; con otra causa (cuota, un 529) un /login no arregla nada.
# <bucle_texto> es el de `senal_bucle`, y decide qué se promete:
#   MUERTO             no hay watch.sh: nadie reintenta.
#   SIN SEÑAL          watch.sh está en `ps`, sin tick reciente: puede estar
#                      colgado. No se afirma ni que reintenta ni que está parado.
#   el resto           (vivo, esperando, modo alto) reintenta solo: `pasada`
#                      corre la sonda en cualquier modo, con o sin GitHub.
aviso_sesion() {  # aviso_sesion [bucle_texto]
  local _desde motivo="" causa="" sigue
  case "${1:-}" in
    *MUERTO*) sigue="bucle parado, nadie reintenta" ;;
    *'SIN SEÑAL'*) sigue="bucle sin señal reciente" ;;
    *) sigue="el bucle reintenta solo" ;;
  esac
  IFS=$'\t' read -r _desde motivo causa 2>/dev/null <"$SESION_FILE"
  if [ "$causa" = otra ]; then
    printf 'Claude no responde: %s; %s' "$motivo" "$sigue"
  else
    printf '%s' "$SESION_AVISO"
  fi
}

sesion_recuperada() {
  [ -f "$SESION_FILE" ] || return 0
  rm -f "$SESION_FILE"
  printf '%s devkit-run sesión de Claude recuperada; vuelven los lanzamientos\n' \
    "$(date +%FT%T%:z)" >>"$WATCH_LOG"
}

# La llamada de prueba del bucle (DEVKIT-388): sin marca no llama a nadie. Con
# marca, un `claude -p` mínimo -aislado como la sonda de modelo, con el último
# de `frontera`-; mientras falle por autenticación no cuesta nada. Si falla por
# otra causa (cuota, un 529, el timeout) la marca también sigue -solo una sonda
# que pasa la quita-, y tanto watch.log -una vez por motivo- como --estado
# (`aviso_sesion`) dicen el motivo real. Si luego vuelve a fallar por
# autenticación, la marca lo recoge para que --estado pida /login otra vez.
sonda_sesion() {  # 0 = se puede lanzar; 1 = la marca sigue puesta
  [ -f "$SESION_FILE" ] || return 0
  local vacio modelo rc=0 motivo causa="" desde="" anterior="" causa_anterior=""
  modelo=$(frontera_list | tail -1)
  vacio=$(mktemp -d)
  (cd "$vacio" && timeout "$MODEL_CHECK_TIMEOUT" "$CLAUDE_BIN" -p "ok" \
      ${modelo:+--model "$modelo"} --output-format json --no-session-persistence \
      --strict-mcp-config --mcp-config '{"mcpServers":{}}' \
      --disallowedTools "Bash" "Read" "Edit" "Write" "Grep" "Glob" "Skill" \
      </dev/null >salida.json 2>/dev/null) || rc=$?
  if [ "$rc" -eq 0 ] && tail -1 "$vacio/salida.json" | jq -e '.is_error != true' >/dev/null 2>&1; then
    rm -rf "$vacio"
    sesion_recuperada
    return 0
  fi
  fallo_de_sesion "$vacio/salida.json" || causa=otra
  motivo=$(tail -1 "$vacio/salida.json" 2>/dev/null | jq -r '.result // "" | gsub("[\t\n]"; " ")' 2>/dev/null)
  motivo=${motivo:0:160}
  motivo=${motivo:-sin respuesta (rc=$rc)}
  rm -rf "$vacio"
  IFS=$'\t' read -r desde anterior causa_anterior 2>/dev/null <"$SESION_FILE"
  if [ -z "$causa" ]; then
    [ -z "$causa_anterior" ] || printf '%s\t%s\n' "$desde" "$motivo" >"$SESION_FILE"
  elif [ "$motivo" != "$anterior" ] || [ -z "$causa_anterior" ]; then
    printf '%s\t%s\t%s\n' "$desde" "$motivo" "$causa" >"$SESION_FILE"
    printf '%s devkit-run sonda de sesión: falló por otra causa (%s); la marca sigue hasta que una sonda pase\n' \
      "$(date +%FT%T%:z)" "$motivo" >>"$WATCH_LOG"
  fi
  return 1
}

# ¿El `claude -p` terminó sin acceso a Notion? (DEVKIT-65). Solo bloquea la
# card el campo estructurado `permission_denials` del evento `result`, cuando
# lista una herramienta de Notion que la CLI negó: es un hecho, no una frase.
notion_denegado() {  # notion_denegado <logf>
  tail -1 "$1" 2>/dev/null \
    | jq -e '[.permission_denials[]?.tool_name // ""] | map(test("mcp__.*notion"; "i")) | any' \
      >/dev/null 2>&1
}

# Respaldo por si la CLI no anota la negación: la frase del agente. Solo deja
# una ALARMA, no bloquea (H13 de pr-review): un `result` que resume este mismo
# mecanismo, como `task-fix-46-ce49aa6.log`, que terminó bien, dice las mismas
# frases, y esa clase de falso positivo no se agota sumando negativos.
# H14: sobre el `result` crudo, sin quitar comillas ni backticks, porque el
# agente suele escribir entre backticks el nombre del plugin o la herramienta.
result_sin_notion() {  # result_sin_notion <logf>
  tail -1 "$1" 2>/dev/null | jq -r '.result // ""' 2>/dev/null | tr '\n' ' ' | grep -qiE \
    'notion[^.]{0,80}(no tiene permiso|no tengo acceso|sin acceso|no (tengo|estoy|están?) autorizad[oa]s?)|(no tiene permiso|no tengo acceso|sin acceso)[^.]{0,40}notion|(autoriza[rd][a-z]*|autorizad[oa]s?)[^.]{0,20}mcp__[a-z_]*notion'
}

# Modelo vacío: la CLI rechaza `--model ""` con un 400 en el primer turno y el
# lanzamiento muere sin hacer nada (DEVKIT-55, `task-start-4.log`). Mejor no
# lanzar y decirlo: motivo por stderr, ALARMA en watch.log y código falso.
modelo_valido() {  # modelo_valido <modelo> <prompt>
  case "$1" in ''|-) ;; *) return 0 ;; esac
  printf 'dk: no se pudo resolver un modelo para "%s" (roles.toml: %s); no se lanza. Revisa `frontera` y el rol.\n' \
    "$2" "$ROLES_FILE" >&2
  printf '%s devkit-run "%s" ALARMA: modelo vacío al resolver el rol (roles.toml: %s); no se lanza\n' \
    "$(date +%FT%T%:z)" "$2" "$ROLES_FILE" >> "$WATCH_LOG" 2>/dev/null
  return 1
}

# Procesos `claude -p` ajenos que ya están trabajando sobre este workspace.
#
# Existe por la Ampliación 2 de DEVKIT-54. Una skill que comprueba si hay otro
# agente corriendo con un `pgrep -f "<Clave>"` a secas se encuentra a sí misma
# cuatro veces: la Clave viaja en el argumento del lanzador, así que coinciden
# el `devkit-run.sh --worker`, el subshell que corre la skill, su vigilante y
# el propio `claude -p`. task-start leyó esos cuatro como "hay un segundo
# proceso sobre /workspace" y bloqueó la card sin motivo.
#
# La regla: descartar la ascendencia propia (que cubre el `claude -p` de uno
# mismo y su lanzador), descartar cualquier `devkit-run.sh` (lanzador y
# vigilante, que no son agentes) y quedarse solo con procesos `claude -p`.

# Cadena de PIDs desde el proceso actual hasta la raíz. La skill llama a este
# script desde su herramienta Bash, así que su propio `claude -p` es un
# ancestro, no el PID actual: filtrar solo por `$$` no alcanza.
ancestros_propios() {
  local pid=$$ padre
  while [ -n "$pid" ] && [ "$pid" != "0" ] && [ "$pid" != "1" ]; do
    printf '%s ' "$pid"
    padre=$(ps -o ppid= -p "$pid" 2>/dev/null | tr -d ' ')
    [ "$padre" != "$pid" ] || break
    pid=$padre
  done
}

# Filtrado puro, separado de la consulta a `ps` para poder probarlo con una
# tabla fija en la autoprueba. Lee "<pid> <args>" por línea en stdin.
filtrar_agentes() {  # filtrar_agentes <lista de pids propios>
  local propios=" $1 " pid args
  while read -r pid args; do
    [ -n "$pid" ] || continue
    case "$propios" in *" $pid "*) continue ;; esac
    case "$args" in *devkit-run.sh*) continue ;; esac
    case "$args" in
      *claude*" -p "*|*claude*" -p") printf '%s %s\n' "$pid" "$args" ;;
    esac
  done
}

# El propio `claude -p` de quien llama, entre sus ancestros (DEVKIT-77):
# descarta `devkit-run.sh` y se queda con `claude ... -p ...`, igual que la
# variante con banderas después de `-p` de `filtrar_agentes` (no la variante
# sin espacio final, `*claude*" -p"`, porque `run_claude` siempre pone algo
# después de `-p`: hoy `--model`, ya no el prompt, DEVKIT-247), pero sobre la
# ascendencia propia en vez del `ps` completo, y devuelve el primero que
# encuentra en vez de filtrarlos todos. Puro, para probarlo con una tabla
# fija: recibe "<pid> <args>" por línea.
propio_de() {
  local pid args prompt
  while read -r pid args; do
    [ -n "$pid" ] || continue
    case "$args" in *devkit-run.sh*) continue ;; esac
    case "$args" in
      *claude*" -p "*)
        case "$args" in
          # DEVKIT-247, H1: el `claude -p` real ya no trae el prompt en `ps`,
          # solo banderas justo después de "-p" (`--model`, ...). La skill
          # sale de `skill_de_entorno` en vez del argumento inexistente.
          *" -p -"*)
            prompt="/$(skill_de_entorno "$pid")"
            [ "$prompt" != "/" ] || prompt="?"
            ;;
          *)
            # Solo el argumento de `-p` (el prompt), sin las banderas que
            # siguen (`--model`, `--effort`, ...): así se lee de un vistazo.
            prompt=$(printf '%s' "$args" | sed -E 's/^.*-p ([^-].*)$/\1/; s/ --.*$//')
            ;;
        esac
        printf '%s claude -p "%s"' "$pid" "$prompt"
        return 0 ;;
    esac
  done
  return 1
}

# Imprime un proceso ajeno por línea. Sale 0 si el workspace está libre y 1 si
# lo ocupa otro agente, para usarlo directo en un `if`. Antes de esa lista,
# si corre dentro de un agente, imprime `propio: <pid> claude -p "<prompt>"`
# (DEVKIT-77): así el agente ve su propio proceso ya identificado -el mismo
# que le hace desconfiar y correr su propio `ps`, como en DEVKIT-63- en vez
# de tener que buscarlo aparte.
otros_agentes() {
  local encontrados propio
  encontrados=$(ps -eo pid=,args= -ww 2>/dev/null | filtrar_agentes "$(ancestros_propios)")
  if propio=$(
    for pid in $(ancestros_propios); do
      printf '%s %s\n' "$pid" "$(ps -o args= -p "$pid" -ww 2>/dev/null)"
    done | propio_de
  ); then
    printf 'propio: %s\n' "$propio"
  fi
  [ -z "$encontrados" ] && return 0
  printf '%s\n' "$encontrados"
  return 1
}

# --- Quién lanzó, arranque y estado de los lanzamientos (DEVKIT-57) ---------
#
# Cada lanzamiento deja en watch.log una línea con forma fija:
#   <fecha> <id> lanzando (origen=<origen>) modelo=<alias> esfuerzo=<x> ronda=<n>: "<prompt>" log=<log>
# donde <id> es el nombre del log sin `.log` (`task-start-3`,
# `pr-review-41-4391e46`). La escriben este script, antes del `nohup`, y
# `run_skill` en watch.sh, antes de tomar el candado (ambos resuelven modelo y
# ronda antes de escribir la línea, DEVKIT-81). `--estado` parte de esas
# líneas y no de los procesos: un lanzamiento existe desde que se pidió, no
# desde que su `claude -p` aparece en `ps`. `lanzamientos()` también acepta el
# formato viejo sin esos tres campos (un `watch.sh` en memoria, sin
# `recreate`, todavía puede escribirlo).

# DEVKIT_SKILL de un PID vivo, leído de su entorno real en
# <DEVKIT_PROC_DIR>/<pid>/environ (DEVKIT-247, H1): desde que `run_claude`
# pasa el prompt por stdin, ese `claude -p` ya no trae "-p /<skill>" en `ps`,
# así que `origen_de` y `propio_de` ya no pueden sacar la skill del
# argumento. El valor sigue disponible porque `run_claude` lo exporta al
# lanzar (`extra[]`, `DEVKIT_SKILL=$skill`) y todo hijo de ese proceso lo
# hereda. DEVKIT_PROC_DIR (por defecto `/proc`) se lee en cada llamada, igual
# que DEVKIT_ORIGEN en `origen_lanzamiento`, y no en una variable resuelta al
# arrancar el script como PS_BIN: así se prueba con un árbol de archivos fijo
# sin relanzar el script en un subproceso. Sale 1 sin imprimir nada si el PID
# ya no existe, no es legible (otro usuario, permisos) o nunca tuvo esa
# variable.
skill_de_entorno() {  # skill_de_entorno <pid>
  local pid=$1 proc_dir="${DEVKIT_PROC_DIR:-/proc}" skill
  [ -r "$proc_dir/$pid/environ" ] || return 1
  skill=$(tr '\0' '\n' <"$proc_dir/$pid/environ" 2>/dev/null | sed -n 's/^DEVKIT_SKILL=//p' | head -1)
  [ -n "$skill" ] || return 1
  printf '%s' "$skill"
}

# Origen de un lanzamiento: `humano`, `bucle`, `task-close` o la skill que lo
# pidió (`epic-plan`). Quien llama puede declararlo con DEVKIT_ORIGEN:
# watch.sh pone `bucle` y task-close.sh pone `task-close`. Si no viene, se
# busca entre los ancestros el primer `claude -p`: epic-plan llama a
# devkit-run desde su herramienta Bash, así que su `claude -p` es ancestro.
# Sin ninguno de los dos, lo lanzó un humano desde la terminal.
#
# La skill de ese ancestro sale primero del argumento clásico "-p /<skill>"
# -formato viejo, todavía posible en medio de un `devkit recreate` a mitad de
# camino- y, si no aparece, de `skill_de_entorno` (DEVKIT-247, H1): el
# `claude -p --model ...` real de hoy no trae la skill en `ps`, solo en su
# entorno.
#
# Filtrado puro, como filtrar_agentes: lee "<pid> <args>" de los ancestros,
# del más cercano al más lejano.
origen_de() {
  local pid args skill
  while read -r pid args; do
    case "$args" in *devkit-run.sh*) continue ;; *claude*) ;; *) continue ;; esac
    skill=$(printf '%s' "$args" | grep -oE '(^| )-p /[a-zA-Z-]+' | head -1 | sed -E 's#.*-p /##')
    [ -n "$skill" ] || skill=$(skill_de_entorno "$pid")
    if [ -n "$skill" ]; then
      printf '%s' "$skill"
      return 0
    fi
  done
  printf 'humano'
}

origen_lanzamiento() {
  if [ -n "${DEVKIT_ORIGEN:-}" ]; then
    printf '%s' "$DEVKIT_ORIGEN"
    return 0
  fi
  local pid
  for pid in $(ancestros_propios); do
    printf '%s %s\n' "$pid" "$(ps -o args= -p "$pid" -ww 2>/dev/null)"
  done | origen_de
}

# Antes de lanzar: ¿ya hay un worker o un `claude -p` de este mismo prompt
# vivo o esperando el candado? Sin esto, un falso "no arrancó" (ver el
# comentario junto a PS_BIN) llevó al humano a relanzar tres veces la misma
# card el 2026-09-17 sin saber que el lanzamiento anterior seguía vivo: la
# reanudación quedó esperando el candado detrás de la primera. Puro: lee
# "<pid> <args>" por línea de stdin, igual que filtrar_agentes.
lanzamiento_duplicado() {  # lanzamiento_duplicado <prompt>
  local prompt=$1 pid args
  while read -r pid args; do
    [ -n "$pid" ] || continue
    case "$args" in
      *"--worker $prompt "*) printf '%s\n' "$pid"; return 0 ;;
    esac
    case "$args" in *devkit-run.sh*) continue ;; esac
    case "$args" in
      # DEVKIT-247: `run_claude` ya no pasa el prompt como argumento (ARG_MAX),
      # así que un `claude -p` real lanzado por el bucle (`--sync`, sin
      # `--worker` de por medio: pr-review/task-fix/task-document) ya no trae
      # texto que comparar contra `$prompt` -este patrón solo sigue
      # encontrando un proceso viejo que todavía lo trajera en `ps` (una
      # versión anterior del binario, en medio de un `devkit recreate`)-. No
      # alcanza con relajarlo a "cualquier `claude -p --model ...` vivo": un
      # `epic-plan` (o cualquier skill que encadene otra, DEVKIT-50) sigue
      # vivo en `ps` mientras su propia llamada a `dk task-start` corre como
      # hijo, y ese match genérico confundía esa llamada legítima con un
      # duplicado de sí misma. Sin esta detección puntual, `skill.lock` sigue
      # siendo la barrera real -un lanzamiento manual duplicado por esta vía
      # espera el candado en vez de avisar antes-, se pierde el aviso
      # temprano, no la exclusión mutua.
      *claude*"-p $prompt "*) printf '%s\n' "$pid"; return 0 ;;
    esac
  done
  return 1
}

# El prompt en una sola línea, sin comillas y corto: un task-fix con el
# comentario del humano trae saltos de línea que romperían la forma fija.
prompt_en_linea() {  # prompt_en_linea <prompt>
  local p
  p=$(printf '%s' "$1" | tr '\n"' '  ')
  printf '%s' "${p:0:120}"
}

# Última línea de <log>, para el DETALLE de una fila `error` en la tabla de
# `--estado`/`--tablero` (DEVKIT-247): antes de esto, un corte que ni siquiera
# alcanzó a producir JSON -`env`/`claude` muriendo con "Argument list too
# long", por ejemplo- solo mostraba "murió sin resumen" o el `rc`, sin decir
# nada del motivo real. Sin tabs ni saltos de línea, que romperían el TSV de
# `estado_filas`, y recortada, igual que `prompt_en_linea`. Se corta por
# caracteres en bash (H6 de pr-review en el PR #135), no con `cut -c1-160`:
# `cut -c` de GNU coreutils corta por bytes, y un mensaje de `dk:` con
# acentos quedaría partido a mitad de un carácter UTF-8 (mismo motivo que
# describe watch.sh:798-800 sobre `prompt_en_linea`).
ultima_linea_log() {  # ultima_linea_log <log>
  local linea
  linea=$(tail -n1 "$1" 2>/dev/null | tr '\t\n' '  ' | sed -E 's/[[:space:]]+$//')
  printf '%s' "${linea:0:160}"
}

# Identidad de un lanzamiento: la skill y su primer argumento (Clave o número
# de PR), sin el resto (DEVKIT-97). Desde DEVKIT-90, `--worker` arma
# `prompt_pleno` para task-start con el volcado de la card bajo "## Card" y
# eso -no el prompt corto- es lo que llega al `claude -p` real, así que
# aparece entero en `ps`; la línea "lanzando" en cambio solo guarda el
# prompt corto. Comparar por el texto completo (incluso recortado a 120
# caracteres por `prompt_en_linea`, que en un prompt de miles de caracteres
# solo alcanza a cubrir el volcado de la card, nunca el prompt corto que
# quedó al principio) daba una fila `sin registro` falsa para el propio
# `task-start` y un DETALLE con la card entera. `ps` aplana los saltos de
# línea de un argumento a espacios (confirmado: dos saltos seguidos quedan
# como dos espacios seguidos), así que ni siquiera hay un salto de línea real
# del que cortar; comparar por skill+primer argumento es la única forma
# estable de identificar el mismo lanzamiento en la línea del log y en `ps`.
identidad_prompt() {  # identidad_prompt <prompt>
  printf '%s' "$1" | awk '{print $1, $2}' | sed -E 's/[[:space:]]+$//'
}

linea_lanzando() {  # linea_lanzando <id> <origen> <prompt> <log> <modelo> <esfuerzo> <ronda>
  printf '%s %s lanzando (origen=%s) modelo=%s esfuerzo=%s ronda=%s: "%s" log=%s\n' \
    "$(date +%FT%T%:z)" "$1" "$2" "${5:--}" "${6:--}" "${7:--}" "$(prompt_en_linea "$3")" "$4"
}

# Espera el marcador de fin de arranque. Sin él, el contenedor todavía está
# leyendo secretos o clonando, y un `claude -p` lanzado en ese rato puede
# morir sin token ni rastro: el caso de origen de DEVKIT-57.
esperar_arranque() {  # esperar_arranque <prompt>
  [ -e "$READY_FILE" ] && return 0
  local t=0
  printf 'dk: esperando a que termine el arranque del contenedor' >&2
  while [ ! -e "$READY_FILE" ] && [ "$t" -lt "$READY_TIMEOUT" ]; do
    sleep 1
    t=$((t + 1))
    printf '.' >&2
  done
  printf '\n' >&2
  [ -e "$READY_FILE" ] && return 0
  printf 'dk: el arranque del contenedor no terminó en %ss (falta %s); no se lanza "%s".\n' \
    "$READY_TIMEOUT" "$READY_FILE" "$1" >&2
  printf 'Mira qué pasó con `devkit logs <proyecto>` desde el host y vuelve a lanzar cuando termine.\n' >&2
  printf '%s devkit-run "%s" ALARMA: arranque del contenedor sin terminar tras %ss; no se lanza\n' \
    "$(date +%FT%T%:z)" "$(prompt_en_linea "$1")" "$READY_TIMEOUT" >> "$WATCH_LOG" 2>/dev/null
  return 1
}

# DEVKIT-576: el Bash de una skill no trae CLAUDE_CODE_OAUTH_TOKEN -Claude Code
# no se la entrega a sus herramientas-. Un `claude -p` lanzado desde ahí nace sin
# credencial, falla al autenticarse y pasa por una sesión caducada. Si el
# contenedor tiene el secreto no se lanza nada: el bucle sí trae la variable.
# `-s` mira el tamaño del secreto, no lo lee. Sin secreto (un contenedor que
# entra con /login) no hay corte. Devuelve 0 si cortó.
cortar_sin_credencial() {  # cortar_sin_credencial <prompt>
  [ -z "${CLAUDE_CODE_OAUTH_TOKEN:-}" ] && [ -s "$RUN_DIR/claude_oauth_token" ] || return 1
  local prompt motivo
  prompt=$(prompt_en_linea "$1")
  motivo='este shell no trae CLAUDE_CODE_OAUTH_TOKEN (el Bash de una skill no la recibe); la card queda como está y la toma el bucle (a mano: `devkit shell`)'
  printf 'dk: "%s" no lanzó: %s\n' "$prompt" "$motivo" >&2
  printf '%s devkit-run "%s" no lanzó: %s\n' "$(date +%FT%T%:z)" "$prompt" "$motivo" >>"$WATCH_LOG" 2>/dev/null
  return 0
}

# Ampliación de DEVKIT-63: en modo dev, `devkit-run` lee `roles.toml` y este
# mismo archivo del workspace en el instante del lanzamiento, no de la imagen.
# Tras el merge de DEVKIT-61 (22:19 del 2026-09-16) el workspace seguía en el
# `main` que había clonado el `recreate` anterior -la Limpieza local de
# `task-close.sh` no lo actualizó, ver el comentario junto a `no_limpia` en
# task-close.sh-, y un lanzamiento manual a las 22:50 salió sin la escalera de
# modelos aunque `origin/main` ya la tenía. Este aviso no arregla eso: solo lo
# hace observable antes de resolver el modelo, cuando todavía se puede parar.
avisar_atras_de_origin() {  # avisar_atras_de_origin <prompt>
  local atras
  if ! timeout 5 git -C "$WS" fetch -q origin main 2>/dev/null; then
    printf 'dk: no se pudo comprobar si el workspace está detrás de origin/main (git fetch falló).\n' >&2
    return 0
  fi
  atras=$(git -C "$WS" rev-list --count main..origin/main 2>/dev/null) || return 0
  case "$atras" in ''|0) return 0 ;; esac
  printf 'dk: el workspace está %s commit(s) detrás de origin/main; puede estar lanzando con código viejo (git switch main && git pull --ff-only).\n' \
    "$atras" >&2
  printf '%s devkit-run "%s" ALARMA: workspace %s commit(s) detrás de origin/main; puede lanzar con código viejo\n' \
    "$(date +%FT%T%:z)" "$(prompt_en_linea "$1")" "$atras" >> "$WATCH_LOG" 2>/dev/null
}

# El `claude -p` del worker recién lanzado, entre sus descendientes: no el
# primer proceso del sistema cuyo prompt coincida (DEVKIT-79). Evidencia del
# 2026-09-17: con dos lanzamientos vivos del mismo prompt -uno esperando el
# candado, otro corriendo de verdad- `confirmar_arranque` tomaba el `claude
# -p` del lanzamiento anterior porque `ps` lo listaba primero, y reportaba
# como "arrancó" el proceso equivocado. Puro: lee "<pid> <ppid> <args>" por
# línea de stdin y recorre el árbol de procesos desde <raíz> en anchura.
claude_descendiente() {  # claude_descendiente <raíz> <prompt>
  local raiz=$1 prompt=$2
  local -A hijos_de args_de vistos
  local pid ppid args hijo
  while read -r pid ppid args; do
    [ -n "$pid" ] || continue
    hijos_de[$ppid]="${hijos_de[$ppid]:-} $pid"
    args_de[$pid]=$args
  done
  local -a cola=("$raiz")
  local i=0
  while [ "$i" -lt "${#cola[@]}" ]; do
    pid=${cola[$i]}
    i=$((i + 1))
    [ -z "${vistos[$pid]:-}" ] || continue
    vistos[$pid]=1
    args=${args_de[$pid]:-}
    case "$args" in
      *devkit-run.sh*) ;;
      # DEVKIT-247: mismo motivo que en `lanzamiento_duplicado`. Acá alcanza
      # con el patrón genérico sin comparar `$prompt`: la búsqueda ya está
      # acotada a los descendientes de <raíz> -el worker que este mismo
      # `confirmar_arranque` acaba de lanzar-, así que no hay otro `claude -p`
      # con el que confundirse.
      *claude*" -p --model "*) printf '%s\n' "$pid"; return 0 ;;
      *claude*"-p $prompt "*) printf '%s\n' "$pid"; return 0 ;;
    esac
    for hijo in ${hijos_de[$pid]:-}; do
      cola+=("$hijo")
    done
  done
  return 1
}

# Confirma que el lanzamiento en segundo plano arrancó. Espera hasta
# ARRANQUE_ESPERA segundos mirando al worker; si sigue vivo, arrancó (corre
# su `claude -p` o espera el candado). Si murió, solo vale como arranque si
# dejó su resumen "terminado" en watch.log: una skill muy corta. En otro
# caso imprime el final del log y las alarmas, y devuelve falso.
# Devuelve 0 si arrancó (o terminó de verdad), 2 si task-begin.sh la cortó
# antes de `claude -p` ("no lanzó", H8 del informe sobre el PR #64 de
# DEVKIT-90) y 1 en cualquier otro caso de no arranque.
confirmar_arranque() {  # confirmar_arranque <pid del worker> <prompt> <log>
  local pid=$1 prompt=$2 logf=$3 id t=0 pasos claude_pid alarmas cierre motivo_no_lanzo
  id=$(basename "$logf" .log)
  pasos=$((ARRANQUE_ESPERA * 5))
  while [ "$t" -lt "$pasos" ] && kill -0 "$pid" 2>/dev/null; do
    sleep 0.2
    t=$((t + 1))
  done
  if kill -0 "$pid" 2>/dev/null; then
    claude_pid=$("$PS_BIN" -eo pid=,ppid=,args= -ww 2>/dev/null | claude_descendiente "$pid" "$prompt")
    if [ -n "$claude_pid" ]; then
      echo "arrancó: claude -p vivo (pid $claude_pid)"
    else
      echo "arrancó: el worker (pid $pid) espera el candado; síguelo con dk --estado"
    fi
    return 0
  fi
  cierre=$(grep -F "terminado [$id]:" "$WATCH_LOG" 2>/dev/null | tail -1)
  if [ -n "$cierre" ]; then
    case "$cierre" in
      *"no lanzó: "*)
        motivo_no_lanzo=${cierre#*no lanzó: }
        printf 'dk: "%s" no lanzó: %s\n' "$prompt" "$motivo_no_lanzo" >&2
        return 2
        ;;
    esac
    echo "arrancó y ya terminó; resumen en $WATCH_LOG"
    return 0
  fi
  # DEVKIT-388: con la credencial vencida `claude -p` muere en milisegundos;
  # no es un worker que no arrancó, y la causa se dice tal cual.
  if grep -qF "[$id]: $SESION_AVISO" "$WATCH_LOG" 2>/dev/null; then
    printf 'dk: "%s" no lanzó: %s\n' "$prompt" "$SESION_AVISO" >&2
    return 2
  fi
  {
    printf 'dk: "%s" no arrancó: el worker murió en sus primeros %ss sin terminar.\n' "$prompt" "$ARRANQUE_ESPERA"
    printf 'Últimas líneas de %s:\n' "$logf"
    if [ -s "$logf" ]; then
      tail -n 20 "$logf" | sed 's/^/  /'
    else
      echo "  (log vacío: claude -p no llegó a escribir)"
    fi
    alarmas=$(grep -F "\"$(prompt_en_linea "$prompt")\"" "$WATCH_LOG" 2>/dev/null | grep 'ALARMA' | tail -3)
    if [ -n "$alarmas" ]; then
      echo "Alarmas en $WATCH_LOG:"
      printf '%s\n' "$alarmas" | sed 's/^/  /'
    fi
  } >&2
  # H5 de pr-review (DEVKIT-65): sin Notion conectada, `alarma_sin_notion` (en
  # `run_claude`) ya dejó la alarma específica del caso; sin este `if`, esto
  # sumaba una segunda "ALARMA: no arrancó" genérica y menos precisa por el
  # mismo evento (rc=67, candado ya liberado).
  if ! grep -qE "falló \(rc=67\) \[$id\]:" "$WATCH_LOG" 2>/dev/null; then
    printf '%s devkit-run "%s" ALARMA: no arrancó; el worker murió en %ss sin resumen [%s]\n' \
      "$(date +%FT%T%:z)" "$(prompt_en_linea "$prompt")" "$ARRANQUE_ESPERA" "$id" >> "$WATCH_LOG" 2>/dev/null
  fi
  return 1
}

# Lanzamientos registrados en watch.log, uno por línea "lanzando", en TSV:
# <n.º de línea> <fecha> <id> <origen> <prompt> <log> <modelo> <esfuerzo> <ronda>.
# `[[ =~ ]]` en vez de `sed -E` con grupos de captura: la línea nueva tiene
# más de 9 grupos y `sed` no los referencia todos (\1-\9 nada más), así que
# se recorre el archivo a mano con `BASH_REMATCH`, sin ese límite. El grupo
# modelo/esfuerzo/ronda es opcional: una línea vieja (DEVKIT-81) cae en las
# ramas `${BASH_REMATCH[n]:--}`.
# DEVKIT-81 H6: `grep -nF` filtra primero -recorre el archivo entero una sola
# vez, en C- y deja para el `while`/`BASH_REMATCH` (bash puro, mucho más
# lento por línea) solo las líneas "lanzando", casi siempre una fracción
# chica del log. Sin este filtro, `agentes_en_curso_rapido` -que llama a
# `lanzamientos` en cada prompt del shell, con el presupuesto de 50 ms de
# `prompt-status.sh`- tardaba cerca de 1 s con un watch.log de 20 000 líneas.
lanzamientos() {  # lanzamientos <watch.log>
  [ -f "$1" ] || return 0
  local ln resto
  local re='^([^ ]+) ([^ ]+) lanzando \(origen=([^)]*)\)( modelo=([^ ]+) esfuerzo=([^ ]+) ronda=([^:]+))?: "(.*)" log=([^ ]+)$'
  while IFS=: read -r ln resto; do
    [[ $resto =~ $re ]] || continue
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$ln" "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" \
      "${BASH_REMATCH[3]}" "${BASH_REMATCH[8]}" "${BASH_REMATCH[9]}" \
      "${BASH_REMATCH[5]:--}" "${BASH_REMATCH[6]:--}" "${BASH_REMATCH[7]:--}"
  done < <(grep -nF ' lanzando (origen=' "$1")
}

hace() {  # hace <segundos>
  local s=$1
  [ "$s" -ge 0 ] 2>/dev/null || s=0
  if [ "$s" -lt 60 ]; then printf '%ss' "$s"
  elif [ "$s" -lt 3600 ]; then printf '%sm' "$((s / 60))"
  elif [ "$s" -lt 86400 ]; then printf '%sh%02dm' "$((s / 3600))" "$((s % 3600 / 60))"
  else printf '%sd' "$((s / 86400))"
  fi
}

# Una fila TSV por lanzamiento: skill, card, origen, hace cuánto, estado,
# detalle, modelo (DEVKIT-81, columna `modelo/esfuerzo rN`), duración y turnos
# (DEVKIT-107, al final para no correr la posición de los campos de arriba,
# que ya leen otras funciones por índice). Estados:
#   en curso    sin resumen, y su proceso vive, o se lanzó hace menos de
#               ESTADO_GRACIA segundos, o espera el candado; si ya pasó
#               SKILL_TIMEOUT sin resumen, el detalle suma "lento"
#   terminó     resumen "terminado"
#   error       resumen con rc distinto de cero, o log escrito sin resumen
#               y sin proceso (murió a medias)
#   bloqueada   terminó o falló, y task-block.sh bloqueó su card después de
#               lanzarlo; el detalle es el motivo
#   no arrancó  sin resumen, sin proceso y sin log pasado el margen, o
#               marcado así por confirmar_arranque
#   no lanzó    review-prep.sh (pr-review) o task-begin.sh (task-start) cortó
#               con rc=3 antes de cualquier `claude -p` real -"nada que
#               revisar" no es un error-; el detalle es el motivo, la única
#               línea de su log (DEVKIT-107)
#   sin registro  el ejecutable real de $CLAUDE_BIN, vivo en `ps` con `-p`,
#               sin ninguna línea "lanzando" que lo explique (regla sin
#               excepción de DEVKIT-81); un binario distinto -los dobles de
#               `--test`/`watch-test.sh`, por ejemplo- no cuenta (DEVKIT-253).
#               El detalle trae el ejecutable y el pid; ver `filas_sin_registro`
# Lee `ps` de PS_BIN y la hora de <ahora>, para probarlo con datos fijos.
estado_filas() {  # estado_filas <watch.log> <ahora epoch>
  local wlog=$1 ahora=$2 procesos candado=libre
  procesos=$("$PS_BIN" -eo pid=,args= -ww 2>/dev/null)
  # Lectura, no escritura: abrir el candado con `>` le cambiaría el mtime,
  # que watch.sh usa como señal de actividad para la alarma de rama huérfana.
  if [ -e "$LOCK" ] && exec 7<"$LOCK"; then
    flock -n 7 || candado=ocupado
    exec 7<&-
  fi
  local ln ts id origen prompt logf modelo esfuerzo ronda skill arg clave t0 edad resto fin estado detalle bloqueo modelo_col resto_bloqueo fin_ln
  local duracion_col dur_seg turnos_usados turnos_col presupuesto pr
  local short_pr decision_ln decision numpr
  # Todos los prompts lanzados alguna vez, no solo los ESTADO_FILAS visibles
  # en la tabla: un `claude -p` lanzado antes de esa cola, y todavía vivo, no
  # debe salir como `sin registro` (DEVKIT-81 H2). Una sola lectura de
  # `lanzamientos` para no duplicar el costo del recorrido de watch.log.
  local full_lanz
  full_lanz=$(lanzamientos "$wlog")
  local -a prompts_vistos=()
  # Solo los lanzamientos sin resumen final (DEVKIT-81 H11): uno que ya
  # terminó, falló o no arrancó no puede explicar un `claude -p` vivo, así
  # que compararlo daba un falso "registrado" cuando el prompt se repite en
  # un lanzamiento posterior (por ejemplo, el mismo PR revisado dos veces).
  while IFS=$'\t' read -r ln _ id _ p _ _ _ _; do
    [ -n "$p" ] || continue
    if ! tail -n +"$((ln + 1))" "$wlog" | grep -q -E \
        "^[^ ]+ ($id (terminado|no lanzó): |ALARMA: $id terminó con error \(rc=[0-9]+\)|devkit-run \".*\" (terminado|falló \(rc=[0-9]+\)) \[$id\]:|devkit-run \".*\" ALARMA: no arrancó.*\[$id\]\$)"; then
      prompts_vistos+=("$p")
    fi
  done <<<"$full_lanz"
  while IFS=$'\t' read -r ln ts id origen prompt logf modelo esfuerzo ronda <&3; do
    skill=${prompt%% *}
    skill=${skill#/}
    arg=$(printf '%s' "$prompt" | awk '{print $2}')
    clave=$(printf '%s' "$prompt" | grep -oE '[A-Z][A-Z0-9]+-[0-9]+' | head -1)
    # pr-review recibe el número de PR, no la Clave: se toma de la línea
    # "PR #<n> (<Clave>)" que el bucle escribe antes de lanzarlo.
    if [ -z "$clave" ] && [ -n "$arg" ]; then
      clave=$(head -n "$ln" "$wlog" | grep -oE "PR #$arg \([A-Z][A-Z0-9]+-[0-9]+\)" | tail -1 \
        | grep -oE '[A-Z][A-Z0-9]+-[0-9]+')
    fi
    # Columna PR (DEVKIT-134): el enlace completo, o "-" sin PR asociado.
    pr=$(url_de_pr "$(pr_de_lanzamiento "$skill" "$arg" "$id")")
    t0=$(date -d "$ts" +%s 2>/dev/null || echo "$ahora")
    edad=$((ahora - t0))
    resto=$(tail -n +"$((ln + 1))" "$wlog")
    fin=$(printf '%s\n' "$resto" | grep -m1 -E \
      "^[^ ]+ ($id (terminado|no lanzó): |ALARMA: $id terminó con error \(rc=[0-9]+\)|devkit-run \".*\" (terminado|falló \(rc=[0-9]+\)) \[$id\]:|devkit-run \".*\" ALARMA: no arrancó.*\[$id\]$)")
    estado="" detalle="" fin_ln=""
    if [ -n "$fin" ]; then
      case "$fin" in
        *"ALARMA: no arrancó"*) estado="no arrancó"; detalle="el worker murió al arrancar; ver $logf" ;;
        # DEVKIT-107: review-prep.sh (rc=3, "nada que revisar") corta antes de
        # cualquier `claude -p` real, en el bucle (`run_skill` en watch.sh,
        # "$id no lanzó: ...") y en `--worker` (task-begin.sh, "... terminado
        # [$id]: no lanzó: ..."). Ninguno de los dos casos es un error: el
        # motivo, la única línea de $logf, va tal cual al detalle.
        *" no lanzó: "*)
          estado="no lanzó"
          detalle=${fin#*no lanzó: }
          ;;
        *"terminó con error"*|*"falló (rc="*)
          estado=error
          # DEVKIT-185: una skill matada por tope de tiempo también cae acá
          # (rc distinto de cero, línea de cierre normal), pero con un
          # detalle propio -"tope de tiempo"-, no el rc del SIGTERM/SIGKILL,
          # que no dice nada por sí solo. `linea_fin`/`log` en ambos scripts
          # dejan esa cuña dentro de la misma línea de cierre.
          if [[ $fin == *"): $SESION_AVISO"* || $fin == *"]: $SESION_AVISO"* ]]; then
            detalle="$SESION_AVISO; ver $logf"
          elif printf '%s' "$fin" | grep -q "tope de tiempo"; then
            detalle="tope de tiempo; ver $logf"
          else
            detalle="$(printf '%s' "$fin" | grep -oE 'rc=[0-9]+' | head -1): $(ultima_linea_log "$logf"); ver $logf"
          fi
          ;;
        *) estado=terminó ;;
      esac
    elif grep -qF -- "$logf" <<<"$procesos" \
         || { [ "$origen" = bucle ] && grep -qF -- "--sync /$skill $arg" <<<"$procesos"; }; then
      estado="en curso"
      # Misma alarma que watch_long_running en watch.sh (SKILL_TIMEOUT):
      # visible en la tabla, no solo en watch.log.
      [ "$edad" -lt "$SKILL_TIMEOUT" ] || detalle="lento"
    elif [ "$edad" -lt "$ESTADO_GRACIA" ]; then
      estado="en curso"; detalle="arrancando"
    elif [ "$candado" = ocupado ] && printf '%s\n' "$resto" | grep -qE "^[^ ]+ $id espera: "; then
      estado="en curso"; detalle="espera el candado"
    elif [ -s "$logf" ]; then
      estado=error; detalle="murió sin resumen: $(ultima_linea_log "$logf"); ver $logf"
    else
      estado="no arrancó"; detalle="sin proceso, log ni resumen tras $(hace "$edad")"
    fi
    # Bloqueo de la card después del lanzamiento y antes de que otro
    # lanzamiento de la misma card tome el relevo. La Clave va seguida de un
    # espacio o de la comilla final del prompt: así DEVKIT-57 no pasa por
    # DEVKIT-5.
    if [ -n "$clave" ] && [ "$estado" != "en curso" ]; then
      # El bloqueo solo puede ser de ESTE lanzamiento si ocurrió antes de su
      # propia línea de resolución ($fin, DEVKIT-97 ampliación del 19:07):
      # ESTADO describe solo el lanzamiento, y un bloqueo posterior a su
      # cierre es de otra corrida de la misma card (un task-fix bloqueado por
      # una pregunta abierta mucho después de que un pr-review ya había
      # terminado bien, por ejemplo), no de esta fila -aunque nada más vuelva
      # a mencionar la Clave entre medio para activar el corte de más abajo.
      resto_bloqueo=$resto
      fin_ln=""
      if [ -n "$fin" ]; then
        fin_ln=$(printf '%s\n' "$resto" | grep -nF -m1 -- "$fin" | cut -d: -f1)
        [ -n "$fin_ln" ] && resto_bloqueo=$(printf '%s\n' "$resto" | head -n "$((fin_ln - 1))")
      fi
      bloqueo=$(printf '%s\n' "$resto_bloqueo" | awk -v c="$clave" '
        / lanzando \(origen=/ && index($0, "\"/") && (index($0, " " c " ") || index($0, " " c "\"")) { exit }
        index($0, " task-block.sh " c " Bloqueada") { print; exit }')
      # DEVKIT-97 H3: block_pr en watch.sh (tres ciclos sin OK, task-fix vacío
      # dos veces) siempre bloquea DESPUÉS del `terminado` del lanzamiento que
      # cortó -el corte de arriba, pensado para un task-block.sh corrido a
      # mano mucho más tarde sobre la misma card, también se comía este caso
      # legítimo. Se distingue por su propia línea "PR #N (Clave) ...:
      # bloqueando con task-block.sh", que precede a la de "Bloqueada" sin
      # nada más entre medio (un `gh pr comment` no escribe en watch.log): si
      # aparece después de $fin y antes de cualquier lanzamiento nuevo de esta
      # Clave, el bloqueo es de esta fila.
      if [ -z "$bloqueo" ] && [ -n "${fin_ln:-}" ]; then
        # DEVKIT-248 H1: pr-review se relanza como "/pr-review $arg", sin la
        # Clave, así que el corte de arriba no lo ve. Un relanzamiento de
        # pr-review sobre este mismo PR también cierra la ventana: lo que
        # bloquee después es del informe nuevo, no de esta fila.
        bloqueo=$(printf '%s\n' "$resto" | tail -n "+$((fin_ln + 1))" | awk -v c="$clave" -v n="$arg" '
          / lanzando \(origen=/ && index($0, "\"/") && (index($0, " " c " ") || index($0, " " c "\"")) { exit }
          $0 ~ ("^[^ ]+ pr-review-" n "-[^ ]+ lanzando \\(origen=") { exit }
          /: bloqueando con task-block\.sh$/ && index($0, "(" c ")") { marcado=1; next }
          marcado && index($0, " task-block.sh " c " Bloqueada") { print; exit }')
      fi
      if [ -n "$bloqueo" ]; then
        estado=bloqueada
        detalle=$(printf '%s' "$bloqueo" | sed -E 's/^.* task-block\.sh [^ ]+ Bloqueada desde [^:]*: //')
        detalle=${detalle:0:100}
      fi
    fi
    # Respaldo de DEVKIT-77: un `task-start` que "terminó" bien según la
    # línea de resumen, pero dejó su card `En progreso` sin PR y sin
    # bloquear, no es un avance real (DEVKIT-63). Mismo corte por el
    # siguiente lanzamiento de la misma Clave que usa `bloqueo`, para no
    # confundir esta alarma con la de un lanzamiento posterior.
    if [ "$skill" = task-start ] && [ "$estado" = terminó ] && [ -n "$clave" ] \
       && printf '%s\n' "$resto" | awk -v c="$clave" '
            / lanzando \(origen=/ && index($0, "\"/") && (index($0, " " c " ") || index($0, " " c "\"")) { found=0; exit }
            index($0, "ALARMA: terminó sin entregar ni bloquear (" c "):") { found=1; exit }
            END { exit (found ? 0 : 1) }'; then
      estado=error
      detalle="terminó sin entregar ni bloquear; card $clave sigue En progreso"
    fi
    # DEVKIT-132: ESTADO de una fila pr-review terminada muestra el veredicto
    # del bucle -Lista para merge, CAMBIOS o Bloqueada- en vez del genérico
    # "terminó", para no tener que abrir GitHub a ver qué decidió el
    # revisor. Se lee de la primera línea "PR #<num> (<Clave>) ..." que
    # watch.sh escribe después de $fin que sea una de las tres decisiones
    # -no cualquier línea con ese prefijo: `avisar_si_lanzada` (DEVKIT-108,
    # cuando `decide` repite la acción ya lanzada porque GitHub todavía no
    # expone el informe recién publicado) también escribe "PR #<num> (<Clave>)
    # ... ya lanzada para este informe; esperando" con el mismo prefijo, y esa
    # línea no es una decisión (DEVKIT-248). Se saltan esos avisos hasta
    # encontrar la primera decisión real, sin pasar la siguiente línea
    # "lanzando (origen=" de esta misma Clave -mismo corte que usa `bloqueo`
    # más arriba-, porque de ahí en adelante cualquier "PR #<num> (<Clave>)"
    # sería el veredicto de un informe posterior, no de este. Un relanzamiento
    # de pr-review sobre el mismo PR corta igual, aunque su prompt
    # "/pr-review $arg" no lleve la Clave (DEVKIT-248 H1). Por la reacción
    # inmediata de `procesar_pr` (DEVKIT-108), la primera decisión real
    # encontrada así es siempre la que salió de ESTE informe (ver el
    # comentario de `procesar_pr` en watch.sh). Sin ninguna línea así -el
    # bucle no volvió a decidir, o decidió `fix-humano`/`nada`, que no dejan
    # una línea con este prefijo- sigue "terminó". También corre cuando el
    # bloqueo de arriba (DEVKIT-97 H3) ya dejó estado=bloqueada: si esa misma
    # línea de decisión es "bloqueando con task-block.sh", el bloqueo es el
    # veredicto de ESTE informe y pasa a "Bloqueada" (negrita), conservando el
    # detalle con el motivo que el bloque de arriba ya extrajo; si no matchea
    # ninguna decisión, el bloqueo era ajeno y sigue "bloqueada" (sin negrita).
    if [ "$skill" = pr-review ] && { [ "$estado" = terminó ] || [ "$estado" = bloqueada ]; } \
       && [ -n "$arg" ]; then
      short_pr=${id#pr-review-"$arg"-}
      short_pr=${short_pr%-tope}  # el reintento tras el tope (DEVKIT-380)
      decision_ln=${fin_ln:-}
      [ -n "$decision_ln" ] || decision_ln=$(printf '%s\n' "$resto" | grep -nF -m1 -- "$fin" | cut -d: -f1)
      if [ -n "$decision_ln" ]; then
        decision=$(printf '%s\n' "$resto" | tail -n "+$((decision_ln + 1))" | awk -v c="$clave" -v short="$short_pr" -v n="$arg" '
          / lanzando \(origen=/ && index($0, "\"/") && (index($0, " " c " ") || index($0, " " c "\"")) { exit }
          $0 ~ ("^[^ ]+ pr-review-" n "-[^ ]+ lanzando \\(origen=") { exit }
          $0 !~ ("^[^ ]+ PR #" n " \\(") { next }
          index($0, " OK en " short) { print; exit }
          $0 ~ (" CAMBIOS en " short ": lanzando task-fix$") { print; exit }
          $0 ~ ("bloqueando con task-block\\.sh$") { print; exit }
        ')
        case "$decision" in
          *" OK en $short_pr"*) estado="Lista para merge" ;;
          *" CAMBIOS en $short_pr: lanzando task-fix") estado=CAMBIOS ;;
          *"bloqueando con task-block.sh") estado=Bloqueada ;;
        esac
        # DEVKIT-148: "Lista para merge" pasa a "Mergeado" si, después de esa
        # misma línea de decisión, watch.log ya trae la línea que escribe
        # close_pr en watch.sh al lanzar task-close.sh sobre este PR y esta
        # Clave ("PR #<num> mergeado (<Clave>): cerrando con
        # task-close.sh"). Mismo mecanismo que la decisión de arriba: primera
        # línea que coincide tras $fin, sin GitHub ni Notion de por medio.
        if [ "$estado" = "Lista para merge" ] \
           && printf '%s\n' "$resto" | tail -n "+$((decision_ln + 1))" \
                | grep -qF -- "PR #$arg mergeado ($clave):"; then
          estado=Mergeado
        fi
      fi
    fi
    if [ "$modelo" = - ] || [ -z "$modelo" ]; then
      modelo_col=-
    elif [ "$ronda" = - ] || [ -z "$ronda" ]; then
      modelo_col="$modelo/$esfuerzo"
    else
      modelo_col="$modelo/$esfuerzo r$ronda"
    fi
    # DEVKIT-107: DURÓ y TURNOS, tomados de la misma línea de cierre ($fin) que
    # ya resolvió ESTADO/DETALLE arriba. "en curso" no tiene línea de cierre
    # todavía: su duración es el tiempo transcurrido desde "lanzando" (el mismo
    # $edad de HACE, creciendo en cada refresco) y sus turnos, desconocidos,
    # quedan en "-" contra el presupuesto. `presupuesto_de_skill` es la misma
    # función que usa `--costos` para marcar un exceso con "!".
    presupuesto=$(presupuesto_de_skill "$skill")
    if [ "$estado" = "en curso" ]; then
      duracion_col=$(hace "$edad")
      turnos_col="-/${presupuesto:--}"
    else
      dur_seg=$(printf '%s' "$fin" | grep -oE 'duracion=[0-9]+' | head -1 | cut -d= -f2)
      if [ -n "$dur_seg" ]; then duracion_col=$(hace "$dur_seg"); else duracion_col=-; fi
      turnos_usados=$(printf '%s' "$fin" | grep -oE 'turnos=[0-9]+' | head -1 | cut -d= -f2)
      if [ -n "$turnos_usados" ]; then
        if [ -n "$presupuesto" ] && [ "$turnos_usados" -gt "$presupuesto" ] 2>/dev/null; then
          turnos_col="${turnos_usados}/${presupuesto}!"
        else
          turnos_col="${turnos_usados}/${presupuesto:--}"
        fi
      else
        turnos_col="-/${presupuesto:--}"
      fi
    fi
    # DEVKIT-250: un PR draft no es una alarma ni un paso pendiente del
    # ciclo -watch.sh ya no lo toca-, así que pisa cualquier ESTADO/DETALLE
    # calculado arriba (incluido un veredicto CAMBIOS/error que ya no aplica:
    # el bucle no va a actuar sobre él mientras siga en draft). Si el
    # lanzamiento sigue realmente "en curso" (un proceso vivo, lanzado antes
    # de marcarse draft) esa realidad manda y no se toca.
    # DEVKIT-262: un PR en conflicto con main, en cambio, sí es un paso
    # pendiente del ciclo -watch.sh va a lanzar task-fix a mezclar en la
    # próxima vuelta- así que no pisa ESTADO, solo suma "conflicto con main"
    # a DETALLE (ámbar, ver `formatear_fila`): la fila sigue diciendo en qué
    # punto del ciclo está (terminó, Lista para merge, CAMBIOS) y además que
    # el auto-merge no la puede cerrar todavía. Draft manda primero -un draft
    # no se puede mergear de todos modos y GitHub no calcula `mergeable`
    # sobre él-, por eso va en el mismo `if`, como rama alternativa.
    if [ "$estado" != "en curso" ] && [ "$pr" != - ]; then
      numpr=${pr##*/}
      case "$numpr" in
        ''|*[!0-9]*) ;;
        *)
          if pr_es_draft "$numpr"; then
            estado=borrador; detalle=borrador
          elif pr_tiene_conflicto "$numpr"; then
            if [ -z "$detalle" ] || [ "$detalle" = - ]; then
              detalle="conflicto con main"
            else
              detalle="$detalle; conflicto con main"
            fi
          elif [ -e "$SIN_AUTOMERGE_DIR/$numpr" ] && [ "$estado" != Mergeado ]; then
            # DEVKIT-274: nadie lo va a mergear; el ESTADO lo dice (ámbar).
            estado="sin auto-merge"
          fi
          ;;
      esac
    fi
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$skill" "${clave:--}" "$origen" "$(hace "$edad")" "$estado" "${detalle:--}" "$modelo_col" "$duracion_col" "$turnos_col" "$pr"
  done 3< <(if [ -n "$full_lanz" ]; then printf '%s\n' "$full_lanz"; fi | tail -n "$ESTADO_FILAS")
  filas_sin_registro "$procesos" "${prompts_vistos[@]}"
}

# Ruta canónica de un ejecutable, para comparar el mismo binario aunque
# llegue por nombres distintos (DEVKIT-253): un nombre suelto se busca en
# $PATH con `command -v`, igual que haría el propio shell al lanzarlo; una
# ruta ya armada -absoluta o relativa, `./doble` incluido- se resuelve tal
# cual. `readlink -f` destapa symlinks (por ejemplo el `claude` de PATH
# apuntando a la versión real bajo ~/.local/share/claude). Vacío si no existe
# o no se puede resolver: ese resultado nunca compara igual a nada.
resolver_ejecutable() {  # resolver_ejecutable <nombre o ruta>
  local t=$1 real
  case "$t" in
    */*) real=$(readlink -f "$t" 2>/dev/null) ;;
    *) real=$(command -v "$t" 2>/dev/null) && real=$(readlink -f "$real" 2>/dev/null) ;;
  esac
  printf '%s' "$real"
}

# Filas `sin registro` (DEVKIT-81, regla sin excepción): un `claude -p` vivo
# en `ps` cuyo prompt no aparece en ninguna línea "lanzando" reciente. Cubre
# un lanzamiento que devkit-run no vio -un bug, algo lanzado a mano por fuera
# de devkit-run/watch.sh-, para que ningún `claude -p` del contenedor quede
# invisible en `--estado`. La sonda de modelo (`claude -p "ok"`, en
# `modelo_disponible`) y la lectura de cuota (`claude -p "/usage"`, en
# `leer_cuota`) no son skills: se excluyen por su prompt exacto, no porque
# tengan línea "lanzando" -no la tienen, y nunca la tendrán.
filas_sin_registro() {  # filas_sin_registro <procesos ps -eo pid=,args=> [prompt activo]...
  local procesos=$1
  shift
  local -a activos=("$@")
  local -a activos_id=()
  local pid resto prompt prompt_id encontrado a
  # DEVKIT-253: comparar contra el ejecutable real de $CLAUDE_BIN, no contra
  # el texto "claude" -cualquier binario cuyo nombre o ruta lo contenga
  # colaba, incluidos los dobles de `--test`/`watch-test.sh` (`claude-doble`,
  # `claude-lento`, en /tmp) mientras un agente que trabaja sobre el propio
  # devkit corre las pruebas.
  local bin_real
  bin_real=$(resolver_ejecutable "$CLAUDE_BIN")
  for a in "${activos[@]}"; do
    activos_id+=("$(identidad_prompt "$a")")
  done
  while read -r pid resto; do
    [ -n "$pid" ] || continue
    case "$resto" in *" -p "*) ;; *) continue ;; esac
    local sin_prefijo=$resto ejecutable ejecutable_real
    # `timeout N cmd...` (la sonda de modelo y la lectura de cuota) bifurca:
    # el envoltorio queda en su propia fila de `ps` con el número de segundos
    # todavía delante del ejecutable. `env VAR=val cmd` no bifurca -`env`
    # reemplaza su propia imagen con `execve`, así que nunca deja rastro en
    # `ps`-, pero se descarta igual por si alguna vez deja de ser así.
    [[ $sin_prefijo =~ ^timeout\ +[0-9]+\ +(.*)$ ]] && sin_prefijo=${BASH_REMATCH[1]}
    [[ $sin_prefijo =~ ^env\ +(.*)$ ]] && sin_prefijo=${BASH_REMATCH[1]}
    ejecutable=${sin_prefijo%% *}
    [ -n "$ejecutable" ] || continue
    ejecutable_real=$(resolver_ejecutable "$ejecutable")
    [ -n "$bin_real" ] && [ "$ejecutable_real" = "$bin_real" ] || continue
    case "$resto" in
      *" -p --model "*)
        # DEVKIT-247: el prompt viaja por stdin, no por argv, así que `ps` ya
        # no trae texto del que sacar una identidad que comparar contra
        # `activos_id`. `skill.lock` nunca deja correr más de un `claude -p`
        # real a la vez: si hay al menos un lanzamiento todavía sin resumen
        # (`activos`), este `pid` es ese -aunque, con más de uno en la lista,
        # no se pueda decir cuál-. Sin ningún lanzamiento que lo explique,
        # sigue siendo `sin registro`: no se pierde el caso real de DEVKIT-81,
        # un `claude -p` corrido por fuera de devkit-run.sh/watch.sh.
        [ "${#activos[@]}" -gt 0 ] && continue
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' - - - - "sin registro" \
          "$ejecutable -p vivo (pid $pid) sin línea lanzando (prompt por stdin)" - - - -
        continue
        ;;
    esac
    prompt=${resto#*" -p "}
    # Lo que llega aquí ya no es un `run_claude` real (ese va por el `case`
    # de arriba, sin prompt en argv, DEVKIT-247): son las dos sondas que
    # siguen pasando un texto corto y fijo directo como argumento
    # (`modelo_disponible` con "ok", `leer_cuota` con "/usage"), o un
    # `claude -p` de una versión anterior del binario todavía vivo en medio
    # de un `devkit recreate`. `modelo_disponible` pone `--model` justo
    # después del prompt: cortar ahí, no en el primer " --", evita partir un
    # comentario humano que trae sus propias banderas (DEVKIT-81 H10).
    # `leer_cuota` no lleva `--model`, así que se cae al corte por el primer
    # " --" de siempre.
    case "$prompt" in
      *" --model "*) prompt=${prompt% --model *} ;;
      *) prompt=${prompt%% --*} ;;
    esac
    case "$prompt" in ok|/usage) continue ;; esac
    # Comparar por identidad (skill + primer argumento, DEVKIT-97), no por el
    # texto completo: la línea "lanzando" solo guarda el prompt corto, pero
    # `ps` trae el volcado de la card que `--worker` le agrega a task-start
    # (ver `identidad_prompt`). Un `prompt_norm` recortado a 120 caracteres
    # del texto completo no comparte prefijo útil con el prompt corto cuando
    # ese volcado es más largo que eso.
    prompt_id=$(identidad_prompt "$prompt")
    encontrado=0
    for a in "${activos_id[@]}"; do
      [ "$prompt_id" = "$a" ] && { encontrado=1; break; }
    done
    [ "$encontrado" = 1 ] && continue
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' - - - - "sin registro" "$ejecutable -p vivo (pid $pid) sin línea lanzando: $(prompt_en_linea "$prompt")" - - - -
  done <<<"$procesos"
}

# Conteo rápido de "en curso" para el segmento `agentes:<a>` del prompt
# (DEVKIT-63): mismo criterio que `estado_filas`, en una sola pasada del log
# y con bash builtins en vez de un `grep`/`date`/`tail` por fila -con unos 15
# lanzamientos, `estado_filas` completo mide sobre 90 ms (`starship timings`),
# muy por encima del presupuesto de 50 ms por módulo del prompt. La única
# diferencia a propósito: un `--sync` anidado del bucle (un `claude -p`
# lanzado dentro de otro, caso raro) cuenta como "en curso" recién cuando
# aparece en `ps` con la ruta de su log, no antes; `estado_filas` también lo
# detecta por su patrón `--sync /<skill> <arg>` en la lista de procesos. Ver
# la entrada de Documentación "Arquitectura del devkit" (Notion), sección 4.4.
agentes_en_curso_rapido() {  # agentes_en_curso_rapido <watch.log> <ahora epoch>
  local wlog=$1 ahora=$2 procesos lanz ids candado=libre en_curso=0
  local -A done_ids
  procesos=$("$PS_BIN" -eo args= -ww 2>/dev/null)
  lanz=$(lanzamientos "$wlog" | tail -n "$ESTADO_FILAS")
  [ -n "$lanz" ] || { echo 0; return 0; }
  ids=$(printf '%s\n' "$lanz" | cut -f3 | paste -sd'|' -)
  if [ -n "$ids" ]; then
    while IFS= read -r d; do [ -n "$d" ] && done_ids[$d]=1; done < <(
      grep -oE "($ids) (terminado|no lanzó): |ALARMA: ($ids) terminó con error \(rc=[0-9]+\)|devkit-run \".*\" (terminado|falló \(rc=[0-9]+\)) \[($ids)\]:|devkit-run \".*\" ALARMA: no arrancó.*\[($ids)\]\$" \
        "$wlog" 2>/dev/null | grep -oE -- "$ids")
  fi
  if [ -e "$LOCK" ] && exec 7<"$LOCK"; then
    flock -n 7 || candado=ocupado
    exec 7<&-
  fi
  local ln ts id origen prompt logf modelo esfuerzo ronda t0 edad
  while IFS=$'\t' read -r ln ts id origen prompt logf modelo esfuerzo ronda; do
    [ -n "${done_ids[$id]:-}" ] && continue
    if [[ $procesos == *"$logf"* ]]; then
      en_curso=$((en_curso + 1)); continue
    fi
    t0=$(date -d "$ts" +%s 2>/dev/null || echo "$ahora")
    edad=$((ahora - t0))
    if [ "$edad" -lt "$ESTADO_GRACIA" ]; then
      en_curso=$((en_curso + 1)); continue
    fi
    if [ "$candado" = ocupado ] && grep -qE "^[^ ]+ $id espera: " "$wlog" 2>/dev/null; then
      en_curso=$((en_curso + 1))
    fi
  done <<<"$lanz"
  echo "$en_curso"
}

# Comando que lista los agentes vivos con su Clave y su paso (DEVKIT-138):
# mismo patrón de proceso que `agentes_vivos` en watch.sh -no se importan
# entre sí, ver la nota junto a ESTADO_GRACIA, así que se repite aquí- para
# que `devkit recreate`/`devkit rebuild` (host/devkit.sh) decidan si abortan
# antes de tumbar el contenedor a mitad de una card. Un agente vivo es un
# `devkit-run.sh --worker` o `--sync` en curso; `-ww` evita que una ruta de
# log larga quede fuera de la línea y el agente parezca no tener paso.
# DEVKIT-138 H1: solo `ps` repite el falso negativo que documenta el
# comentario de ESTADO_GRACIA -entre la línea "lanzando" y que el `--worker`/
# `--sync` aparezca en `ps` pasan la sonda de modelo y `esperar_arranque",
# hasta ESTADO_GRACIA segundos sin proceso visible-, así que también se
# cuentan los lanzamientos de watch.log sin línea de cierre, con el mismo
# criterio que `agentes_en_curso_rapido`: menos de ESTADO_GRACIA segundos, o
# esperando el candado de skill.lock.
# `filas_agentes_vivos` hace la detección y `agentes_vivos` la presenta:
# `--ocioso` necesita las filas sin leer el texto para humanos (DEVKIT-459).
# Sale con 1 si `ps` falla: no ver procesos no es lo mismo que no haberlos.
filas_agentes_vivos() {
  local procesos lineas ahora candado=libre
  local -a filas=()
  procesos=$("$PS_BIN" -eo pid=,args= -ww 2>/dev/null) || return 1
  lineas=$(printf '%s\n' "$procesos" | grep -E -- '--(worker|sync) /' | grep -v grep)
  if [ -n "$lineas" ]; then
    local linea pid args paso arg clave
    while IFS= read -r linea; do
      pid=$(printf '%s' "$linea" | awk '{print $1}')
      args=$(printf '%s' "$linea" | cut -d' ' -f2-)
      paso=$(printf '%s' "$args" | grep -oE -- '--(worker|sync)[[:space:]]+/[a-zA-Z-]+' | grep -oE '/[a-zA-Z-]+$' | tr -d '/')
      # DEVKIT-138 H3: la Clave es el argumento que sigue a `/<paso>`, no
      # cualquier Clave citada en el resto de la línea -un `--sync` de
      # pr-review lleva el prompt completo, con el diff, y ese texto puede
      # mencionar otra card. pr-review no recibe Clave sino número de PR.
      arg=$(printf '%s' "$args" | grep -oE -- "/${paso:-x}[[:space:]]+[^[:space:]]+" | awk '{print $2}')
      if [ "$paso" = pr-review ]; then
        clave="PR ${arg:-?}"
      elif printf '%s' "$arg" | grep -qE '^[A-Z][A-Z0-9]+-[0-9]+$'; then
        clave="$arg"
      else
        clave="?"
      fi
      filas+=("$(printf '%s\t%s\t%s' "$pid" "$clave" "${paso:-?}")")
    done <<<"$lineas"
  fi
  ahora=${DEVKIT_AHORA:-$(date +%s)}
  if [ -e "$LOCK" ] && exec 8<"$LOCK"; then
    flock -n 8 || candado=ocupado
    exec 8<&-
  fi
  local ln ts id origen prompt logf modelo esfuerzo ronda skill arg_lanz clave_lanz t0 edad
  while IFS=$'\t' read -r ln ts id origen prompt logf modelo esfuerzo ronda; do
    [ -n "$id" ] || continue
    grep -qE "^[^ ]+ ($id (terminado|no lanzó): |ALARMA: $id terminó con error \(rc=[0-9]+\)|devkit-run \".*\" (terminado|falló \(rc=[0-9]+\)) \[$id\]:|devkit-run \".*\" ALARMA: no arrancó.*\[$id\]\$)" "$WATCH_LOG" 2>/dev/null && continue
    [[ $procesos == *"$logf"* ]] && continue
    t0=$(date -d "$ts" +%s 2>/dev/null || echo "$ahora")
    edad=$((ahora - t0))
    if [ "$edad" -lt "$ESTADO_GRACIA" ] \
       || { [ "$candado" = ocupado ] && grep -qE "^[^ ]+ $id espera: " "$WATCH_LOG" 2>/dev/null; }; then
      skill=${prompt%% *}; skill=${skill#/}
      arg_lanz=$(printf '%s' "$prompt" | awk '{print $2}')
      if [ "$skill" = pr-review ]; then
        clave_lanz="PR ${arg_lanz:-?}"
      elif printf '%s' "$arg_lanz" | grep -qE '^[A-Z][A-Z0-9]+-[0-9]+$'; then
        clave_lanz="$arg_lanz"
      else
        clave_lanz="?"
      fi
      filas+=("$(printf '%s\t%s\t%s' - "$clave_lanz" "$skill")")
    fi
  done < <(lanzamientos "$WATCH_LOG")
  [ "${#filas[@]}" -eq 0 ] || printf '%s\n' "${filas[@]}"
  return 0
}

agentes_vivos() {
  local filas
  filas=$(filas_agentes_vivos)
  printf '%s\n' "${filas:-sin agentes vivos}"
}

# `devkit-run --ocioso` (DEVKIT-459, ver la cabecera). Los agentes van primero:
# es local, y así "atascada" solo se dice de una card sin ningún agente vivo.
# Solo un `nada` explícito sale con 0.
ocioso() {
  local filas salida rc pid clave paso tipo estado vuelo="" cola="" prs="" que
  local -a pregunta=(bash "$WATCH_BIN")  # watch.sh no es ejecutable
  if ! filas=$(filas_agentes_vivos); then
    echo "no sé si hay trabajo: no pude listar los procesos"
    return 2
  fi
  if [ -n "$filas" ]; then
    salida=""
    while IFS=$'\t' read -r pid clave paso; do
      salida="$salida${salida:+, }$paso $clave (pid $pid)"
    done < <(awk -F'\t' '!visto[$2 FS $3]++' <<<"$filas")
    echo "hay trabajo: agente vivo: $salida"
    return 1
  fi
  # La misma condición que `hay_github` en watch.sh. Sin ella `watch.sh
  # --pendiente` sale con 1, y un proyecto sin GitHub no se apagaría nunca.
  [ -n "${GH_TOKEN:-}" ] && [ -d "$WS/.git" ] || pregunta=("$COLA_BIN")
  salida=$("${pregunta[@]}" --pendiente 2>&1); rc=$?
  if [ "$rc" -eq 0 ]; then
    if [ "$salida" = nada ]; then
      echo "ocioso: sin agentes vivos, sin cards en vuelo y cola vacía"
      return 0
    fi
    while IFS=$'\t' read -r tipo clave estado; do
      case "$tipo" in
        vuelo) vuelo="$vuelo${vuelo:+, }$clave está en $estado" ;;
        cola) cola="$clave ($estado)" ;;
        pr) # el tercer campo es "<acción> #<número>"
          case "${estado% *}" in
            cerrar) que="por cerrar" ;;
            fix|fix-humano) que="por corregir" ;;
            mezclar) que="por mezclar con main" ;;
            revisar) que="por revisar" ;;
            documentar) que="por documentar" ;;
            bloquear) que="por bloquear" ;;
            *) que="con ${estado% *} pendiente" ;;
          esac
          prs="$prs${prs:+, }PR ${estado##* } de $clave $que" ;;
      esac
    done <<<"$salida"
    if [ -n "$vuelo" ]; then
      echo "hay trabajo atascado, sin agente vivo: $vuelo"
      return 1
    fi
    if [ -n "$cola" ]; then
      echo "hay trabajo: en cola $cola"
      return 1
    fi
    if [ -n "$prs" ]; then
      echo "hay trabajo: $prs"
      return 1
    fi
  fi
  echo "no sé si hay trabajo (${pregunta[-1]##*/} rc=$rc): $(printf '%s' "$salida" | tr '\n\t' '  ')"
  return 2
}

# Rellena a <n> caracteres. `printf %-Ns` cuenta bytes, y "terminó" o
# "no arrancó" desalinearían la tabla.
rellenar() {  # rellenar <texto> <ancho>
  local s=$1 n=$2
  printf '%s%*s' "$s" "$(( n > ${#s} ? n - ${#s} : 0 ))" ''
}

# Tamaño de la terminal para recortar la tabla (DEVKIT-97, H1): solo
# `$COLUMNS`/`$LINES` -así la autoprueba fija un tamaño sin una tty real, y
# `seguir_estado`/`seguir_lanzamiento`/`seguir_tablero`/la rama `--estado` sin
# `--seguir` los exportan con `tput` (y solo con tty real, `[ -t 1 ]`) antes de
# armar el cuadro, porque adentro de un `$(...)` -que es como arman ese
# cuadro- `tput` ya no ve la tty real (mismo problema que `color` en
# `senal_bucle`). Sin ninguna de las dos (una tubería, `cron`, un lanzamiento
# de watch.sh, esta autoprueba, todos sin tty pero a veces con `$TERM`
# heredado): un tamaño grande a propósito, no uno chico. Un `tput` de respaldo
# acá adentro devolvía 80/24 con `$TERM` definido pero sin tty -el caso más
# común fuera de una terminal interactiva-, y esta tabla ya usa
# `$ANCHO_COLUMNAS_FIJAS` columnas fijas antes de DETALLE (DEVKIT-131: se
# calculan, no se fijan a mano; no repetir la cifra acá, que queda vieja en
# cuanto un valor posible cambia): a 80 quedaban pocos caracteres para
# DETALLE, mucho peor que no recortar nada cuando no hay certeza real del
# tamaño.
ancho_terminal() {
  local c=${COLUMNS:-}
  [ "$c" -gt 0 ] 2>/dev/null || c=200
  printf '%s' "$c"
}

alto_terminal() {
  local l=${LINES:-}
  [ "$l" -gt 0 ] 2>/dev/null || l=1000
  printf '%s' "$l"
}

# Owner/repo del remoto actual (DEVKIT-134, columna PR de `--estado`), con
# REPO_NAME_WITH_OWNER_CACHE (arriba, junto a Bloqueos/Épicas): una sola
# llamada a `gh repo view` mientras esa caché exista, no una por fila ni una
# por refresco de `--seguir` -la primera fila con un PR real la llena; desde
# DEVKIT-156 `ANCHO_PR` ya no la necesita (mide "#99999", no la URL). Definida
# aquí arriba, no junto a `clave_de_pr` más abajo, porque `url_de_pr`, un poco
# más abajo, ya la usa. "-" si `gh` no responde: sin owner/repo no hay enlace
# que armar, y esa fila cae al mismo "-" que una fila sin PR. Ese "-" no se
# persiste (DEVKIT-134 H1): si se guardara, un solo fallo de `gh` -sin red,
# sin auth, o un `--test` corrido sin `gh`- dejaría la columna en "-" para
# siempre mientras viva /run/devkit, aunque `gh` ya responda en la siguiente
# llamada.
repo_name_with_owner() {
  local repo
  if [ -s "$REPO_NAME_WITH_OWNER_CACHE" ]; then
    cat "$REPO_NAME_WITH_OWNER_CACHE"
    return 0
  fi
  repo=$("$GH_BIN" repo view --json nameWithOwner --jq .nameWithOwner 2>/dev/null)
  case "$repo" in
    ?*/?*)
      mkdir -p "$(dirname "$REPO_NAME_WITH_OWNER_CACHE")" 2>/dev/null
      printf '%s' "$repo" >"$REPO_NAME_WITH_OWNER_CACHE" 2>/dev/null
      printf '%s' "$repo"
      ;;
    *)
      printf -- '-'
      ;;
  esac
}

# Número de PR de un lanzamiento (DEVKIT-134): "-" si no tiene uno todavía
# -task-start crea la card sin PR-. pr-review lo recibe como su propio
# argumento ("/pr-review 41": <arg> ya lo trae, la misma resolución que usa
# la Clave un poco más arriba en `estado_filas`, sin volver a leer el log).
# task-fix, task-document, task-close y task-block lo llevan en el propio
# <id> que arma watch.sh (`task-fix-<n>-<sha>`, `task-document-<n>-<sha>`,
# `task-close-<n>`, `task-block-<n>`), mismo patrón de <id> que ya usa
# `clave_de_lanzamiento` (más abajo) para pr-review/task-close.
pr_de_lanzamiento() {  # pr_de_lanzamiento <skill> <arg> <id>
  local skill=$1 arg=$2 id=$3 num
  if [ "$skill" = pr-review ]; then
    case "$arg" in ''|*[!0-9]*) : ;; *) printf '%s' "$arg"; return 0 ;; esac
  fi
  num=$(printf '%s' "$id" | grep -oE '^(pr-review|task-fix|task-document|task-close|task-block)-[0-9]+' | grep -oE '[0-9]+$')
  printf '%s' "${num:--}"
}

# Enlace completo del PR de una fila de `--estado` (DEVKIT-134): "-" sin
# número o sin owner/repo, nunca un enlace roto a medias.
url_de_pr() {  # url_de_pr <número de PR o "-">
  local num=$1 repo
  if [ "$num" = - ]; then
    printf -- '-'
    return 0
  fi
  repo=$(repo_name_with_owner)
  if [ "$repo" = - ]; then
    printf -- '-'
    return 0
  fi
  printf 'https://github.com/%s/pull/%s' "$repo" "$num"
}

# Ancho de una columna fija: la longitud del valor posible más largo, más un
# espacio de separación con la siguiente (DEVKIT-131). `rellenar` no agrega
# ese espacio cuando el texto ya llena el ancho (DEVKIT-107 H4), así que tiene
# que venir incluido acá. Sin este cálculo cada ANCHO_* se fijaba a mano
# contra una foto de los valores del momento, y un valor nuevo la desbordaba
# en silencio corriendo el resto de la fila -caso real: ANCHO_LANZO=8 no
# alcanzaba para "task-close" (10).
ancho_de() {  # ancho_de <valor>...
  local max=0 v
  for v in "$@"; do
    [ "${#v}" -gt "$max" ] && max=${#v}
  done
  printf '%s' "$((max + 1))"
}

# SKILL: las cinco skills que de verdad lanza el bucle en segundo plano
# -dejan línea "lanzando" en watch.log (autoprueba de /task-submit, línea
# ~6852)-; task-close y task-block son bash, DEVKIT-55, y no aparecen aquí.
# Lista fija, no el directorio de skills instaladas (DEVKIT-251, revierte
# DEVKIT-131 H1): ese directorio también trae project-init, project-status,
# task-create, task-submit, template-propagate y template-update -skills
# reales pero que un humano corre a mano desde `claude`, nunca por
# `devkit-run`/el bucle-, y la más larga de esas (template-propagate, 18)
# desbordaba ANCHO_SKILL contra un valor que la columna nunca necesitaba
# mostrar. Un lanzamiento manual de cualquier otra skill sigue funcionando
# igual; su nombre solo se recorta con "…" en `formatear_fila` en vez de
# ensanchar la columna para todas las filas. LANZÓ: quién pidió el
# lanzamiento -"humano" es el respaldo de origen_de sin ancestro reconocido,
# "bucle" lo pone run_skill de watch.sh, "task-close" lo exporta
# task-close.sh (DEVKIT_ORIGEN) y también es el origen fijo que costos_filas
# asigna al cierre bash del PR- o "epic-plan" como ancestro (origen_de: un
# `claude -p /epic-plan` lanzando `task-start` desde su propia herramienta
# Bash deja origen=epic-plan; es la única skill de esta lista que lanza otra
# skill así, DEVKIT-251).
skills_lanzables() {
  printf '%s\n' task-start pr-review task-fix task-document epic-plan
}
mapfile -t SKILLS_CON_LANZAMIENTO < <(skills_lanzables)
# Lista fija de los cuatro orígenes reales (DEVKIT-251, ver el comentario de
# SKILL arriba): humano/bucle/task-close los escriben literal `--worker` y
# `run_skill`/`DEVKIT_ORIGEN`, y "epic-plan" es el único caso de
# `origen_de` con un ancestro -las otras cuatro skills de
# SKILLS_CON_LANZAMIENTO nunca lanzan otra por Bash, así que no repetir esa
# lista acá: antes le sumaba a LANZÓ el mismo exceso que a SKILL.
ORIGENES_LANZAMIENTO=(humano bucle task-close epic-plan)

# ESTADO: cada estado que arma estado_filas (comentario de esa función,
# arriba: en curso, terminó, error, bloqueada, no arrancó, no lanzó, y "sin
# registro" como único valor del caso por defecto), más "lista para merge",
# "bloqueada" y "cambios" (DEVKIT-132: los tres veredictos de un pr-review
# terminado) y "mergeado" (DEVKIT-148, el paso siguiente a "lista para
# merge"). Todo en minúscula y sin glifo (DEVKIT-153): el glifo se mudó a su
# propia columna, antes de SKILL (`GLIFOS_ESTADO`/`ANCHO_ICONO`, debajo), y
# ESTADO queda solo con texto -"Bloqueada" (el veredicto de un pr-review) y
# "bloqueada" (el bloqueo genérico) comparten acá el mismo texto; lo que los
# distingue es la negrita que le suma `color_de_estado_fila`, no una palabra
# distinta. Esta lista es la que usa `ancho_de` para ANCHO_ESTADO, no la que
# arma `estado_filas`: esa sigue devolviendo "Lista para merge"/"Bloqueada"/
# "CAMBIOS"/"Mergeado" con mayúsculas -el token interno que matchean
# `glifo_estado_fila`/`color_de_estado_fila`, sin tocar-, y es
# `formatear_fila` quien lo pasa a minúscula recién al armar la columna.
ESTADOS_CON_GLIFO=(
  "en curso"
  terminó
  "lista para merge"
  mergeado
  error
  bloqueada
  "no arrancó"
  "no lanzó"
  "en espera"
  "sin registro"
  cambios
  borrador
  "sin Clave"
)

# Glifo de ESTADO (DEVKIT-153): primera columna de la tabla, sin título, un
# carácter en UTF-8 y hasta dos en el respaldo ASCII ("ok"/"!!"/"<>", los más
# anchos) -mismo criterio que ANCHO_HACE: un ancho fijo que cubre las dos
# variantes reales de `glifo_estado_fila`, para no depender de qué locale
# esté activa cuando arranca el script.
GLIFOS_ESTADO=(
  '⠿' '*'
  '✔' 'ok'
  '⎇' '<>'
  '✖' 'x'
  '⊘' '!!'
  '○' 'o'
  '⚠' '!'
)
ANCHO_ICONO=$(ancho_de "${GLIFOS_ESTADO[@]}")

# MODELO: "<alias>/<esfuerzo>[ r<ronda>]", con <alias> de `frontera` (roles.toml,
# DEVKIT-131: el alias, no un número a mano) y también de `implementacion.rondas`/
# `revision.rondas` -alias:esfuerzo por elemento, DEVKIT-61-, porque esos dos
# también son alias reales de roles.toml y `frontera` no los repite (DEVKIT-131
# H3: MODELO solo tomaba los de `frontera` y un alias más largo en `.rondas`
# desbordaba la columna sin que nada lo notara). El esfuerzo usa el más largo
# que de verdad aparece en roles.toml -el de cada rol (`revision.effort`/
# `implementacion.effort`), el de cada anulación por skill (`<skill>.effort`,
# solo sobre las skills reales de SKILLS_CON_LANZAMIENTO) y el de cada
# elemento de `rondas` (`<alias>:<esfuerzo>`)-, no "medium" fijo (DEVKIT-251:
# "medium" es el esfuerzo más largo que acepta `--esfuerzo`, pero ningún rol
# de roles.toml lo declara; le sumaba tres columnas de más a MODELO que la
# tabla nunca mostraba). Sin ningún esfuerzo declarado (roles.toml vacío, caso
# que hoy no ocurre) cae a "high" de respaldo. Una ronda de un dígito es la
# que se ve en la práctica. Un `--esfuerzo` manual más largo que este cálculo
# se recorta con "…" en `formatear_fila`, igual que SKILL.
esfuerzos_de_roles() {
  role_field revision effort
  role_field implementacion effort
  local _skill_esfuerzo
  for _skill_esfuerzo in "${SKILLS_CON_LANZAMIENTO[@]}"; do
    role_field "$_skill_esfuerzo" effort
  done
  { toml_lista implementacion.rondas; toml_lista revision.rondas; } | sed -E 's/^[^:]*://'
}
mapfile -t ESFUERZOS_ROLES < <(esfuerzos_de_roles | grep -v '^$')
ESFUERZO_MAS_LARGO=""
for _esfuerzo_rol in "${ESFUERZOS_ROLES[@]}"; do
  [ "${#_esfuerzo_rol}" -gt "${#ESFUERZO_MAS_LARGO}" ] && ESFUERZO_MAS_LARGO=$_esfuerzo_rol
done
[ -n "$ESFUERZO_MAS_LARGO" ] || ESFUERZO_MAS_LARGO=high
unset _esfuerzo_rol

mapfile -t ALIAS_FRONTERA < <(frontera_list)
[ "${#ALIAS_FRONTERA[@]}" -gt 0 ] || ALIAS_FRONTERA=(fable opus sonnet)
mapfile -t ALIAS_RONDAS < <({ toml_lista implementacion.rondas; toml_lista revision.rondas; } | sed -E 's/:.*$//')
MODELOS_CON_ESFUERZO=()
for _alias_frontera in "${ALIAS_FRONTERA[@]}" "${ALIAS_RONDAS[@]}"; do
  MODELOS_CON_ESFUERZO+=("$_alias_frontera/$ESFUERZO_MAS_LARGO r9")
done
unset _alias_frontera

ANCHO_SKILL=$(ancho_de "${SKILLS_CON_LANZAMIENTO[@]}")
ANCHO_CARD=12  # sin cambios (DEVKIT-107 H4): DEVKIT-9999 mide 11, más el espacio de separación.
# PR (DEVKIT-134, DEVKIT-156): "#<número>", no la URL completa -la URL
# completa (~47 caracteres fijos) le comía casi el 40 % de una terminal de
# 120 columnas a DETALLE (pedido del 2026-09-21); un enlace no necesita
# verse para poder abrirse, y `formatear_fila` lo envuelve en un
# hipervínculo OSC 8 con esa URL completa cuando la salida es una TTY (ver
# `enlazar_rango`, junto a `pintar_rango`, más abajo). Cinco dígitos de PR
# (99999) es el mismo margen amplio de siempre contra el volumen real de
# este proyecto, mismo criterio que ANCHO_CARD con DEVKIT-9999.
ANCHO_PR=$(ancho_de "#99999")
ANCHO_LANZO=$(ancho_de "${ORIGENES_LANZAMIENTO[@]}")
# HACE/DURÓ: la forma más larga que devuelve `hace()` es "23h59m" (6);
# "59m59s" no ocurre, `hace()` no combina minutos y segundos.
ANCHO_HACE=$(ancho_de "23h59m")
ANCHO_DURO=$ANCHO_HACE
ANCHO_ESTADO=$(ancho_de "${ESTADOS_CON_GLIFO[@]}")
ANCHO_MODELO=$(ancho_de "${MODELOS_CON_ESFUERZO[@]}")
# TURNOS: "<turnos_usados>/<presupuesto>[!]", con <presupuesto> el mayor
# `presupuesto_de_skill` entre las skills reales -`presupuesto.<skill>` de
# roles.toml, o el `max_turns` de su rol si esa skill no lo anula- (DEVKIT-131
# H3: antes era el literal "125/120!", y un roles.toml de proyecto con un
# presupuesto de más dígitos desbordaba la columna sin que nada lo detectara).
# <turnos_usados> puede llevar un dígito más que <presupuesto> por un exceso
# real; de ahí el "9" de más en PRESUPUESTO_MAX_MAS_UNO.
PRESUPUESTO_MAX=0
for _skill_presupuesto in "${SKILLS_CON_LANZAMIENTO[@]}"; do
  _v_presupuesto=$(presupuesto_de_skill "$_skill_presupuesto")
  case "$_v_presupuesto" in '' | *[!0-9]*) continue ;; esac
  [ "$_v_presupuesto" -gt "$PRESUPUESTO_MAX" ] && PRESUPUESTO_MAX=$_v_presupuesto
done
unset _skill_presupuesto _v_presupuesto
PRESUPUESTO_MAX_MAS_UNO=$(printf '9%.0s' $(seq 1 $((${#PRESUPUESTO_MAX} + 1))))
ANCHO_TURNOS=$(ancho_de "${PRESUPUESTO_MAX_MAS_UNO}/${PRESUPUESTO_MAX}!")
ANCHO_COLUMNAS_FIJAS=$((ANCHO_ICONO + ANCHO_SKILL + ANCHO_CARD + ANCHO_PR + ANCHO_LANZO + ANCHO_HACE + ANCHO_DURO + ANCHO_ESTADO + ANCHO_MODELO + ANCHO_TURNOS))

# Recorta <texto> a <ancho> con "…" al final si no entra entero. <ancho>
# menor a 1 corta a 1 -nunca a 0 ni negativo, `${s:0:n}` con `n` negativo
# cuenta desde el final y mostraría lo último, no lo primero.
recortar() {  # recortar <texto> <ancho>
  local s=$1 n=$2
  [ "$n" -ge 1 ] 2>/dev/null || n=1
  [ "${#s}" -gt "$n" ] || { printf '%s' "$s"; return 0; }
  printf '%s…' "${s:0:$((n - 1))}"
}

# Envuelve en color ANSI los caracteres de <fila> en [<inicio>, <inicio>+
# <largo>) -recortado a lo que <fila> realmente tenga, para cuando el recorte
# de la fila entera al ancho de la terminal (DEVKIT-107 H1) se llevó parte o
# toda esa columna. Se aplica siempre DESPUÉS de recortar la fila entera,
# nunca antes: `recortar`/`${#fila}` cuentan caracteres visibles, y una
# secuencia ANSI de por medio correría el corte (mismo motivo por el que
# DEVKIT-106 H3 ya pintaba cada columna después de recortar DETALLE, no
# antes).
pintar_rango() {  # pintar_rango <fila> <inicio> <largo> <color>
  local fila=$1 inicio=$2 largo=$3 color=$4 visible
  [ "$inicio" -lt "${#fila}" ] || { printf '%s' "$fila"; return 0; }
  visible=$(( inicio + largo > ${#fila} ? ${#fila} - inicio : largo ))
  printf '%s%s%s' "${fila:0:inicio}" "$(colorear "$color" "${fila:inicio:visible}" 1)" "${fila:$((inicio + visible))}"
}

# Envuelve en un hipervínculo OSC 8 (DEVKIT-156: ESC ] 8 ; ; <url> ESC \
# <texto> ESC ] 8 ; ; ESC \, el mismo escape que usan `ls --hyperlink=auto`,
# `gh` y `git core.hyperlinks`) los caracteres de <fila> en [<inicio>,
# <inicio>+<largo>) -mismo recorte sobre el ancho visible que `pintar_rango`,
# y la misma regla de orden: se aplica siempre DESPUÉS de rellenar/recortar la
# fila entera, nunca antes. Los envoltorios (este y `pintar_rango`) insertan
# bytes en <fila> sin ajustar los <inicio> de los que faltan por aplicarse, así
# que cada llamada sobre la misma fila tiene que ir de <inicio> mayor a menor
# -por eso `formatear_fila` envuelve la columna PR antes de pintar el icono en
# la posición 0, no después: ese color sí correría el <inicio> de PR.
enlazar_rango() {  # enlazar_rango <fila> <inicio> <largo> <url>
  local fila=$1 inicio=$2 largo=$3 url=$4 visible abre cierra
  [ "$inicio" -lt "${#fila}" ] || { printf '%s' "$fila"; return 0; }
  visible=$(( inicio + largo > ${#fila} ? ${#fila} - inicio : largo ))
  abre=$'\033]8;;'"$url"$'\033\\'
  cierra=$'\033]8;;\033\\'
  printf '%s%s%s%s%s' "${fila:0:inicio}" "$abre" "${fila:inicio:visible}" "$cierra" "${fila:$((inicio + visible))}"
}

# Iconos y color de `--estado`/`--tablero` (DEVKIT-106): un vistazo sin leer
# texto. Sin UTF-8 declarada en LANG/LC_ALL caen a un respaldo ASCII de un
# carácter -bash cuenta bytes, no caracteres, fuera de una locale UTF-8, y un
# icono multibyte desalinearía `rellenar` igual que "terminó" antes de
# DEVKIT-81 H7-. Misma precedencia que la libc para decidir cómo bash cuenta
# caracteres (DEVKIT-106 H8): LC_ALL, luego LC_CTYPE, luego LANG.
utf8_disponible() {
  case "${LC_ALL:-${LC_CTYPE:-${LANG:-}}}" in
    *[Uu][Tt][Ff]-8*|*[Uu][Tt][Ff]8*) return 0 ;;
    *) return 1 ;;
  esac
}

# Girador de "en curso" (DEVKIT-106): el de npm/ora, un punto braille por
# refresco de `--seguir`; fijo en ⠿ en una sola foto de `--estado`.
GIRO_BRAILLE='⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏'

# Aplica el color ANSI de <color> ("verde"/"ambar"/"rojo"/"gris"/"morado"/
# "negrita"/vacío, cada uno de los primeros cinco con un sufijo "-negrita"
# opcional -DEVKIT-132, para "Lista para merge" y "Bloqueada" en
# `color_de_estado_fila`-) a <texto> si <habilitado> es 1 -mismo patrón que
# <color> en `senal_bucle`: quien arma el cuadro dentro de un `$(...)` no
# puede decidirlo ahí adentro con `[ -t 1 ]` y lo resuelve antes, afuera.
# "negrita" sola es un atributo, no un color (DEVKIT-134: SKILL en negrita
# para task-start, distinguir de un vistazo la fila que abre una card de la
# que la continúa, sin competir con los colores de ESTADO). "morado"
# (DEVKIT-148, "Mergeado") es el único de 24 bits: el mismo #8250df
# (--fgColor-done de Primer) que GitHub usa para un PR mergeado, secuencia
# 38;2;130;80;223, solo si COLORTERM anuncia truecolor/24bit -si no, cae al
# magenta estándar (35), como cualquier terminal sin esa extensión-. Sin
# color que aplicar (vacío o <habilitado> distinto de 1), <texto> vuelve
# intacto.
colorear() {  # colorear <color> <texto> <habilitado>
  local color=$1 texto=$2 habilitado=$3 code='' negrita='' num=''
  case "$color" in
    *-negrita) negrita=1; color=${color%-negrita} ;;
  esac
  if [ "$habilitado" = 1 ]; then
    case "$color" in
      verde) num=32 ;;
      ambar) num=33 ;;
      rojo) num=31 ;;
      gris) num=90 ;;
      morado)
        case "${COLORTERM:-}" in
          truecolor|24bit)
            if [ -n "$negrita" ]; then code=$'\033[1;38;2;130;80;223m'; else code=$'\033[38;2;130;80;223m'; fi
            ;;
          *) num=35 ;;
        esac
        ;;
      negrita) code=$'\033[1m' ;;
    esac
    if [ -n "$num" ]; then
      if [ -n "$negrita" ]; then code=$'\033[1;'"$num"m; else code=$'\033['"$num"m; fi
    fi
  fi
  if [ -n "$code" ]; then printf '%s%s\033[0m' "$code" "$texto"; else printf '%s' "$texto"; fi
}

# Glifo sin color de una fila de `estado_filas` (skill/tarea). "en curso" gira
# en braille, una posición por refresco (<idx>), fijo en ⠿ con <fijo>=1 (una
# foto de `--estado`, `--foto` o sin tty); terminó ✔ -mismo icono para "Lista
# para merge" (DEVKIT-132): el veredicto OK de un pr-review terminado, no un
# paso distinto-; error -mismo icono para
# "falló", el texto que trae la línea cruda de watch.log antes de que
# `estado_filas` lo normalice a "error"- ✖; bloqueada ⊘ -mismo icono para
# "Bloqueada" (DEVKIT-132), el veredicto de bloqueo de un pr-review terminado-
# -no ⛔: ese glifo es
# East Asian Wide y mide dos celdas, mientras que `rellenar` cuenta caracteres
# (DEVKIT-106 H1)-; "Mergeado" (DEVKIT-148, el paso siguiente a "Lista para
# merge" cuando el PR ya se mergeó) ⎇, el símbolo de rama de git/GitHub, con
# <> de respaldo ASCII -"<>" no compite con ningún otro respaldo de esta
# función-; no arrancó (la card
# nunca llegó a lanzar; "no lanzó" es el mismo caso con otro nombre) ○;
# cualquier otro valor -"sin registro", un `claude -p` vivo que `devkit-run`
# no reconoce, y también "CAMBIOS" (DEVKIT-132): el veredicto de corrección de
# un pr-review terminado- ⚠, la misma alarma que "lento": es una anomalía o
# algo que necesita atención, no un paso resuelto del ciclo. Separado de
# `color_de_estado_fila` para que
# `formatear_fila` rellene la columna con el texto plano -sin las secuencias
# ANSI, que `rellenar` contaría como caracteres visibles y correría el resto
# de la tabla- y recién después pinte el glifo ya alineado.
glifo_estado_fila() {  # glifo_estado_fila <estado> <idx> <fijo:0|1> <utf:0|1>
  local estado=$1 idx=$2 fijo=$3 utf=$4
  case "$estado" in
    "en curso")
      if [ "$fijo" = 1 ]; then
        [ "$utf" = 1 ] && printf '⠿' || printf '*'
      elif [ "$utf" = 1 ]; then
        printf '%s' "${GIRO_BRAILLE:$((idx % 10)):1}"
      else
        printf '*'
      fi
      ;;
    terminó|"Lista para merge") [ "$utf" = 1 ] && printf '✔' || printf 'ok' ;;
    Mergeado) [ "$utf" = 1 ] && printf '⎇' || printf '<>' ;;
    error|falló|"falló ("*) [ "$utf" = 1 ] && printf '✖' || printf 'x' ;;
    bloqueada|Bloqueada) [ "$utf" = 1 ] && printf '⊘' || printf '!!' ;;
    "no arrancó"|"no lanzó"|"en espera"|borrador|Borrador) [ "$utf" = 1 ] && printf '○' || printf 'o' ;;
    *) [ "$utf" = 1 ] && printf '⚠' || printf '!' ;;
  esac
}

# Color del glifo de `glifo_estado_fila` para el mismo <estado>. "en curso"
# (DEVKIT-186) es verde y negrita -la única fila activa, la que más importa
# distinguir de un vistazo frente a las que ya terminaron- pero
# `formatear_fila` no lo aplica al girador de la primera columna: ese ya se
# distingue por moverse, y pintarlo competiría con la alarma ámbar de
# "lento" que se le suma al lado en DETALLE. "Lista para merge" y
# "Bloqueada" (DEVKIT-132) son los mismos verde/rojo de "terminó"/
# "bloqueada", pero en negrita -el atributo ANSI que suma `colorear`-: son
# un veredicto ya tomado por el revisor, no el genérico "el lanzamiento
# terminó" o "la card quedó bloqueada por otro motivo". "CAMBIOS"
# (DEVKIT-132, el tercer veredicto) no tiene caso propio: cae en el `ambar`
# por defecto, igual que cualquier estado que esta función no reconoce.
# "Mergeado" (DEVKIT-148, el paso siguiente a "Lista para merge") es morado
# y negrita, el mismo tono que GitHub usa para el ícono de un PR ya
# mergeado.
color_de_estado_fila() {  # color_de_estado_fila <estado>
  case "$1" in
    "en curso") printf verde-negrita ;;
    terminó) printf verde ;;
    "Lista para merge") printf verde-negrita ;;
    Mergeado) printf morado-negrita ;;
    error|falló|"falló ("*|bloqueada) printf rojo ;;
    Bloqueada) printf rojo-negrita ;;
    "no arrancó"|"no lanzó"|borrador|Borrador) printf gris ;;
    "en espera") printf ambar ;;
    *) printf ambar ;;
  esac
}

# Mismo set de iconos que `glifo_estado_fila`/`color_de_estado_fila`, sobre el
# Estado de Notion de una fila de `--tablero` (DEVKIT-106): "En progreso" y
# "Revisión automática" son trabajo activo -mismo braille que "en curso"-;
# "Lista para merge" ya terminó el trabajo del agente; "Lista" es la cola,
# todavía sin lanzar -mismo icono que "no arrancó"-; "Bloqueada" es la misma
# palabra que en `estado_filas`. A diferencia de `formatear_fila`, acá ESTADO
# no tiene columna propia -el glifo va pegado al texto en la misma celda,
# `formatear_fila_tablero` arma "<glifo> <estado>" y solo colorea esos
# primeros caracteres-, así que "En progreso"/"Revisión automática" en verde
# y negrita (DEVKIT-186) sí tiñe el girador ahí: no hay forma de separarlo
# del texto como en `--estado`. "Borrador" (DEVKIT-250) no es un Estado de
# Notion real -Notion no sabe de PRs draft-, sino lo que `mostrar_tablero`
# pasa en vez del Estado real cuando `pr_es_draft` dice que sí: mismo ○ gris
# que "no arrancó"/"Lista", nunca el girador de trabajo activo ni la alarma
# ámbar por defecto, sin importar qué Estado tenga la card en Notion.
glifo_estado_tablero() {  # glifo_estado_tablero <estado card> <idx> <fijo:0|1> <utf:0|1>
  case "$1" in
    Borrador) glifo_estado_fila "no arrancó" 0 1 "$4" ;;
    "En progreso"|"Revisión automática") glifo_estado_fila "en curso" "$2" "$3" "$4" ;;
    "Lista para merge") glifo_estado_fila terminó 0 1 "$4" ;;
    Bloqueada) glifo_estado_fila bloqueada 0 1 "$4" ;;
    Lista) glifo_estado_fila "no arrancó" 0 1 "$4" ;;
    *) glifo_estado_fila desconocido 0 1 "$4" ;;
  esac
}

color_de_estado_tablero() {  # color_de_estado_tablero <estado card>
  case "$1" in
    Borrador) printf gris ;;
    "En progreso"|"Revisión automática") printf verde-negrita ;;
    "Lista para merge") printf verde ;;
    Bloqueada) printf rojo ;;
    Lista) printf gris ;;
    *) printf ambar ;;
  esac
}

# Modo del interruptor de tres posiciones (DEVKIT-136), leído de MODO_FILE:
# "trabajo" (el valor por defecto, sin archivo), "pausa" o "alto".
# `devkit-run.sh` lo obedece rechazando un lanzamiento manual en alto (ver el
# `if` que sigue a `prompt="/$skill $clave"`, cerca del final del archivo);
# watch.sh (DEVKIT-137) tiene su propia copia de esta función -los dos
# scripts no se importan entre sí- y es quien de verdad frena el ciclo
# automático: en pausa deja terminar lo que ya está en curso y no toma la
# siguiente card, en alto además mata la skill que esté corriendo.
modo_actual() {
  local m
  m=$(tr -d '[:space:]' 2>/dev/null < "$MODO_FILE")
  case "$m" in
    pausa|alto) printf '%s' "$m" ;;
    *) printf trabajo ;;
  esac
}

# Escribe <modo> en MODO_FILE y confirma con la línea que --pausa/--alto/
# --reanudar devuelven al humano: el modo nuevo y qué implica.
escribir_modo() {  # escribir_modo <modo> <línea de confirmación>
  mkdir -p "$RUN_DIR"
  printf '%s' "$1" > "$MODO_FILE"
  printf '%s\n' "$2"
}

# Color de <modo> para la cabecera de `--estado`/`--tablero`, junto al punto
# de estado (DEVKIT-136): trabajo verde -todo sigue su curso normal-, pausa
# ámbar -aviso, nada se corta todavía-, alto rojo y negrita -el único que de
# verdad rechaza un lanzamiento manual, mismo criterio que "Bloqueada" en
# `color_de_estado_fila`-.
color_de_modo() {  # color_de_modo <modo>
  case "$1" in
    trabajo) printf verde ;;
    pausa) printf ambar ;;
    alto) printf rojo-negrita ;;
  esac
}

# "modo: <modo actual>" ya coloreado, para pegar junto al punto de estado en
# la cabecera de `--estado`/`--tablero`, con o sin `--seguir`.
texto_modo() {  # texto_modo <color_habilitado>
  local modo
  modo=$(modo_actual)
  printf 'modo: %s' "$(colorear "$(color_de_modo "$modo")" "$modo" "${1:-}")"
}

# Punto de la cabecera de `--estado`/`--tablero --seguir` (DEVKIT-106): verde
# "ejecutando" con al menos una fila "en curso" en <filas> (la salida de
# `estado_filas`); si no hay ninguna, ámbar "en espera" con el bucle vivo o
# esperando una skill, rojo "parado" con el bucle MUERTO o SIN SEÑAL -las
# mismas ramas que ya distingue el texto de <bucle> (`senal_bucle`), leídas de
# ahí para no duplicar esa lógica-. <fijo>=1 (una sola foto de `--estado`, sin
# `--seguir`) deja el punto sin parpadeo; en `--seguir` alterna ● lleno/○
# hueco con <idx>, la señal de vida del propio monitor (DEVKIT-81): si dos
# refrescos seguidos muestran el mismo símbolo, el monitor está congelado.
punto_estado() {  # punto_estado <filas de estado_filas> <bucle de senal_bucle> <idx> <fijo:0|1> <utf:0|1> <color_habilitado>
  local filas=$1 bucle=$2 idx=$3 fijo=$4 utf=$5 habilitado=$6 color palabra relleno
  if printf '%s\n' "$filas" | awk -F'\t' '$5=="en curso"{f=1} END{exit !f}'; then
    color=verde; palabra=ejecutando
  else
    case "$bucle" in
      *MUERTO*|*'SIN SEÑAL'*) color=rojo; palabra=parado ;;
      *) color=ambar; palabra="en espera" ;;
    esac
  fi
  if [ "$fijo" = 1 ] || [ "$((idx % 2))" -eq 0 ]; then
    relleno=$([ "$utf" = 1 ] && printf '●' || printf '*')
  else
    relleno=$([ "$utf" = 1 ] && printf '○' || printf 'o')
  fi
  printf '%s %s' "$(colorear "$color" "$relleno" "$habilitado")" "$(colorear "$color" "$palabra" "$habilitado")"
}

encabezado_tabla() {
  # Cada ANCHO_* sale de `ancho_de` contra los valores posibles reales de su
  # columna (DEVKIT-131), no de una cifra fijada a mano: no repetir números
  # acá, que quedan viejos en cuanto un valor posible cambia (caso real:
  # "⚠ sin registro" ensanchó ESTADO en DEVKIT-106 H2, después de que
  # DEVKIT-81 H7 ya la había ensanchado una vez). Las constantes `ANCHO_*`
  # están junto a `ANCHO_COLUMNAS_FIJAS`, arriba. La primera columna (glifo de
  # ESTADO, DEVKIT-153) va sin título, un bloque de espacios del ancho de
  # `ANCHO_ICONO`: la tabla la lee de un vistazo por el color y la forma, no
  # por un encabezado.
  printf '%s%s%s%s%s%s%s%s%s%s%s\n' "$(rellenar '' "$ANCHO_ICONO")" "$(rellenar SKILL "$ANCHO_SKILL")" "$(rellenar CARD "$ANCHO_CARD")" \
    "$(rellenar PR "$ANCHO_PR")" "$(rellenar LANZÓ "$ANCHO_LANZO")" "$(rellenar HACE "$ANCHO_HACE")" "$(rellenar DURÓ "$ANCHO_DURO")" \
    "$(rellenar ESTADO "$ANCHO_ESTADO")" "$(rellenar MODELO "$ANCHO_MODELO")" \
    "$(rellenar TURNOS "$ANCHO_TURNOS")" DETALLE
}

# Fondo de un grupo de CARD alterno (DEVKIT-135), tenue a propósito -un gris
# de paleta de 256 colores, no uno de los ocho básicos que ya usa `colorear`
# para ESTADO/TURNOS-: sirve para separar visualmente, no para llamar la
# atención como sí hacen esos otros colores.
FONDO_GRUPO=$'\033[48;5;236m'

# Una fila formateada de `--estado`, con "bloquea a: ..." sumado al detalle
# si corresponde. Aparte de `mostrar_estado` para que agrupar por Épica
# (DEVKIT-80) no duplique el formato de columnas. DETALLE se recorta al
# ancho disponible de la terminal (DEVKIT-97): sin esto, una card completa
# colgada de un `sin registro` (o cualquier motivo largo) desbordaba una
# sola fila a veinte líneas de pantalla, y el redibujo en el sitio de
# `--seguir` (`\033[H`) apilaba cuadros en vez de refrescar uno solo.
# <idx>/<fijo>/<color> (DEVKIT-106) van a `glifo_estado_fila`/`colorear` para
# el icono, ahora su propia primera columna (DEVKIT-153, antes de SKILL, sin
# título); por defecto una sola foto sin color, así las llamadas directas de
# la autoprueba (sin esos tres argumentos) no cambian. ANCHO_ESTADO sale de
# `ancho_de` sobre `ESTADOS_CON_GLIFO` -pese al nombre, desde DEVKIT-153 es
# la lista de textos sin glifo (DEVKIT-131): "lista para merge" es hoy el más
# largo, sin margen quedaría pegado a MODELO. <estado> le llega a esta
# función con su forma interna -"Lista para merge"/"Bloqueada"/"CAMBIOS"/
# "Mergeado", la que matchean `glifo_estado_fila`/`color_de_estado_fila`- y
# es acá donde se pasa a minúscula para la columna ESTADO; el veredicto
# "Bloqueada" y la "bloqueada" genérica quedan con el mismo texto, y lo que
# los distingue es la negrita que ya trae `color_de_estado_fila` para el
# veredicto, pintada sobre el texto en vez del glifo. <duracion> y <turnos>
# (DEVKIT-107), y <pr> (DEVKIT-134, el enlace completo o "-" sin PR) ya
# llegan formateados desde `estado_filas` (o de la autoprueba, directo): esta
# función solo alinea y colorea, no vuelve a calcularlos.
#
# La fila se arma entera en texto plano (sin ANSI) y solo al final, si no
# entra en el ancho de la terminal, se recorta completa con `recortar` -no
# solo DETALLE- y recién ahí se pintan los colores con `pintar_rango`
# (DEVKIT-107 H1): angostar `ANCHO_COLUMNAS_FIJAS` (calculado, DEVKIT-131) no
# alcanza en una terminal más angosta que eso, y ahí hace falta comerse parte
# de las columnas fijas de la derecha (TURNOS, MODELO), no solo DETALLE. Pintar
# antes de ese recorte final correría el corte, como ya cuidaba DEVKIT-106 H3
# para DETALLE por separado.
#
# <fondo_grupo>=1 (DEVKIT-135, quien agrupa por CARD en `mostrar_estado`
# decide cuáles) pinta la fila entera con `FONDO_GRUPO`. Se envuelve toda la
# fila ya armada, después de cualquier `pintar_rango` -mismo orden que el
# recorte final, por la misma razón: envolver antes correría el corte al
# contar los bytes ANSI como visibles-, y cada `\033[0m` que haya adentro
# (el reset de `colorear`, por ESTADO/TURNOS/lento) se reabre el fondo justo
# después: un reset a secas apaga *todo* el SGR, fondo incluido, y sin este
# parche el fondo se cortaría en la primera columna coloreada.
formatear_fila() {  # formatear_fila <skill> <clave> <pr> <origen> <edad> <duracion> <estado> <modelo> <turnos> <detalle> [idx=0] [fijo=1] [color=] [fondo_grupo=0]
  local skill=$1 clave=$2 pr=$3 origen=$4 edad=$5 duracion=$6 estado=$7 modelo=$8 turnos=$9 detalle=${10} \
        idx=${11:-0} fijo=${12:-1} color_habilitado=${13:-} fondo_grupo=${14:-0} frena="" utf glifo color icono_len \
        estado_texto glifo_lento glifo_lento_len ancho fila off_skill off_pr off_estado off_turnos off_detalle pr_texto \
        conflicto_txt conflicto_prefix conflicto_off conflicto_len
  # PR (DEVKIT-156): "#<número>" en la columna, no la URL completa que sigue
  # viajando en <pr> -esta función la recibe ya armada desde `estado_filas`,
  # que la arma con `url_de_pr`- para envolverla en el hipervínculo OSC 8 más
  # abajo, sin volver a construirla.
  if [ "$pr" = - ]; then pr_texto=-; else pr_texto="#${pr##*/}"; fi
  [ "$clave" = - ] || frena=$(bloquea_a "$clave")
  if [ -n "$frena" ]; then
    [ "$detalle" = - ] && detalle=$frena || detalle="$detalle; $frena"
  fi
  utf8_disponible && utf=1 || utf=0
  # "lento" (el detalle que deja `estado_filas` cuando un "en curso" supera
  # SKILL_TIMEOUT) suma su propio icono ámbar delante, aparte del girador de
  # ESTADO: son dos alarmas distintas, sigue en curso pero además va lento.
  glifo_lento_len=0
  case "$detalle" in
    lento|"lento;"*)
      glifo_lento=$([ "$utf" = 1 ] && printf '⚠' || printf '!')
      glifo_lento_len=${#glifo_lento}
      detalle="$glifo_lento $detalle"
      ;;
  esac
  ancho=$(ancho_terminal)
  detalle=$(recortar "$detalle" "$((ancho - ANCHO_COLUMNAS_FIJAS))")
  # "conflicto con main" (DEVKIT-262, la misma alarma ámbar que "lento" pero
  # sin su glifo: `estado_filas` ya la suma al DETALLE que trae esta función,
  # en cualquier posición -al final, si ya había otro motivo-). Se ubica
  # después del recorte de arriba, no antes: apéndice al final del texto,
  # es lo primero que un terminal angosto se come, y pintar un rango que ya
  # no existe correría el resto de la fila.
  conflicto_txt="conflicto con main"
  conflicto_off=0
  conflicto_len=0
  case "$detalle" in
    *"$conflicto_txt"*)
      conflicto_prefix=${detalle%%"$conflicto_txt"*}
      conflicto_off=${#conflicto_prefix}
      conflicto_len=${#conflicto_txt}
      ;;
  esac
  glifo=$(glifo_estado_fila "$estado" "$idx" "$fijo" "$utf")
  color=$(color_de_estado_fila "$estado")
  icono_len=${#glifo}
  # ESTADO en minúscula (DEVKIT-153), sin el glifo que ya va en la primera
  # columna: "Bloqueada"/"bloqueada", "CAMBIOS" y "Mergeado" son el único
  # token interno que matchean `glifo_estado_fila`/`color_de_estado_fila`
  # arriba; acá es donde se convierten al texto que de verdad ve la tabla.
  estado_texto=${estado,,}
  # "Clave" es el nombre propio del identificador de una card (DEVKIT-273).
  [ "$estado" != "sin Clave" ] || estado_texto=$estado
  off_skill=$ANCHO_ICONO
  off_pr=$((ANCHO_ICONO + ANCHO_SKILL + ANCHO_CARD))
  off_estado=$((off_pr + ANCHO_PR + ANCHO_LANZO + ANCHO_HACE + ANCHO_DURO))
  off_turnos=$((off_estado + ANCHO_ESTADO + ANCHO_MODELO))
  off_detalle=$((off_turnos + ANCHO_TURNOS))
  # SKILL y MODELO se recortan a su ancho antes de rellenar (DEVKIT-251): ambos
  # anchos salen de valores reales (las cinco skills del bucle, el esfuerzo más
  # largo de roles.toml) y ya no del máximo que la CLI podría producir, así que
  # una skill lanzada a mano o un `--esfuerzo` manual más largo que ese máximo
  # se recorta con "…" en vez de correr el resto de la fila.
  fila="$(rellenar "$glifo" "$ANCHO_ICONO")$(rellenar "$(recortar "$skill" "$((ANCHO_SKILL - 1))")" "$ANCHO_SKILL")$(rellenar "$clave" "$ANCHO_CARD")$(rellenar "$pr_texto" "$ANCHO_PR")$(rellenar "$origen" "$ANCHO_LANZO")"
  fila+="$(rellenar "$edad" "$ANCHO_HACE")$(rellenar "$duracion" "$ANCHO_DURO")$(rellenar "$estado_texto" "$ANCHO_ESTADO")"
  fila+="$(rellenar "$(recortar "$modelo" "$((ANCHO_MODELO - 1))")" "$ANCHO_MODELO")$(rellenar "$turnos" "$ANCHO_TURNOS")$detalle"
  [ "${#fila}" -le "$ancho" ] || fila=$(recortar "$fila" "$ancho")
  if [ "$color_habilitado" = 1 ]; then
    [ "$glifo_lento_len" -eq 0 ] || fila=$(pintar_rango "$fila" "$off_detalle" "$glifo_lento_len" ambar)
    [ "$conflicto_len" -eq 0 ] || fila=$(pintar_rango "$fila" "$((off_detalle + conflicto_off))" "$conflicto_len" ambar)
    # TURNOS excedido ("67/60!", DEVKIT-107).
    case "$turnos" in *'!') fila=$(pintar_rango "$fila" "$off_turnos" "$ANCHO_TURNOS" rojo) ;; esac
    # ESTADO en negrita y color solo para los veredictos de pr-review (DEVKIT-
    # 132), "mergeado" (DEVKIT-148) y "en curso" (DEVKIT-186): son los únicos
    # casos con "-negrita" en `color_de_estado_fila`. El resto de los estados
    # ya se distingue por el color del glifo en la primera columna, sin
    # duplicarlo sobre el texto. Va antes que PR (DEVKIT-156 H1): todo
    # envoltorio se aplica de <inicio> mayor a menor, y `off_estado` >
    # `off_pr`.
    case "$color" in *-negrita) fila=$(pintar_rango "$fila" "$off_estado" "$ANCHO_ESTADO" "$color") ;; esac
    # "sin Clave" (DEVKIT-273) pide que alguien renombre el PR: el texto va en
    # ámbar, no solo el glifo.
    [ "$estado" != "sin Clave" ] || fila=$(pintar_rango "$fila" "$off_estado" "$ANCHO_ESTADO" "$color")
    # PR (DEVKIT-156): el hipervínculo OSC 8 con la URL completa. Va antes de
    # SKILL y del icono, cuyos `off_*` son menores (ver el comentario de
    # `enlazar_rango`). Sin URL (solo el número, DEVKIT-273) no hay enlace.
    case "$pr" in http*) fila=$(enlazar_rango "$fila" "$off_pr" "${#pr_texto}" "$pr") ;; esac
    # SKILL en negrita para task-start (DEVKIT-134): distingue de un vistazo
    # la fila que abre una card de la que la continúa.
    [ "$skill" != task-start ] || fila=$(pintar_rango "$fila" "$off_skill" "$ANCHO_SKILL" negrita)
    # Icono en la posición 0, siempre el último envoltorio: ya no queda ningún
    # `off_*` menor por delante que este `pintar_rango` pudiera correr.
    # "en curso" queda afuera (DEVKIT-186) aunque ya tenga color: el girador
    # de esta columna es una alarma aparte que se distingue por moverse, no
    # por teñirse, y no debe competir con el ⚠ ámbar de "lento" que se le
    # suma al lado en DETALLE.
    [ -z "$color" ] || [ "$estado" = "en curso" ] || fila=$(pintar_rango "$fila" 0 "$icono_len" "$color")
  fi
  if [ "$color_habilitado" = 1 ] && [ "$fondo_grupo" = 1 ]; then
    fila=${fila//$'\033[0m'/$'\033[0m'$FONDO_GRUPO}
    fila="$FONDO_GRUPO$fila"$'\033[0m'
  fi
  printf '%s\n' "$fila"
}

# Última vez que algún lanzamiento terminó, de cualquier skill (DEVKIT-133,
# ancla de la fila "(en espera)"): la línea de cierre -éxito o error- más
# reciente de watch.log, tanto de un lanzamiento directo de `run_skill`
# (`$id terminado: `/`ALARMA: $id terminó con error (rc=N)`) como de uno
# lanzado por `--worker` (`devkit-run "..." terminado [$id]:`/`devkit-run
# "..." falló (rc=N) [$id]:`). "no lanzó"/"no arrancó" no cuentan: ninguno de
# los dos deja trabajo real terminado, así que no deberían reiniciar el
# tiempo ocioso. Vacío si watch.log no existe o no tiene ninguna.
ultima_actividad_ts() {  # ultima_actividad_ts <watch.log>
  local wlog=$1 linea
  [ -f "$wlog" ] || return 1
  linea=$(grep -E ' (terminado: |terminó con error \(rc=[0-9]+\)|terminado \[[^]]+\]:|falló \(rc=[0-9]+\) \[[^]]+\]:)' \
    "$wlog" | tail -1)
  [ -n "$linea" ] || return 1
  date -d "$(awk '{print $1}' <<<"$linea")" +%s 2>/dev/null
}

# Arranque del bucle (DEVKIT-133): respaldo de `ultima_actividad_ts` cuando
# watch.log todavía no tiene ningún cierre -un contenedor recién levantado-,
# sobre la línea que `watch.sh` deja al arrancar ("vigilancia iniciada").
arranque_bucle_ts() {  # arranque_bucle_ts <watch.log>
  local wlog=$1 linea
  [ -f "$wlog" ] || return 1
  linea=$(grep -E ' vigilancia iniciada ' "$wlog" | tail -1)
  [ -n "$linea" ] || return 1
  date -d "$(awk '{print $1}' <<<"$linea")" +%s 2>/dev/null
}

# Fila sintética "(en espera)" (DEVKIT-133): cuando ninguna fila de
# `estado_filas` está en curso, mide desde que terminó el último lanzamiento
# del proyecto -o desde que arrancó el bucle si todavía no hay ninguno- y
# explica qué espera. Devuelve vacío (rc=1) si no hay ningún punto de partida
# -watch.log inexistente o sin ninguna línea reconocible, el caso que ya
# cubre "sin lanzamientos registrados"- para no inventar una duración desde
# `ahora`. Mismo formato de columnas que `estado_filas`, así fluye por el
# mismo `formatear_fila` que el resto de la tabla.
# <bucle_texto> (DEVKIT-133 H2) es la salida de `senal_bucle`: con el bucle
# MUERTO o SIN SEÑAL nadie va a tomar la cola, así que DETALLE dice "bucle
# parado" en vez de "cola vacía"/"cola detenida: ...", que daría a entender que
# el sistema sigue esperando trabajo.
#
# Sin nada de lo de arriba, `detalle_cola` distingue la cola sin trabajo de la
# cola donde todo espera una dependencia (DEVKIT-467) o el merge de una card
# (DEVKIT-474).
#
# <motivo> (DEVKIT-269): con el bucle vivo y la cola con cards, `watch.sh`
# puede no tomarlas por un motivo que solo deja en watch.log, una vez
# (DEVKIT-101: "workspace sucio: ...", "otro agente: ..."); `modo pausa`/`modo
# alto` no salen del log sino de `modo_actual`, ver abajo. `motivo_espera_cola`
# lo rescata y DETALLE lo muestra en vez de "cola vacía", que aquí sería falso.
# Va antes que "cola detenida: ..." y después de "bucle parado": con el
# bucle muerto ningún motivo del log sigue vigente.
motivo_espera_cola() {  # motivo_espera_cola <watch.log>
  local wlog=$1 modo motivo
  # "modo pausa"/"modo alto" es un estado persistente, no un evento: watch.log
  # solo deja una línea al entrar en pausa, y cualquier cierre posterior (un
  # merge, un `dk <skill>` a mano) la taparía. Se lee de `modo_actual`, que
  # además cubre `alto` y no deja el motivo pegado al reanudar (DEVKIT-269, H2).
  modo=$(modo_actual)
  if [ "$modo" != trabajo ]; then
    printf 'modo %s: no se toma la siguiente card de la cola hasta reanudar\n' "$modo"
    return 0
  fi
  [ -f "$wlog" ] || return 0
  # Un solo recorrido: el último motivo queda vigente solo si ninguna línea
  # posterior es el lanzamiento de `lanzar_cola` (`cola-<n> terminado`/`falló`,
  # en watch.sh o en task-close.sh), `cola-<n> sin cards` (la cola se vació
  # sin lanzar nada, DEVKIT-269 H3), el de un `task-start` o un reinicio del
  # bucle -después de cualquiera de esos, el bucle ya pasó de largo el motivo
  # o perdió su memoria (`LANZAR_COLA_ULTIMO_MOTIVO`)-. El cierre de otra skill
  # (`task-close`, `task-fix`, `pr-review`...) no lo borra: `watch.sh` no vuelve
  # a avisar el mismo motivo, así que esa línea sigue siendo la única
  # explicación (DEVKIT-269, H1). Se comparan campos, no texto libre: un
  # archivo sucio llamado "terminado" no debe contar como cierre.
  motivo=$(awk '
    $2 ~ /^cola-[0-9]+$/ && $3 == "espera:" {
      m = substr($0, index($0, " espera: ") + 9); next
    }
    ($2 ~ /^cola-[0-9]+$/ && ($3 == "terminado:" || $3 == "falló")) ||
    ($2 ~ /^task-start-/ && $3 == "lanzando") ||
    ($2 ~ /^cola-[0-9]+$/ && $3 == "sin" && $4 == "cards:") ||
    ($2 == "vigilancia" && $3 == "iniciada") { m = "" }
    END { if (m != "") print m }
  ' "$wlog" | tr -s ' ' | sed 's/ *$//')
  [ -n "$motivo" ] || return 0
  printf '%s\n' "$motivo"
}

# Claves con el PR bloqueado y la card ya en `Revisión automática`, separadas
# por coma (DEVKIT-288). Las escribe `atender_bloqueado` de watch.sh, un
# archivo por Clave.
claves_esperando_comentario() {
  local f claves=""
  for f in "$ESPERA_COMENTARIO_DIR"/*; do
    [ -f "$f" ] || continue
    claves="${claves:+$claves, }${f##*/}"
  done
  printf '%s' "$claves"
}

# <filas> de `estado_filas` con DETALLE "esperando comentario en el PR" en la
# fila más reciente de cada Clave que lo espera, salvo que esté en curso.
anotar_esperando_comentario() {  # anotar_esperando_comentario <filas>
  local filas=$1 claves
  claves=$(claves_esperando_comentario)
  if [ -z "$claves" ] || [ -z "$filas" ]; then
    printf '%s' "$filas"
    return 0
  fi
  awk -F'\t' -v OFS='\t' -v claves="$claves" '
    BEGIN { n = split(claves, k, ", "); for (i = 1; i <= n; i++) espera[k[i]] = 1 }
    { linea[NR] = $0; if ($2 in espera) ultima[$2] = NR }
    END {
      for (c in ultima) marca[ultima[c]] = 1
      for (r = 1; r <= NR; r++) {
        $0 = linea[r]
        if ((r in marca) && $5 != "en curso") $6 = "esperando comentario en el PR"
        print
      }
    }
  ' <<<"$filas"
}

fila_en_espera() {  # fila_en_espera <watch.log> <ahora epoch> [bucle_texto]
  local wlog=$1 ahora=$2 bucle_texto=${3:-} t0 edad detalle motivo esperando
  t0=$(ultima_actividad_ts "$wlog") || t0=$(arranque_bucle_ts "$wlog") || return 1
  [ -n "$t0" ] || return 1
  edad=$((ahora - t0))
  # DEVKIT-388: la causa manda sobre "bucle parado" y sobre el modo.
  if [ -f "$SESION_FILE" ]; then
    detalle=$(aviso_sesion "$bucle_texto")
  elif grep -qE 'MUERTO|SIN SEÑAL' <<<"$bucle_texto"; then
    detalle="bucle parado"
  elif motivo=$(motivo_espera_cola "$wlog") && [ -n "$motivo" ]; then
    detalle=$motivo
  elif esperando=$(claves_esperando_comentario) && [ -n "$esperando" ]; then
    detalle="esperando comentario en el PR: $esperando"
  else
    detalle=$(detalle_cola)
  fi
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
    "(en espera)" - bucle "$(hace "$edad")" "en espera" "$detalle" - "$(hace "$edad")" - -
}

# Filas `sin Clave` (DEVKIT-273): un PR abierto cuyo título no da Clave queda
# fuera del ciclo. Salen de las líneas que deja `atender_sin_clave` en watch.sh,
# sin consultar sus datos a GitHub; la última línea de cada PR manda. Mismo
# formato que `estado_filas`, con el título en DETALLE.
filas_sin_clave() {  # filas_sin_clave <watch.log> <ahora epoch>
  local wlog=$1 ahora=$2 ts num titulo pr t0
  [ -f "$wlog" ] || return 0
  while IFS=$'\t' read -r -u 3 ts num titulo; do
    t0=$(date -d "$ts" +%s 2>/dev/null || echo "$ahora")
    # Sin owner/repo queda el número solo: la fila no puede perderlo.
    pr=$(url_de_pr "$num")
    [ "$pr" != - ] || pr=$num
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
      - - bucle "$(hace $((ahora - t0)))" "sin Clave" "${titulo:--}" - - - "$pr"
  done 3< <(awk '
    $2 != "PR" || $3 !~ /^#[0-9]+$/ { next }
    { n = substr($3, 2) }
    $4 == "sin" && $5 == "Clave" && $6 == "reconocible" {
      marca = "el bucle no lo toca: "
      if (!(n in visto)) { visto[n] = 1; orden[++total] = n }
      ts[n] = $1; titulo[n] = substr($0, index($0, marca) + length(marca))
    }
    $4 == "deja" && $5 == "de" && $6 == "estar" { delete ts[n] }
    END {
      for (i = 1; i <= total; i++) {
        n = orden[i]
        if (n in ts) printf "%s\t%s\t%s\n", ts[n], n, titulo[n]
      }
    }
  ' "$wlog")
}

# Imprime filas ya formateadas, recortadas al alto de la terminal (DEVKIT-97)
# con las más recientes al final del arreglo, y un resumen de cuántas
# quedaron afuera. Desde DEVKIT-135, el orden ya no es el cronológico puro de
# `estado_filas`: quien llama agrupó antes por CARD (`filas_agrupadas`), así
# que "las más recientes" son los grupos cuya fila más nueva quedó más abajo,
# no las filas más nuevas del log una por una. Sin esto, muchos lanzamientos
# desbordan `--seguir` y el redibujo en el sitio (`\033[H` en
# `cuadro_sin_parpadeo`) apila cuadros en vez de refrescar uno solo.
# `devkit-run --estado --todo` (`DEVKIT_ESTADO_TODO`) lo desactiva para verlas
# todas.
imprimir_tabla() {  # imprimir_tabla <fila formateada>...
  local -a filas=("$@")
  local total=${#filas[@]} max ini i restantes=0
  if [ -n "${DEVKIT_ESTADO_TODO:-}" ] || [ "$total" -eq 0 ]; then
    [ "$total" -eq 0 ] || printf '%s\n' "${filas[@]}"
    return 0
  fi
  max=$(( $(alto_terminal) - RESERVA_LINEAS_TABLA ))
  [ "$max" -ge 1 ] 2>/dev/null || max=1
  if [ "$total" -le "$max" ]; then
    printf '%s\n' "${filas[@]}"
    return 0
  fi
  ini=$(( total - max ))
  # Un separador de `agrupar_por_card` (`separador_grupo`, todo guiones) no
  # es una fila real (DEVKIT-135 H2): si el recorte lo deja como primera
  # línea visible, se descarta -sin la fila anterior que marcaba el cambio de
  # card, no explica nada ahí- y no cuenta para "quedaron afuera".
  [[ "${filas[ini]}" =~ ^-+$ ]] && ini=$((ini + 1))
  for ((i = 0; i < ini; i++)); do
    [[ "${filas[i]}" =~ ^-+$ ]] || restantes=$((restantes + 1))
  done
  printf '%s\n' "${filas[@]:ini}"
  printf '… %s filas más antiguas (dk --estado --todo para verlas)\n' "$restantes"
}

# Reordena <filas> (formato de `estado_filas`) agrupando por CARD -columna
# CLAVE- en vez del orden cronológico puro (DEVKIT-135): con muchas filas
# intercaladas (task-start, pr-review, task-fix, ... de cards distintas) no
# se distingue dónde termina una card y empieza otra sin leer la columna
# CARD fila por fila. Dentro de cada grupo se conserva el orden del log
# -Notas de la card-; los grupos se ordenan por la posición de su fila más
# reciente, así el grupo con la actividad más nueva queda al final, igual
# que ya quedaba con el orden cronológico puro (`imprimir_tabla` recorta las
# filas más viejas primero, arriba). Las filas sin Clave (`-`: la fila
# "(en espera)" de DEVKIT-133 y las "sin registro" de DEVKIT-81) no forman
# grupo -no hay CARD que agrupar-: quedan fuera de la agrupación, al final,
# en su orden original. awk, no bash puro: `estado_filas` ya entrega este
# formato por un pipe y el reordenamiento es más simple con arreglos nativos
# que con la manipulación de líneas de bash.
agrupar_por_card() {  # agrupar_por_card <filas>
  local filas=$1
  [ -n "$filas" ] || return 0
  awk -F'\t' '
    { lineas[NR] = $0; claves[NR] = $2 }
    $2 != "-" && !(($2) in visto) { visto[$2] = 1; orden[++n] = $2 }
    $2 != "-" { ultima[$2] = NR }
    END {
      for (i = 1; i <= n; i++) {
        for (j = i + 1; j <= n; j++) {
          if (ultima[orden[i]] > ultima[orden[j]]) {
            tmp = orden[i]; orden[i] = orden[j]; orden[j] = tmp
          }
        }
      }
      for (i = 1; i <= n; i++) {
        for (r = 1; r <= NR; r++) if (claves[r] == orden[i]) print lineas[r]
      }
      for (r = 1; r <= NR; r++) if (claves[r] == "-") print lineas[r]
    }
  ' <<<"$filas"
}

# Línea de separación entre dos grupos de CARD consecutivos cuando el color
# está deshabilitado (DEVKIT-135): sin fondo alterno que marque el cambio de
# card, una fila de guiones -tenue por ser un carácter discreto, no por un
# color que sin `color_habilitado` no existe- del mismo ancho que las filas
# de la tabla, para no desalinear la lectura vertical.
separador_grupo() {
  printf '%*s' "$(ancho_terminal)" '' | tr ' ' -
}

# Formatea <filas> agrupadas por CARD, alternando `FONDO_GRUPO` -o, sin
# color, el separador de guiones- en cada cambio de Clave (DEVKIT-135 H1):
# la misma función para la tabla plana y para cada bloque de Épica y el
# bloque "(sin Épica)" de `mostrar_estado`, que antes de este hallazgo
# imprimían sin pasar por `agrupar_por_card` y por eso no agrupaban ni
# alternaban fondo cuando había dos o más Épicas `En progreso`.
filas_agrupadas() {  # filas_agrupadas <filas> <idx> <fijo> <color>
  local filas=$1 idx=$2 fijo=$3 color_habilitado=$4
  local skill clave origen edad estado detalle modelo duracion turnos pr
  local grupo_idx=-1 clave_grupo_previa="" fondo_grupo
  while IFS=$'\t' read -r skill clave origen edad estado detalle modelo duracion turnos pr; do
    fondo_grupo=0
    if [ "$clave" != - ]; then
      if [ "$clave" != "$clave_grupo_previa" ]; then
        grupo_idx=$((grupo_idx + 1))
        [ "$grupo_idx" -eq 0 ] || [ "$color_habilitado" = 1 ] || printf '%s\n' "$(separador_grupo)"
        clave_grupo_previa=$clave
      fi
      [ $((grupo_idx % 2)) -eq 1 ] && fondo_grupo=1
    fi
    formatear_fila "$skill" "$clave" "$pr" "$origen" "$edad" "$duracion" "$estado" "$modelo" "$turnos" "$detalle" "$idx" "$fijo" "$color_habilitado" "$fondo_grupo"
  done < <(agrupar_por_card "$filas")
}

mostrar_estado() {  # mostrar_estado [permitir_refresco_cuota=1] [idx=0] [fijo=1] [color=] [filas=] [bucle_texto=]
  local permitir_refresco_cuota=${1:-1} idx=${2:-0} fijo=${3:-1} color_habilitado=${4:-}
  local filas skill clave origen edad estado detalle modelo duracion turnos pr
  # <filas> (DEVKIT-106 H5): quien ya llamó a `estado_filas` esta misma vuelta
  # -para el punto de la cabecera, en `seguir_estado`/`seguir_lanzamiento`/
  # una foto de `--estado` (`--foto`, o sin tty)- se las pasa acá para no leer watch.log/ps dos
  # veces por refresco y arriesgar que el punto y la tabla salgan de fotos
  # distintas. `$#` -ge 5, no el valor: una llamada sin filas activas de
  # verdad pasa una cadena vacía a propósito.
  local ahora_estado=${DEVKIT_AHORA:-$(date +%s)}
  if [ $# -ge 5 ]; then
    filas=$5
  else
    filas=$(estado_filas "$WATCH_LOG" "$ahora_estado")
  fi
  filas=$(anotar_esperando_comentario "$filas")
  # <bucle_texto> (DEVKIT-133 H2), sexto argumento: mismo <bucle> que ya
  # calculó quien llama para la cabecera (`senal_bucle`), pasado tal cual a
  # `fila_en_espera` para que DETALLE no diga "cola vacía" con el bucle
  # parado.
  local bucle_texto=${6:-}
  # Los PRs que el bucle no toca por su título (DEVKIT-273).
  local sin_clave
  sin_clave=$(filas_sin_clave "$WATCH_LOG" "$ahora_estado")
  [ -z "$sin_clave" ] || filas="${filas:+$filas$'\n'}$sin_clave"
  # Fila "(en espera)" (DEVKIT-133): sin ninguna en curso, se agrega al final
  # para medir el tiempo ocioso, con lo que el sistema espera en DETALLE.
  # `fila_en_espera` sale vacía (rc=1) sin ningún cierre ni arranque de bucle
  # que anclarla -watch.log inexistente o recién creado-, y la tabla queda
  # igual que antes de esta card.
  if ! printf '%s\n' "$filas" | awk -F'\t' '$5=="en curso"{f=1} END{exit !f}'; then
    local fila_espera
    if fila_espera=$(fila_en_espera "$WATCH_LOG" "$ahora_estado" "$bucle_texto"); then
      if [ -n "$filas" ]; then filas="$filas"$'\n'"$fila_espera"; else filas=$fila_espera; fi
    fi
  fi
  # Alerta de sesión caducada (DEVKIT-388), encima de la tabla: así no la
  # recorta ni el ancho ni el alto de la terminal.
  if [ -f "$SESION_FILE" ]; then
    local sesion_desde
    sesion_desde=$(cut -f1 "$SESION_FILE" 2>/dev/null)
    colorear rojo-negrita "ALERTA: $(aviso_sesion "$bucle_texto") (hace $(hace "$((ahora_estado - ${sesion_desde:-$ahora_estado}))"))" "$color_habilitado"
    printf '\n'
  fi
  if [ -z "$filas" ]; then
    echo "sin lanzamientos registrados en $WATCH_LOG"
  else
    # Épica de origen por Clave (DEVKIT-80): una consulta a la caché por
    # Clave distinta, no por fila. Agrupa la tabla solo si hay más de una
    # Épica `En progreso` entre las filas; con una sola, o ninguna, la tabla
    # queda plana como antes de esta card.
    local -A epica_de_clave
    local -a orden_epicas=()
    local clave_vista=""
    while IFS=$'\t' read -r skill clave origen edad estado detalle modelo duracion turnos pr; do
      [ "$clave" = - ] && continue
      case " $clave_vista " in *" $clave "*) continue ;; esac
      clave_vista="$clave_vista $clave"
      epica_de_clave[$clave]=$(epica_de "$clave")
      if [ -n "${epica_de_clave[$clave]}" ]; then
        local encontrada=0 e
        for e in "${orden_epicas[@]}"; do [ "$e" = "${epica_de_clave[$clave]}" ] && { encontrada=1; break; }; done
        [ "$encontrada" = 1 ] || orden_epicas+=("${epica_de_clave[$clave]}")
      fi
    done <<<"$filas"

    # DEVKIT-97 H5: la tabla agrupada por Épica (dos o más Épicas `En
    # progreso` entre las filas) no pasa por `imprimir_tabla` y no se recorta
    # al alto de la terminal -a diferencia de la tabla plana, más abajo.
    # Excepción a propósito, no un olvido: `ESTADO_FILAS` (20 por defecto) ya
    # acota cuántos lanzamientos del log llegan hasta acá, agrupar por Épica
    # es el caso menos frecuente (una sola card `En progreso` por Épica a la
    # vez, AGENTS.md), y recortar por grupo sin perder la cabecera de cada
    # Épica es harina de otro costal. Si esto empieza a desbordar `--seguir`
    # en la práctica, se resuelve aparte.
    if [ "${#orden_epicas[@]}" -ge 2 ]; then
      local primero=1 subset
      for e in "${orden_epicas[@]}"; do
        [ "$primero" = 1 ] || echo
        primero=0
        printf '%s\n' "$e"
        encabezado_tabla
        subset=""
        while IFS=$'\t' read -r skill clave origen edad estado detalle modelo duracion turnos pr; do
          [ "${epica_de_clave[$clave]:-}" = "$e" ] || continue
          subset+="$skill"$'\t'"$clave"$'\t'"$origen"$'\t'"$edad"$'\t'"$estado"$'\t'"$detalle"$'\t'"$modelo"$'\t'"$duracion"$'\t'"$turnos"$'\t'"$pr"$'\n'
        done <<<"$filas"
        # Agrupadas por CARD dentro de esta Épica, con `filas_agrupadas`
        # (DEVKIT-135 H1): antes de este hallazgo este bloque imprimía en
        # orden cronológico, sin agrupar ni alternar fondo.
        [ -z "$subset" ] || filas_agrupadas "${subset%$'\n'}" "$idx" "$fijo" "$color_habilitado"
      done
      # Filas sin Épica activa (sin Padre En progreso, o sin Clave): quedan
      # en un bloque aparte al final, no se pierden, también agrupadas por
      # CARD (DEVKIT-135 H1).
      local hay_sin=0
      subset=""
      while IFS=$'\t' read -r skill clave origen edad estado detalle modelo duracion turnos pr; do
        [ "$clave" != - ] && [ -n "${epica_de_clave[$clave]:-}" ] && continue
        if [ "$hay_sin" = 0 ]; then
          echo
          echo "(sin Épica)"
          encabezado_tabla
          hay_sin=1
        fi
        subset+="$skill"$'\t'"$clave"$'\t'"$origen"$'\t'"$edad"$'\t'"$estado"$'\t'"$detalle"$'\t'"$modelo"$'\t'"$duracion"$'\t'"$turnos"$'\t'"$pr"$'\n'
      done <<<"$filas"
      [ -z "$subset" ] || filas_agrupadas "${subset%$'\n'}" "$idx" "$fijo" "$color_habilitado"
    else
      encabezado_tabla
      # Agrupadas por CARD (DEVKIT-135), no en el orden cronológico puro de
      # `estado_filas`: cada grupo alterna `FONDO_GRUPO` con el siguiente -o,
      # sin color, una línea de guiones entre ambos- justo en el cambio de
      # Clave. Las filas sin Clave (la "(en espera)" de DEVKIT-133 y las "sin
      # registro" de DEVKIT-81) ya llegan al final por `agrupar_por_card` y no
      # alternan fondo ni separan nada: no son un grupo, y "al final" ya las
      # distingue de la tabla agrupada de arriba. `filas_agrupadas` (DEVKIT-135
      # H1) es la misma función que usan los bloques por Épica de arriba.
      local -a filas_fmt=()
      while IFS= read -r linea; do filas_fmt+=("$linea"); done \
        < <(filas_agrupadas "$filas" "$idx" "$fijo" "$color_habilitado")
      imprimir_tabla "${filas_fmt[@]}"
    fi
  fi
  mostrar_consumo "$permitir_refresco_cuota"
  mkdir -p "$(dirname "$ALARMAS_VISTAS")" 2>/dev/null
  wc -l <"$WATCH_LOG" 2>/dev/null >"$ALARMAS_VISTAS.tmp" && mv -f "$ALARMAS_VISTAS.tmp" "$ALARMAS_VISTAS" \
    || echo 0 >"$ALARMAS_VISTAS"
}

# Señal de vida del bucle para la cabecera de `--estado --seguir` (DEVKIT-81,
# reordenada por DEVKIT-97 con un caso nuevo). El indicador antiguo medía un
# solo tick con un umbral fijo (el doble de INTERVALO_BUCLE) sin importar qué
# corría en ese momento: `watch.sh` lanza pr-review/task-fix de forma
# síncrona -`run_skill` espera a que termine antes de seguir con el próximo
# PR- así que el tick "consultando GitHub" no puede llegar mientras esa skill
# sigue corriendo, y una corrección larga (13 min con DEVKIT-87) disparaba
# `SIN SEÑAL` con el bucle vivo. El tick es la línea que `pasada` deja en cada
# vuelta: "consultando GitHub" o, si no consulta, "sin consultar GitHub:
# <motivo>" (DEVKIT-494). Orden de las ramas, cada una excluye a las de abajo:
#   1. `watch.sh` no está en `ps`: `MUERTO`, no hay bucle que espere nada.
#   2. Una fila `en curso` de origen `bucle`, salvo `task-start` (DEVKIT-97
#      H2), explica la falta de tick: el bucle está esperando a esa skill, no
#      muerto. Sin alarma -si esa fila ya superó SKILL_TIMEOUT, la marca
#      "lento" vive en su propia fila de la tabla (`estado_filas`); esta línea
#      no la duplica ni la reemplaza. `task-start` con origen `bucle` viene de
#      `lanzar_cola` -> `cola.sh` -> `devkit-run.sh task-start`, que lanza
#      un worker con `nohup setsid` y vuelve enseguida (ver la cabecera de
#      este archivo): no bloquea a `watch.sh` como sí lo hace `run_skill` con
#      pr-review/task-fix/task-close/task-document (`--sync`, con `wait`).
#      Contarlo aquí taparía un SIN SEÑAL real de `watch.sh` mientras ese
#      worker, ajeno al tick, sigue corriendo.
#   3. Modo alto: `en modo alto`, sin mirar la edad del tick (DEVKIT-494). El
#      modo se lee de MODO_FILE, no del log: vale aunque la pasada que lo
#      anuncia no haya llegado. A cambio, en alto no se detecta un bucle colgado.
#   4. Sin skill ni modo que lo explique, el último tick (o su ausencia total)
#      más viejo que el doble de INTERVALO_BUCLE: `SIN SEÑAL` de verdad.
#   5. Cualquier otro caso: vivo, con la edad del último tick; "sin GitHub" si
#      ese tick dice que falta GH_TOKEN o .git. Lo decide el log y no el entorno
#      del monitor, que es otro proceso y puede tener otras variables.
# Por `ps` de PS_BIN y `estado_filas` sobre el mismo `wlog`, como el resto de
# este archivo, para poder fijarlo en la autoprueba.
# <color> no vacío pinta la rama `SIN SEÑAL`/`MUERTO` en rojo (DEVKIT-81 H4,
# mismo patrón que ROJO/RESET en prompt-status.sh). senal_bucle no puede
# decidirlo por su cuenta con `[ -t 1 ]`: seguir_estado la llama siempre
# dentro de `$(...)`, donde el descriptor 1 nunca es una terminal aunque la
# de verdad sí lo sea. El caso 2 nunca lleva color: no es una alarma del
# bucle.
senal_bucle() {  # senal_bucle <watch.log> <ahora epoch> [color]
  local wlog=$1 ahora=$2 color=${3:-} procesos tick t0 edad rojo='' reset=''
  local skill clave origen edad_fila estado detalle modelo n
  if [ -n "$color" ]; then rojo=$'\033[31m'; reset=$'\033[0m'; fi
  procesos=$("$PS_BIN" -eo args= -ww 2>/dev/null)
  if ! grep -qF 'watch.sh' <<<"$procesos"; then
    printf '%sbucle: MUERTO, no encuentro watch.sh en ps%s\n' "$rojo" "$reset"
    return 0
  fi
  while IFS=$'\t' read -r skill clave origen edad_fila estado detalle modelo; do
    if [ "$origen" = bucle ] && [ "$estado" = "en curso" ] && [ "$skill" != task-start ]; then
      if [ "$clave" = - ]; then
        printf 'bucle: esperando %s hace %s\n' "$skill" "$edad_fila"
      else
        n=${clave##*-}
        printf 'bucle: esperando %s-%s hace %s\n' "$skill" "$n" "$edad_fila"
      fi
      return 0
    fi
  done < <(estado_filas "$wlog" "$ahora")
  if [ "$(modo_actual)" = alto ]; then
    printf 'bucle: vivo, en modo alto no consulta GitHub\n'
    return 0
  fi
  tick=$(grep -E '^[^ ]+ (consultando GitHub$|sin consultar GitHub: )' "$wlog" 2>/dev/null | tail -1)
  if [ -z "$tick" ]; then
    printf '%sbucle: SIN SEÑAL, watch.sh vive pero sin ningún tick "consultando GitHub" todavía%s\n' "$rojo" "$reset"
    return 0
  fi
  t0=$(date -d "${tick%% *}" +%s 2>/dev/null || echo "$ahora")
  edad=$((ahora - t0))
  if [ "$edad" -gt "$((2 * INTERVALO_BUCLE))" ]; then
    printf '%sbucle: SIN SEÑAL hace %s%s\n' "$rojo" "$(hace "$edad")" "$reset"
  elif [[ $tick == *' falta GH_TOKEN o .git' ]]; then
    printf 'bucle: vivo sin GitHub (falta GH_TOKEN o .git), último tick hace %s\n' "$(hace "$edad")"
  else
    printf 'bucle: vivo, último tick hace %s\n' "$(hace "$edad")"
  fi
}

# `--seguir` sin parpadeo (DEVKIT-81): arma el cuadro completo en memoria y
# recién entonces lo imprime, con el cursor de vuelta al origen (`\033[H`) y
# `\033[J` (borra desde el cursor hasta el final) solo al terminar, para
# limpiar el resto de un cuadro anterior más largo sin borrar y volver a
# dibujar todo -que es lo que parpadea. Cada renglón lleva `\033[K` al final
# (DEVKIT-81 H3): sin eso, si ese mismo renglón viene más corto que en el
# cuadro anterior, queda el resto del texto viejo pegado a la derecha; `\033[J`
# solo limpia lo que queda debajo del último renglón, no a la derecha de uno
# más corto. El cursor se oculta con `tput civis` mientras refresca y se
# restaura con `tput cnorm` al salir, Ctrl-C incluido.
cuadro_sin_parpadeo() {  # cuadro_sin_parpadeo <cuadro>
  printf '\033[H%s\033[K\n\033[J' "${1//$'\n'/$'\033[K\n'}"
}

# Si un bucle sin nadie mirando puede seguir refrescando la cuota (H3,
# pr-review DEVKIT-78): pasado CUOTA_DESATENDIDO desde que arrancó <desde>, ya
# no. Compartida por seguir_estado y seguir_lanzamiento -- antes solo la
# aplicaba el primero, y el segundo (`--seguir <skill> <Clave>`) podía correr
# igual de desatendido durante un task-fix o pr-review largo.
calcular_permitir_refresco_cuota() {  # calcular_permitir_refresco_cuota <desde> <ahora>
  [ "$(( $2 - $1 ))" -lt "$CUOTA_DESATENDIDO" ] && printf 1 || printf 0
}

seguir_estado() {
  local i=0 frame ahora color_tty='' desde utf filas bucle punto
  desde=${DEVKIT_AHORA:-$(date +%s)}
  utf8_disponible && utf=1 || utf=0
  # Marca del aviso "headless" de `mostrar_consumo` (H2/H7 de pr-review en el
  # PR#142, DEVKIT-255): propia de esta sesión de `--seguir`, no de
  # RUN_DIR/CUOTA_CACHE -que sobreviven a la sesión y por eso antes el aviso
  # solo salía una vez por vida del contenedor. `mktemp` a secas deja el
  # archivo ya creado, y `mostrar_consumo` solo avisa si la marca *no existe*:
  # el aviso no salía nunca. Se crea el directorio y la marca vive adentro,
  # sin existir todavía -`mostrar_consumo` es quien la crea la primera vez.
  # Se borra siempre al salir, con o sin tty.
  local aviso_consumo_dir aviso_consumo
  aviso_consumo_dir=$(mktemp -d)
  aviso_consumo="$aviso_consumo_dir/aviso"
  export DEVKIT_CONSUMO_AVISO=$aviso_consumo
  # El trap EXIT sigue vivo después de que esta función retorne -y con ella,
  # su ámbito de variables `local`-, así que la ruta va dentro de comillas
  # dobles: se sustituye al registrar el trap, no al dispararse. Con comillas
  # simples, `set -u` revienta con "aviso_consumo_dir: unbound variable"
  # apenas el script termina de verdad, porque la variable local ya no existe.
  trap "rm -rf '$aviso_consumo_dir'" EXIT
  if [ -t 1 ]; then
    tput civis 2>/dev/null
    trap "tput cnorm 2>/dev/null; rm -rf '$aviso_consumo_dir'" EXIT
    trap "tput cnorm 2>/dev/null; rm -rf '$aviso_consumo_dir'; exit 130" INT TERM
    color_tty=1
  fi
  while true; do
    ahora=${DEVKIT_AHORA:-$(date +%s)}
    # `COLUMNS`/`LINES` de verdad, tomados acá afuera (DEVKIT-97): adentro del
    # `$(...)` de más abajo `tput` ya no ve la tty real -mismo problema que
    # `color` en `senal_bucle`-, y se toman de nuevo en cada vuelta por si el
    # humano cambió el tamaño de la ventana mientras `--seguir` corría.
    if [ -t 1 ]; then export COLUMNS=$(tput cols 2>/dev/null) LINES=$(tput lines 2>/dev/null); fi
    # El punto de la cabecera (DEVKIT-106) lee las mismas <filas> y el mismo
    # <bucle> que ya arma esta vuelta para `mostrar_estado`/`senal_bucle`, y
    # se las pasa a `mostrar_estado` como quinto argumento (DEVKIT-106 H5):
    # sin esto, `mostrar_estado` volvía a leer watch.log/ps por su cuenta y el
    # punto y la tabla podían salir de fotos distintas.
    filas=$(estado_filas "$WATCH_LOG" "$ahora")
    bucle=$(senal_bucle "$WATCH_LOG" "$ahora" "$color_tty")
    punto=$(punto_estado "$filas" "$bucle" "$i" 0 "$utf" "$color_tty")
    # `frame=$(...)` recorta *todos* los saltos de línea finales de lo que
    # captura, no uno solo (DEVKIT-97/DEVKIT-85): con "...\n\n" al final del
    # `printf`, la sustitución se comía las dos líneas en blanco antes de que
    # `frame+=` pegara la tabla, y la fila de títulos quedaba pegada a la
    # cabecera. El separador se agrega aparte, después de la sustitución.
    frame=$(printf 'dk --estado  %s %s  %s  (cada %ss; Ctrl-C para salir)\n%s' \
      "$(date +%T)" "$punto" "$(texto_modo "$color_tty")" "$ESTADO_INTERVALO" "$bucle")
    frame+=$'\n\n'
    frame+=$(mostrar_estado "$(calcular_permitir_refresco_cuota "$desde" "$ahora")" "$i" 0 "$color_tty" "$filas" "$bucle")
    i=$((i + 1))
    if [ -t 1 ]; then
      cuadro_sin_parpadeo "$frame"
    else
      printf '%s\n' "$frame"
    fi
    sleep "$ESTADO_INTERVALO"
  done
}

# `--seguir <skill> <Clave>` (DEVKIT-82): en vez de devolver el prompt tras
# lanzar, se queda mostrando `--estado` -mismo redibujo sin parpadeo que
# `seguir_estado`- hasta que ESTE lanzamiento (identificado por <id>, el
# nombre del log sin ".log") deje su línea de cierre en watch.log, y esa
# línea es la última que imprime. El trap de Ctrl-C corre siempre, no solo
# con terminal: un doble sin tty en la autoprueba también necesita el aviso.
# No mata al worker -nada en este trap lo toca-: ya nació en su propia sesión
# con `setsid`, así que una señal real de la terminal no lo alcanza.
# <pid> (H3, DEVKIT-82) es el PID del worker que lanzó `$!`: si `kill -0`
# falla (murió por SIGKILL, OOM u otra causa que no deja resumen) y sigue
# fallando pasado `MARGEN_LANZAMIENTO_MUERTO`, el monitor no espera para
# siempre -antes se quedaba corriendo hasta que algo externo lo cortara-, lo
# dice y sale con un código distinto de cero.
# Pasado CUOTA_DESATENDIDO desde que arrancó (H3, pr-review DEVKIT-78), deja
# de refrescar la cuota sola -mismo tope que seguir_estado, vía
# calcular_permitir_refresco_cuota-: un task-fix o pr-review largo también
# corre desatendido.
seguir_lanzamiento() {  # seguir_lanzamiento <id> <pid del worker>
  local id=$1 pid=$2 i=0 frame ahora color_tty='' resumen_final muerto_desde=0 desde utf filas bucle punto
  desde=${DEVKIT_AHORA:-$(date +%s)}
  utf8_disponible && utf=1 || utf=0
  # Marca del aviso "headless" (H2/H7 de pr-review en el PR#142, DEVKIT-255):
  # mismo criterio que seguir_estado, ver su comentario.
  local aviso_consumo_dir aviso_consumo
  aviso_consumo_dir=$(mktemp -d)
  aviso_consumo="$aviso_consumo_dir/aviso"
  export DEVKIT_CONSUMO_AVISO=$aviso_consumo
  # Comillas dobles, no simples (mismo motivo que en seguir_estado): el trap
  # EXIT dispara después de que esta función retorne, con sus `local` ya
  # fuera de ámbito, y `set -u` revienta con "unbound variable" si la ruta se
  # busca recién ahí en vez de quedar fija al registrar el trap.
  trap "rm -rf '$aviso_consumo_dir'" EXIT
  if [ -t 1 ]; then tput civis 2>/dev/null; color_tty=1; fi
  trap '
    [ -t 1 ] && tput cnorm 2>/dev/null
    rm -rf "$aviso_consumo_dir"
    printf "dk: Ctrl-C cierra el monitor; el lanzamiento \"%s\" sigue en curso (síguelo con dk --estado)\n" "$id"
    exit 130
  ' INT TERM
  while true; do
    ahora=${DEVKIT_AHORA:-$(date +%s)}
    # COLUMNS/LINES de verdad, tomados acá afuera: mismo motivo que en
    # seguir_estado (DEVKIT-97).
    if [ -t 1 ]; then export COLUMNS=$(tput cols 2>/dev/null) LINES=$(tput lines 2>/dev/null); fi
    # Punto de cabecera (DEVKIT-106): mismas <filas>/<bucle> de esta vuelta,
    # ver el comentario de seguir_estado.
    filas=$(estado_filas "$WATCH_LOG" "$ahora")
    bucle=$(senal_bucle "$WATCH_LOG" "$ahora" "$color_tty")
    punto=$(punto_estado "$filas" "$bucle" "$i" 0 "$utf" "$color_tty")
    # Mismo recorte de "$(...)" que en seguir_estado (DEVKIT-97/DEVKIT-85):
    # el separador va aparte de la sustitución que trae senal_bucle.
    frame=$(printf 'dk --seguir %s  %s %s  (cada %ss; Ctrl-C solo cierra el monitor)\n%s' \
      "$id" "$(date +%T)" "$punto" "$ESTADO_INTERVALO" "$bucle")
    frame+=$'\n\n'
    frame+=$(mostrar_estado "$(calcular_permitir_refresco_cuota "$desde" "$ahora")" "$i" 0 "$color_tty" "$filas" "$bucle")
    i=$((i + 1))
    if [ -t 1 ]; then
      cuadro_sin_parpadeo "$frame"
    else
      printf '%s\n' "$frame"
    fi
    resumen_final=$(grep -E "devkit-run \".*\" (terminado|falló \(rc=[0-9]+\)) \[$id\]:" "$WATCH_LOG" 2>/dev/null | tail -1)
    if [ -n "$resumen_final" ]; then
      [ -t 1 ] && tput cnorm 2>/dev/null
      printf '%s\n' "$resumen_final"
      return 0
    fi
    if [ -n "$pid" ] && ! kill -0 "$pid" 2>/dev/null; then
      if [ "$muerto_desde" -eq 0 ]; then
        muerto_desde=$ahora
      elif [ "$((ahora - muerto_desde))" -ge "$MARGEN_LANZAMIENTO_MUERTO" ]; then
        [ -t 1 ] && tput cnorm 2>/dev/null
        printf 'dk: el lanzamiento "%s" murió sin dejar resumen en %s\n' "$id" "$WATCH_LOG"
        return 71
      fi
    else
      muerto_desde=0
    fi
    sleep "$ESTADO_INTERVALO"
  done
}

# Tabla de `--tablero` (DEVKIT-82): Clave, Estado, Tipo y PR, "#<número>"
# desde DEVKIT-156 -mismo formato que la columna PR de `--estado`, ver
# `ANCHO_PR`/`formatear_fila`.
encabezado_tablero() {
  printf '%s%s%s%s%s\n' "$(rellenar CLAVE 12)" "$(rellenar ESTADO 22)" "$(rellenar TIPO 10)" \
    "$(rellenar PR "$ANCHO_PR")" 'BLOQUEA A'
}

# <idx>/<fijo>/<color> (DEVKIT-106): mismos iconos y mismo punto de cabecera
# que `--estado`, ver `glifo_estado_tablero`. La columna ESTADO tampoco crece:
# "Revisión automática" mide 19 y el icono+espacio ocupan 2 de los 3 que le
# sobran a la columna de 22.
formatear_fila_tablero() {  # formatear_fila_tablero <clave> <estado> <tipo> <pr> [idx=0] [fijo=1] [color=]
  local clave=$1 estado=$2 tipo=$3 pr=$4 idx=${5:-0} fijo=${6:-1} color_habilitado=${7:-} \
        frena utf glifo color estado_col icono_len pr_texto prefijo fila numpr
  # DEVKIT-250: un PR draft pisa el Estado real de Notion -"En progreso" o
  # "Revisión automática" mientras el humano decide qué hacer con él- porque
  # ya no es trabajo activo del ciclo: watch.sh no lo va a tocar mientras
  # siga en draft, y mostrarlo como "en curso" (girando) sería mentir.
  # DEVKIT-262: un PR en conflicto con main pisa igual -mismo criterio,
  # "Conflicto con main" cae en el ámbar por defecto de
  # `glifo_estado_tablero`/`color_de_estado_tablero`, ninguno de los casos
  # con nombre propio- salvo que ya esté en draft, que manda primero: un
  # draft no se puede mergear de todos modos y GitHub no calcula
  # `mergeable` sobre él.
  if [ "$pr" != - ]; then
    numpr=${pr##*/}
    case "$numpr" in
      ''|*[!0-9]*) ;;
      *)
        if pr_es_draft "$numpr"; then
          estado=Borrador
        elif pr_tiene_conflicto "$numpr"; then
          estado="Conflicto con main"
        fi
        ;;
    esac
  fi
  frena=$(bloquea_a "$clave")
  utf8_disponible && utf=1 || utf=0
  glifo=$(glifo_estado_tablero "$estado" "$idx" "$fijo" "$utf")
  color=$(color_de_estado_tablero "$estado")
  estado_col=$(rellenar "$glifo $estado" 22)
  if [ -n "$color" ] && [ "$color_habilitado" = 1 ]; then
    icono_len=${#glifo}
    estado_col="$(colorear "$color" "${estado_col:0:icono_len}" 1)${estado_col:icono_len}"
  fi
  # PR (DEVKIT-156): "#<número>" envuelto en el hipervínculo OSC 8 a la URL
  # completa que trae Notion, igual que `formatear_fila`. <prefijo> mide su
  # ancho ya armado -no una suma de constantes- porque `estado_col` puede
  # traer el color de arriba adentro, con sus propios bytes ANSI.
  if [ "$pr" = - ]; then pr_texto=-; else pr_texto="#${pr##*/}"; fi
  prefijo="$(rellenar "$clave" 12)$estado_col$(rellenar "$tipo" 10)"
  fila="$prefijo$(rellenar "$pr_texto" "$ANCHO_PR")${frena#bloquea a: }"
  if [ "$color_habilitado" = 1 ] && [ "$pr_texto" != - ]; then
    fila=$(enlazar_rango "$fila" "${#prefijo}" "${#pr_texto}" "$pr")
  fi
  printf '%s\n' "$fila"
}

# Cards activas del proyecto (DEVKIT-82): una consulta a Notion (`notion.sh
# activas`), agrupadas por Épica de origen cuando hay más de una Épica `En
# progreso` -mismo patrón que `mostrar_estado` (DEVKIT-80)-, y "bloquea a" con
# la misma caché que `--estado` (`bloquea_a`, DEVKIT-63). A diferencia de
# `--estado`, que solo dispara el refresco de esas cachés en segundo plano
# porque de todos modos hay algo que mostrar mientras llegan (los procesos, el
# log), `--tablero` las asegura en primer plano (`asegurar_bloqueos_cache`,
# `asegurar_epicas_cache`) antes de agrupar: con la caché fría, la primera
# vuelta paga hasta tres consultas -activas, bloqueos y epicas-, no una sola
# (H1 de pr-review en DEVKIT-82: antes salía plano y sin "bloquea a" la
# primera vez, porque esas dos cachés recién arrancaban a llenarse detrás).
mostrar_tablero() {  # mostrar_tablero [idx=0] [fijo=1] [color=]
  local idx=${1:-0} fijo=${2:-1} color_habilitado=${3:-}
  local codigo filas
  codigo=$(project_code)
  if [ -z "$codigo" ]; then
    echo "dk --tablero: no encuentro \"project\" en $WS/.devkit/devkit.toml"
    return 1
  fi
  if ! filas=$("$NOTION_BIN" activas "$codigo" 2>&1); then
    printf 'dk --tablero: no se pudo leer Notion: %s\n' "$filas" >&2
    return 1
  fi
  if [ "$(jq 'length' <<<"$filas" 2>/dev/null)" = 0 ]; then
    echo "sin cards activas en el proyecto $codigo"
    return 0
  fi
  asegurar_bloqueos_cache
  asegurar_epicas_cache
  asegurar_draft_cache
  asegurar_conflict_cache
  local clave estado tipo pr
  local -A epica_de_clave
  local -a orden_epicas=()
  while IFS= read -r clave; do
    [ -n "$clave" ] || continue
    epica_de_clave[$clave]=$(epica_de "$clave")
    if [ -n "${epica_de_clave[$clave]}" ]; then
      local encontrada=0 e
      for e in "${orden_epicas[@]}"; do [ "$e" = "${epica_de_clave[$clave]}" ] && { encontrada=1; break; }; done
      [ "$encontrada" = 1 ] || orden_epicas+=("${epica_de_clave[$clave]}")
    fi
  done < <(jq -r '.[].clave' <<<"$filas")

  if [ "${#orden_epicas[@]}" -ge 2 ]; then
    local primero=1
    for e in "${orden_epicas[@]}"; do
      [ "$primero" = 1 ] || echo
      primero=0
      printf '%s\n' "$e"
      encabezado_tablero
      while IFS=$'\t' read -r clave estado tipo pr; do
        [ "${epica_de_clave[$clave]:-}" = "$e" ] && formatear_fila_tablero "$clave" "$estado" "$tipo" "$pr" "$idx" "$fijo" "$color_habilitado"
      done < <(jq -r '.[] | [.clave, .estado, (.tipo // "" | if . == "" then "-" else . end), (.pr // "" | if . == "" then "-" else . end)] | @tsv' <<<"$filas")
    done
    local hay_sin=0
    while IFS=$'\t' read -r clave estado tipo pr; do
      [ -n "${epica_de_clave[$clave]:-}" ] && continue
      if [ "$hay_sin" = 0 ]; then
        echo
        echo "(sin Épica)"
        encabezado_tablero
        hay_sin=1
      fi
      formatear_fila_tablero "$clave" "$estado" "$tipo" "$pr" "$idx" "$fijo" "$color_habilitado"
    done < <(jq -r '.[] | [.clave, .estado, (.tipo // "" | if . == "" then "-" else . end), (.pr // "" | if . == "" then "-" else . end)] | @tsv' <<<"$filas")
  else
    encabezado_tablero
    while IFS=$'\t' read -r clave estado tipo pr; do
      formatear_fila_tablero "$clave" "$estado" "$tipo" "$pr" "$idx" "$fijo" "$color_habilitado"
    done < <(jq -r '.[] | [.clave, .estado, (.tipo // "" | if . == "" then "-" else . end), (.pr // "" | if . == "" then "-" else . end)] | @tsv' <<<"$filas")
  fi
}

# `--tablero --seguir` (DEVKIT-82): mismo redibujo sin parpadeo y cursor
# oculto que `seguir_estado`, pero cada `TABLERO_INTERVALO` (30 s, no 3: cada
# vuelta paga una consulta real a Notion, sin la caché de 30 s que sí
# protege a `--estado`).
seguir_tablero() {
  local i=0 frame ahora color_tty='' utf filas bucle punto
  utf8_disponible && utf=1 || utf=0
  if [ -t 1 ]; then
    tput civis 2>/dev/null
    trap 'tput cnorm 2>/dev/null' EXIT
    trap 'tput cnorm 2>/dev/null; exit 130' INT TERM
    color_tty=1
  fi
  while true; do
    ahora=${DEVKIT_AHORA:-$(date +%s)}
    # Punto de cabecera (DEVKIT-106): el mismo que `--estado`, calculado
    # sobre `estado_filas`/`senal_bucle` de WATCH_LOG -es la misma realidad
    # (¿hay algo lanzado ahora mismo? ¿el bucle vive?), sin importar cuál
    # tabla la esté mostrando.
    filas=$(estado_filas "$WATCH_LOG" "$ahora")
    bucle=$(senal_bucle "$WATCH_LOG" "$ahora" "$color_tty")
    punto=$(punto_estado "$filas" "$bucle" "$i" 0 "$utf" "$color_tty")
    # Mismo recorte de "$(...)" que en seguir_estado (DEVKIT-97/DEVKIT-85):
    # el separador va aparte de la sustitución que trae senal_bucle.
    frame=$(printf 'dk --tablero  %s %s  %s  (cada %ss; Ctrl-C para salir)\n%s' \
      "$(date +%T)" "$punto" "$(texto_modo "$color_tty")" "$TABLERO_INTERVALO" "$bucle")
    frame+=$'\n\n'
    frame+=$(mostrar_tablero "$i" 0 "$color_tty")
    i=$((i + 1))
    if [ -t 1 ]; then
      cuadro_sin_parpadeo "$frame"
    else
      printf '%s\n' "$frame"
    fi
    sleep "$TABLERO_INTERVALO"
  done
}

# --- devkit-run --costos [<Clave>] (DEVKIT-89) ------------------------------
# Mide el costo por card desde costos.log, que sobrevive a `devkit recreate`.
# Solo suma cifras que ya están en el log (costo=, turnos=, duracion=);
# prohibido estimar (misma regla que DEVKIT-62). `--costos <Clave>` marca con
# "!" pegado al número de turnos las filas que superaron el presupuesto
# vigente en roles.toml para ese skill (DEVKIT-94); el resumen de proyecto
# (sin Clave) agrega turnos de varios skills por card y no tiene un único
# presupuesto contra el que comparar, así que no lleva marca.

# Precarga `CLAVE_DE_PR_CACHE` con una sola llamada a `gh pr list`, en vez de
# una `gh pr view` por cada PR distinto del log (H3 de pr-review en
# DEVKIT-89, segunda vuelta): `costos_filas` resuelve la Clave de *todas* las
# líneas de pr-review/task-close antes de filtrar por la Clave pedida, así
# que sin esto un solo `--costos-totales <Clave>` paga un `gh pr view` por
# cada PR distinto que haya pasado por el proyecto. `--limit` acota el costo
# de esta llamada; un PR más viejo que el límite no queda en la caché y cae
# al `gh pr view` individual de `clave_de_pr`, que sigue siendo correcto,
# solo más lento para ese caso puntual.
poblar_cache_pr() {  # poblar_cache_pr <archivo de caché>
  local cache=$1
  "$GH_BIN" pr list --state all --limit 500 --json number,title 2>/dev/null \
    | jq -r '.[] | ((.title | capture("^((feat|fix|chore)\\((?<a>[A-Z][A-Z0-9]+-[0-9]+)\\):|(?<b>[A-Z][A-Z0-9]+-[0-9]+))") | .a // .b) // "-") as $c | [(.number|tostring), $c] | @tsv' \
    2>/dev/null >>"$cache"
}

# Clave de un PR, por su título (mismo patrón que `key_of` en watch.sh). "-"
# si `gh` no responde o el título no trae Clave: nunca se inventa.
# `CLAVE_DE_PR_CACHE`, si está seteada, apunta a un archivo "num<TAB>clave"
# que evita repetir `gh pr view` por cada línea de pr-review/task-close que
# comparte PR (H3 de pr-review en DEVKIT-89): `costos_filas` y
# `costos_resumen_proyecto` llaman a esta función una vez por card y por
# fila dentro de un `< <(...)`, así que un array en memoria no sobrevive
# entre esas invocaciones; un archivo sí, sin importar el subshell. La
# arman `mostrar_costos` y `--costos-totales`, dueños de la corrida
# completa, con `poblar_cache_pr` antes de la primera lectura.
clave_de_pr() {  # clave_de_pr <número de PR>
  local num=$1 titulo clave hit
  if [ -n "${CLAVE_DE_PR_CACHE:-}" ] && [ -f "$CLAVE_DE_PR_CACHE" ]; then
    hit=$(grep -m1 -E "^$num	" "$CLAVE_DE_PR_CACHE" 2>/dev/null | cut -f2)
    if [ -n "$hit" ]; then
      [ "$hit" = - ] && return 0
      printf '%s' "$hit"
      return 0
    fi
  fi
  titulo=$("$GH_BIN" pr view "$num" --json title --jq .title 2>/dev/null)
  clave=$(printf '%s\n' "$titulo" | sed -nE 's/^((feat|fix|chore)\(([A-Z][A-Z0-9]+-[0-9]+)\):|([A-Z][A-Z0-9]+-[0-9]+)).*/\3\4/p')
  if [ -n "${CLAVE_DE_PR_CACHE:-}" ]; then
    printf '%s\t%s\n' "$num" "${clave:--}" >> "$CLAVE_DE_PR_CACHE" 2>/dev/null
  fi
  printf '%s' "$clave"
}

# Clave de un lanzamiento. task-start/task-fix/task-document/epic-plan la
# traen en el propio prompt; pr-review y el cierre de task-close solo traen
# el número de PR (mismo caso especial que `estado_filas` con pr-review), así
# que se resuelve con `clave_de_pr`. "-" si no hay ninguna.
clave_de_lanzamiento() {  # clave_de_lanzamiento <prompt> <id>
  local prompt=$1 id=$2 clave num
  clave=$(printf '%s' "$prompt" | grep -oE '[A-Z][A-Z0-9]+-[0-9]+' | head -1)
  if [ -z "$clave" ]; then
    num=$(printf '%s' "$id" | grep -oE '^(pr-review|task-close)-[0-9]+' | grep -oE '[0-9]+$')
    [ -z "$num" ] || clave=$(clave_de_pr "$num")
  fi
  printf '%s' "${clave:--}"
}

# Línea de cierre ("terminado"/"falló") de un <id>, la primera tras su línea
# "lanzando" en <línea> (mismo emparejamiento que `estado_filas` en watch.sh,
# sin las ramas de "en curso"/"no arrancó": aquí solo interesa lo que ya
# cerró). Un cierre con error cuenta igual que uno exitoso (H2 de pr-review en
# DEVKIT-89), así que se empareja también "$id falló (rc=" (task-close-N,
# cola-N) y "ALARMA: $id terminó con error" (`run_skill` en watch.sh, que
# no deja línea "$id terminado:" cuando falla). "$id no lanzó: " también
# cierra (DEVKIT-107 H2): sin esto, un pr-review que no lanzó (por ejemplo
# "ya revisado en <sha>") y que luego se relanza con el mismo id -mismo head,
# tras un devkit-fix sin push- deja sin emparejar su propio cierre; la
# búsqueda salta hasta el "terminado" del relanzamiento y `costos_filas`
# cuenta ese costo dos veces, una por cada "lanzando". Los IDs no son únicos
# para siempre -se reinician en cada `devkit recreate`, igual que en
# watch.log-, así que se empareja con el cierre más cercano, no con uno
# global.
costos_cierre_de() {  # costos_cierre_de <archivo> <línea de "lanzando"> <id>
  local file=$1 desde=$2 id=$3
  tail -n +"$((desde + 1))" "$file" 2>/dev/null | grep -m1 -E \
    "^[^ ]+ ($id (terminado|falló \(rc=[0-9]+\)|no lanzó): |ALARMA: $id terminó con error \(rc=[0-9]+\): |devkit-run \".*\" (terminado|falló \(rc=[0-9]+\)) \[$id\]:)"
}

# Un campo "campo=N" de una línea de cierre, vacío si no está (bash no gasta
# modelo: task-close no deja costo= ni turnos=).
costos_campo() {  # costos_campo <línea> <campo>
  printf '%s' "$1" | grep -oE "$2=[0-9.]+" | head -1 | cut -d= -f2
}

# Una fila TSV por lanzamiento cerrado, filtrando por Clave si se da:
# fecha, clave, skill, id, modelo/esfuerzo/ronda, turnos, costo, duracion(s).
# Cubre las cinco skills con línea "lanzando" (task-start, pr-review,
# task-fix, task-document, epic-plan) más el cierre de task-close por el
# bucle (DEVKIT-55), que no tiene "lanzando" propia: se busca aparte, por su
# id `task-close-<num>`, sin duplicar los que ya salieron por la vía normal
# (un `devkit-run task-close` manual no pasa por aquí: DEVKIT-55 lo resuelve
# como `exec` directo a task-close.sh, sin línea "lanzando").
costos_filas() {  # costos_filas <archivo> [Clave]
  local file=$1 filtro=${2:-} ln ts id origen prompt logf modelo esfuerzo ronda
  local -A vistos=()
  local skill clave cierre c t d
  while IFS=$'\t' read -r ln ts id origen prompt logf modelo esfuerzo ronda; do
    [ -n "$id" ] || continue
    vistos[$id]=1
    clave=$(clave_de_lanzamiento "$prompt" "$id")
    [ -z "$filtro" ] || [ "$clave" = "$filtro" ] || continue
    skill=${prompt#/}; skill=${skill%% *}
    cierre=$(costos_cierre_de "$file" "$ln" "$id")
    # Un cierre "no lanzó" (DEVKIT-107 H2) no tiene costo ni turnos: no es un
    # lanzamiento real de claude -p, sino review-prep.sh/task-begin.sh
    # cortando antes. Se descarta en vez de imprimir una fila en blanco.
    case "$cierre" in *" no lanzó: "*) continue ;; esac
    c=$(costos_campo "${cierre:-}" costo); t=$(costos_campo "${cierre:-}" turnos); d=$(costos_campo "${cierre:-}" duracion)
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$ts" "$clave" "$skill" "$id" "$modelo" "$esfuerzo" "$ronda" "${t:--}" "${c:--}" "${d:--}"
  done < <(lanzamientos "$file")
  while IFS=: read -r ln resto; do
    [[ $resto =~ ^([^ ]+)\ task-close-([0-9]+)\ (terminado|falló) ]] || continue
    id="task-close-${BASH_REMATCH[2]}"
    [ -n "${vistos[$id]:-}" ] && continue
    ts=${BASH_REMATCH[1]}
    clave=$(clave_de_pr "${BASH_REMATCH[2]}")
    [ -z "$filtro" ] || [ "$clave" = "$filtro" ] || continue
    printf '%s\t%s\ttask-close\t%s\t-\t-\t-\t-\t-\t-\n' "$ts" "${clave:--}" "$id"
  done < <(grep -nE ' task-close-[0-9]+ (terminado|falló)' "$file" 2>/dev/null)
}

# Turnos, costo, minutos y revisiones (lanzamientos de pr-review) de una
# card, sumando solo lo presente en costos.log. La usan la fila TOTAL de
# `--costos <Clave>` y task-close.sh, para la línea "Costo: ..." del
# comentario de cierre (misma función, DEVKIT-89 criterio 4). Sin filas para
# la Clave, no imprime nada: un "0 turnos, 0 USD" sería una medición
# inventada, no una lectura de costos.log (H5 de pr-review en DEVKIT-89).
costos_totales_card() {  # costos_totales_card <Clave>
  local clave=$1 turnos_tot=0 costo_tot=0 dur_tot=0 revisiones=0 filas=0
  local ts c_clave skill id modelo esfuerzo ronda t c d
  while IFS=$'\t' read -r ts c_clave skill id modelo esfuerzo ronda t c d; do
    [ -n "$skill" ] || continue
    filas=1
    [ "$skill" != pr-review ] || revisiones=$((revisiones + 1))
    [ "$t" = - ] || turnos_tot=$((turnos_tot + t))
    [ "$c" = - ] || costo_tot=$(awk -v a="$costo_tot" -v b="$c" 'BEGIN{printf "%.4f", a+b}')
    [ "$d" = - ] || dur_tot=$((dur_tot + d))
  done < <(costos_filas "${COSTOS_LOG:-/dev/null}" "$clave")
  [ "$filas" = 1 ] || return 1
  printf '%s\t%s\t%s\t%s' "$turnos_tot" "$costo_tot" "$((dur_tot / 60))" "$revisiones"
}

# Tabla de una card: una fila por lanzamiento y una fila TOTAL.
costos_tabla_card() {
  local clave=$1 ts c_clave skill id modelo esfuerzo ronda t c d modelo_col min filas=0 presupuesto t_col
  # FECHA mide 27, no 21 (H7 de pr-review en DEVKIT-89): el timestamp con
  # zona (`2026-09-18T10:05:00-05:00`) mide 25, y `rellenar` no trunca.
  printf '%s%s%s%s%s%s\n' "$(rellenar SKILL 16)" "$(rellenar FECHA 27)" "$(rellenar MODELO/ESFUERZO/RONDA 28)" \
    "$(rellenar TURNOS 8)" "$(rellenar COSTO 10)" MIN
  while IFS=$'\t' read -r ts c_clave skill id modelo esfuerzo ronda t c d; do
    [ -n "$skill" ] || continue
    filas=1
    if [ "$modelo" = - ] || [ -z "$modelo" ]; then modelo_col=-
    elif [ "$ronda" = - ] || [ -z "$ronda" ]; then modelo_col="$modelo/$esfuerzo"
    else modelo_col="$modelo/$esfuerzo r$ronda"; fi
    min=-
    [ "$d" = - ] || min=$((d / 60))
    t_col=$t
    if [ "$t" != - ] && [ -n "$t" ]; then
      presupuesto=$(presupuesto_de_skill "$skill")
      if [ -n "$presupuesto" ] && [ "$t" -gt "$presupuesto" ] 2>/dev/null; then
        t_col="${t}!"
      fi
    fi
    printf '%s%s%s%s%s%s\n' "$(rellenar "$skill" 16)" "$(rellenar "$ts" 27)" "$(rellenar "$modelo_col" 28)" \
      "$(rellenar "$t_col" 8)" "$(rellenar "$c" 10)" "$min"
  done < <(costos_filas "$COSTOS_LOG" "$clave")
  if [ "$filas" = 0 ]; then
    echo "Sin lanzamientos de $clave en $COSTOS_LOG."
    return 0
  fi
  local turnos_tot costo_tot min_tot revisiones
  IFS=$'\t' read -r turnos_tot costo_tot min_tot revisiones < <(costos_totales_card "$clave")
  printf '%s%s%s%s%s%s\n' "$(rellenar TOTAL 16)" "$(rellenar - 27)" "$(rellenar - 28)" \
    "$(rellenar "$turnos_tot" 8)" "$(rellenar "$costo_tot" 10)" "$min_tot ($revisiones revisiones)"
}

# Sin argumento: una fila por card con al menos un cierre exitoso de
# task-close en los últimos 30 días, con la suma de todos sus lanzamientos,
# más el promedio. Es la serie histórica del criterio de aceptación: mide si
# las hijas 4 a 8 de la Épica DEVKIT-86 bajan el costo, sin estimar nada. Un
# `task-close-N falló` no cierra la card -queda para el siguiente ciclo del
# bucle-, así que no cuenta aquí (H2 de pr-review en DEVKIT-89); sí aparece
# como fila en `costos_filas`/`costos_tabla_card`, porque ese lanzamiento
# igual costó turnos.
costos_resumen_proyecto() {
  local corte hoy_epoch
  hoy_epoch=$(date +%s)
  corte=$((hoy_epoch - 30 * 86400))
  local -a cerradas=()
  local ts c_clave skill id resto
  while IFS=: read -r ln resto; do
    [[ $resto =~ ^([^ ]+)\ task-close-([0-9]+)\ terminado ]] || continue
    ts=${BASH_REMATCH[1]}
    [ "$(date -d "$ts" +%s 2>/dev/null || echo 0)" -ge "$corte" ] || continue
    c_clave=$(clave_de_pr "${BASH_REMATCH[2]}")
    [ "$c_clave" != - ] && [ -n "$c_clave" ] || continue
    case " ${cerradas[*]:-} " in *" $c_clave "*) continue ;; esac
    cerradas+=("$c_clave")
  done < <(grep -nE ' task-close-[0-9]+ terminado' "$COSTOS_LOG" 2>/dev/null)
  if [ "${#cerradas[@]}" -eq 0 ]; then
    echo "Sin cards cerradas en los últimos 30 días en $COSTOS_LOG."
    return 0
  fi
  printf '%s%s%s%s%s\n' "$(rellenar CARD 14)" "$(rellenar TURNOS 8)" "$(rellenar COSTO 10)" \
    "$(rellenar MIN 6)" REVISIONES
  local turnos costo min revisiones suma_turnos=0 suma_costo=0 suma_min=0 suma_rev=0 n=0
  for c_clave in "${cerradas[@]}"; do
    IFS=$'\t' read -r turnos costo min revisiones < <(costos_totales_card "$c_clave")
    printf '%s%s%s%s%s\n' "$(rellenar "$c_clave" 14)" "$(rellenar "$turnos" 8)" "$(rellenar "$costo" 10)" \
      "$(rellenar "$min" 6)" "$revisiones"
    suma_turnos=$((suma_turnos + turnos))
    suma_costo=$(awk -v a="$suma_costo" -v b="$costo" 'BEGIN{printf "%.4f", a+b}')
    suma_min=$((suma_min + min))
    suma_rev=$((suma_rev + revisiones))
    n=$((n + 1))
  done
  printf '%s%s%s%s%s\n' "$(rellenar PROMEDIO 14)" "$(rellenar "$((suma_turnos / n))" 8)" \
    "$(rellenar "$(awk -v a="$suma_costo" -v n="$n" 'BEGIN{printf "%.4f", a/n}')" 10)" \
    "$(rellenar "$((suma_min / n))" 6)" "$(awk -v a="$suma_rev" -v n="$n" 'BEGIN{printf "%.1f", a/n}')"
}

mostrar_costos() {  # mostrar_costos [Clave]
  if [ ! -f "$COSTOS_LOG" ]; then
    echo "Sin costos.log todavía: ningún lanzamiento se registró desde que existe DEVKIT-89."
    return 0
  fi
  if [ -n "${1:-}" ]; then costos_tabla_card "$1"; else costos_resumen_proyecto; fi
}

run_tests() {
  local fail=0 tmp
  # El directorio de ejecución con el que arrancó la suite (DEVKIT-638): vacío,
  # y así debe terminar. Se anota antes de que algún caso cambie RUN_DIR.
  local centinela=$RUN_DIR
  check() {
    local name=$1 want=$2 got=$3
    if [ "$want" = "$got" ]; then
      printf 'ok   %-58s %s\n' "$name" "$got"
    else
      printf 'FAIL %-58s esperado %s, obtenido %s\n' "$name" "$want" "${got:-<vacío>}"
      fail=1
    fi
  }
  # Aislamiento (DEVKIT-638): `--test` llega aquí con DEVKIT_RUN_DIR en un
  # centinela vacío. Cualquier archivo que aparezca ahí lo escribió un caso que,
  # sin el centinela, habría tocado el /run/devkit real.
  restos_de() {  # restos_de <directorio>: sus archivos en una línea
    find "$1" -mindepth 1 -printf '%P\n' 2>&1 | LC_ALL=C sort | paste -sd' ' -
  }
  check_aislamiento() {  # check_aislamiento <directorio>
    check "aislamiento: el centinela sigue vacío" "" "$(restos_de "$1")"
  }
  # Esperas de la suite (DEVKIT-640): ningún caso duerme un tiempo fijo para
  # "dar tiempo". `esperar` sondea hasta que la condición se cumple, con un tope
  # común; sale con 1 si vence.
  local tope_espera=30
  esperar() {  # esperar <comando...>
    local fin=$((SECONDS + tope_espera))
    until "$@"; do
      [ "$SECONDS" -lt "$fin" ] || return 1
      sleep 0.05
    done
  }
  espera_linea() { esperar grep -qsE "$2" "$1"; }  # espera_linea <archivo> <patrón>
  sin_fondo() { [ -z "$(jobs -pr)" ]; }
  # `mostrar_estado` y, antes de volver, lo que dejó en segundo plano: en un
  # subshell propio, `jobs` solo ve lo que lanzó esta llamada.
  mostrar_estado_y_fondo() { (mostrar_estado "$@" >/dev/null; esperar sin_fondo); }
  # Doble de `claude` que vive hasta que la prueba lo suelta, con 300 s de tope
  # por si la prueba muere antes. `<ruta>.vivo` aparece cuando ya puede recibir
  # la suelta.
  doble_retenido() {  # doble_retenido <ruta>; stdin: lo que hace al soltarlo
    mkfifo "$1.suelta"
    {
      cat <<FIN
#!/usr/bin/env bash
case "\$*" in *"-p ok"*) printf '{"result":"ok"}\n'; exit 0 ;; esac
exec 3<>"$1.suelta"
echo \$\$ >"$1.vivo"
read -r -t 300 -u 3 _
FIN
      cat
    } >"$1"
    chmod +x "$1"
  }
  soltar_doble() { printf 'x\n' 1<>"$1.suelta"; }  # soltar_doble <ruta>
  # Candado de las pruebas (DEVKIT-388, H4): se toma en segundo plano y se
  # suelta cuando watch.log anota que alguien lo espera, no tras un tiempo
  # fijo: con el contenedor cargado, el worker puede llegar tarde. Vuelve con
  # el candado ya tomado y deja el pid en `tenedor`. Con un segundo argumento,
  # el `ps` de la prueba (más abajo) agrega esa línea, un `claude -p` ajeno,
  # mientras dura el candado (DEVKIT-639).
  avisos_candado() {  # avisos_candado <watch.log>
    local n
    n=$(grep -c 'espera: otra skill ocupa el workspace' "$1" 2>/dev/null)
    echo "${n:-0}"
  }
  retener_candado() {  # retener_candado <run_dir> [línea de ps del ajeno]
    local dir=$1 ajeno=${2:-} previos t=0
    previos=$(avisos_candado "$dir/watch.log")
    rm -f "$dir/candado-tomado"
    (
      exec 9>"$dir/skill.lock"
      flock 9
      [ -z "$ajeno" ] || printf '%s\n' "$ajeno" >"$ps_dir/ajeno"
      : >"$dir/candado-tomado"
      n=0
      while [ "$(avisos_candado "$dir/watch.log")" -le "$previos" ] && [ "$n" -lt 600 ]; do
        sleep 0.1
        n=$((n + 1))
      done
      rm -f "$ps_dir/ajeno"
    ) &
    tenedor=$!
    while [ ! -e "$dir/candado-tomado" ] && [ "$t" -lt 600 ]; do sleep 0.1; t=$((t + 1)); done
  }

  # Los dobles de `claude` de esta autoprueba no entienden `mcp list`
  # (DEVKIT-65): sin apagar la comprobación aquí, cada lanzamiento de abajo
  # la vería como "sin Notion" y no llegaría a correr. Los casos que sí
  # prueban la comprobación la reactivan a mano con DEVKIT_NOTION_CHECK=1.
  export DEVKIT_NOTION_CHECK=0

  # Ancho/alto amplios por defecto (DEVKIT-97 H1): sin esto, un COLUMNS/LINES
  # heredado de quien corre `--test` (una terminal angosta, un `COLUMNS=80` de
  # otra invocación) angostaba los checks que no fijan su propio tamaño. Los
  # que sí necesitan un tamaño puntual lo fijan aparte con
  # `COLUMNS=... LINES=... <comando>`, que pisa esta exportación solo para esa
  # invocación.
  export COLUMNS=200 LINES=1000

  # Ningún caso depende de los `claude -p` que haya en la máquina (DEVKIT-639):
  # un `ps` propio, primero en el PATH, esconde de los listados (`-e`) los que
  # no nacieron de esta corrida. Son de la corrida los que llevan su temporal en
  # la ruta: con TMPDIR ahí, todo `mktemp` de aquí en adelante queda debajo. Si
  # existe `$ps_dir/ajeno`, agrega su contenido: es el ajeno que monta H1. Para
  # que CI compruebe el filtro en toda la suite, cada listado trae además un
  # ajeno fijo (99990) antes de filtrar: el caso que lo vea, falla.
  local ps_dir ps_real ps_filtrado
  ps_dir=$(mktemp -d) || return 1
  ps_real=$(command -v ps)
  export TMPDIR="$ps_dir"
  mkdir "$ps_dir/bin"
  {
    printf '#!/usr/bin/env bash\nreal=${PS_REAL_PRUEBA:-%q}\nraiz=%q\n' "$ps_real" "$ps_dir"
    cat <<'FIN'
case " $* " in *" -e"*) ;; *) exec "$real" "$@" ;; esac
{ "$real" "$@"; rc=$?; echo '99990 claude -p --model fable'; exit "$rc"; } | awk -v raiz="$raiz/" '
  index($0, raiz) || /devkit-run\.sh/ || !/claude.* -p( |$)/ { print; next }
  $1 == 99990 { printf "" > (raiz "fijo-escondido") }'
rc=${PIPESTATUS[0]}
[ ! -f "$raiz/ajeno" ] || cat "$raiz/ajeno"
exit "$rc"
FIN
  } >"$ps_dir/bin/ps"
  printf '#!/usr/bin/env bash\necho "101 claude -p --model fable"\necho "102 bash %s/claude -p --model modelo-x"\n' \
    "$ps_dir" >"$ps_dir/tabla-fija"
  chmod +x "$ps_dir/bin/ps" "$ps_dir/tabla-fija"
  export PATH="$ps_dir/bin:$PATH"
  ps_filtrado=$(PS_REAL_PRUEBA="$ps_dir/tabla-fija" ps -eo pid=,args= -ww)
  check "ps de la prueba: de un ajeno y uno de la corrida, queda este" \
    "102 bash $ps_dir/claude -p --model modelo-x" "$ps_filtrado"
  printf 'nota ps de la prueba (devkit-run): de un claude -p ajeno y uno de la corrida queda: %s\n' \
    "${ps_filtrado:-ninguno}"
  check "ps de la prueba: el ajeno fijo estaba en el listado y quedó escondido" 1 \
    "$([ -e "$ps_dir/fijo-escondido" ] && echo 1 || echo 0)"
  printf 'nota ps de la prueba (devkit-run): cada listado -e lleva el ajeno fijo "99990 claude -p --model fable"\n'

  check "rol de pr-review" revision "$(role_of '/pr-review 31')"
  check "rol de epic-plan" revision "$(role_of '/epic-plan DEVKIT-1')"
  # DEVKIT-55: task-close y task-block son bash; el rol que los agrupaba ya no
  # existe en la tabla del template. Fuera de dev no hay ../agents: se busca
  # la tabla como ROLES_FILE, y un archivo ausente cuenta 0.
  local tabla_template="$HERE/../agents/roles.toml"
  [ -f "$tabla_template" ] || tabla_template="${DEVKIT_ROLES_FILE_FALLBACK:-/opt/devkit/template/agents/roles.toml}"
  check "roles.toml del template sin rol contabilidad" 0 \
    "$(cat "$tabla_template" 2>/dev/null | grep -c '^contabilidad\.')"
  check "rol de task-start" implementacion "$(role_of '/task-start')"
  check "rol de task-fix" implementacion "$(role_of '/task-fix DEVKIT-44')"
  check "rol de task-submit" implementacion "$(role_of '/task-submit DEVKIT-44')"
  check "rol de task-document" implementacion "$(role_of '/task-document DEVKIT-44')"

  # Comprobación de concurrencia (DEVKIT-54, Ampliación 2). La tabla imita lo
  # que devolvió `ps` el 2026-09-16: tres procesos propios del lanzador más el
  # `claude -p` propio, que es de donde salió el falso positivo. Solo el
  # `claude -p` ajeno debe aparecer.
  local tabla propios
  propios="37786 37792 37794"
  tabla='37786 bash /workspace/devkit/scripts/devkit-run.sh --worker /task-start DEVKIT-54 /run/devkit/task-start-3.log opus high 40
37792 bash /workspace/devkit/scripts/devkit-run.sh --worker /task-start DEVKIT-54 /run/devkit/task-start-3.log opus high 40
37793 bash /workspace/devkit/scripts/devkit-run.sh --worker /task-start DEVKIT-54 /run/devkit/task-start-3.log opus high 40
37794 claude -p /task-start DEVKIT-54 --model opus --effort high --output-format json
40001 claude -p /pr-review 38 --model fable --effort high --output-format json'
  check "concurrencia: solo cuenta el claude -p ajeno" \
    "40001 claude -p /pr-review 38 --model fable --effort high --output-format json" \
    "$(printf '%s\n' "$tabla" | filtrar_agentes "$propios")"
  # El vigilante (37793) no está en la lista de propios y aun así se descarta,
  # porque sus argumentos son los de devkit-run.sh: sin esa regla, un
  # lanzamiento se vería a sí mismo como agente ajeno.
  check "concurrencia: sin ajenos, el workspace está libre" "" \
    "$(printf '%s\n' "$tabla" | grep -v '^40001 ' | filtrar_agentes "$propios")"
  # DEVKIT-77: `--otros-agentes` identifica su propio `claude -p` entre los
  # ancestros (37794), no el vigilante (37793, argumentos de devkit-run.sh) ni
  # el `claude -p` ajeno (40001, ni siquiera está en la lista de ancestros).
  check "concurrencia: identifica el propio claude -p entre los ancestros" \
    '37794 claude -p "/task-start DEVKIT-54"' \
    "$(printf '%s\n' "$tabla" | grep -E '^(37786|37792|37793|37794) ' | propio_de)"
  local propio_rc=0 propio_sin
  propio_sin=$(printf '%s\n' "$tabla" | grep -E '^(37786|37792|37793) ' | propio_de) || propio_rc=$?
  check "concurrencia: sin un claude -p propio entre los ancestros, no hay salida" "" "$propio_sin"
  check "concurrencia: sin un claude -p propio entre los ancestros, sale con error" 1 "$propio_rc"

  # DEVKIT-247, H1: con el prompt por stdin, el `claude -p` real ya no trae
  # "-p /<skill>" en `ps`. `filtrar_agentes` no le presta atención al
  # contenido después de "-p" y sigue encontrándolo igual; `propio_de` sí
  # necesita `skill_de_entorno` para identificar cuál es.
  local tabla_nueva proc_concurrencia
  tabla_nueva='37793 bash /workspace/devkit/scripts/devkit-run.sh --worker /task-start DEVKIT-54 /run/devkit/task-start-3.log opus high 40
37794 claude -p --model opus --effort high --output-format json
40002 claude -p --model fable --effort high --output-format json'
  check "concurrencia: filtrar_agentes con el formato nuevo (sin skill en argv)" \
    "40002 claude -p --model fable --effort high --output-format json" \
    "$(printf '%s\n' "$tabla_nueva" | filtrar_agentes "37793 37794")"
  proc_concurrencia=$(mktemp -d)
  mkdir -p "$proc_concurrencia/37794"
  printf 'DEVKIT_SKILL=task-start\0' >"$proc_concurrencia/37794/environ"
  check "concurrencia: propio_de con el formato nuevo resuelve por el entorno" \
    '37794 claude -p "/task-start"' \
    "$(printf '%s\n' "$tabla_nueva" | grep -E '^(37793|37794) ' \
       | DEVKIT_PROC_DIR="$proc_concurrencia" propio_de)"
  rm -rf "$proc_concurrencia"

  # DEVKIT-79: lanzamiento_duplicado encuentra el worker vivo del mismo
  # prompt, sin confundirse con un `claude -p` de otra card.
  local tabla_dup
  tabla_dup='50001 bash /workspace/devkit/scripts/devkit-run.sh --worker /task-start DEVKIT-9 /run/devkit/task-start-1.log opus high 40
50002 claude -p /task-fix DEVKIT-9 --model opus --effort high --output-format json'
  check "lanzamiento_duplicado: encuentra el worker vivo del mismo prompt" 50001 \
    "$(printf '%s\n' "$tabla_dup" | lanzamiento_duplicado '/task-start DEVKIT-9')"
  check "lanzamiento_duplicado: sin coincidencia, no hay salida" "" \
    "$(printf '%s\n' "$tabla_dup" | lanzamiento_duplicado '/task-start DEVKIT-99')"
  local tabla_dup2
  tabla_dup2='50003 claude -p /task-start DEVKIT-9 --model opus --effort high --output-format json'
  check "lanzamiento_duplicado: encuentra el claude -p vivo del mismo prompt" 50003 \
    "$(printf '%s\n' "$tabla_dup2" | lanzamiento_duplicado '/task-start DEVKIT-9')"
  # H1 de pr-review en el PR #56: una Clave que es prefijo de otra no debe
  # dar falso positivo.
  local tabla_dup3
  tabla_dup3='50004 claude -p /task-start DEVKIT-79 --model opus --effort high --output-format json'
  check "lanzamiento_duplicado: Clave prefijo de otra no da falso positivo" "" \
    "$(printf '%s\n' "$tabla_dup3" | lanzamiento_duplicado '/task-start DEVKIT-7')"
  # DEVKIT-97: el rechazo de lanzamiento duplicado sigue viendo el `claude -p`
  # vivo aunque su prompt real lleve el volcado de la card entera detrás
  # (DEVKIT-90) -el prompt que se compara (`/task-start DEVKIT-94`) es un
  # prefijo del que trae `ps`, con un espacio del "\n\n" aplanado justo
  # después, así que el patrón de siempre ya lo encuentra.
  local tabla_dup4
  tabla_dup4="50005 claude -p /task-start DEVKIT-94  ## Card - Clave: DEVKIT-94 $(printf 'relleno %.0s' $(seq 1 100)) --model opus --effort high --output-format json"
  check "lanzamiento_duplicado: encuentra el claude -p vivo aunque el prompt real lleve la card entera" 50005 \
    "$(printf '%s\n' "$tabla_dup4" | lanzamiento_duplicado '/task-start DEVKIT-94')"

  tmp=$(mktemp -d)
  trap 'rm -rf "$tmp"' RETURN
  # La fila "(en espera)" refresca ESPERA_CACHE en segundo plano (DEVKIT-467):
  # que ninguna prueba escriba la del contenedor.
  ESPERA_CACHE="$tmp/espera-global/espera.cache"
  ESPERA_LOCK="$tmp/espera-global/espera.lock"
  # Tampoco lee las esperas de comentario del contenedor (DEVKIT-288): una card
  # real esperando cambiaría el DETALLE de la fila "(en espera)".
  ESPERA_COMENTARIO_DIR="$tmp/sin-esperas"
  # Ni las marcas de "sin auto-merge" (DEVKIT-274).
  SIN_AUTOMERGE_DIR="$tmp/sin-marcas"
  # Las demás cachés del panel (DEVKIT-638): `mostrar_estado` las escribe desde
  # este mismo proceso, y sus rutas ya se resolvieron al cargar el script, así
  # que el `export DEVKIT_RUN_DIR` de más abajo no las mueve.
  mkdir -p "$tmp/panel"
  ALARMAS_VISTAS="$tmp/panel/alarmas-vistas"
  BLOQUEOS_CACHE="$tmp/panel/bloqueos.cache" BLOQUEOS_LOCK="$tmp/panel/bloqueos.lock"
  EPICAS_CACHE="$tmp/panel/epicas.cache" EPICAS_LOCK="$tmp/panel/epicas.lock"
  DRAFT_CACHE="$tmp/panel/draft.cache" DRAFT_LOCK="$tmp/panel/draft.lock"
  CONFLICT_CACHE="$tmp/panel/conflict.cache" CONFLICT_LOCK="$tmp/panel/conflict.lock"

  # Git propio (DEVKIT-488): las pruebas crean repos, y la identidad y la rama
  # por defecto de quien corre `--test` no pueden decidir el resultado. Un
  # runner de CI no trae ninguna de las dos.
  # El ignore global repite las líneas que `entrypoint.sh` instala en el
  # contenedor y que `task-submit` da por puestas.
  printf '.devkit/costos.log\n.devkit/pr-body.md\n.devkit/review-*.md\n' >"$tmp/gitignore"
  printf '[user]\n\tname = prueba\n\temail = prueba@example.invalid\n[init]\n\tdefaultBranch = main\n[core]\n\texcludesfile = %s\n' \
    "$tmp/gitignore" >"$tmp/gitconfig"
  export GIT_CONFIG_GLOBAL="$tmp/gitconfig" GIT_CONFIG_NOSYSTEM=1
  # Y su propio directorio de estado: un caso que no fije el suyo escribía en
  # el /run/devkit del contenedor, y donde no existe (CI) no llegaba a correr.
  export DEVKIT_RUN_DIR="$tmp/run-defecto"
  mkdir -p "$DEVKIT_RUN_DIR"

  # Dobles de notion.sh y gh para la ronda (DEVKIT-61). Responden desde
  # $RONDA_DIR: `card-<Clave>.json`, `pr-view.json` (comentarios del PR) y
  # `pr-list.json`; sin archivo, fallan como un servicio caído. Se exportan
  # para que ningún lanzamiento de esta prueba (task-fix, task-document)
  # consulte la card real en Notion ni el PR real en GitHub.
  export RONDA_DIR="$tmp/ronda"
  mkdir -p "$RONDA_DIR"
  # Repo aislado para pr_de_clave: sin card ni PR en los dobles, cae a buscar
  # una rama `<tipo>/<Clave>-` en el workspace. Sin este repo vacío usaría el
  # workspace real (WS por defecto) y una rama real que calzara con la Clave
  # de prueba (DEVKIT-99) volvería flaky el caso "sin PR ni rama" (DEVKIT-104).
  git init -q "$tmp/ronda-ws"
  cat >"$tmp/notion-doble" <<'FIN'
#!/usr/bin/env bash
case "$1" in
  card) cat "$RONDA_DIR/card-$2.json" 2>/dev/null ;;
  comentar) printf '%s\t%s\n' "$2" "$3" >>"$RONDA_DIR/comentarios" ;;
esac
FIN
  cat >"$tmp/gh-doble" <<'FIN'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$RONDA_DIR/gh-llamadas"
case "$1 $2" in
  "pr view") cat "$RONDA_DIR/pr-view.json" 2>/dev/null ;;
  "pr list") cat "$RONDA_DIR/pr-list.json" 2>/dev/null ;;
  *) exit 1 ;;
esac
FIN
  chmod +x "$tmp/notion-doble" "$tmp/gh-doble"
  export DEVKIT_NOTION_BIN="$tmp/notion-doble" DEVKIT_GH_BIN="$tmp/gh-doble"
  NOTION_BIN="$tmp/notion-doble" GH_BIN="$tmp/gh-doble"

  # Doble de task-begin.sh (DEVKIT-90), exportado para el resto de la
  # autoprueba: las pruebas de más abajo que lanzan task-start no giran
  # alrededor de sus pasos mecánicos (workspace, rama, Notion) y no necesitan
  # un repositorio git completo solo para que el agente arranque. Las pruebas
  # que sí prueban task-begin.sh de verdad anulan esta variable con el
  # binario real, por invocación.
  cat >"$tmp/task-begin-doble" <<'FIN'
#!/usr/bin/env bash
echo "- Clave: $1"
echo "- Título: card de prueba"
FIN
  chmod +x "$tmp/task-begin-doble"
  export DEVKIT_TASK_BEGIN_BIN="$tmp/task-begin-doble"

  # Doble de review-prep.sh (DEVKIT-93), exportado igual que el de
  # task-begin.sh: dice que siempre hay algo que revisar, sin tocar gh ni
  # Notion, para que las pruebas de más abajo que lanzan "/pr-review ..." sin
  # probar la preparación en sí no dependan del PR 9 de verdad. Las pruebas
  # que sí prueban la preparación anulan esta variable por invocación.
  cat >"$tmp/review-prep-doble" <<'FIN'
#!/usr/bin/env bash
echo "## Card
material de prueba"
FIN
  chmod +x "$tmp/review-prep-doble"
  export DEVKIT_REVIEW_PREP_BIN="$tmp/review-prep-doble"

  # Un doble de `claude` que no gasta cuota: responde bien a cualquier
  # `--model`, así sirve tanto para las comprobaciones de disponibilidad como
  # para los lanzamientos de punta a punta de más abajo.
  local doble
  doble="$tmp/claude"
  cat >"$doble" <<'FIN'
#!/usr/bin/env bash
printf '{"result":"listo","total_cost_usd":0.02,"num_turns":3}\n'
FIN
  chmod +x "$doble"

  cat >"$tmp/roles.toml" <<'FIN'
frontera = ["modelo-barato", "modelo-medio", "modelo-fuerte"]
implementacion.model_index = 1
implementacion.effort = "low"
implementacion.max_turns = 15
revision.model_index = 3
revision.effort = "high"
revision.max_turns = 50
epic-plan.effort = "max"
FIN

  check "campo model_index de implementación" "1" \
    "$(ROLES_FILE="$tmp/roles.toml" role_field implementacion model_index)"
  check "campo model_index de revisión" "3" \
    "$(ROLES_FILE="$tmp/roles.toml" role_field revision model_index)"
  check "anulación de esfuerzo por skill (epic-plan)" "max" \
    "$(ROLES_FILE="$tmp/roles.toml" role_field epic-plan effort)"
  check "lista de frontera, una por línea" "modelo-barato
modelo-medio
modelo-fuerte" "$(ROLES_FILE="$tmp/roles.toml" frontera_list)"
  # Un comentario al final de la línea es TOML válido y `.devkit/roles.toml`
  # se edita a mano: no puede colarse en el valor (DEVKIT-54, H3).
  cat >"$tmp/roles-comentarios.toml" <<'FIN'
frontera = ["a", "b"]  # del más fuerte al más barato
revision.model_index = 1 # primero de la lista
revision.effort = "high"  # "max" solo en epic-plan
FIN
  check "frontera_list ignora un comentario en línea" "a
b" "$(ROLES_FILE="$tmp/roles-comentarios.toml" frontera_list)"
  check "role_field ignora un comentario en línea (número)" "1" \
    "$(ROLES_FILE="$tmp/roles-comentarios.toml" role_field revision model_index)"
  check "role_field ignora un comentario en línea (cadena)" "high" \
    "$(ROLES_FILE="$tmp/roles-comentarios.toml" role_field revision effort)"

  # Sin DEVKIT_ROLES_FILE y sin hermano ../agents (la forma en que corre
  # desde /opt/devkit/scripts en la imagen), el valor por defecto debe caer
  # al respaldo en vez de a un archivo que no existe (DEVKIT-50, H1).
  mkdir -p "$tmp/nested/scripts"
  cp "$HERE/devkit-run.sh" "$tmp/nested/scripts/devkit-run.sh"
  check "ROLES_FILE por defecto cae al respaldo sin ../agents" "modelo-fuerte high 50 -" \
    "$(DEVKIT_CLAUDE_BIN="$doble" DEVKIT_ROLES_FILE_FALLBACK="$tmp/roles.toml" DEVKIT_WS="$tmp" \
       DEVKIT_FRONTERA_CACHE_DIR="$tmp/frontera-fallback" DEVKIT_WATCH_LOG="$tmp/sonda-watch.log" \
       bash "$tmp/nested/scripts/devkit-run.sh" --rol '/pr-review 9')"

  # Resolución normal de la lista (DEVKIT-54): con todos los modelos
  # disponibles, resolver_modelo devuelve el que toca por model_index, sin
  # caer al siguiente.
  check "resolución normal: primer modelo de la lista" "modelo-barato" \
    "$(CLAUDE_BIN="$doble" ROLES_FILE="$tmp/roles.toml" FRONTERA_CACHE_DIR="$tmp/frontera-normal-1" WATCH_LOG="$tmp/sonda-watch.log" resolver_modelo 1)"
  check "resolución normal: tercer modelo de la lista" "modelo-fuerte" \
    "$(CLAUDE_BIN="$doble" ROLES_FILE="$tmp/roles.toml" FRONTERA_CACHE_DIR="$tmp/frontera-normal-3" WATCH_LOG="$tmp/sonda-watch.log" resolver_modelo 3)"

  # Caída al siguiente modelo (DEVKIT-54): un doble que rechaza un alias
  # puntual simula un modelo que no existe o no responde; resolver_modelo
  # debe caer al siguiente de la lista, y quedar cacheado que el primero no
  # sirve.
  local caido
  caido="$tmp/claude-caido"
  cat >"$caido" <<'FIN'
#!/usr/bin/env bash
modelo=""
while [ $# -gt 0 ]; do
  case "$1" in
    --model) modelo=$2; shift 2 ;;
    *) shift ;;
  esac
done
if [ "$modelo" = "modelo-inexistente" ]; then
  echo "error: modelo desconocido" >&2
  exit 1
fi
printf '{"result":"listo","total_cost_usd":0.01,"num_turns":1}\n'
FIN
  chmod +x "$caido"
  # Tres modelos a propósito, no dos: con dos, "el siguiente de la lista" y
  # "el último recurso" son el mismo valor y la prueba pasa aunque la
  # resolución esté rota. Así se escapó que la sonda se comía el stdin del
  # bucle y cortaba la lista tras el primer modelo (DEVKIT-54).
  cat >"$tmp/roles-caida.toml" <<'FIN'
frontera = ["modelo-inexistente", "modelo-bueno", "modelo-ultimo"]
implementacion.model_index = 1
implementacion.effort = "high"
implementacion.max_turns = 10
FIN
  check "caída al siguiente modelo cuando el primero no responde" "modelo-bueno" \
    "$(CLAUDE_BIN="$caido" ROLES_FILE="$tmp/roles-caida.toml" FRONTERA_CACHE_DIR="$tmp/frontera-caida" WATCH_LOG="$tmp/sonda-watch.log" resolver_modelo 1)"
  check "el modelo caído queda cacheado como no disponible" "no" \
    "$(cat "$tmp/frontera-caida/modelo-inexistente" 2>/dev/null)"
  check "el modelo elegido tras la caída queda cacheado como disponible" "si" \
    "$(cat "$tmp/frontera-caida/modelo-bueno" 2>/dev/null)"
  # Una sonda que lee stdin no debe truncar la lista: con un doble que se
  # come la entrada, la resolución tiene que seguir llegando al segundo
  # modelo y no saltar al último.
  local traga
  traga="$tmp/claude-traga"
  cat >"$traga" <<'FIN'
#!/usr/bin/env bash
modelo=""
while [ $# -gt 0 ]; do
  case "$1" in
    --model) modelo=$2; shift 2 ;;
    *) shift ;;
  esac
done
cat >/dev/null            # se come todo el stdin, como hace claude -p
[ "$modelo" != "modelo-inexistente" ] || exit 1
printf '{"result":"listo","total_cost_usd":0.01,"num_turns":1}\n'
FIN
  chmod +x "$traga"
  check "una sonda que lee stdin no trunca la lista de frontera" "modelo-bueno" \
    "$(CLAUDE_BIN="$traga" ROLES_FILE="$tmp/roles-caida.toml" FRONTERA_CACHE_DIR="$tmp/frontera-traga" WATCH_LOG="$tmp/sonda-watch.log" resolver_modelo 1)"
  # La caída tiene que quedar en watch.log: es la forma de verla sin
  # reproducirla a mano (criterio de aceptación de DEVKIT-54).
  : >"$tmp/sonda-watch.log"
  CLAUDE_BIN="$caido" ROLES_FILE="$tmp/roles-caida.toml" \
    FRONTERA_CACHE_DIR="$tmp/frontera-log" WATCH_LOG="$tmp/sonda-watch.log" \
    resolver_modelo 1 >/dev/null
  # Un error inmediato de la CLI se registra como fallo con su stderr, no como
  # timeout, y el stderr queda junto a la caché.
  check "la caída al siguiente modelo queda registrada en watch.log" \
    'sonda de modelo: modelo-inexistente falló (rc=1): error: modelo desconocido' \
    "$(grep -oE 'sonda de modelo: modelo-inexistente falló \(rc=1\): error: modelo desconocido' "$tmp/sonda-watch.log" | head -1)"
  check "el stderr de la sonda queda en <alias>.err" "error: modelo desconocido" \
    "$(cat "$tmp/frontera-log/modelo-inexistente.err" 2>/dev/null)"
  # Solo el rc 124 de `timeout` se registra como "no responde en Ns".
  local lento
  lento="$tmp/claude-lento"
  printf '#!/usr/bin/env bash\nsleep 5\n' >"$lento"
  chmod +x "$lento"
  CLAUDE_BIN="$lento" FRONTERA_CACHE_DIR="$tmp/frontera-lento" WATCH_LOG="$tmp/sonda-watch.log" \
    MODEL_CHECK_TIMEOUT=1 modelo_disponible modelo-lento
  check "un timeout de la sonda se registra como no responde" \
    'sonda de modelo: modelo-lento no responde en 1s' \
    "$(grep -oE 'sonda de modelo: modelo-lento no responde en 1s' "$tmp/sonda-watch.log" | head -1)"
  check "el modelo que sí responde también deja su línea" \
    'sonda de modelo: modelo-bueno responde' \
    "$(grep -oE 'sonda de modelo: modelo-bueno responde' "$tmp/sonda-watch.log" | head -1)"
  # Una segunda resolución con la caché ya escrita no vuelve a sondear ni a
  # registrar: "una vez por arranque".
  : >"$tmp/sonda-watch.log"
  CLAUDE_BIN="$caido" ROLES_FILE="$tmp/roles-caida.toml" \
    FRONTERA_CACHE_DIR="$tmp/frontera-log" WATCH_LOG="$tmp/sonda-watch.log" \
    resolver_modelo 1 >/dev/null
  check "con la caché escrita no vuelve a sondear" "0" \
    "$(grep -c 'sonda de modelo' "$tmp/sonda-watch.log" | tr -d ' ')"
  # Un `no` caduca: un fallo transitorio (cuota, red) no puede dejar el modelo
  # fuera todo el arranque. Dentro del plazo se respeta sin sondear; con
  # MODEL_RETRY=0 ya venció, la sonda vuelve a correr y el modelo queda en `si`.
  mkdir -p "$tmp/frontera-transitorio"
  printf 'no' >"$tmp/frontera-transitorio/modelo-bueno"
  check "un no dentro del plazo no vuelve a sondear" "no" \
    "$(CLAUDE_BIN="$doble" FRONTERA_CACHE_DIR="$tmp/frontera-transitorio" WATCH_LOG="$tmp/sonda-watch.log" MODEL_RETRY=600 modelo_disponible modelo-bueno; cat "$tmp/frontera-transitorio/modelo-bueno")"
  check "un fallo transitorio no persiste tras el plazo" "si" \
    "$(CLAUDE_BIN="$doble" FRONTERA_CACHE_DIR="$tmp/frontera-transitorio" WATCH_LOG="$tmp/sonda-watch.log" MODEL_RETRY=0 modelo_disponible modelo-bueno; cat "$tmp/frontera-transitorio/modelo-bueno")"

  check "modelo/esfuerzo de pr-review" "modelo-fuerte high 50 -" \
    "$(CLAUDE_BIN="$doble" ROLES_FILE="$tmp/roles.toml" FRONTERA_CACHE_DIR="$tmp/frontera-pr" WATCH_LOG="$tmp/sonda-watch.log" model_effort_of '/pr-review 9')"
  check "modelo/esfuerzo de epic-plan (esfuerzo máximo por skill)" "modelo-fuerte max 50 -" \
    "$(CLAUDE_BIN="$doble" ROLES_FILE="$tmp/roles.toml" FRONTERA_CACHE_DIR="$tmp/frontera-epic" WATCH_LOG="$tmp/sonda-watch.log" model_effort_of '/epic-plan DEVKIT-1')"
  check "modelo/esfuerzo de task-fix (rol implementación)" "modelo-barato low 15 1" \
    "$(CLAUDE_BIN="$doble" ROLES_FILE="$tmp/roles.toml" FRONTERA_CACHE_DIR="$tmp/frontera-fix" WATCH_LOG="$tmp/sonda-watch.log" model_effort_of '/task-fix DEVKIT-2')"

  # --- Presupuesto de turnos por skill (DEVKIT-94) ---------------------------
  # `presupuesto.task-fix` anula `implementacion.max_turns` (15 en
  # $tmp/roles.toml), igual que ya hacían `model_index`/`effort` por skill.
  cat >"$tmp/roles-presupuesto.toml" <<'FIN'
frontera = ["modelo-barato"]
implementacion.model_index = 1
implementacion.effort = "low"
implementacion.max_turns = 40
revision.model_index = 1
revision.effort = "high"
revision.max_turns = 50
presupuesto.task-fix = 7
FIN
  check "model_effort_of usa presupuesto.task-fix, no implementacion.max_turns" "modelo-barato low 7 1" \
    "$(CLAUDE_BIN="$doble" ROLES_FILE="$tmp/roles-presupuesto.toml" FRONTERA_CACHE_DIR="$tmp/frontera-presupuesto" WATCH_LOG="$tmp/sonda-watch.log" model_effort_of '/task-fix DEVKIT-2')"
  check "sin presupuesto.pr-review, sigue el max_turns del rol" "modelo-barato high 50 -" \
    "$(CLAUDE_BIN="$doble" ROLES_FILE="$tmp/roles-presupuesto.toml" FRONTERA_CACHE_DIR="$tmp/frontera-presupuesto" WATCH_LOG="$tmp/sonda-watch.log" model_effort_of '/pr-review 9')"

  # De punta a punta: un lanzamiento que se pasa del presupuesto nunca
  # bloquea la card (DEVKIT-105): el presupuesto de roles.toml es una meta de
  # optimización, no un límite, así que solo avisa -ALARMA en watch.log y un
  # comentario en la card-, sin llamar a task-block.sh y sin tocar el Estado.
  # $tmp/roles.toml no trae `presupuesto.task-fix`, así que el tope es
  # `implementacion.max_turns` (15); el doble de `claude` responde con 99
  # turnos, muy por encima.
  local gastador bloqueo_presupuesto espera
  gastador="$tmp/claude-gastador"
  cat >"$gastador" <<'FIN'
#!/usr/bin/env bash
printf '{"result":"Completé DEVKIT-3: listo.","total_cost_usd":0.5,"num_turns":99}\n'
FIN
  chmod +x "$gastador"
  bloqueo_presupuesto="$tmp/task-block-doble-presupuesto"
  printf '#!/usr/bin/env bash\nprintf "%%s|" "$@" >"%s/bloqueo.args"\n' "$tmp" >"$bloqueo_presupuesto"
  chmod +x "$bloqueo_presupuesto"
  mkdir -p "$tmp/run"
  : >"$tmp/run/ready"  # sin esto, esperar_arranque espera 120s de verdad
  printf '{"id":"card-3","estado":"En progreso"}\n' >"$RONDA_DIR/card-DEVKIT-3.json"
  rm -f "$tmp/bloqueo.args" "$RONDA_DIR/comentarios"
  : >"$tmp/run/watch.log"
  DEVKIT_CLAUDE_BIN="$gastador" DEVKIT_RUN_DIR="$tmp/run" DEVKIT_WS="$tmp" \
    DEVKIT_ROLES_FILE="$tmp/roles.toml" DEVKIT_FRONTERA_CACHE_DIR="$tmp/run/frontera" \
    DEVKIT_TASK_BLOCK_BIN="$bloqueo_presupuesto" \
    bash "$HERE/devkit-run.sh" task-fix DEVKIT-3 >/dev/null 2>&1
  espera=0
  while [ ! -s "$RONDA_DIR/comentarios" ] && [ "$espera" -lt 40 ]; do
    sleep 0.1
    espera=$((espera + 1))
  done
  check "presupuesto excedido no bloquea la card con task-block.sh" 0 \
    "$([ -e "$tmp/bloqueo.args" ] && echo 1 || echo 0)"
  check "watch.log deja la ALARMA de presupuesto excedido" \
    'ALARMA: presupuesto excedido (99 turnos, presupuesto 15)' \
    "$(grep -oE 'ALARMA: presupuesto excedido \(99 turnos, presupuesto 15\)' "$tmp/run/watch.log" | head -1)"
  check "el comentario en la card nombra el presupuesto excedido" \
    'Presupuesto excedido: 99 turnos contra 15 en task-fix; el ciclo sigue' \
    "$(grep -oE 'Presupuesto excedido: 99 turnos contra 15 en task-fix; el ciclo sigue' "$RONDA_DIR/comentarios" | head -1)"

  # Mismo resultado con la card ya entregada (PR abierto, Revisión
  # automática): antes de DEVKIT-105 esto la dejaba Bloqueada y la revisión
  # que el bucle lanzaba segundos después salía sin revisar (pasó cuatro
  # veces en un día: 97, 99, 101 y 102). Ahora tampoco bloquea ni cambia el
  # Estado; solo avisa igual que arriba.
  printf '{"id":"card-3","estado":"Revisión automática","pr":"https://github.com/o/r/pull/61"}\n' \
    >"$RONDA_DIR/card-DEVKIT-3.json"
  rm -f "$tmp/bloqueo.args" "$RONDA_DIR/comentarios"
  : >"$tmp/run/watch.log"
  DEVKIT_CLAUDE_BIN="$gastador" DEVKIT_RUN_DIR="$tmp/run" DEVKIT_WS="$tmp" \
    DEVKIT_ROLES_FILE="$tmp/roles.toml" DEVKIT_FRONTERA_CACHE_DIR="$tmp/run/frontera" \
    DEVKIT_TASK_BLOCK_BIN="$bloqueo_presupuesto" \
    bash "$HERE/devkit-run.sh" task-fix DEVKIT-3 >/dev/null 2>&1
  espera=0
  while [ ! -s "$RONDA_DIR/comentarios" ] && [ "$espera" -lt 40 ]; do
    sleep 0.1
    espera=$((espera + 1))
  done
  check "presupuesto excedido con card ya entregada tampoco bloquea" 0 \
    "$([ -e "$tmp/bloqueo.args" ] && echo 1 || echo 0)"
  check "presupuesto excedido con card ya entregada también comenta" \
    'Presupuesto excedido: 99 turnos contra 15 en task-fix; el ciclo sigue' \
    "$(grep -oE 'Presupuesto excedido: 99 turnos contra 15 en task-fix; el ciclo sigue' "$RONDA_DIR/comentarios" | head -1)"
  rm -f "$RONDA_DIR/card-DEVKIT-3.json" "$RONDA_DIR/comentarios"

  # --- Tope duro de tiempo (DEVKIT-185) --------------------------------------
  # A diferencia de SKILL_TIMEOUT, que solo avisa, DEVKIT_WATCH_SKILL_KILL sí
  # corta: `watch_long_running` mata el árbol con `detener_arbol`, `--worker`
  # comenta en la card y lanza un segundo worker; si también muere, la
  # bloquea (DEVKIT-380). El doble duerme mucho más que el tope (2s aquí, muy
  # por debajo del real de 3600s) para que la prueba no tarde.
  local matador bloqueo_matador espera_matada
  matador="$tmp/claude-matador-tope"
  cat >"$matador" <<'FIN'
#!/usr/bin/env bash
sleep 20
printf '{"result":"no debería llegar","total_cost_usd":0.1,"num_turns":2}\n'
FIN
  chmod +x "$matador"
  bloqueo_matador="$tmp/task-block-doble-matador"
  printf '#!/usr/bin/env bash\nprintf "%%s|" "$@" >"%s/bloqueo-matador.args"\n' "$tmp" >"$bloqueo_matador"
  chmod +x "$bloqueo_matador"
  printf '{"id":"card-185","estado":"En progreso"}\n' >"$RONDA_DIR/card-DEVKIT-185.json"
  rm -f "$tmp/bloqueo-matador.args" "$RONDA_DIR/comentarios"
  : >"$tmp/run/watch.log"
  DEVKIT_CLAUDE_BIN="$matador" DEVKIT_RUN_DIR="$tmp/run" DEVKIT_WS="$tmp" \
    DEVKIT_ROLES_FILE="$tmp/roles.toml" DEVKIT_FRONTERA_CACHE_DIR="$tmp/run/frontera" \
    DEVKIT_TASK_BLOCK_BIN="$bloqueo_matador" \
    DEVKIT_WATCH_SKILL_TIMEOUT=100 DEVKIT_WATCH_SKILL_POLL=1 DEVKIT_WATCH_SKILL_KILL=2 \
    bash "$HERE/devkit-run.sh" task-fix DEVKIT-185 >/dev/null 2>&1
  espera_matada=0
  while [ ! -s "$tmp/bloqueo-matador.args" ] && [ "$espera_matada" -lt 300 ]; do
    sleep 0.1
    espera_matada=$((espera_matada + 1))
  done
  check "tope de tiempo: el segundo corte bloquea la card" 1 \
    "$(grep -c 'murió dos veces por tope de tiempo' "$tmp/bloqueo-matador.args" 2>/dev/null)"
  check "tope de tiempo: watch_long_running deja su propia ALARMA en los dos cortes" 2 \
    "$(grep -coE 'devkit-run "/task-fix DEVKIT-185" ALARMA: matada a los [0-9]+ min \(tope de tiempo, límite 2s\)' "$tmp/run/watch.log")"
  check "tope de tiempo: las dos líneas de cierre traen la cuña para el monitor (--estado)" 2 \
    "$(grep -coE 'devkit-run "/task-fix DEVKIT-185" falló \(rc=[0-9]+\) \[task-fix-[0-9]+\]: tope de tiempo, matada a los [0-9]+ min' "$tmp/run/watch.log")"
  check "tope de tiempo: un solo reintento" 1 \
    "$(grep -c 'lanzando (origen=reintento)' "$tmp/run/watch.log")"
  check "tope de tiempo: el primer corte comenta la causa, la duración y que reintenta" 1 \
    "$(grep -coE 'Skill matada por tope de tiempo: task-fix llevaba [0-9]+ min corriendo \(límite 2s, DEVKIT_WATCH_SKILL_KILL\)\. Se reintenta una vez' "$RONDA_DIR/comentarios")"
  rm -f "$RONDA_DIR/card-DEVKIT-185.json" "$RONDA_DIR/comentarios"

  # --- Anulación de `model_index` por skill (DEVKIT-72) ---------------------
  # `epic-plan.model_index` anula `revision.model_index`, igual que ya hacía
  # `epic-plan.effort`: con la tabla real del template, pr-review sube al
  # segundo modelo de frontera (opus) y epic-plan se queda en el primero
  # (fable).
  cat >"$tmp/roles-anulacion-modelo.toml" <<'FIN'
frontera = ["fable", "opus", "sonnet"]
revision.model_index = 2
revision.effort = "high"
revision.max_turns = 50
epic-plan.model_index = 1
epic-plan.effort = "max"
FIN
  check "pr-review sube al segundo modelo de frontera (revision.model_index)" "opus high 50 -" \
    "$(CLAUDE_BIN="$doble" ROLES_FILE="$tmp/roles-anulacion-modelo.toml" FRONTERA_CACHE_DIR="$tmp/frontera-anulacion" WATCH_LOG="$tmp/sonda-watch.log" model_effort_of '/pr-review 9')"
  check "epic-plan anula model_index a 1: primer modelo de frontera" "fable max 50 -" \
    "$(CLAUDE_BIN="$doble" ROLES_FILE="$tmp/roles-anulacion-modelo.toml" FRONTERA_CACHE_DIR="$tmp/frontera-anulacion" WATCH_LOG="$tmp/sonda-watch.log" model_effort_of '/epic-plan DEVKIT-1')"
  # De punta a punta, no solo en `model_effort_of` aislado: el doble de
  # `claude` recibe de verdad `--model opus` para pr-review y `--model fable`
  # para epic-plan. La ruta del log queda fija en el script del doble, no en
  # una variable de entorno: `run_claude` lanza con `env -i` y una lista
  # blanca que no incluye variables de esta prueba.
  local registra
  registra="$tmp/claude-registra"
  cat >"$registra" <<FIN
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"$tmp/claude-llamadas"
# DEVKIT-247: el prompt ya no llega como argumento, sino por stdin. Lo que
# antes veían estas pruebas en "\$*" (el slash command, "## Material", la
# cabecera de metadatos) ahora hay que leerlo de acá.
cat >>"$tmp/claude-llamadas"
printf '{"result":"listo","total_cost_usd":0.02,"num_turns":3}\n'
FIN
  chmod +x "$registra"
  : >"$tmp/claude-llamadas"
  DEVKIT_CLAUDE_BIN="$registra" DEVKIT_ROLES_FILE="$tmp/roles-anulacion-modelo.toml" \
    DEVKIT_FRONTERA_CACHE_DIR="$tmp/frontera-anulacion" DEVKIT_RUN_DIR="$tmp/run" DEVKIT_WS="$tmp" \
    bash "$HERE/devkit-run.sh" --sync '/pr-review 9' >/dev/null 2>&1
  check "el claude -p de pr-review recibe --model opus" 1 \
    "$(grep -c -- '--model opus' "$tmp/claude-llamadas")"
  : >"$tmp/claude-llamadas"
  DEVKIT_CLAUDE_BIN="$registra" DEVKIT_ROLES_FILE="$tmp/roles-anulacion-modelo.toml" \
    DEVKIT_FRONTERA_CACHE_DIR="$tmp/frontera-anulacion" DEVKIT_RUN_DIR="$tmp/run" DEVKIT_WS="$tmp" \
    bash "$HERE/devkit-run.sh" --sync '/epic-plan DEVKIT-1' >/dev/null 2>&1
  check "el claude -p de epic-plan recibe --model fable" 1 \
    "$(grep -c -- '--model fable' "$tmp/claude-llamadas")"

  # --- review-prep.sh antes de pr-review (DEVKIT-93) ------------------------
  # `run_claude` corre `review-prep.sh` antes de cualquier `claude -p` de
  # pr-review: con un PR simulado docs y uno código (la clasificación la
  # decide el propio `review-prep.sh`, acá solo importa que su salida llegue
  # al prompt bajo `## Material`) y, por separado, el caso que paga esta card:
  # "nada que revisar" no debe gastar ningún turno de Opus.
  cat >"$tmp/review-prep-docs" <<'FIN'
#!/usr/bin/env bash
echo "## Card
PR simulado de documentación.
## Comprobaciones mecánicas
PR de documentación: sin worktree, sin comprobaciones mecánicas."
FIN
  cat >"$tmp/review-prep-codigo" <<'FIN'
#!/usr/bin/env bash
echo "## Card
PR simulado de código.
## Comprobaciones mecánicas
Comprobaciones mecánicas (2 Verificado, 0 Falla):
- **bash -n foo.sh**: Verificado"
FIN
  cat >"$tmp/review-prep-nada" <<'FIN'
#!/usr/bin/env bash
echo "ya revisado en abc123"
exit 3
FIN
  chmod +x "$tmp/review-prep-docs" "$tmp/review-prep-codigo" "$tmp/review-prep-nada"

  : >"$tmp/claude-llamadas"
  DEVKIT_CLAUDE_BIN="$registra" DEVKIT_REVIEW_PREP_BIN="$tmp/review-prep-docs" \
    DEVKIT_ROLES_FILE="$tmp/roles-anulacion-modelo.toml" DEVKIT_FRONTERA_CACHE_DIR="$tmp/frontera-anulacion" \
    DEVKIT_RUN_DIR="$tmp/run" DEVKIT_WS="$tmp" \
    bash "$HERE/devkit-run.sh" --sync '/pr-review 20' >/dev/null 2>&1
  check "PR docs simulado: el material de review-prep.sh entra en el prompt" 1 \
    "$(grep -c 'PR de documentación: sin worktree' "$tmp/claude-llamadas")"
  check "PR docs simulado: el prompt trae el encabezado ## Material" 1 \
    "$(grep -c '## Material' "$tmp/claude-llamadas")"

  : >"$tmp/claude-llamadas"
  DEVKIT_CLAUDE_BIN="$registra" DEVKIT_REVIEW_PREP_BIN="$tmp/review-prep-codigo" \
    DEVKIT_ROLES_FILE="$tmp/roles-anulacion-modelo.toml" DEVKIT_FRONTERA_CACHE_DIR="$tmp/frontera-anulacion" \
    DEVKIT_RUN_DIR="$tmp/run" DEVKIT_WS="$tmp" \
    bash "$HERE/devkit-run.sh" --sync '/pr-review 21' >/dev/null 2>&1
  check "PR código simulado: el material de review-prep.sh entra en el prompt" 1 \
    "$(grep -c 'bash -n foo.sh' "$tmp/claude-llamadas")"

  # --- Diff de PR de 500 KB: no revienta con "Argument list too long"
  # (DEVKIT-247) --------------------------------------------------------------
  # El caso real: un fixture de texto de ~340 KB (intrinsica, PR #59) hizo
  # morir a `/usr/bin/env` antes de que `claude` alcanzara a arrancar, porque
  # el prompt entero (instrucciones + diff) viajaba como argumento de `-p`.
  # Linux limita tanto el total de `argv` como cada argumento individual (128
  # KiB, MAX_ARG_STRLEN): un solo material de 500 KB ya excede el segundo
  # límite por sí solo. Este material de prueba es real texto de 500 KB, y el
  # `env`/`exec` de abajo es el de verdad, sin mockear el límite del kernel:
  # si `run_claude` todavía pasara el prompt por argumento, este `--sync`
  # moriría con rc 126 y "Argument list too long" en stderr, como pasó en el
  # incidente real.
  local material_500k salida_500k_rc
  material_500k=$(printf 'línea de diff número %d, con relleno de sobra\n' $(seq 1 15000))
  printf '#!/usr/bin/env bash\necho "## Card\nPR simulado con un fixture de texto grande.\n## Comprobaciones mecánicas\n%s"\n' \
    "$material_500k" >"$tmp/review-prep-500k"
  chmod +x "$tmp/review-prep-500k"
  check "el material de prueba de verdad pesa al menos 500 KB" si \
    "$([ "$(wc -c <"$tmp/review-prep-500k")" -ge 500000 ] && echo si || echo no)"
  : >"$tmp/claude-llamadas"
  salida_500k_rc=0
  DEVKIT_CLAUDE_BIN="$registra" DEVKIT_REVIEW_PREP_BIN="$tmp/review-prep-500k" \
    DEVKIT_ROLES_FILE="$tmp/roles-anulacion-modelo.toml" DEVKIT_FRONTERA_CACHE_DIR="$tmp/frontera-anulacion" \
    DEVKIT_RUN_DIR="$tmp/run" DEVKIT_WS="$tmp" \
    bash "$HERE/devkit-run.sh" --sync '/pr-review 23' >"$tmp/salida-500k.log" 2>&1 || salida_500k_rc=$?
  check "PR con material de 500 KB: --sync no muere (nada de 'Argument list too long')" 0 \
    "$(grep -c 'Argument list too long' "$tmp/salida-500k.log")"
  check "PR con material de 500 KB: --sync sale con 0, claude -p sí llegó a arrancar" 0 "$salida_500k_rc"
  check "PR con material de 500 KB: el material completo llega por stdin, no por argv" 1 \
    "$(grep -c 'PR simulado con un fixture de texto grande' "$tmp/claude-llamadas")"

  : >"$tmp/claude-llamadas"
  salida_nada=$(DEVKIT_CLAUDE_BIN="$registra" DEVKIT_REVIEW_PREP_BIN="$tmp/review-prep-nada" \
    DEVKIT_ROLES_FILE="$tmp/roles-anulacion-modelo.toml" DEVKIT_FRONTERA_CACHE_DIR="$tmp/frontera-anulacion" \
    DEVKIT_RUN_DIR="$tmp/run" DEVKIT_WS="$tmp" \
    bash "$HERE/devkit-run.sh" --sync '/pr-review 22' 2>&1)
  salida_nada_rc=$?
  check "nada que revisar: devkit-run --sync sale con 3" 3 "$salida_nada_rc"
  check "nada que revisar: el motivo llega a stdout/stderr" 1 \
    "$(grep -c 'ya revisado en abc123' <<<"$salida_nada")"
  check "nada que revisar: no llama a claude -p (cero turnos de Opus)" 0 \
    "$(wc -l <"$tmp/claude-llamadas" | tr -d ' ')"

  # --- Perfil de herramientas por skill (DEVKIT-125) --------------------------
  # pr-review y task-document no tocan la rama: reciben Read/Grep/Glob/Skill,
  # Notion, y Bash acotado a patrones concretos, sin Edit ni Write y con
  # `--permission-mode default`. task-start, task-fix y epic-plan siguen con
  # el perfil amplio de siempre. `perfil_de` aislada primero, y después de
  # punta a punta con el doble de `claude` (la línea real que recibiría).
  check "perfil_de: pr-review sin worktree, sin el --test acotado" \
    "default
Read
Grep
Glob
Skill
mcp__plugin_Notion_notion
mcp__claude_ai_Notion
Bash(gh pr:*)
Bash(gh api:*)
Bash(git diff:*)
Bash(git log:*)
Bash(git show:*)
Bash($HERE/review-prep.sh:*)
Bash($HERE/review-publish.sh:*)
Bash($HERE/notion.sh:*)
Bash(gh run list:*)
Bash(gh run view:*)" \
    "$(perfil_de pr-review)"
  check "perfil_de: task-document recibe el mismo perfil restringido que pr-review, sin el --test ni el CI" \
    "$(perfil_de pr-review | grep -v '^Bash(gh run ')" "$(perfil_de task-document)"
  check "perfil_de: task-document ignora un worktree, nunca agrega el --test" 0 \
    "$(perfil_de task-document /tmp/devkit-review-42 | grep -c -F -- '--test')"
  check "perfil_de: pr-review y task-document no traen Edit ni Write" 0 \
    "$(perfil_de pr-review | grep -xc -E 'Edit|Write')"
  # H1 y H3 de la revisión del PR 92: ningún patrón puede traer una
  # expansión de variable (`$` o backtick), porque Claude Code la rechaza con
  # "Contains expansion" antes de mirar la lista allow. Cubre también el
  # perfil amplio, aunque ahí nunca importó (acceptEdits no consulta la
  # lista), para que nadie vuelva a colar `${DEVKIT_SCRIPTS_DIR:-...}` ahí.
  for skill_chequeo in pr-review task-document task-start task-fix epic-plan; do
    check "perfil_de: $skill_chequeo sin expansión de variables en ningún patrón" 0 \
      "$(perfil_de "$skill_chequeo" /tmp/devkit-review-42 | grep -c '[$`]')"
  done
  for skill_amplio in task-start task-fix epic-plan; do
    check "perfil_de: $skill_amplio conserva el perfil amplio de siempre" \
      'acceptEdits
Bash
Read
Edit
Write
Grep
Glob
Skill
mcp__plugin_Notion_notion
mcp__claude_ai_Notion' \
      "$(perfil_de "$skill_amplio")"
  done

  # H4 y H7 de la revisión del PR 92: el `--test` del worktree ya no depende
  # de un `*` a mitad de patrón (esa sintaxis no existe para Claude Code, que
  # solo entiende un prefijo literal más `:*` al final): `perfil_de` expande
  # el glob de bash sobre los scripts que de verdad están en el worktree y
  # agrega un patrón literal por cada uno, más la lectura de git y las
  # comprobaciones mecánicas acotadas a esa misma ruta.
  local worktree_perfil="$tmp/worktree-perfil-h4"
  mkdir -p "$worktree_perfil/devkit/scripts"
  : >"$worktree_perfil/devkit/scripts/devkit-run.sh"
  : >"$worktree_perfil/devkit/scripts/pr-guard.sh"
  : >"$worktree_perfil/devkit/entrypoint.sh"
  : >"$worktree_perfil/new-project.sh"
  check "perfil_de: --check del worktree, un patrón literal por script real" \
    "Bash(bash $worktree_perfil/devkit/scripts/devkit-run.sh --check:*)
Bash(bash $worktree_perfil/devkit/scripts/pr-guard.sh --check:*)
Bash(git -C $worktree_perfil diff:*)
Bash(git -C $worktree_perfil log:*)
Bash(git -C $worktree_perfil show:*)
Bash(git -C $worktree_perfil grep:*)
Bash(bash -n $worktree_perfil/new-project.sh:*)
Bash(bash -n $worktree_perfil/devkit/entrypoint.sh:*)
Bash(bash -n $worktree_perfil/devkit/scripts/devkit-run.sh:*)
Bash(bash -n $worktree_perfil/devkit/scripts/pr-guard.sh:*)" \
    "$(perfil_de pr-review "$worktree_perfil" | tail -10)"
  # DEVKIT-488: las autopruebas las corre CI, el revisor no puede ejecutarlas.
  local worktree_484="$tmp/worktree-perfil-484" prueba_484
  mkdir -p "$worktree_484/devkit/scripts" "$worktree_484/devkit/host" "$worktree_484/infra/gcp"
  : >"$worktree_484/devkit/scripts/watch-test.sh"
  : >"$worktree_484/devkit/host/devkit-test.sh"
  : >"$worktree_484/infra/gcp/startup-test.sh"
  check "perfil_de: pr-review no recibe permiso para ejecutar autopruebas del worktree (DEVKIT-488)" 0 \
    "$(perfil_de pr-review "$worktree_484" | grep -c -- '--test\|^Bash(bash [^-].*-test\.sh:')"
  for prueba_484 in devkit/host/devkit-test.sh infra/gcp/startup-test.sh; do
    check "perfil_de: bash -n de $prueba_484 en el worktree (DEVKIT-484)" 1 \
      "$(perfil_de pr-review "$worktree_484" | grep -cxF "Bash(bash -n $worktree_484/$prueba_484:*)")"
    check "settings.json: permite $prueba_484 (DEVKIT-484)" true \
      "$(jq --arg regla "Bash(bash $prueba_484:*)" '.permissions.allow | index($regla) != null' "$HERE/../agents/settings.json")"
  done
  # settings.json lleva una regla exacta por script: esta prueba es la que
  # avisa cuando un script nuevo gana `--test` o `--check` y no la agrega.
  local opcion script_471 faltan_471=""
  for script_471 in "$HERE"/*.sh; do
    for opcion in test check; do
      grep -qE "^(if .*\\\$\{1:-\}\" = \"?--$opcion\"? |  --$opcion\)|  \"--$opcion \"\)|  '' \| --$opcion\))" "$script_471" || continue
      jq -e --arg regla "Bash(bash devkit/scripts/${script_471##*/} --$opcion:*)" \
        '.permissions.allow | index($regla)' "$HERE/../agents/settings.json" >/dev/null \
        || faltan_471="$faltan_471 ${script_471##*/}:--$opcion"
    done
  done
  check "settings.json: permite el --test y el --check de cada script (DEVKIT-471)" "" "$faltan_471"
  check "settings.json: permite watch-test.sh (DEVKIT-471)" true \
    "$(jq '.permissions.allow | index("Bash(bash devkit/scripts/watch-test.sh:*)") != null' "$HERE/../agents/settings.json")"
  check "settings.json: no abre bash entero (DEVKIT-471)" 0 \
    "$(jq '[.permissions.allow[] | select(test("^Bash(\\(bash(:| )?\\*?\\))?$"))] | length' "$HERE/../agents/settings.json")"
  check "perfil_de: sin scripts en el worktree, ningún --test ni bash -n, pero sí la lectura acotada" \
    "Bash(git -C /tmp/devkit-review-vacio diff:*)
Bash(git -C /tmp/devkit-review-vacio log:*)
Bash(git -C /tmp/devkit-review-vacio show:*)
Bash(git -C /tmp/devkit-review-vacio grep:*)" \
    "$(perfil_de pr-review /tmp/devkit-review-vacio | tail -4)"
  check "perfil_de: sin patrón bash -n, ruff check ni pytest sobre la raíz del worktree" \
    0 "$(perfil_de pr-review "$worktree_perfil" \
      | grep -cE "^Bash\((bash -n|ruff check|pytest) $worktree_perfil:")"

  # H5 de la revisión del PR 92: `--allowedTools` solo se suma a la lista
  # `allow` de `settings.json`, que sigue autorizando `git add/commit/push` y
  # `gh pr merge --auto` para el perfil amplio. `perfil_disallow_de` niega
  # eso aparte para pr-review/task-document -`--disallowedTools` sí gana
  # sobre cualquier `allow`- y va vacía para el perfil amplio.
  check "perfil_disallow_de: pr-review niega escritura y push/merge" \
    'Edit
Write
NotebookEdit
Bash(git add:*)
Bash(git commit:*)
Bash(git push:*)
Bash(gh pr merge:*)
Bash(uv:*)
Bash(uvx:*)
Bash(git checkout:*)
Bash(git switch:*)
Bash(git pull:*)
Bash(git worktree:*)
Bash(find:*)
Bash(gh pr edit:*)
Bash(gh issue:*)
Bash(git branch:*)
Bash(git fetch:*)' \
    "$(perfil_disallow_de pr-review)"
  check "perfil_disallow_de: task-document recibe la misma lista de negados" \
    "$(perfil_disallow_de pr-review)" "$(perfil_disallow_de task-document)"
  for skill_amplio in task-start task-fix epic-plan; do
    check "perfil_disallow_de: $skill_amplio no niega nada" "" \
      "$(perfil_disallow_de "$skill_amplio")"
  done

  # H1, H3 y H6 de la revisión del PR 92: comprobación estática de que
  # ningún bloque ```sh``` de estas dos skills -los comandos que de verdad
  # se ejecutan, a diferencia de la prosa que explica el respaldo para una
  # sesión interactiva- trae la sintaxis `${VAR:-...}` que Claude Code
  # rechaza con "Contains expansion". Una referencia simple como `"$cuerpo"`
  # (una variable local que la misma skill arma en el paso anterior, sin
  # respaldo de shell) no es el problema que encontró la revisión: solo
  # `${...}` lo es. Es la clase de comprobación que el "ciclo real" de más
  # abajo no puede hacer, porque su doble de `claude` no pasa por el motor de
  # permisos real (H6).
  local bloques_sh_sin_expansion
  bloques_sh_sin_expansion() {  # bloques_sh_sin_expansion <SKILL.md>
    awk '/^   ```sh$/{f=1;next} /^   ```$/{f=0} f' "$1" | grep -c '\${'
  }
  check "pr-review/SKILL.md: los bloques sh no traen expansión de variables" 0 \
    "$(bloques_sh_sin_expansion "$HERE/../agents/skills/pr-review/SKILL.md")"
  check "task-document/SKILL.md: los bloques sh no traen expansión de variables" 0 \
    "$(bloques_sh_sin_expansion "$HERE/../agents/skills/task-document/SKILL.md")"

  # De punta a punta: la línea que de verdad recibe el doble de `claude`,
  # reconstruida con `perfil_de`/`perfil_disallow_de` para no repetir la
  # lista a mano y quedar desincronizada si cambia (la integración con
  # `run_claude` -el slice `perfil[@]:1`, sobre todo- es lo que esto prueba;
  # la lista en sí ya quedó cubierta arriba). También comprueba que el
  # argumento de `-p` siga empezando por el slash command (H8: Claude Code
  # solo lo interpreta si es lo primero del mensaje) y que la cabecera de
  # metadatos (`DEVKIT_SCRIPTS_DIR=... DEVKIT_MODEL=... DEVKIT_EFFORT=...`)
  # llegue como segunda línea, solo para pr-review/task-document.
  local perfil_prompt perfil_skill perfil_extra
  for perfil_prompt in '/pr-review 30' '/task-document DEVKIT-1 5' \
      '/task-start DEVKIT-1' '/task-fix DEVKIT-1' '/epic-plan DEVKIT-1'; do
    perfil_skill=${perfil_prompt#/}; perfil_skill=${perfil_skill%% *}
    perfil_extra=""
    [ "$perfil_skill" = pr-review ] && perfil_extra="$tmp/worktrees-perfil/devkit-review-30"
    local -a perfil_esperado perfil_disallow_esperado
    mapfile -t perfil_esperado < <(perfil_de "$perfil_skill" "$perfil_extra")
    mapfile -t perfil_disallow_esperado < <(perfil_disallow_de "$perfil_skill")
    local linea_esperada="--permission-mode ${perfil_esperado[0]} --allowedTools ${perfil_esperado[*]:1}"
    [ "${#perfil_disallow_esperado[@]}" -eq 0 ] \
      || linea_esperada="$linea_esperada --disallowedTools ${perfil_disallow_esperado[*]}"
    : >"$tmp/claude-llamadas"
    DEVKIT_CLAUDE_BIN="$registra" DEVKIT_REVIEW_PREP_BIN="$tmp/review-prep-codigo" \
      DEVKIT_REVIEW_WORKTREE_DIR="$tmp/worktrees-perfil" \
      DEVKIT_ROLES_FILE="$tmp/roles-anulacion-modelo.toml" DEVKIT_FRONTERA_CACHE_DIR="$tmp/frontera-anulacion" \
      DEVKIT_RUN_DIR="$tmp/run" DEVKIT_WS="$tmp" \
      bash "$HERE/devkit-run.sh" --sync "$perfil_prompt" >/dev/null 2>&1
    check "el claude -p de $perfil_skill recibe exactamente su perfil" 1 \
      "$(grep -c -F -- "$linea_esperada" "$tmp/claude-llamadas")"
    # DEVKIT-247: el prompt ya no va en el argumento de `-p` (línea 1 del
    # registro, el `$*` de `$registra`), sino por stdin (línea 2 en adelante).
    check "el claude -p de $perfil_skill empieza por el slash command" "$perfil_prompt" \
      "$(sed -n '2p' "$tmp/claude-llamadas")"
    case "$perfil_skill" in
      pr-review|task-document)
        check "el claude -p de $perfil_skill recibe la cabecera de metadatos" 1 \
          "$(grep -c -F -- "DEVKIT_SCRIPTS_DIR=$HERE" "$tmp/claude-llamadas")"
        ;;
      *)
        check "el claude -p de $perfil_skill no recibe la cabecera de metadatos (H8)" 0 \
          "$(grep -c -F -- "DEVKIT_SCRIPTS_DIR=$HERE" "$tmp/claude-llamadas")"
        ;;
    esac
    # H7 reabierto de la revisión del PR 92: sin `--add-dir`, `git -C
    # <worktree>` queda fuera de los directorios de trabajo permitidos y la
    # lectura del worktree de pr-review se bloquea entera.
    if [ "$perfil_skill" = pr-review ]; then
      check "el claude -p de pr-review recibe --add-dir con el worktree" 1 \
        "$(grep -c -F -- "--add-dir $perfil_extra" "$tmp/claude-llamadas")"
    else
      check "el claude -p de $perfil_skill no recibe --add-dir" 0 \
        "$(grep -c -F -- '--add-dir' "$tmp/claude-llamadas")"
    fi
  done

  # --- Ciclo real de pr-review con el perfil restringido (DEVKIT-125, AC2) ---
  # Con los dobles de DEVKIT-93 (notion-doble, gh-doble), de punta a punta:
  # `review-prep.sh` prepara el material, `run_claude` lanza el doble de
  # `claude` con el perfil restringido, y el doble hace lo único que ese
  # perfil permite escribir de verdad -el informe y la llamada a
  # `review-publish.sh`, los dos cubiertos por los patrones nuevos-. Con
  # veredicto OK, la card debe terminar igual que con el perfil de antes: en
  # "Lista para merge", informe publicado y sin residuo en el árbol.
  local ciclo2_dir
  ciclo2_dir=$(mktemp -d "$tmp/ciclo2.XXXXXX")
  mkdir -p "$ciclo2_dir/ws/.devkit" "$ciclo2_dir/run"
  cat >"$ciclo2_dir/notion-doble" <<FIN
#!/usr/bin/env bash
case "\$1" in
  card) printf '{"id":"card-9401","url":"https://notion.so/card9401","estado":"Revisión automática","titulo":"Probar ciclo con perfil restringido"}' ;;
  set) shift; printf '%s\n' "\$*" >>"$ciclo2_dir/set-llamadas" ;;
esac
FIN
  chmod +x "$ciclo2_dir/notion-doble"
  cat >"$ciclo2_dir/gh-doble" <<'FIN'
#!/usr/bin/env bash
case "$1 $2" in
  "pr view") echo '{"title":"DEVKIT-9401: probar ciclo con perfil restringido","body":"## Qué cambia\nProbar el perfil restringido.","state":"OPEN","headRefOid":"abc9401","headRefName":"feat/DEVKIT-9401","reviews":[],"comments":[]}' ;;
  "pr review") cat >/dev/null; exit 0 ;;
  "pr edit") cat >/dev/null; exit 0 ;;
  "pr comment") cat >/dev/null; exit 0 ;;
  "api "*) echo '{"login":"devkit-bot","owner":{"type":"User","login":"byroncz"}}' ;;
  *) exit 1 ;;
esac
FIN
  chmod +x "$ciclo2_dir/gh-doble"
  cat >"$ciclo2_dir/review-prep-codigo" <<'FIN'
#!/usr/bin/env bash
echo "## Card
PR simulado de código, perfil restringido.
## Comprobaciones mecánicas
Comprobaciones mecánicas (1 Verificado, 0 Falla):
- **bash -n foo.sh**: Verificado"
FIN
  chmod +x "$ciclo2_dir/review-prep-codigo"
  cat >"$ciclo2_dir/agente-doble" <<FIN
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"$ciclo2_dir/claude-llamadas"
cat >"$ciclo2_dir/ws/.devkit/review-9401.md" <<'INFORME'
<!-- devkit-review sha=abc9401 verdict=OK -->
Revisado con fable, esfuerzo high
## Revisión independiente (commit abc9401)

### Criterios de aceptación
| Criterio | Estado | Cómo se comprobó |
|---|---|---|
| Todo | Verificado | bash -n foo.sh |

### Lectura adversarial
- Nada que objetar.

### Veredicto
**OK** todo bien.
INFORME
env DEVKIT_WS="$ciclo2_dir/ws" DEVKIT_GH_BIN="$ciclo2_dir/gh-doble" DEVKIT_NOTION_BIN="$ciclo2_dir/notion-doble" \
  DEVKIT_REVIEW_WORKTREE_DIR="$ciclo2_dir/worktrees" DEVKIT_RUN_DIR="$ciclo2_dir/run" \
  bash "$HERE/review-publish.sh" 9401 "$ciclo2_dir/ws/.devkit/review-9401.md" >/dev/null 2>&1
printf '{"result":"listo","total_cost_usd":0.02,"num_turns":3}\n'
FIN
  chmod +x "$ciclo2_dir/agente-doble"
  DEVKIT_CLAUDE_BIN="$ciclo2_dir/agente-doble" DEVKIT_REVIEW_PREP_BIN="$ciclo2_dir/review-prep-codigo" \
    DEVKIT_ROLES_FILE="$tmp/roles-anulacion-modelo.toml" DEVKIT_FRONTERA_CACHE_DIR="$tmp/frontera-anulacion" \
    DEVKIT_RUN_DIR="$ciclo2_dir/run" DEVKIT_WS="$ciclo2_dir/ws" \
    bash "$HERE/devkit-run.sh" --sync '/pr-review 9401' >/dev/null 2>&1
  check "ciclo real con perfil restringido: el doble recibe --permission-mode default" 1 \
    "$(grep -c -- '--permission-mode default' "$ciclo2_dir/claude-llamadas")"
  check "ciclo real con perfil restringido: --allowedTools no trae Edit ni Write" 0 \
    "$(sed -E 's/--disallowedTools.*//' "$ciclo2_dir/claude-llamadas" | grep -c -E '(^| )(Edit|Write)( |$)')"
  check "ciclo real con perfil restringido: --disallowedTools sí niega Edit y Write (H5)" 1 \
    "$(grep -c -E -- '--disallowedTools.*( |^)Edit( |$)' "$ciclo2_dir/claude-llamadas")"
  check "ciclo real con perfil restringido: veredicto OK mueve la card a Lista para merge" 1 \
    "$(grep -c 'card-9401 Estado=Lista para merge' "$ciclo2_dir/set-llamadas" 2>/dev/null)"
  check "ciclo real con perfil restringido: el informe publicado no deja residuo" 1 \
    "$([ -e "$ciclo2_dir/ws/.devkit/review-9401.md" ] && echo 0 || echo 1)"
  check "ciclo real con perfil restringido: toca /run/devkit/poke" 1 \
    "$([ -e "$ciclo2_dir/run/poke" ] && echo 1 || echo 0)"

  # --- run_claude no hereda la tubería de quien lo lanza (DEVKIT-102) --------
  # `watch.sh:1061` recorre los PRs abiertos con `gh pr list | while read -r
  # num url title; do ... done`; dentro de ese `while`, `run_skill` lanza
  # `devkit-run.sh --sync` en segundo plano sin tocar su entrada estándar
  # (watch.sh:530). Sin `</dev/null` en el `claude -p` real de `run_claude`,
  # ese lanzamiento hereda la tubería y se come la fila que le tocaba a la
  # siguiente vuelta del bucle -pasó con la fila de PR #67/DEVKIT-93 mientras
  # se corregía el PR 68/DEVKIT-94-, y esa fila termina pegada al final del
  # prompt real. El doble de abajo copia a un archivo lo que de verdad llega
  # a su entrada estándar: con la tubería reproducida tal cual, ese archivo
  # debe quedar vacío.
  local traga_stdin
  traga_stdin="$tmp/claude-traga-stdin"
  cat >"$traga_stdin" <<FIN
#!/usr/bin/env bash
cat >"$tmp/stdin-recibido" 2>/dev/null
printf '{"result":"listo","total_cost_usd":0.01,"num_turns":1}\n'
FIN
  chmod +x "$traga_stdin"
  : >"$tmp/stdin-recibido"
  printf 'fila-actual\tsim\tsim\nfila-de-otro-pr\thttps://example.com/pull/67\tDEVKIT-93 otro PR\n' | {
    IFS=$'\t' read -r _sim_num _sim_url _sim_title
    DEVKIT_CLAUDE_BIN="$traga_stdin" DEVKIT_ROLES_FILE="$tmp/roles.toml" \
      DEVKIT_FRONTERA_CACHE_DIR="$tmp/frontera-102" DEVKIT_RUN_DIR="$tmp/run" DEVKIT_WS="$tmp" \
      bash "$HERE/devkit-run.sh" --sync '/task-fix DEVKIT-3' >/dev/null 2>&1 &
    wait
  }
  # DEVKIT-247: el prompt ahora sí llega por esta misma entrada estándar -ya
  # no es `</dev/null`, es un archivo temporal-, así que el invariante real ya
  # no es "queda vacía" sino "trae el prompt exacto, sin la fila ajena
  # pegada atrás".
  check "el claude -p real no se come la fila que le tocaba al bucle (DEVKIT-102)" "/task-fix DEVKIT-3" \
    "$(cat "$tmp/stdin-recibido" 2>/dev/null)"

  # --- review-prep.sh de verdad: worktree y entorno heredado (DEVKIT-93, H1 y
  # H2 de la revisión del PR 67) ---------------------------------------------
  # Los dobles de más arriba nunca tocan gh, Notion ni crean un worktree de
  # verdad: acá se invoca el binario real sobre un PR simulado con un origin
  # local, dos veces seguidas, para probar que un worktree que sobrevive a un
  # ciclo interrumpido no deja el PR sin revisión para siempre (H1); y una
  # tercera vez con las variables que `watch.sh:495` exporta al `--sync`,
  # para probar que no se filtran a las comprobaciones mecánicas (H2).
  local rp_dir rp_head
  rp_dir=$(mktemp -d "$tmp/rp.XXXXXX")
  git init -q --bare "$rp_dir/origin.git"
  git init -q "$rp_dir/ws"
  git -C "$rp_dir/ws" config user.email test@example.com
  git -C "$rp_dir/ws" config user.name test
  git -C "$rp_dir/ws" remote add origin "$rp_dir/origin.git"
  mkdir -p "$rp_dir/ws/.devkit" "$rp_dir/ws/devkit/scripts"
  cat >"$rp_dir/ws/.devkit/devkit.toml" <<'FIN'
project = "DEVKIT"
FIN
  echo "echo real" >"$rp_dir/ws/devkit/scripts/devkit-run.sh"
  git -C "$rp_dir/ws" add -A
  git -C "$rp_dir/ws" commit -q -m init --no-gpg-sign
  git -C "$rp_dir/ws" branch -q -m main
  git -C "$rp_dir/ws" push -q -u origin main
  git -C "$rp_dir/ws" switch -q -c feat/DEVKIT-9302-probar-review-prep
  # Un devkit-run.sh de mentira: deja una marca si alguien lo ejecuta. Las
  # autopruebas las corre CI, review-prep.sh no (DEVKIT-488).
  cat >"$rp_dir/ws/devkit/scripts/devkit-run.sh" <<FIN
#!/usr/bin/env bash
: >"$rp_dir/ejecutado"
FIN
  # pyproject.toml sin ruff ni uv: review-prep.sh debe avisarlo (H2, DEVKIT-447).
  printf '[project]\nname = "probe"\n' >"$rp_dir/ws/pyproject.toml"
  mkdir -p "$rp_dir/ws/tests"
  : >"$rp_dir/ws/tests/.keep"
  git -C "$rp_dir/ws" add -A
  git -C "$rp_dir/ws" commit -q -m 'feat(DEVKIT-9302): probar review-prep.sh' --no-gpg-sign
  git -C "$rp_dir/ws" push -q -u origin feat/DEVKIT-9302-probar-review-prep
  rp_head=$(git -C "$rp_dir/ws" rev-parse HEAD)
  git -C "$rp_dir/origin.git" update-ref "refs/pull/9302/head" "$rp_head"
  mkdir -p "$rp_dir/run"
  cat >"$rp_dir/notion-doble" <<'FIN'
#!/usr/bin/env bash
case "$1" in
  card) printf '{"id":"card-9302","estado":"Revisión automática"}' ;;
  contenido) echo "## Objetivo
Probar review-prep.sh de verdad." ;;
esac
FIN
  chmod +x "$rp_dir/notion-doble"
  cat >"$rp_dir/gh-doble" <<FIN
#!/usr/bin/env bash
case "\$1 \$2" in
  "pr view") printf '{"state":"OPEN","title":"DEVKIT-9302: probar review-prep.sh","body":"cuerpo","headRefOid":"$rp_head","headRefName":"feat/DEVKIT-9302-probar-review-prep","reviews":[],"comments":[]}' ;;
  *) exit 1 ;;
esac
FIN
  chmod +x "$rp_dir/gh-doble"
  local rp_env=(DEVKIT_WS="$rp_dir/ws" DEVKIT_NOTION_BIN="$rp_dir/notion-doble" DEVKIT_GH_BIN="$rp_dir/gh-doble" \
    DEVKIT_REVIEW_WORKTREE_DIR="$rp_dir/worktrees")

  env "${rp_env[@]}" bash "$HERE/review-prep.sh" 9302 >/dev/null 2>"$rp_dir/salida-1.err"
  check "review-prep.sh de verdad: primera corrida sale con 0" 0 "$?"
  # Sin `review-publish.sh` de por medio (nadie llamó a `git worktree
  # remove`), el worktree queda atascado: el ciclo siguiente vuelve a correr
  # review-prep.sh contra el mismo número de PR, tal como haría `devkit-run`
  # en el siguiente tick.
  env "${rp_env[@]}" bash "$HERE/review-prep.sh" 9302 >"$rp_dir/salida-2.out" 2>"$rp_dir/salida-2.err"
  check "review-prep.sh de verdad: un worktree atascado no bloquea el ciclo siguiente (H1)" 0 "$?"

  # DEVKIT-273: el mismo PR titulado `tipo(CLAVE): ...` tiene la misma card;
  # sin esto el bucle lanzaría pr-review y respondería "sin card que revisar".
  sed 's/"title":"DEVKIT-9302: /"title":"chore(DEVKIT-9302): /' "$rp_dir/gh-doble" >"$rp_dir/gh-tipo"
  chmod +x "$rp_dir/gh-tipo"
  env "${rp_env[@]}" DEVKIT_GH_BIN="$rp_dir/gh-tipo" bash "$HERE/review-prep.sh" 9302 >/dev/null 2>"$rp_dir/salida-tipo.err"
  check "review-prep.sh de verdad: título tipo(CLAVE) revisa la card (DEVKIT-273)" 0 "$?"

  # H2 (DEVKIT-447): con pyproject.toml y sin ruff ni uv, la fila no se omite
  # en silencio: dice "No verificado" y no cuenta como Falla.
  env "${rp_env[@]}" DEVKIT_RUFF_BIN="$rp_dir/no-existe-ruff" DEVKIT_UV_BIN="$rp_dir/no-existe-uv" \
    bash "$HERE/review-prep.sh" 9302 >"$rp_dir/salida-5.out" 2>"$rp_dir/salida-5.err"
  check "review-prep.sh de verdad: sin ruff avisa No verificado, no Falla (H2)" 1 \
    "$(grep -c '\*\*ruff\*\*: No verificado' "$rp_dir/salida-5.out")"
  check "review-prep.sh de verdad: sin uv avisa No verificado en pytest (H2)" 1 \
    "$(grep -c '\*\*uv run pytest\*\*: No verificado' "$rp_dir/salida-5.out")"
  check "review-prep.sh de verdad: las filas No verificado no suman Falla (H2)" 0 \
    "$(grep -c '\*\*ruff\*\*: Falla\|\*\*uv run pytest\*\*: Falla' "$rp_dir/salida-5.out")"

  # DEVKIT-380: una comprobación que no termina se mata al vencer el tope, aun
  # si deja un proceso en segundo plano con la salida abierta.
  printf '#!/usr/bin/env bash\nsleep 40 &\nsleep 40\n' >"$rp_dir/uv-colgado"
  chmod +x "$rp_dir/uv-colgado"
  local rp_inicio=$SECONDS
  env "${rp_env[@]}" DEVKIT_UV_BIN="$rp_dir/uv-colgado" DEVKIT_REVIEW_CHECK_TIMEOUT=2 \
    bash "$HERE/review-prep.sh" 9302 >"$rp_dir/salida-6.out" 2>"$rp_dir/salida-6.err"
  check "review-prep.sh de verdad: un pytest colgado queda No verificado (humano) por tope" 1 \
    "$(grep -c '\*\*uv run pytest\*\*: No verificado (humano)' "$rp_dir/salida-6.out")"
  check "review-prep.sh de verdad: dice que superó el tope" 1 \
    "$(grep -c 'superó el tope de 2s' "$rp_dir/salida-6.out")"
  check "review-prep.sh de verdad: no espera más allá del tope" si \
    "$([ $((SECONDS - rp_inicio)) -lt 30 ] && echo si || echo no)"

  check "review-prep.sh de verdad: no ejecuta las autopruebas del PR (DEVKIT-488)" 1 \
    "$([ -e "$rp_dir/ejecutado" ] && echo 0 || echo 1)"
  check "review-prep.sh de verdad: sin workflow de PR no habla de CI (DEVKIT-488)" 0 \
    "$(grep -c '\*\*CI' "$rp_dir/salida-2.out")"

  # --- Lectura del CI (DEVKIT-488): el workflow está en main y no en el head.
  cat >"$rp_dir/gh-ci" <<FIN
#!/usr/bin/env bash
if [ "\$1 \$2" = "run view" ]; then # run view --job <id> <--log|--log-failed>
  [ ! -e "$rp_dir/log-caido" ] || { printf 'HTTP 404: log\nexpirado\n' >&2; exit 1; }
  [ ! -e "$rp_dir/log-\$4" ] || { cat "$rp_dir/log-\$4"; exit 0; }
  for n in \$(seq 1 100); do
    printf 'autopruebas\tPaso\t\357\273\2772026-12-30T23:13:55.0528145Z linea %s del job %s %s\n' "\$n" "\$4" "\$5"
  done
  exit 0
fi
if [ "\$1 \$2" = "pr checks" ]; then
  [ ! -e "$rp_dir/gh-caido" ] || { echo "HTTP 502" >&2; exit 1; }
  [ ! -e "$rp_dir/gh-502" ] || { rm "$rp_dir/gh-502"; echo "HTTP 502" >&2; exit 1; }
  [ -e "$rp_dir/checks.json" ] || { echo "no checks reported on the branch" >&2; exit 1; }
  cat "$rp_dir/checks.json"
  exit 8
fi
exec "$rp_dir/gh-doble" "\$@"
FIN
  chmod +x "$rp_dir/gh-ci"
  git -C "$rp_dir/ws" switch -q main
  local rp_ci=("${rp_env[@]}" DEVKIT_GH_BIN="$rp_dir/gh-ci" DEVKIT_UV_BIN="$rp_dir/no-existe-uv"
    DEVKIT_RUFF_BIN="$rp_dir/no-existe-ruff" DEVKIT_REVIEW_CI_GRACIA=1 DEVKIT_REVIEW_CI_TIMEOUT=1
    DEVKIT_REVIEW_CI_INTERVALO=1)
  mkdir -p "$rp_dir/ws/.github/workflows"
  # Como encender-vm.yml: nombra `pull_request` pero no se dispara con el PR.
  printf 'on:\n  pull_request_target:\n    types: [closed]\njobs:\n  a:\n    if: github.event.pull_request.merged\n' \
    >"$rp_dir/ws/.github/workflows/encender.yml"
  git -C "$rp_dir/ws" add -A
  git -C "$rp_dir/ws" commit -q -m encender --no-gpg-sign
  git -C "$rp_dir/ws" push -q origin main
  env "${rp_ci[@]}" bash "$HERE/review-prep.sh" 9302 >"$rp_dir/salida-ci.out" 2>"$rp_dir/salida-ci.err"
  check "review-prep.sh de verdad: pull_request_target no es CI de PR (DEVKIT-488)" 0,0 \
    "$?,$(grep -c '\*\*CI' "$rp_dir/salida-ci.out")"
  printf 'on:\n  pull_request:\n    branches: [main]\n' >"$rp_dir/ws/.github/workflows/autopruebas.yml"
  git -C "$rp_dir/ws" add -A
  git -C "$rp_dir/ws" commit -q -m ci --no-gpg-sign
  git -C "$rp_dir/ws" push -q origin main
  printf '[{"name":"autopruebas","bucket":"pass","link":"u1"},{"name":"linters","bucket":"fail","link":"u2"}]' \
    >"$rp_dir/checks.json"
  env "${rp_ci[@]}" bash "$HERE/review-prep.sh" 9302 >"$rp_dir/salida-ci.out" 2>"$rp_dir/salida-ci.err"
  check "review-prep.sh de verdad: un check en verde queda Verificado" 1 \
    "$(grep -c '\*\*CI: autopruebas\*\*: Verificado' "$rp_dir/salida-ci.out")"
  check "review-prep.sh de verdad: un check en rojo queda Falla" 1 \
    "$(grep -c '\*\*CI: linters\*\*: Falla' "$rp_dir/salida-ci.out")"
  printf '[{"name":"autopruebas","bucket":"skipping","link":"u1"}]' >"$rp_dir/checks.json"
  env "${rp_ci[@]}" bash "$HERE/review-prep.sh" 9302 >"$rp_dir/salida-ci.out" 2>"$rp_dir/salida-ci.err"
  check "review-prep.sh de verdad: un check saltado no queda Verificado" 1 \
    "$(grep -c '\*\*CI: autopruebas\*\*: No verificado (humano)' "$rp_dir/salida-ci.out")"
  printf '[{"name":"autopruebas","bucket":"pending","link":"u1"}]' >"$rp_dir/checks.json"
  env "${rp_ci[@]}" bash "$HERE/review-prep.sh" 9302 >"$rp_dir/salida-ci.out" 2>"$rp_dir/salida-ci.err"
  check "review-prep.sh de verdad: un check que no termina queda Falla" 1 \
    "$(grep -c '\*\*CI: autopruebas\*\*: Falla' "$rp_dir/salida-ci.out")"
  rm -f "$rp_dir/checks.json"
  env "${rp_ci[@]}" bash "$HERE/review-prep.sh" 9302 >"$rp_dir/salida-ci.out" 2>"$rp_dir/salida-ci.err"
  check "review-prep.sh de verdad: sin checks, CI no corrió es Falla" 1 \
    "$(grep -c '\*\*CI\*\*: Falla' "$rp_dir/salida-ci.out")"
  printf '[{"name":"autopruebas","bucket":"pass","link":"u1"}]' >"$rp_dir/checks.json"
  : >"$rp_dir/gh-502"
  env "${rp_ci[@]}" bash "$HERE/review-prep.sh" 9302 >"$rp_dir/salida-ci.out" 2>"$rp_dir/salida-ci.err"
  check "review-prep.sh de verdad: un fallo suelto de gh pr checks no aborta" 0,1 \
    "$?,$(grep -c '\*\*CI: autopruebas\*\*: Verificado' "$rp_dir/salida-ci.out")"
  : >"$rp_dir/gh-caido"
  env "${rp_ci[@]}" bash "$HERE/review-prep.sh" 9302 >/dev/null 2>&1
  check "review-prep.sh de verdad: gh pr checks caído es un fallo, no un verde" 1 "$?"
  rm -f "$rp_dir/gh-caido"

  # --- Banco de pruebas (DEVKIT-589): el estado y el log de cada job ----------
  local rp_job="https://github.com/o/r/actions/runs/111/job"
  # banco <checks.json, o vacío si el PR no tiene checks>: corre review-prep.sh y
  # deja la sección `## Banco de pruebas` en $rp_dir/banco.
  banco() {
    rm -f "$rp_dir/checks.json"
    [ -z "$1" ] || printf '%s' "$1" >"$rp_dir/checks.json"
    env "${rp_ci[@]}" bash "$HERE/review-prep.sh" 9302 >"$rp_dir/salida-banco.out" 2>"$rp_dir/salida-banco.err"
    echo $? >"$rp_dir/banco.rc"
    sed -n '/^## Banco de pruebas$/,$p' "$rp_dir/salida-banco.out" >"$rp_dir/banco"
  }
  estado_banco() { sed -n 2p "$rp_dir/banco"; }
  en_banco() { grep -cxF -- "$1" "$rp_dir/banco"; }  # líneas exactas en la sección

  banco "[{\"name\":\"pruebas\",\"bucket\":\"pass\",\"link\":\"$rp_job/5\"},{\"name\":\"externo\",\"bucket\":\"pass\",\"link\":\"https://ci.example.com/9\"}]"
  check "banco de pruebas: todo en verde es pasó" "Banco de pruebas: pasó" "$(estado_banco)"
  check "banco de pruebas: trae la última línea del log, sin marca de tiempo" 1 \
    "$(en_banco '    linea 100 del job 5 --log')"
  check "banco de pruebas: solo las últimas 80 líneas" 1,0 \
    "$(en_banco '    linea 21 del job 5 --log'),$(en_banco '    linea 20 del job 5 --log')"
  check "banco de pruebas: de un check que no es de Actions basta el enlace" 1,80 \
    "$(en_banco 'https://ci.example.com/9'),$(grep -c '^    ' "$rp_dir/banco")"

  banco "[{\"name\":\"pruebas\",\"bucket\":\"pass\",\"link\":\"$rp_job/5\"},{\"name\":\"linters\",\"bucket\":\"fail\",\"link\":\"$rp_job/6\"}]"
  check "banco de pruebas: un check en rojo es falló" "Banco de pruebas: falló" "$(estado_banco)"
  check "banco de pruebas: del rojo trae el paso que falló" 1 \
    "$(en_banco '    linea 100 del job 6 --log-failed')"

  local rp_bucket
  for rp_bucket in cancel pending; do
    banco "[{\"name\":\"pruebas\",\"bucket\":\"$rp_bucket\",\"link\":\"$rp_job/5\"}]"
    check "banco de pruebas: un check $rp_bucket es falló" "Banco de pruebas: falló" "$(estado_banco)"
  done

  banco ""
  check "banco de pruebas: PR sin checks es no existe" \
    "Banco de pruebas: no existe (el PR no tiene ningún check)" "$(estado_banco)"
  banco "[{\"name\":\"pruebas\",\"bucket\":\"skipping\",\"link\":\"$rp_job/5\"}]"
  check "banco de pruebas: todos saltados es no existe" \
    "Banco de pruebas: no existe (todos los checks se saltaron)" "$(estado_banco)"
  check "banco de pruebas: repo sin CI de pull_request es no existe" \
    "Banco de pruebas: no existe (el repo no tiene CI de \`pull_request\`)" \
    "$(sed -n '/^## Banco de pruebas$/{n;p;}' "$rp_dir/salida-2.out")"

  : >"$rp_dir/log-caido"
  banco "[{\"name\":\"pruebas\",\"bucket\":\"pass\",\"link\":\"$rp_job/5\"}]"
  check "banco de pruebas: sin log sale con 0 y sigue en pasó" "0,Banco de pruebas: pasó" \
    "$(cat "$rp_dir/banco.rc"),$(estado_banco)"
  check "banco de pruebas: dice log no disponible con el error en una línea" 1 \
    "$(en_banco 'log no disponible: HTTP 404: log expirado')"
  rm -f "$rp_dir/log-caido"

  # --- Plan de Terraform en el Banco de pruebas (DEVKIT-597) ------------------
  # log_tf <job> <línea>...: el log que devuelve el doble de gh para ese job.
  log_tf() {
    local job=$1
    shift
    printf 'linters\tterraform plan\t2026-12-31T04:00:00.0000000Z %s\n' "$@" >"$rp_dir/log-$job"
  }
  local rp_relleno=() rp_i
  for ((rp_i = 1; rp_i <= 1100; rp_i++)); do rp_relleno+=("relleno $rp_i"); done
  # Como DEVKIT-581: el recurso queda lejos del final. El primero va con los
  # colores que Terraform pone sin `-no-color`.
  log_tf 7 \
    $'\e[1m  # google_cloud_scheduler_job.sondeo\e[0m will be created' \
    '  + resource "google_cloud_scheduler_job" "sondeo" {' \
    '      + retry_count = 0' \
    '  # google_compute_instance.devkit will be updated in-place' \
    '  # google_storage_bucket.respaldo must be replaced' \
    '  # google_service_account.vieja will be destroyed' \
    '  # (because google_service_account.vieja is not in configuration)' \
    '  # google_compute_network.a has moved to google_compute_network.b' \
    $'\e[1mPlan:\e[0m 1 to add, 1 to change, 1 to destroy.' \
    "${rp_relleno[@]}"
  local rp_un_job="[{\"name\":\"linters\",\"bucket\":\"pass\",\"link\":\"$rp_job/7\"}]"
  banco "$rp_un_job"
  check "plan de terraform: trae el recurso que quedó fuera de las últimas líneas" 1 \
    "$(en_banco '      # google_cloud_scheduler_job.sondeo will be created')"
  check "plan de terraform: el bloque va antes de las últimas líneas del log" si \
    "$([ "$(grep -nxF 'Plan de Terraform:' "$rp_dir/banco" | cut -d: -f1)" -lt \
      "$(grep -nxF '    relleno 1100' "$rp_dir/banco" | cut -d: -f1)" ] && echo si || echo no)"
  check "plan de terraform: una línea por recurso y el resumen" \
    "      # google_cloud_scheduler_job.sondeo will be created
      # google_compute_instance.devkit will be updated in-place
      # google_storage_bucket.respaldo must be replaced
      # google_service_account.vieja will be destroyed
      # google_compute_network.a has moved to google_compute_network.b
    Plan: 1 to add, 1 to change, 1 to destroy." \
    "$(sed -n '/^Plan de Terraform:$/,/^Últimas líneas del log:$/p' "$rp_dir/banco" | grep '^    ')"
  check "plan de terraform: los atributos del recurso no entran" 0 \
    "$(grep -c 'resource\|retry_count' "$rp_dir/banco")"

  DEVKIT_REVIEW_PLAN_LINEAS=2 banco "$rp_un_job"
  check "plan de terraform: con tope dice cuántas quedaron fuera y conserva el resumen" \
    "      # google_cloud_scheduler_job.sondeo will be created
      # google_compute_instance.devkit will be updated in-place
    (quedaron fuera 3 líneas de recurso: tope DEVKIT_REVIEW_PLAN_LINEAS=2)
    Plan: 1 to add, 1 to change, 1 to destroy." \
    "$(sed -n '/^Plan de Terraform:$/,/^Últimas líneas del log:$/p' "$rp_dir/banco" | grep '^    ')"

  log_tf 7 'No changes. Your infrastructure matches the configuration.'
  banco "$rp_un_job"
  check "plan de terraform: sin cambios trae la línea de resumen" 1,2 \
    "$(en_banco 'Plan de Terraform:'),$(en_banco '    No changes. Your infrastructure matches the configuration.')"

  log_tf 7 '  # esto must be un comentario de otro log' 'fin'
  banco "$rp_un_job"
  check "plan de terraform: un log sin plan no muestra el bloque" 0,0 \
    "$(en_banco 'Plan de Terraform:'),$(en_banco 'Últimas líneas del log:')"
  rm -f "$rp_dir/log-7"

  # --- review-publish.sh de verdad: no confunde un informe distinto con un
  # reintento del mismo (H7 de la revisión del PR 67) -------------------------
  # Caso de DEVKIT-22: el head no cambió y el veredicto se repite (CAMBIOS),
  # pero un informe nuevo trae hallazgos distintos al último publicado -por
  # ejemplo, porque task-fix respondió después de ese informe-. El marcador
  # (sha+verdict) es idéntico al de arriba; solo el cuerpo cambia.
  local rpub_dir
  rpub_dir=$(mktemp -d "$tmp/rpub.XXXXXX")
  cat >"$rpub_dir/informe-nuevo.md" <<'FIN'
<!-- devkit-review sha=abc123 verdict=CAMBIOS -->
Informe nuevo, con hallazgos distintos al anterior.
FIN
  cat >"$rpub_dir/gh-doble" <<'FIN'
#!/usr/bin/env bash
echo "$1 $2" >>"$(dirname "$0")/llamadas"
case "$1 $2" in
  "pr view")
    printf '<!-- devkit-review sha=abc123 verdict=CAMBIOS -->\nInforme anterior, con otros hallazgos.'
    ;;
  *) exit 0 ;;
esac
FIN
  chmod +x "$rpub_dir/gh-doble"
  DEVKIT_WS="$rpub_dir" DEVKIT_GH_BIN="$rpub_dir/gh-doble" \
    bash "$HERE/review-publish.sh" 9303 "$rpub_dir/informe-nuevo.md" >"$rpub_dir/salida.out" 2>"$rpub_dir/salida.err"
  check "review-publish.sh de verdad: publica un informe distinto aunque el marcador se repita (H7)" 1 \
    "$(grep -c '^pr review$' "$rpub_dir/llamadas" 2>/dev/null)"

  # --- review-publish.sh de verdad: normaliza filas de tabla con barra en
  # devkit-findings (DEVKIT-261) -----------------------------------------------
  # pr-review a veces escribe un hallazgo como fila de tabla completa
  # (`| H8 | media | ... |`) en vez de la fila sin barra que pide la
  # plantilla. fix-publish.sh y task-document.sh extraen el id asumiendo que
  # la línea empieza con `H<n>`, así que una fila con barra inicial se
  # perdía y, con el informe en CAMBIOS, la guarda de DEVKIT-102 abortaba una
  # respuesta que sí atendía el hallazgo (PR 145, DEVKIT-258). Un bloque
  # mixto -H1 sin barra, H2 con barra inicial y final, H3 solo con barra
  # inicial- prueba que los tres quedan normalizados en el cuerpo publicado.
  local rpub_norm_dir
  rpub_norm_dir=$(mktemp -d "$tmp/rpub-norm.XXXXXX")
  cat >"$rpub_norm_dir/informe.md" <<'FIN'
<!-- devkit-review sha=abc261 verdict=CAMBIOS -->
Informe de prueba con un bloque mixto de hallazgos.

<!-- devkit-findings -->
H1 | alta | a.sh:1 | falla algo | arreglarlo
| H2 | media | b.sh:2 | falla otra cosa | arreglarla |
| H3 | baja | c.sh:3 | un detalle | ajustarlo
<!-- /devkit-findings -->
FIN
  cat >"$rpub_norm_dir/gh-doble" <<'FIN'
#!/usr/bin/env bash
echo "$1 $2" >>"$(dirname "$0")/llamadas"
case "$1 $2" in
  "pr view") printf '' ;;
  "pr review")
    shift 2
    while [ $# -gt 0 ]; do
      if [ "$1" = --body-file ]; then
        cat "$2" >"$(dirname "$0")/cuerpo-publicado"
        shift
      fi
      shift
    done
    ;;
  *) exit 0 ;;
esac
FIN
  chmod +x "$rpub_norm_dir/gh-doble"
  DEVKIT_WS="$rpub_norm_dir" DEVKIT_GH_BIN="$rpub_norm_dir/gh-doble" \
    bash "$HERE/review-publish.sh" 9308 "$rpub_norm_dir/informe.md" >"$rpub_norm_dir/salida.out" 2>"$rpub_norm_dir/salida.err"
  check "review-publish.sh de verdad: normaliza H1 sin barra (queda igual)" 1 \
    "$(grep -c '^H1 | alta | a\.sh:1 | falla algo | arreglarlo$' "$rpub_norm_dir/cuerpo-publicado" 2>/dev/null)"
  check "review-publish.sh de verdad: normaliza H2 con barra inicial y final" 1 \
    "$(grep -c '^H2 | media | b\.sh:2 | falla otra cosa | arreglarla$' "$rpub_norm_dir/cuerpo-publicado" 2>/dev/null)"
  check "review-publish.sh de verdad: normaliza H3 con barra inicial" 1 \
    "$(grep -c '^H3 | baja | c\.sh:3 | un detalle | ajustarlo$' "$rpub_norm_dir/cuerpo-publicado" 2>/dev/null)"
  check "review-publish.sh de verdad: ninguna fila de devkit-findings conserva la barra inicial" 0 \
    "$(sed -n '/<!-- devkit-findings -->/,/<!-- \/devkit-findings -->/p' "$rpub_norm_dir/cuerpo-publicado" | grep -c '^|')"
  # Mismo patrón `grep -oE '^H[0-9]+'` que fix-publish.sh:159 usa para leer los
  # ids válidos de un informe CAMBIOS: los tres deben reconocerse.
  check "review-publish.sh de verdad: bloque mixto, se reconocen los tres ids (H1 sin barra, H2 y H3 con barra)" \
    "H1 H2 H3" \
    "$(sed -n '/<!-- devkit-findings -->/,/<!-- \/devkit-findings -->/p' "$rpub_norm_dir/cuerpo-publicado" \
       | grep -oE '^H[0-9]+' | tr '\n' ' ' | sed -E 's/ +$//')"

  # --- review-publish.sh de verdad: `-` lee el informe por stdin, sin que la
  # skill tenga que escribirlo antes (DEVKIT-125, revisión del PR 92, H2) ----
  # El perfil restringido de pr-review no trae `Write`; el heredoc que la
  # skill manda por `stdin` debe llegar igual a `gh pr review` y, con
  # `--conservar`, dejar una copia en `.devkit/review-<N>.md` para depurar.
  local rpub_stdin_dir
  rpub_stdin_dir=$(mktemp -d "$tmp/rpub-stdin.XXXXXX")
  mkdir -p "$rpub_stdin_dir/.devkit" "$rpub_stdin_dir/tmpdir"
  cat >"$rpub_stdin_dir/gh-doble" <<'FIN'
#!/usr/bin/env bash
echo "$1 $2" >>"$(dirname "$0")/llamadas"
case "$1 $2" in
  "pr view") printf '' ;;
  "pr review")
    shift 2
    while [ $# -gt 0 ]; do
      if [ "$1" = --body-file ]; then
        cat "$2" >"$(dirname "$0")/cuerpo-publicado"
        shift
      fi
      shift
    done
    ;;
  *) exit 0 ;;
esac
FIN
  chmod +x "$rpub_stdin_dir/gh-doble"
  DEVKIT_WS="$rpub_stdin_dir" DEVKIT_GH_BIN="$rpub_stdin_dir/gh-doble" TMPDIR="$rpub_stdin_dir/tmpdir" \
    bash "$HERE/review-publish.sh" 9307 - <<'FIN' >"$rpub_stdin_dir/salida.out" 2>"$rpub_stdin_dir/salida.err"
<!-- devkit-review sha=def456 verdict=CAMBIOS -->
Informe recibido por stdin.
FIN
  check "review-publish.sh de verdad: '-' publica el informe recibido por stdin" 1 \
    "$(grep -c 'Informe recibido por stdin' "$rpub_stdin_dir/cuerpo-publicado" 2>/dev/null)"
  check "review-publish.sh de verdad: '-' no deja ningún temporal sin '--conservar'" 0 \
    "$(find "$rpub_stdin_dir/tmpdir" -type f 2>/dev/null | wc -l | tr -d ' ')"
  DEVKIT_WS="$rpub_stdin_dir" DEVKIT_GH_BIN="$rpub_stdin_dir/gh-doble" TMPDIR="$rpub_stdin_dir/tmpdir" \
    bash "$HERE/review-publish.sh" --conservar 9307 - <<'FIN' >/dev/null 2>&1
<!-- devkit-review sha=def456 verdict=CAMBIOS -->
Informe recibido por stdin, con --conservar.
FIN
  check "review-publish.sh de verdad: '-' con --conservar deja una copia en .devkit/review-<N>.md" 1 \
    "$(grep -c 'con --conservar' "$rpub_stdin_dir/.devkit/review-9307.md" 2>/dev/null)"

  # --- review-publish.sh de verdad: "Qué hace" trae el primer párrafo
  # completo de "## Qué cambia", no dos líneas físicas (DEVKIT-115) ----------
  # task-submit.sh envuelve el cuerpo del PR a unos 75 caracteres: un párrafo
  # real ocupa varias líneas físicas. El `head -2` original cortaba a media
  # frase (evidencia del PR 81, comentario del 2026-09-21).
  local rpub2_dir
  rpub2_dir=$(mktemp -d "$tmp/rpub2.XXXXXX")
  mkdir -p "$rpub2_dir/ws/.devkit"
  cat >"$rpub2_dir/informe.md" <<'FIN'
<!-- devkit-review sha=def456 verdict=OK -->
Informe de prueba, todos los criterios verificados.
FIN
  printf '## Qué cambia\nEl caso "sin PR ni rama" del bloque de devkit-run.sh --test aislado\nusaba el workspace real (WS por defecto) para el git for-each-ref de\nramas, en vez de un workspace de prueba propio.\n\n## Cómo probarlo\nN/A\n' \
    >"$rpub2_dir/cuerpo.md"
  jq -Rs --arg titulo "DEVKIT-9305: probar review-publish.sh" '{title: $titulo, body: .}' \
    "$rpub2_dir/cuerpo.md" >"$rpub2_dir/pr-view.json"
  cat >"$rpub2_dir/notion-doble" <<'FIN'
#!/usr/bin/env bash
case "$1" in
  card) printf '{"id":"card-9305"}' ;;
  set) exit 0 ;;
esac
FIN
  chmod +x "$rpub2_dir/notion-doble"
  cat >"$rpub2_dir/gh-doble" <<FIN
#!/usr/bin/env bash
[ "\$1" = api ] && exit 1
if [ "\$1 \$2" = "pr view" ]; then
  if printf '%s' "\$*" | grep -q reviews; then
    printf '{"reviews":[]}'
  else
    cat "$rpub2_dir/pr-view.json"
  fi
  exit 0
fi
case "\$1 \$2" in
  "pr review") exit 0 ;;
  "pr edit") cat >/dev/null; exit 0 ;;
  "pr comment") cat >"$rpub2_dir/comentario.md"; exit 0 ;;
  *) exit 0 ;;
esac
FIN
  chmod +x "$rpub2_dir/gh-doble"
  DEVKIT_WS="$rpub2_dir/ws" DEVKIT_GH_BIN="$rpub2_dir/gh-doble" DEVKIT_NOTION_BIN="$rpub2_dir/notion-doble" \
    DEVKIT_REVIEW_WORKTREE_DIR="$rpub2_dir/worktrees" DEVKIT_RUN_DIR="$rpub2_dir/run" \
    bash "$HERE/review-publish.sh" 9305 "$rpub2_dir/informe.md" >"$rpub2_dir/salida.out" 2>"$rpub2_dir/salida.err"
  check "review-publish.sh de verdad: \"Qué hace\" trae el párrafo completo de un cuerpo envuelto a 75 columnas (DEVKIT-115)" 1 \
    "$(grep -c 'ramas, en vez de un workspace de prueba propio\.' "$rpub2_dir/comentario.md" 2>/dev/null)"

  # --- review-publish.sh de verdad: párrafo de más de 400 caracteres corta en
  # el último punto seguido, no en el punto de un nombre de archivo (DEVKIT-115,
  # H1) ------------------------------------------------------------------------
  # Antes de esta card, `corte="${limite%.*}"` cortaba en el último punto de
  # cualquier clase. Un párrafo con un nombre de archivo (con su propio punto,
  # sin espacio detrás) después del último punto seguido reproducía el corte a
  # media frase: "...review-publish. (…)". El párrafo de abajo pone ese punto de
  # nombre de archivo dentro de los primeros 400 caracteres, después del único
  # punto seguido real.
  local rpub3_dir
  rpub3_dir=$(mktemp -d "$tmp/rpub3.XXXXXX")
  mkdir -p "$rpub3_dir/ws/.devkit"
  local rpub3_sent1 rpub3_filler1 rpub3_filler2 rpub3_parrafo
  rpub3_sent1="Esta oracion termina aqui de verdad. "
  rpub3_filler1=$(printf 'x%.0s' $(seq 1 300))
  rpub3_filler2=$(printf 'x%.0s' $(seq 1 80))
  rpub3_parrafo="${rpub3_sent1}${rpub3_filler1} review-publish.sh ${rpub3_filler2}"
  printf '## Qué cambia\n%s\n\n## Cómo probarlo\nN/A\n' "$rpub3_parrafo" >"$rpub3_dir/cuerpo.md"
  jq -Rs --arg titulo "DEVKIT-9306: probar el corte de review-publish.sh" '{title: $titulo, body: .}' \
    "$rpub3_dir/cuerpo.md" >"$rpub3_dir/pr-view.json"
  cat >"$rpub3_dir/informe.md" <<'FIN'
<!-- devkit-review sha=cafe123 verdict=OK -->
Informe de prueba, todos los criterios verificados.
FIN
  cat >"$rpub3_dir/notion-doble" <<'FIN'
#!/usr/bin/env bash
case "$1" in
  card) printf '{"id":"card-9306"}' ;;
  set) exit 0 ;;
esac
FIN
  chmod +x "$rpub3_dir/notion-doble"
  cat >"$rpub3_dir/gh-doble" <<FIN
#!/usr/bin/env bash
[ "\$1" = api ] && exit 1
if [ "\$1 \$2" = "pr view" ]; then
  if printf '%s' "\$*" | grep -q reviews; then
    printf '{"reviews":[]}'
  else
    cat "$rpub3_dir/pr-view.json"
  fi
  exit 0
fi
case "\$1 \$2" in
  "pr review") exit 0 ;;
  "pr edit") cat >/dev/null; exit 0 ;;
  "pr comment") cat >"$rpub3_dir/comentario.md"; exit 0 ;;
  *) exit 0 ;;
esac
FIN
  chmod +x "$rpub3_dir/gh-doble"
  DEVKIT_WS="$rpub3_dir/ws" DEVKIT_GH_BIN="$rpub3_dir/gh-doble" DEVKIT_NOTION_BIN="$rpub3_dir/notion-doble" \
    DEVKIT_REVIEW_WORKTREE_DIR="$rpub3_dir/worktrees" DEVKIT_RUN_DIR="$rpub3_dir/run" \
    bash "$HERE/review-publish.sh" 9306 "$rpub3_dir/informe.md" >"$rpub3_dir/salida.out" 2>"$rpub3_dir/salida.err"
  check "review-publish.sh de verdad: el corte de más de 400 caracteres cae en el último punto seguido (DEVKIT-115, H1)" 1 \
    "$(grep -c 'Esta oracion termina aqui de verdad\. (…)' "$rpub3_dir/comentario.md" 2>/dev/null)"
  check "review-publish.sh de verdad: el corte no cae a mitad del nombre de archivo (DEVKIT-115, H1)" 0 \
    "$(grep -c 'publish\. (…)' "$rpub3_dir/comentario.md" 2>/dev/null)"

  # --- review-publish.sh de verdad: un criterio sin verificar por permisos no
  # produce OK (DEVKIT-471) ----------------------------------------------------
  # `task-block.sh` es el real; solo gh y Notion son dobles.
  local perm_dir
  perm_dir=$(mktemp -d "$tmp/perm.XXXXXX")
  cat >"$perm_dir/gh-doble" <<'FIN'
#!/usr/bin/env bash
dir=$(dirname "$0")
echo "$1 $2" >>"$dir/llamadas"
case "$1 $2" in
  "pr view")
    case "$*" in
      *reviews*) ;;
      *) printf '{"title":"DEVKIT-9471: probar permisos","body":"%s","url":"https://github.com/o/r/pull/9471","number":9471,"headRefOid":"abc471","comments":[],"state":"OPEN"}' \
           "$(cat "$dir/cuerpo-pr" 2>/dev/null)" ;;
    esac ;;
  "pr review")
    while [ $# -gt 0 ]; do
      [ "$1" != --body-file ] || cat "$2" >"$dir/cuerpo-publicado"
      shift
    done ;;
  "pr comment") printf '%s\n' "$*" >>"$dir/comentarios"; [ "$4" != - ] || cat >>"$dir/comentarios" ;;
  *) exit 0 ;;
esac
FIN
  cat >"$perm_dir/notion-doble" <<'FIN'
#!/usr/bin/env bash
case "$1" in
  card) printf '{"id":"card-9471","estado":"Revisión automática","pr":""}' ;;
  set|comentar) printf '%s\n' "$*" >>"$(dirname "$0")/notion-llamadas" ;;
esac
FIN
  chmod +x "$perm_dir/gh-doble" "$perm_dir/notion-doble"
  publicar_471() {  # publicar_471 <veredicto> <estado de la fila> [hallazgo] [comprobación] [sha] [estado de la fila Uno] [comprobación de la fila Uno]
    rm -f "$perm_dir/llamadas" "$perm_dir/cuerpo-publicado" "$perm_dir/comentarios" "$perm_dir/notion-llamadas"
    printf '<!-- devkit-review sha=%s verdict=%s -->\n### Criterios de aceptación\n| Criterio | Estado | Cómo se comprobó |\n|---|---|---|\n| Uno | %s | %s |\n| Dos, con a\\|b | %s | %s |\n\n### Veredicto\n**%s** porque sí.\n%s' \
      "${5:-abc471}" "$1" "${6:-Verificado}" "${7:-leí el diff}" "$2" "${4:-\`bash x.sh --test\` pide aprobación}" "$1" "${3:+
<!-- devkit-findings -->
$3
<!-- /devkit-findings -->
}" | env -u DEVKIT_HALLAZGO_TITULO DEVKIT_WS="$perm_dir" DEVKIT_GH_BIN="$perm_dir/gh-doble" \
      DEVKIT_NOTION_BIN="$perm_dir/notion-doble" DEVKIT_RUN_DIR="$perm_dir" \
      DEVKIT_WATCH_LOG="$perm_dir/watch.log" DEVKIT_LOCK="$perm_dir/lock" \
      DEVKIT_REVIEW_WORKTREE_DIR="$perm_dir/worktrees" \
      bash "$HERE/review-publish.sh" 9471 - >"$perm_dir/salida" 2>&1
  }
  # El comando del bloqueo recrea el worktree ya borrado: se copia del
  # comentario y se ejecuta contra un repo de verdad (DEVKIT-471, H2).
  git -C "$perm_dir" init -q
  git -C "$perm_dir" -c user.name=t -c user.email=t@t commit -q --allow-empty -m base
  git -C "$perm_dir" remote add origin "$perm_dir"
  git -C "$perm_dir" update-ref refs/pull/9471/head HEAD
  local sha_471 recrear_471
  sha_471=$(git -C "$perm_dir" rev-parse HEAD)
  publicar_471 OK 'No verificado (permisos)' '' '' "$sha_471"
  recrear_471=$(grep -oE "git -C [^\`]+ worktree add --detach [^\` ]+ [0-9a-f]+" "$perm_dir/comentarios" | head -1)
  bash -c "$recrear_471" >/dev/null 2>&1
  check "permisos: el comando del bloqueo recrea el worktree en la misma ruta" "$sha_471" \
    "$(git -C "$perm_dir/worktrees/devkit-review-9471" rev-parse HEAD 2>/dev/null)"
  local variante
  for variante in 'No verificado (permisos)' '**No verificado** (permisos)'; do
    publicar_471 OK "$variante"
    check "permisos ($variante): el informe sale como CAMBIOS, sin OK" "1 0" \
      "$(grep -c 'verdict=CAMBIOS -->' "$perm_dir/cuerpo-publicado") $(grep -c 'verdict=OK' "$perm_dir/cuerpo-publicado")"
    check "permisos ($variante): la card queda Bloqueada, no Lista para merge" "1 0" \
      "$(grep -c 'Estado=Bloqueada' "$perm_dir/notion-llamadas") $(grep -c 'Lista para merge' "$perm_dir/notion-llamadas")"
    check "permisos ($variante): deja el marcador devkit-block que detiene al bucle" 1 \
      "$(grep -c '<!-- devkit-block sha=abc471 -->' "$perm_dir/comentarios")"
  done
  check "permisos: el bloqueo dice qué criterio y qué comando correr" 1 \
    "$(grep -c -- '- Dos, con a|b: `bash x.sh --test` pide aprobación' "$perm_dir/comentarios")"
  # H4: un comando largo y con acentos se corta por caracteres y se avisa.
  local largo_471
  largo_471=$(printf 'á%.0s' {1..500})
  publicar_471 OK 'No verificado (permisos)' '' "x$largo_471"
  check "permisos: lo recortado se avisa con el enlace a la review" "1 1" \
    "$(grep -c -- "- Dos, con a|b: x${largo_471:0:399} (…)" "$perm_dir/comentarios") $(grep -c 'comandos completos de la review, en https://github.com/o/r/pull/9471' "$perm_dir/comentarios")"
  check "permisos: el recorte no parte un acento" 0 \
    "$(iconv -f utf-8 -t utf-8 "$perm_dir/comentarios" >/dev/null 2>&1; echo $?)"
  # H5: la entrada de decisión queda pendiente hasta el cierre, y el bloqueo
  # lo dice sin pedir nada a mano (DEVKIT-486).
  printf '%s' '## Qué cambia\nAlgo.\n\nTipo: decisión' >"$perm_dir/cuerpo-pr"
  publicar_471 OK 'No verificado (permisos)'
  check "permisos con Tipo: decisión: el bloqueo dice que la entrada falta y quién la lanza" "1 0" \
    "$(grep -c 'su entrada todavía no está escrita; al cerrar la card se lanza task-document solo' "$perm_dir/comentarios") $(grep -c 'devkit-run task-document' "$perm_dir/comentarios")"
  rm -f "$perm_dir/cuerpo-pr"
  publicar_471 CAMBIOS 'No verificado (permisos)'
  check "permisos: sin Tipo: decisión, no pide task-document" 0 "$(grep -c 'task-document' "$perm_dir/comentarios")"
  check "permisos: sin recorte, no avisa" 0 "$(grep -c 'Hay texto recortado' "$perm_dir/comentarios")"
  check "permisos: un CAMBIOS sin otra cosa que corregir también bloquea" 1 \
    "$(grep -c 'Estado=Bloqueada' "$perm_dir/notion-llamadas")"
  publicar_471 OK 'No verificado (permisos)' 'H1 | media | a.sh:1 | falla | arreglar'
  check "permisos con un hallazgo media: CAMBIOS para task-fix, sin bloquear" "1 no" \
    "$(grep -c 'verdict=CAMBIOS -->' "$perm_dir/cuerpo-publicado") $([ -e "$perm_dir/notion-llamadas" ] && echo si || echo no)"
  publicar_471 OK 'No verificado (humano)'
  check "humano: no bloquea, la card pasa a Lista para merge" "1 1" \
    "$(grep -c 'verdict=OK -->' "$perm_dir/cuerpo-publicado") $(grep -c 'Lista para merge' "$perm_dir/notion-llamadas")"
  check "humano: el comentario nombra lo que solo el humano puede comprobar" 1 \
    "$(grep -c 'salvo los que solo tú puedes comprobar: Dos, con a|b\.' "$perm_dir/comentarios")"
  local invalido
  for invalido in 'No verificado' 'Verificado (lectura) / No verificado (ejecución)' \
    'no verificado (permisos)' 'No Verificado (permisos)' 'Falla (parcial)'; do
    publicar_471 OK "$invalido"
    check "estado fuera de la lista ($invalido): se rechaza y no se publica" "1 no" \
      "$? $([ -e "$perm_dir/cuerpo-publicado" ] && echo si || echo no)"
  done
  publicar_471 OK 'Verificado' '' 'cita "No verificado (permisos)" en la skill'
  check "la etiqueta citada fuera de la columna Estado no convierte el OK (DEVKIT-471)" "1 1" \
    "$(grep -c 'verdict=OK -->' "$perm_dir/cuerpo-publicado") $(grep -c 'Lista para merge' "$perm_dir/notion-llamadas")"

  # --- review-publish.sh de verdad: un hallazgo alta o media impide el OK,
  # haya o no criterios sin verificar (DEVKIT-499) ----------------------------
  # reglas_499: cinco cuentas, en orden: marcador OK, motivo "hallazgos",
  # motivo "permisos", card a Lista para merge y card a Bloqueada.
  reglas_499() {
    local nota
    nota=$(grep 'puesto por review-publish' "$perm_dir/cuerpo-publicado")
    echo "$(grep -c 'verdict=OK -->' "$perm_dir/cuerpo-publicado")" \
      "$(grep -cF 'hallazgos `alta` o `media` abiertos' <<<"$nota")" \
      "$(grep -cF 'criterios en `No verificado (permisos)`' <<<"$nota")" \
      "$(cat "$perm_dir/notion-llamadas" 2>/dev/null | grep -c 'Lista para merge')" \
      "$(cat "$perm_dir/notion-llamadas" 2>/dev/null | grep -c 'Estado=Bloqueada')"
  }
  local media_499='H1 | media | a.sh:1 | falla | arreglar'
  publicar_471 OK 'Verificado'
  check "sin hallazgos ni permisos: sigue OK" "1 0 0 1 0" "$(reglas_499)"
  publicar_471 OK 'Verificado' "$media_499"
  check "hallazgo media sin permisos: CAMBIOS solo por hallazgos, sin bloquear" "0 1 0 0 0" \
    "$(reglas_499)"
  publicar_471 OK 'No verificado (permisos)'
  check "permisos sin hallazgos: CAMBIOS solo por permisos, Bloqueada" "0 0 1 0 1" \
    "$(reglas_499)"
  publicar_471 OK 'No verificado (permisos)' "$media_499"
  check "hallazgo media y permisos: CAMBIOS por las dos reglas, sin bloquear" "0 1 1 0 0" \
    "$(reglas_499)"
  publicar_471 OK 'Verificado' '| H1 | alta | a.sh:1 | falla | arreglar |'
  check "hallazgo alta escrito como fila de tabla: también CAMBIOS" "0 1 0 0 0" \
    "$(reglas_499)"
  publicar_471 OK 'Verificado' 'H1 | baja | a.sh:1 | detalle | mejorar'
  check "solo hallazgos baja: sigue OK" "1 0 0 1 0" "$(reglas_499)"
  publicar_471 OK 'Verificado' ' '
  check "bloque devkit-findings vacío: sigue OK" "1 0 0 1 0" "$(reglas_499)"

  # --- review-publish.sh de verdad: citar el marcador de devkit-findings no
  # abre ni cierra el bloque (DEVKIT-578) --------------------------------------
  # La fila Uno cita el marcador; la fila Dos, que va después, no debe perder
  # su barra inicial ni, con ella, salir de la tabla de Criterios.
  local cita_578='cita <!-- devkit-findings --> en el texto'
  publicar_471 OK 'No verificado (permisos)' '' '' '' '' "$cita_578"
  check "marcador citado y una fila posterior sin verificar: CAMBIOS, Bloqueada" "0 0 1 0 1" \
    "$(reglas_499)"
  publicar_471 OK 'No verificado' '' '' '' '' "$cita_578"
  check "marcador citado y un estado fuera de la lista después: se rechaza y no se publica" "1 no" \
    "$? $([ -e "$perm_dir/cuerpo-publicado" ] && echo si || echo no)"
  publicar_471 OK 'Verificado' 'H1 | baja | a.sh:1 | cita <!-- /devkit-findings --> | mejorar
H2 | alta | b.sh:2 | falla | arreglar'
  check "cierre citado en un hallazgo: el alta que le sigue todavía impide el OK" "0 1 0 0 0" \
    "$(reglas_499)"
  # Espacios y \r alrededor del marcador siguen abriendo y cerrando: el primer
  # bloque queda vacío y el segundo lleva la sangría y el fin de línea CRLF.
  publicar_471 OK 'Verificado' $'\n<!-- /devkit-findings -->\n  <!-- devkit-findings -->  \r\n| H1 | media | a.sh:1 | falla | arreglar |\r\n  <!-- /devkit-findings -->\r'
  check "marcador con sangría y CRLF: el bloque se lee y el hallazgo media impide el OK" "0 1 0 0 0" \
    "$(reglas_499)"

  # --- review-publish.sh de verdad: un OK no convive con un criterio en Falla
  # (DEVKIT-575) --------------------------------------------------------------
  local baja_575 hallazgo_575 rc_575
  baja_575='H1 | baja | a.sh:1 | detalle | mejorar'
  for hallazgo_575 in '' "$baja_575"; do
    publicar_471 OK 'Falla' "$hallazgo_575"
    rc_575=$?
    check "OK con Falla (hallazgos: ${hallazgo_575:-ninguno}): sale con 1, sin publicar ni mover la card" "1 no no" \
      "$rc_575 $([ -e "$perm_dir/cuerpo-publicado" ] && echo si || echo no) $([ -e "$perm_dir/notion-llamadas" ] && echo si || echo no)"
  done
  check "OK con Falla: el error cita la fila" 1 \
    "$(grep -cF '| Dos, con a|b | Falla |' "$perm_dir/salida")"
  publicar_471 OK '**Falla**'
  check "OK con Falla en negrita: también se rechaza" "1 no" \
    "$? $([ -e "$perm_dir/cuerpo-publicado" ] && echo si || echo no)"
  publicar_471 OK 'Falla' "$media_499"
  check "OK con Falla y hallazgo media: se publica como CAMBIOS por DEVKIT-499" "0 0 1 0 0 0" \
    "$? $(reglas_499)"
  publicar_471 OK 'No verificado (humano)'
  check "OK solo con Verificado y No verificado (humano): sigue OK" "0 1 0 0 1 0" \
    "$? $(reglas_499)"

  # --- review-publish.sh de verdad: tampoco un CAMBIOS se publica con un Falla
  # sin hallazgo, porque task-fix no tendría qué atender (DEVKIT-604) ----------
  # rechazo_604: código de salida, si publicó y si tocó la card.
  rechazo_604() {
    echo "$1 $([ -e "$perm_dir/cuerpo-publicado" ] && echo si || echo no) $([ -e "$perm_dir/notion-llamadas" ] && echo si || echo no)"
  }
  for hallazgo_575 in '' "$baja_575"; do
    publicar_471 CAMBIOS 'Falla' "$hallazgo_575"
    check "CAMBIOS con Falla (hallazgos: ${hallazgo_575:-ninguno}): sale con 1, sin publicar ni mover la card" "1 no no" \
      "$(rechazo_604 $?)"
  done
  check "CAMBIOS con Falla sin hallazgos: el error cita la fila" 1 \
    "$(grep -cF '| Dos, con a|b | Falla |' "$perm_dir/salida")"
  local veredicto_604
  for veredicto_604 in OK CAMBIOS; do
    publicar_471 "$veredicto_604" 'No verificado (permisos)' '' '' '' 'Falla'
    check "$veredicto_604 con permisos y otra fila en Falla, sin hallazgos: sale con 1, sin publicar ni bloquear" "1 no no" \
      "$(rechazo_604 $?)"
    check "$veredicto_604 con permisos y otra fila en Falla: el error cita solo la fila en Falla" "1 0" \
      "$(grep -cF '| Uno | Falla |' "$perm_dir/salida") $(grep -cF '| Dos,' "$perm_dir/salida")"
  done
  for hallazgo_575 in "$media_499" 'H1 | alta | a.sh:1 | falla | arreglar'; do
    publicar_471 CAMBIOS 'Falla' "$hallazgo_575"
    check "CAMBIOS con Falla y hallazgo ($hallazgo_575): se publica igual, sin nota ni mover la card" "0 1 0 0" \
      "$? $(grep -c 'verdict=CAMBIOS -->' "$perm_dir/cuerpo-publicado") $(grep -c 'puesto por review-publish' "$perm_dir/cuerpo-publicado") $([ -e "$perm_dir/notion-llamadas" ] && echo 1 || echo 0)"
  done

  # --- Ciclo limpio: review-publish.sh + task-submit.sh no dejan residuos
  # (DEVKIT-99, H3) -----------------------------------------------------------
  # Un informe de pr-review sin publicar (o publicado y sin borrar) y un
  # `.devkit/pr-body.md` a medio consumir son justo los dos residuos que
  # bloquean la siguiente card en `task-begin.sh`. Reproduce ambos scripts,
  # de verdad y en el mismo workspace, para comprobar que el árbol queda
  # limpio al final del ciclo.
  local ciclo_dir
  ciclo_dir=$(mktemp -d "$tmp/ciclo.XXXXXX")
  git init -q --bare "$ciclo_dir/origin.git"
  git init -q "$ciclo_dir/ws"
  git -C "$ciclo_dir/ws" config user.email test@example.com
  git -C "$ciclo_dir/ws" config user.name test
  git -C "$ciclo_dir/ws" remote add origin "$ciclo_dir/origin.git"
  git -C "$ciclo_dir/ws" commit -q --allow-empty -m init --no-gpg-sign
  git -C "$ciclo_dir/ws" branch -q -m main
  git -C "$ciclo_dir/ws" push -q -u origin main
  git -C "$ciclo_dir/ws" switch -q -c feat/DEVKIT-9304-probar-ciclo-limpio
  git -C "$ciclo_dir/ws" push -q -u origin feat/DEVKIT-9304-probar-ciclo-limpio
  mkdir -p "$ciclo_dir/run" "$ciclo_dir/ws/.devkit"
  cat >"$ciclo_dir/notion-doble" <<'FIN'
#!/usr/bin/env bash
case "$1" in
  card) printf '{"id":"card-9304","url":"https://notion.so/card9304","estado":"En progreso","titulo":"Probar ciclo limpio"}' ;;
  set) shift; printf '%s\n' "$*" >>"$FAKE_DIR/set-llamadas" ;;
  comentar) shift; printf '%s\n' "$*" >>"$FAKE_DIR/comentar-llamadas" ;;
esac
FIN
  chmod +x "$ciclo_dir/notion-doble"
  cat >"$ciclo_dir/gh-doble" <<'FIN'
#!/usr/bin/env bash
case "$1 $2" in
  "pr view") exit 1 ;;
  "pr review") exit 0 ;;
  "pr create")
    cat >/dev/null
    echo "https://github.com/o/r/pull/9304"
    exit 0 ;;
  "pr edit") cat >/dev/null; exit 0 ;;
  "pr merge") exit 0 ;;
  "pr comment") cat >/dev/null; exit 0 ;;
  *) exit 1 ;;
esac
FIN
  chmod +x "$ciclo_dir/gh-doble"
  cat >"$ciclo_dir/ws/.devkit/review-9304.md" <<'FIN'
<!-- devkit-review sha=abc999 verdict=CAMBIOS -->
Informe de prueba, sin hallazgos reales.
FIN
  env DEVKIT_WS="$ciclo_dir/ws" DEVKIT_GH_BIN="$ciclo_dir/gh-doble" \
    DEVKIT_REVIEW_WORKTREE_DIR="$ciclo_dir/worktrees" DEVKIT_RUN_DIR="$ciclo_dir/run" \
    bash "$HERE/review-publish.sh" 9304 "$ciclo_dir/ws/.devkit/review-9304.md" >/dev/null 2>&1
  check "ciclo limpio: review-publish.sh borra el informe" 1 \
    "$([ -e "$ciclo_dir/ws/.devkit/review-9304.md" ] && echo 0 || echo 1)"
  # DEVKIT-108: último paso, como en task-submit.sh, para que watch.sh no
  # espere el resto del intervalo cuando un humano corre pr-review a mano.
  check "ciclo limpio: review-publish.sh toca /run/devkit/poke" 1 \
    "$([ -e "$ciclo_dir/run/poke" ] && echo 1 || echo 0)"

  cat >"$ciclo_dir/ws/.devkit/pr-body.md" <<'FIN'
## Qué cambia
Probar que el ciclo no deja residuos.

## Cómo probarlo
N/A

## Cambios requeridos
Ninguno.
FIN
  echo "cambio de prueba" >"$ciclo_dir/ws/archivo.txt"
  env FAKE_DIR="$ciclo_dir" DEVKIT_WS="$ciclo_dir/ws" DEVKIT_RUN_DIR="$ciclo_dir/run" \
    DEVKIT_NOTION_BIN="$ciclo_dir/notion-doble" DEVKIT_GH_BIN="$ciclo_dir/gh-doble" \
    bash "$HERE/task-submit.sh" --mensaje "feat(DEVKIT-9304): probar ciclo limpio" >/dev/null 2>&1
  check "ciclo limpio: task-submit.sh sale con 0" 0 "$?"
  check "ciclo limpio: git status --porcelain queda vacío tras el ciclo completo" "" \
    "$(git -C "$ciclo_dir/ws" status --porcelain)"

  # --- fix-publish.sh: guarda mecánica del paso 8 de task-fix (DEVKIT-102) ---
  # Exige una fila por cada `H<n>` del informe CAMBIOS que declara atender
  # (`review=` del propio marcador). El caso real del PR 68 (DEVKIT-94): la
  # respuesta solo traía "C1" y ningún hallazgo del informe -debía abortar en
  # vez de publicarse.
  local fp_dir
  fp_dir=$(mktemp -d "$tmp/fp.XXXXXX")
  cat >"$fp_dir/gh-doble" <<'FIN'
#!/usr/bin/env bash
echo "$*" >>"$(dirname "$0")/llamadas"
campo="" prev="" con_jq=0
for a in "$@"; do
  [ "$a" = --jq ] && con_jq=1
  [ "$prev" = --json ] && campo=$a
  prev=$a
done
case "$1 $2" in
  "pr view")
    case "$campo" in
      reviews)
        printf '{"reviews":[{"submittedAt":"2026-01-01T00:00:00Z","body":"<!-- devkit-review sha=abc123 verdict=CAMBIOS -->\\nInforme.\\n<!-- devkit-findings -->\\nH1 | alta | a.sh:1 | falla algo | arreglarlo\\nH2 | media | b.sh:2 | falla otra cosa | arreglarla\\n<!-- /devkit-findings -->"}]}'
        ;;
      comments) [ "$con_jq" = 1 ] && echo "" || echo '{"comments":[]}' ;;
      title) [ "$con_jq" = 1 ] && echo "DEVKIT-9305: probar fix-publish" || echo '{"title":"DEVKIT-9305: probar fix-publish"}' ;;
      *) exit 1 ;;
    esac
    ;;
  "pr comment") cat >/dev/null; exit 0 ;;
  *) exit 1 ;;
esac
FIN
  chmod +x "$fp_dir/gh-doble"
  cat >"$fp_dir/notion-doble" <<'FIN'
#!/usr/bin/env bash
case "$1" in
  card) printf '{"id":"card-9305"}' ;;
  comentar) shift 2; printf '%s\n' "$*" >>"$(dirname "$0")/comentario" ;;
esac
FIN
  chmod +x "$fp_dir/notion-doble"
  local fp_env=(DEVKIT_GH_BIN="$fp_dir/gh-doble" DEVKIT_NOTION_BIN="$fp_dir/notion-doble" \
    DEVKIT_RUN_DIR="$fp_dir/run" DEVKIT_WATCH_LOG="$fp_dir/run/watch.log")
  mkdir -p "$fp_dir/run"

  cat >"$fp_dir/respuesta-c1.md" <<'FIN'
<!-- devkit-fix sha=def456 review=abc123 -->
<!-- devkit-fixes -->
C1 | descartado | hace referencia al PR #67, no a este PR
<!-- /devkit-fixes -->
FIN
  : >"$fp_dir/llamadas"
  env "${fp_env[@]}" bash "$HERE/fix-publish.sh" 9305 "$fp_dir/respuesta-c1.md" >"$fp_dir/salida-c1.out" 2>"$fp_dir/salida-c1.err"
  check "fix-publish.sh: sin filas para los hallazgos aborta (rc)" 1 "$?"
  check "fix-publish.sh: sin filas para los hallazgos no llega a comentar en el PR" 0 \
    "$(grep -c '^pr comment' "$fp_dir/llamadas")"
  check "fix-publish.sh: el motivo nombra los hallazgos sin fila y el sha del informe" 1 \
    "$(cat "$fp_dir/salida-c1.out" "$fp_dir/salida-c1.err" | grep -c 'faltan filas para H1 H2, .*abc123')"
  check "fix-publish.sh: el motivo queda en watch.log como ALARMA" 1 \
    "$(grep -c 'ALARMA: fix-publish PR #9305 aborta' "$fp_dir/run/watch.log")"
  check "fix-publish.sh: el motivo queda comentado en la card" 1 \
    "$(grep -c 'fix-publish: a la respuesta le faltan filas' "$fp_dir/comentario" 2>/dev/null)"
  check "fix-publish.sh: borra el archivo de respuesta aunque aborte (mismo criterio que DEVKIT-99)" 1 \
    "$([ -e "$fp_dir/respuesta-c1.md" ] && echo 0 || echo 1)"

  cat >"$fp_dir/respuesta-h.md" <<'FIN'
<!-- devkit-fix sha=def789 review=abc123 -->
<!-- devkit-fixes -->
H1 | atendido | def789
H2 | descartado | fuera de alcance
<!-- /devkit-fixes -->
FIN
  : >"$fp_dir/llamadas"
  env "${fp_env[@]}" bash "$HERE/fix-publish.sh" 9305 "$fp_dir/respuesta-h.md" >"$fp_dir/salida-h.out" 2>"$fp_dir/salida-h.err"
  check "fix-publish.sh: todos los ids en el informe, publica (rc)" 0 "$?"
  check "fix-publish.sh: todos los ids en el informe, llama a pr comment" 1 \
    "$(grep -c '^pr comment' "$fp_dir/llamadas")"
  check "fix-publish.sh: todos los ids en el informe, sin aviso" 0 \
    "$(grep -c 'AVISO: fix-publish' "$fp_dir/run/watch.log")"

  # DEVKIT-389: la fila de un hallazgo cita la decisión del humano y además
  # llega una fila propia para ella. Se publica y queda solo un aviso.
  cat >"$fp_dir/respuesta-decision.md" <<'FIN'
<!-- devkit-fix sha=def321 review=abc123 -->
<!-- devkit-fixes -->
H1 | atendido | def321
H2 | atendido | def321 (decisión C3)
C3 | atendido | def321
<!-- /devkit-fixes -->
FIN
  : >"$fp_dir/llamadas"
  env "${fp_env[@]}" bash "$HERE/fix-publish.sh" 9305 "$fp_dir/respuesta-decision.md" >"$fp_dir/salida-decision.out" 2>"$fp_dir/salida-decision.err"
  check "fix-publish.sh: fila C3 además de los hallazgos, publica (rc)" 0 "$?"
  check "fix-publish.sh: fila C3 además de los hallazgos, llama a pr comment" 1 \
    "$(grep -c '^pr comment' "$fp_dir/llamadas")"
  check "fix-publish.sh: la fila C3 queda como aviso en watch.log" 1 \
    "$(grep -c 'AVISO: fix-publish PR #9305 .*abc123: C3$' "$fp_dir/run/watch.log")"

  # Falta la fila de un solo hallazgo: la fila ajena no la suple.
  cat >"$fp_dir/respuesta-incompleta.md" <<'FIN'
<!-- devkit-fix sha=def654 review=abc123 -->
<!-- devkit-fixes -->
H1 | atendido | def654
C3 | atendido | def654
<!-- /devkit-fixes -->
FIN
  : >"$fp_dir/llamadas"
  env "${fp_env[@]}" bash "$HERE/fix-publish.sh" 9305 "$fp_dir/respuesta-incompleta.md" >"$fp_dir/salida-incompleta.out" 2>"$fp_dir/salida-incompleta.err"
  check "fix-publish.sh: falta la fila de un hallazgo, aborta (rc)" 1 "$?"
  check "fix-publish.sh: falta la fila de un hallazgo, no llega a comentar en el PR" 0 \
    "$(grep -c '^pr comment' "$fp_dir/llamadas")"
  check "fix-publish.sh: el motivo nombra solo el hallazgo sin fila" 1 \
    "$(grep -c 'faltan filas para H2, ' "$fp_dir/salida-incompleta.err")"

  # Respuesta a un comentario humano: `review=` es el headRefOid leído en el
  # paso 2, no el sha de un informe CAMBIOS. Sin informe que coincida, no hay
  # `devkit-findings` que cumplir y un C<n> se publica sin más (paso 3,
  # tercera viñeta de task-fix/SKILL.md).
  cat >"$fp_dir/respuesta-humano.md" <<'FIN'
<!-- devkit-fix sha=def999 review=cafe00 manual=1 -->
<!-- devkit-fixes -->
C1 | atendido | def999
<!-- /devkit-fixes -->
FIN
  : >"$fp_dir/llamadas"
  env "${fp_env[@]}" bash "$HERE/fix-publish.sh" 9305 "$fp_dir/respuesta-humano.md" >"$fp_dir/salida-humano.out" 2>"$fp_dir/salida-humano.err"
  check "fix-publish.sh: respuesta a comentario humano, sin informe que comparar, publica (rc)" 0 "$?"
  check "fix-publish.sh: respuesta a comentario humano, llama a pr comment" 1 \
    "$(grep -c '^pr comment' "$fp_dir/llamadas")"

  # `review=` con un sha corto (prefijo de abc123): no cuela, aunque el id sea
  # válido. La comparación es carácter a carácter, sin aceptar prefijos.
  cat >"$fp_dir/respuesta-sha-corto.md" <<'FIN'
<!-- devkit-fix sha=defaaa review=abc12 -->
<!-- devkit-fixes -->
H1 | atendido | defaaa
<!-- /devkit-fixes -->
FIN
  : >"$fp_dir/llamadas"
  env "${fp_env[@]}" bash "$HERE/fix-publish.sh" 9305 "$fp_dir/respuesta-sha-corto.md" >"$fp_dir/salida-sha-corto.out" 2>"$fp_dir/salida-sha-corto.err"
  check "fix-publish.sh: sha corto en review= aborta (rc)" 1 "$?"
  check "fix-publish.sh: sha corto en review= no llega a comentar en el PR" 0 \
    "$(grep -c '^pr comment' "$fp_dir/llamadas")"

  # `review=` con el sha del head nuevo (el que declara `sha=`), no el del
  # último informe: tampoco cuela.
  cat >"$fp_dir/respuesta-head-nuevo.md" <<'FIN'
<!-- devkit-fix sha=def456 review=def456 -->
<!-- devkit-fixes -->
H1 | atendido | def456
<!-- /devkit-fixes -->
FIN
  : >"$fp_dir/llamadas"
  env "${fp_env[@]}" bash "$HERE/fix-publish.sh" 9305 "$fp_dir/respuesta-head-nuevo.md" >"$fp_dir/salida-head-nuevo.out" 2>"$fp_dir/salida-head-nuevo.err"
  check "fix-publish.sh: review=head nuevo aborta (rc)" 1 "$?"
  check "fix-publish.sh: review=head nuevo no llega a comentar en el PR" 0 \
    "$(grep -c '^pr comment' "$fp_dir/llamadas")"

  # Sin bloque devkit-fixes: nada que publicar, aborta en vez de comentar un
  # cuerpo vacío.
  cat >"$fp_dir/respuesta-sin-bloque.md" <<'FIN'
<!-- devkit-fix sha=defbbb review=abc123 -->
Sin hallazgos que reportar.
FIN
  : >"$fp_dir/llamadas"
  env "${fp_env[@]}" bash "$HERE/fix-publish.sh" 9305 "$fp_dir/respuesta-sin-bloque.md" >"$fp_dir/salida-sin-bloque.out" 2>"$fp_dir/salida-sin-bloque.err"
  check "fix-publish.sh: sin bloque devkit-fixes aborta (rc)" 1 "$?"
  check "fix-publish.sh: sin bloque devkit-fixes no llega a comentar en el PR" 0 \
    "$(grep -c '^pr comment' "$fp_dir/llamadas")"

  # Un informe CAMBIOS seguido de un OK sobre el mismo sha (respuesta sin
  # push, DEVKIT-22): el último marcador es el OK, así que una respuesta a un
  # comentario humano sobre ese mismo sha publica sin comparar contra el
  # CAMBIOS viejo (antes era un falso positivo: DEVKIT-102, H3).
  local fp_dir2
  fp_dir2=$(mktemp -d "$tmp/fp2.XXXXXX")
  cat >"$fp_dir2/gh-doble" <<'FIN'
#!/usr/bin/env bash
echo "$*" >>"$(dirname "$0")/llamadas"
campo="" prev="" con_jq=0
for a in "$@"; do
  [ "$a" = --jq ] && con_jq=1
  [ "$prev" = --json ] && campo=$a
  prev=$a
done
case "$1 $2" in
  "pr view")
    case "$campo" in
      reviews)
        printf '{"reviews":[{"submittedAt":"2026-01-01T00:00:00Z","body":"<!-- devkit-review sha=abc123 verdict=CAMBIOS -->\\nInforme.\\n<!-- devkit-findings -->\\nH1 | alta | a.sh:1 | falla algo | arreglarlo\\n<!-- /devkit-findings -->"},{"submittedAt":"2026-01-01T00:05:00Z","body":"<!-- devkit-review sha=abc123 verdict=OK -->\\nRevisado tras una respuesta sin push."}]}'
        ;;
      comments) [ "$con_jq" = 1 ] && echo "" || echo '{"comments":[]}' ;;
      title) [ "$con_jq" = 1 ] && echo "DEVKIT-9306: probar fix-publish CAMBIOS+OK" || echo '{"title":"DEVKIT-9306: probar fix-publish CAMBIOS+OK"}' ;;
      *) exit 1 ;;
    esac
    ;;
  "pr comment") cat >/dev/null; exit 0 ;;
  *) exit 1 ;;
esac
FIN
  chmod +x "$fp_dir2/gh-doble"
  local fp_env2=(DEVKIT_GH_BIN="$fp_dir2/gh-doble" DEVKIT_NOTION_BIN="$fp_dir/notion-doble" \
    DEVKIT_RUN_DIR="$fp_dir2/run" DEVKIT_WATCH_LOG="$fp_dir2/run/watch.log")
  mkdir -p "$fp_dir2/run"
  cat >"$fp_dir2/respuesta-cambios-ok.md" <<'FIN'
<!-- devkit-fix sha=def777 review=abc123 manual=1 -->
<!-- devkit-fixes -->
C1 | atendido | def777
<!-- /devkit-fixes -->
FIN
  : >"$fp_dir2/llamadas"
  env "${fp_env2[@]}" bash "$HERE/fix-publish.sh" 9306 "$fp_dir2/respuesta-cambios-ok.md" >"$fp_dir2/salida.out" 2>"$fp_dir2/salida.err"
  check "fix-publish.sh: último informe OK tras un CAMBIOS en el mismo sha, publica (rc)" 0 "$?"
  check "fix-publish.sh: último informe OK tras un CAMBIOS en el mismo sha, llama a pr comment" 1 \
    "$(grep -c '^pr comment' "$fp_dir2/llamadas")"

  # `fix-humano` (watch.sh) lanza task-fix sin `manual=1` cuando el último
  # informe sigue en CAMBIOS: una respuesta que solo trae `C<n>` no tiene
  # `devkit-findings` que cumplir si responde a un comentario humano genuino
  # posterior al corte (mismo criterio que `$human` en `decide`), aunque no
  # lleve `manual=1` (DEVKIT-102, H5). Sin ese comentario -el caso del PR
  # 68- sigue abortando.
  local fp_dir3
  fp_dir3=$(mktemp -d "$tmp/fp3.XXXXXX")
  cat >"$fp_dir3/gh-doble" <<'FIN'
#!/usr/bin/env bash
echo "$*" >>"$(dirname "$0")/llamadas"
campo="" prev="" con_jq=0
for a in "$@"; do
  [ "$a" = --jq ] && con_jq=1
  [ "$prev" = --json ] && campo=$a
  prev=$a
done
case "$1 $2" in
  "api user") [ "$con_jq" = 1 ] && echo "bot-ci" || echo '{"login":"bot-ci"}' ;;
  "pr view")
    case "$campo" in
      reviews)
        printf '{"reviews":[{"submittedAt":"2026-01-01T00:00:00Z","state":"COMMENTED","author":{"login":"bot-ci"},"body":"<!-- devkit-review sha=abc123 verdict=CAMBIOS -->\\nInforme.\\n<!-- devkit-findings -->\\nH1 | alta | a.sh:1 | falla algo | arreglarlo\\n<!-- /devkit-findings -->"}]}'
        ;;
      comments)
        if [ -e "$(dirname "$0")/con-humano" ]; then
          if [ "$con_jq" = 1 ]; then
            echo ""
          else
            printf '{"comments":[{"createdAt":"2026-01-01T01:00:00Z","author":{"login":"humano-x"},"body":"Por favor revisen esto de nuevo."}]}'
          fi
        else
          [ "$con_jq" = 1 ] && echo "" || echo '{"comments":[]}'
        fi
        ;;
      title) [ "$con_jq" = 1 ] && echo "DEVKIT-9307: probar fix-publish comentario humano" || echo '{"title":"DEVKIT-9307: probar fix-publish comentario humano"}' ;;
      *) exit 1 ;;
    esac
    ;;
  "pr comment") cat >/dev/null; exit 0 ;;
  *) exit 1 ;;
esac
FIN
  chmod +x "$fp_dir3/gh-doble"
  local fp_env3=(DEVKIT_GH_BIN="$fp_dir3/gh-doble" DEVKIT_NOTION_BIN="$fp_dir/notion-doble" \
    DEVKIT_RUN_DIR="$fp_dir3/run" DEVKIT_WATCH_LOG="$fp_dir3/run/watch.log")
  mkdir -p "$fp_dir3/run"

  cat >"$fp_dir3/respuesta-humano-sin-manual.md" <<'FIN'
<!-- devkit-fix sha=defccc review=abc123 -->
<!-- devkit-fixes -->
C1 | atendido | defccc
<!-- /devkit-fixes -->
FIN
  : >"$fp_dir3/llamadas"
  env "${fp_env3[@]}" bash "$HERE/fix-publish.sh" 9307 "$fp_dir3/respuesta-humano-sin-manual.md" \
    >"$fp_dir3/salida-sin-humano.out" 2>"$fp_dir3/salida-sin-humano.err"
  check "fix-publish.sh: C1 sin manual=1 y sin comentario humano, aborta (rc)" 1 "$?"
  check "fix-publish.sh: C1 sin manual=1 y sin comentario humano, no llega a comentar en el PR" 0 \
    "$(grep -c '^pr comment' "$fp_dir3/llamadas")"

  touch "$fp_dir3/con-humano"
  cat >"$fp_dir3/respuesta-humano-sin-manual.md" <<'FIN'
<!-- devkit-fix sha=defccc review=abc123 -->
<!-- devkit-fixes -->
C1 | atendido | defccc
<!-- /devkit-fixes -->
FIN
  : >"$fp_dir3/llamadas"
  env "${fp_env3[@]}" bash "$HERE/fix-publish.sh" 9307 "$fp_dir3/respuesta-humano-sin-manual.md" \
    >"$fp_dir3/salida-con-humano.out" 2>"$fp_dir3/salida-con-humano.err"
  check "fix-publish.sh: C1 sin manual=1 pero con comentario humano posterior, publica (rc)" 0 "$?"
  check "fix-publish.sh: C1 sin manual=1 pero con comentario humano posterior, llama a pr comment" 1 \
    "$(grep -c '^pr comment' "$fp_dir3/llamadas")"

  # --- Escalera de modelos por ronda (DEVKIT-61) ----------------------------
  # Tres rondas con modelo y esfuerzo distintos, para que cada ronda se vea en
  # la salida. La ronda de task-fix es 1 más los comentarios devkit-fix del PR.
  cat >"$tmp/roles-rondas.toml" <<'FIN'
frontera = ["modelo-fuerte", "modelo-medio", "modelo-barato"]
implementacion.model_index = 2
implementacion.effort = "low"
implementacion.max_turns = 40
implementacion.rondas = ["modelo-barato:low", "modelo-medio:medium", "modelo-fuerte:high"]  # experimento
revision.model_index = 1
revision.effort = "high"
revision.max_turns = 50
revision.rondas = ["modelo-barato:low"]
FIN
  # prs_con <n>: el PR de la card trae n comentarios devkit-fix y uno ajeno.
  prs_con() {
    local i c='{"body":"<!-- devkit-review sha=a1 verdict=CAMBIOS -->"}'
    for ((i = 0; i < $1; i++)); do c="$c,{\"body\":\"<!-- devkit-fix sha=b$i review=a$i -->\\nH1 | atendido\"}"; done
    printf '{"comments":[%s]}' "$c" >"$RONDA_DIR/pr-view.json"
  }
  ronda_env() {  # ronda_env <función> <args...>, con la tabla de rondas
    CLAUDE_BIN="$doble" ROLES_FILE="$tmp/roles-rondas.toml" FRONTERA_CACHE_DIR="$tmp/frontera-rondas" \
      WATCH_LOG="$tmp/rondas-watch.log" WS="$tmp/ronda-ws" "$@"
  }
  printf '{"pr":"https://github.com/o/r/pull/7","rama":"https://github.com/o/r/tree/feat/DEVKIT-7-algo"}' \
    >"$RONDA_DIR/card-DEVKIT-7.json"
  : >"$tmp/rondas-watch.log"
  prs_con 0
  check "ronda 1: task-fix sin devkit-fix previos" "modelo-barato low 40 1" \
    "$(ronda_env model_effort_of '/task-fix DEVKIT-7')"
  prs_con 1
  check "ronda 2: un devkit-fix previo" "modelo-medio medium 40 2" \
    "$(ronda_env model_effort_of '/task-fix DEVKIT-7')"
  prs_con 2
  check "ronda 3: dos devkit-fix previos" "modelo-fuerte high 40 3" \
    "$(ronda_env model_effort_of '/task-fix DEVKIT-7')"
  prs_con 3
  check "ronda 4 repite el último elemento de la lista" "modelo-fuerte high 40 4" \
    "$(ronda_env model_effort_of '/task-fix DEVKIT-7')"
  # task-document ya no escala por ronda (DEVKIT-83, DEVKIT-92): siempre es
  # la ronda 1, así que siempre le toca el primer elemento de la lista, sin
  # importar cuántos devkit-fix tenga el PR.
  check "task-document no escala: siempre ronda 1" "modelo-barato low 40 1" \
    "$(ronda_env model_effort_of '/task-document DEVKIT-7 7')"
  : >"$RONDA_DIR/gh-llamadas"
  check "task-start es ronda 1 sin consultar el PR" "modelo-barato low 40 1 0" \
    "$(ronda_env model_effort_of '/task-start DEVKIT-7') $(wc -l <"$RONDA_DIR/gh-llamadas" | tr -d ' ')"
  check "task-submit es ronda 1" "modelo-barato low 40 1" \
    "$(ronda_env model_effort_of '/task-submit DEVKIT-7')"
  check "ronda ya resuelta: no consulta el PR" "modelo-medio medium 40 2 0" \
    "$(ronda_env model_effort_of '/task-fix DEVKIT-7' 2) $(wc -l <"$RONDA_DIR/gh-llamadas" | tr -d ' ')"
  # Sin URL del PR en Notion: gh pr list --head <rama de la card>.
  printf '{"pr":null,"rama":"https://github.com/o/r/tree/feat/DEVKIT-8-otra"}' >"$RONDA_DIR/card-DEVKIT-8.json"
  printf '[{"number":8}]' >"$RONDA_DIR/pr-list.json"
  prs_con 1
  check "sin PR en Notion lo busca por la rama" "modelo-medio medium 40 2" \
    "$(ronda_env model_effort_of '/task-fix DEVKIT-8')"
  check "gh pr list recibe la rama de la card" "pr list --head feat/DEVKIT-8-otra --state all --limit 1 --json number" \
    "$(grep '^pr list' "$RONDA_DIR/gh-llamadas" | tail -1)"
  # PR ilegible: ronda 1 y la línea en watch.log.
  rm -f "$RONDA_DIR/pr-view.json"
  check "PR ilegible: ronda 1" "modelo-barato low 40 1" \
    "$(ronda_env model_effort_of '/task-fix DEVKIT-7')"
  check "PR ilegible: lo dice en watch.log" "no pude leer los comentarios del PR https://github.com/o/r/pull/7 de DEVKIT-7; uso la ronda 1" \
    "$(grep -oE 'no pude leer los comentarios del PR .*' "$tmp/rondas-watch.log" | tail -1)"
  check "card sin PR ni rama: ronda 1 con aviso" "modelo-barato low 40 1 1" \
    "$(ronda_env model_effort_of '/task-fix DEVKIT-99') $(grep -c 'no encuentro el PR de DEVKIT-99' "$tmp/rondas-watch.log")"
  # El alias de la ronda pasa por la sonda: si no responde, model_index.
  mkdir -p "$tmp/frontera-rondas-caida"
  printf 'si' >"$tmp/frontera-rondas-caida/modelo-medio"
  printf 'no' >"$tmp/frontera-rondas-caida/modelo-fuerte"
  prs_con 2
  check "alias de la ronda caído: usa el de model_index" "modelo-medio high 40 3" \
    "$(CLAUDE_BIN="$doble" ROLES_FILE="$tmp/roles-rondas.toml" FRONTERA_CACHE_DIR="$tmp/frontera-rondas-caida" \
       WATCH_LOG="$tmp/rondas-watch.log" MODEL_RETRY=600 model_effort_of '/task-fix DEVKIT-7')"
  check "alias de la ronda caído: lo dice en watch.log" "ronda 3 pide modelo-fuerte, que no responde; uso modelo-medio (model_index del rol)" \
    "$(grep -oE 'ronda 3 pide modelo-fuerte.*' "$tmp/rondas-watch.log" | tail -1)"
  # El revisor no escala: revision.rondas se ignora con una línea.
  : >"$tmp/rondas-watch.log"
  check "revisión ignora sus rondas" "modelo-fuerte high 50 -" \
    "$(ronda_env model_effort_of '/pr-review 7')"
  printf 'epic-plan.effort = "max"\n' >>"$tmp/roles-rondas.toml"
  check "epic-plan ignora las rondas y sube a max" "modelo-fuerte max 50 -" \
    "$(ronda_env model_effort_of '/epic-plan DEVKIT-1')"
  check "revision.rondas ignorada queda en watch.log" 2 \
    "$(grep -c 'revision.rondas se ignora; el revisor no escala' "$tmp/rondas-watch.log")"
  # Sin rondas, model_index y effort del rol, como antes (tabla de arriba),
  # aunque el PR vaya por la ronda 3: la ronda solo queda anotada.
  check "sin rondas manda model_index" "modelo-barato low 15 3" \
    "$(CLAUDE_BIN="$doble" ROLES_FILE="$tmp/roles.toml" FRONTERA_CACHE_DIR="$tmp/frontera-fix" WATCH_LOG="$tmp/sonda-watch.log" model_effort_of '/task-fix DEVKIT-7')"
  printf '{"result":"x","total_cost_usd":0.5,"num_turns":1}\n' >"$tmp/resumen-ronda.log"
  check "la línea de resumen lleva ronda= junto a modelo= y esfuerzo=" "modelo=modelo-fuerte esfuerzo=high ronda=3 costo=0.5" \
    "$(resumen "$tmp/resumen-ronda.log" modelo-fuerte high 99 3 | grep -oE '^modelo=[^ ]+ esfuerzo=[^ ]+ ronda=[^ ]+ costo=[0-9.]+')"
  check "--resumen por línea de comandos pasa la ronda (lo usa watch.sh)" "modelo=m esfuerzo=e ronda=2" \
    "$(bash "$HERE/devkit-run.sh" --resumen "$tmp/resumen-ronda.log" m e 99 2 | grep -oE '^modelo=[^ ]+ esfuerzo=[^ ]+ ronda=[^ ]+')"
  check "resumen sin ronda (watch.sh viejo) escribe ronda=-" "modelo=m esfuerzo=e ronda=-" \
    "$(resumen "$tmp/resumen-ronda.log" m e 99 | grep -oE '^modelo=[^ ]+ esfuerzo=[^ ]+ ronda=[^ ]+')"
  # --modelo y --esfuerzo mandan sobre la ronda, de punta a punta.
  mkdir -p "$tmp/run-rondas"
  : >"$tmp/run-rondas/ready"
  DEVKIT_ARRANQUE_ESPERA=1 DEVKIT_CLAUDE_BIN="$doble" DEVKIT_RUN_DIR="$tmp/run-rondas" DEVKIT_WS="$tmp" \
    DEVKIT_ROLES_FILE="$tmp/roles-rondas.toml" DEVKIT_FRONTERA_CACHE_DIR="$tmp/frontera-rondas" \
    bash "$HERE/devkit-run.sh" --modelo modelo-a-mano --esfuerzo max task-fix DEVKIT-7 >/dev/null 2>&1
  espera_linea "$tmp/run-rondas/watch.log" 'terminado \['
  check "--modelo/--esfuerzo mandan sobre la ronda" "modelo=modelo-a-mano esfuerzo=max ronda=3" \
    "$(grep -oE 'modelo=modelo-a-mano esfuerzo=max ronda=[0-9-]+' "$tmp/run-rondas/watch.log" | head -1)"
  # DEVKIT_MODELO_FORZADO pisa el modelo de la ronda; el esfuerzo de la ronda
  # se mantiene.
  cat >"$tmp/claude-espejo-ronda" <<'FIN'
#!/usr/bin/env bash
case "$*" in *"-p ok"*) printf '{"result":"ok"}\n'; exit 0 ;; esac
printf '{"result":"%s %s","total_cost_usd":0,"num_turns":1}\n' "$DEVKIT_MODEL" "$DEVKIT_EFFORT"
FIN
  chmod +x "$tmp/claude-espejo-ronda"
  check "DEVKIT_MODELO_FORZADO manda sobre la ronda" '{"result":"modelo-forzado high","total_cost_usd":0,"num_turns":1}' \
    "$(DEVKIT_MODELO_FORZADO=modelo-forzado DEVKIT_CLAUDE_BIN="$tmp/claude-espejo-ronda" DEVKIT_RUN_DIR="$tmp/run-rondas" DEVKIT_WS="$tmp" \
       DEVKIT_ROLES_FILE="$tmp/roles-rondas.toml" DEVKIT_FRONTERA_CACHE_DIR="$tmp/frontera-rondas" \
       bash "$HERE/devkit-run.sh" --sync '/task-fix DEVKIT-7' 2>/dev/null | tail -1)"

  # --worker de punta a punta, con el mismo doble de arriba.
  mkdir -p "$tmp/run"
  # Arranque terminado y confirmación corta (DEVKIT-57): sin el marcador, cada
  # lanzamiento de abajo esperaría 120 s; con 5 s de confirmación, la cadena
  # epic-plan -> task-start no cabe en su tope de espera.
  : >"$tmp/run/ready"
  export DEVKIT_ARRANQUE_ESPERA=1
  DEVKIT_CLAUDE_BIN="$doble" DEVKIT_RUN_DIR="$tmp/run" DEVKIT_WS="$tmp" \
    DEVKIT_ROLES_FILE="$tmp/roles.toml" DEVKIT_FRONTERA_CACHE_DIR="$tmp/run/frontera" \
    bash "$HERE/devkit-run.sh" --worker '/task-document DEVKIT-2' "$tmp/run/task-document-1.log" \
      modelo-barato low 15 >/dev/null 2>&1
  check "worker deja el log de claude" 'listo' \
    "$(jq -r .result "$tmp/run/task-document-1.log" 2>/dev/null)"
  check "worker agrega el resumen a watch.log" 'modelo=modelo-barato esfuerzo=low' \
    "$(grep -oE 'modelo=modelo-barato esfuerzo=low' "$tmp/run/watch.log" 2>/dev/null | head -1)"

  # Lanzamiento en segundo plano: vuelve enseguida y numera el log si ya
  # existe uno para la misma skill.
  : >"$tmp/run/pr-review-1.log"
  local antes despues rc espera=0
  antes=$(date +%s%N)
  DEVKIT_CLAUDE_BIN="$doble" DEVKIT_RUN_DIR="$tmp/run" DEVKIT_WS="$tmp" \
    DEVKIT_ROLES_FILE="$tmp/roles.toml" DEVKIT_FRONTERA_CACHE_DIR="$tmp/run/frontera" \
    bash "$HERE/devkit-run.sh" pr-review DEVKIT-2 >/dev/null 2>&1
  rc=$?
  despues=$(date +%s%N)
  check "el lanzamiento en segundo plano no espera al claude de mentira" 0 "$rc"
  # Tope amplio (DEVKIT-388, H4): solo debe distinguir el retorno de una
  # espera de READY_TIMEOUT (120 s), no medir la velocidad del contenedor.
  if [ $(( (despues - antes) / 1000000 )) -lt 10000 ]; then
    printf 'ok   %-58s %s\n' "vuelve enseguida (< 10s)" "sí"
  else
    printf 'FAIL %-58s tardó %sms\n' "vuelve enseguida (< 10s)" "$(( (despues - antes) / 1000000 ))"
    fail=1
  fi
  # El worker corre en segundo plano (nohup): se espera a que aparezca el
  # log, con tope, en vez de comprobar justo después de volver.
  while [ ! -e "$tmp/run/pr-review-2.log" ] && [ "$espera" -lt 40 ]; do
    sleep 0.1
    espera=$((espera + 1))
  done
  check "numera el log siguiente en vez de pisar el existente" 1 \
    "$([ -e "$tmp/run/pr-review-2.log" ] && echo 1 || echo 0)"

  # El candado: con skill.lock tomado, --worker espera y avisa en vez de
  # correr en paralelo con lo que sea que lo tiene (DEVKIT-27: dos agentes
  # sobre el mismo workspace se pisarían la rama).
  local tenedor
  retener_candado "$tmp/run"
  DEVKIT_CLAUDE_BIN="$doble" DEVKIT_RUN_DIR="$tmp/run" DEVKIT_WS="$tmp" \
    DEVKIT_ROLES_FILE="$tmp/roles.toml" DEVKIT_FRONTERA_CACHE_DIR="$tmp/run/frontera" \
    bash "$HERE/devkit-run.sh" --worker '/task-document DEVKIT-2' "$tmp/run/candado.log" \
      modelo-barato low 15 >/dev/null 2>&1
  wait "$tenedor" 2>/dev/null
  check "espera el candado en vez de correr en paralelo" \
    "espera: otra skill ocupa el workspace" \
    "$(grep -oE 'espera: otra skill ocupa el workspace' "$tmp/run/watch.log" | head -1)"

  # DEVKIT-137, H7 de la revisión sobre el PR #103: si el modo pasa a alto
  # mientras el `--worker` espera el candado, al tomarlo no debe correr
  # `claude -p`. Antes seguía adelante igual, y `vigilar_alto_once` lo mataba
  # y bloqueaba su card segundos después -un lanzamiento que alto debía
  # evitar, no limpiar después.
  retener_candado "$tmp/run"
  printf alto >"$tmp/run/modo"
  DEVKIT_CLAUDE_BIN="$doble" DEVKIT_RUN_DIR="$tmp/run" DEVKIT_WS="$tmp" \
    DEVKIT_ROLES_FILE="$tmp/roles.toml" DEVKIT_FRONTERA_CACHE_DIR="$tmp/run/frontera" \
    bash "$HERE/devkit-run.sh" --worker '/task-document DEVKIT-2' "$tmp/run/modo-alto.log" \
      modelo-barato low 15 >/dev/null 2>&1
  rc=$?
  wait "$tenedor" 2>/dev/null
  printf trabajo >"$tmp/run/modo"
  check "worker: no corre claude -p si el modo pasó a alto mientras esperaba el candado" \
    "modo alto" "$(cat "$tmp/run/modo-alto.log" 2>/dev/null)"
  check "worker: sale con 76 en vez de correr la skill" 76 "$rc"
  check "worker: deja \"no lanzó: modo alto\" en watch.log" \
    "no lanzó: modo alto" \
    "$(grep -oE 'no lanzó: modo alto' "$tmp/run/watch.log" | tail -1)"

  # El resumen avisa cuando se pasa del presupuesto de turnos.
  printf '{"result":"listo","total_cost_usd":0.5,"num_turns":99}\n' >"$tmp/exceso.log"
  check "avisa cuando se excede el presupuesto de turnos" 'excede el presupuesto de 15 turnos' \
    "$(resumen "$tmp/exceso.log" modelo-x low 15 | grep -oE 'excede el presupuesto de 15 turnos')"

  # Cadena epic-plan -> task-start (DEVKIT-50): el doble de claude, al ver un
  # prompt de epic-plan, lanza a su vez devkit-run task-start con el mismo
  # entorno de prueba, imitando lo que hace la skill al arrancar la primera
  # hija. Debe quedar en watch.log un resumen por cada rol (revisión para
  # epic-plan, implementación para task-start). Hasta DEVKIT-55 la cadena
  # salía de task-close, que ahora es bash y se prueba en watch-test.sh.
  git -C "$tmp" init -q
  git -C "$tmp" commit -q --allow-empty -m init --no-gpg-sign
  git -C "$tmp" checkout -q -b feat/DEVKIT-3-algo
  local cadena
  cadena="$tmp/claude-cadena"
  cat >"$cadena" <<FIN
#!/usr/bin/env bash
# DEVKIT-247: el prompt ya no llega en \$2 (ahora es "--model"), sino por
# stdin.
prompt_stdin=\$(cat)
case "\$prompt_stdin" in
  */epic-plan*)
    DEVKIT_CLAUDE_BIN="$cadena" DEVKIT_RUN_DIR="$tmp/run" DEVKIT_WS="$tmp" \\
      DEVKIT_ROLES_FILE="$tmp/roles.toml" DEVKIT_FRONTERA_CACHE_DIR="$tmp/run/frontera" \\
      DEVKIT_TASK_BEGIN_BIN="$tmp/task-begin-doble" \\
      bash "$HERE/devkit-run.sh" task-start DEVKIT-3 >/dev/null 2>&1
    ;;
esac
printf '{"result":"listo","total_cost_usd":0.02,"num_turns":3}\n'
FIN
  chmod +x "$cadena"
  : >"$tmp/run/watch.log"
  DEVKIT_CLAUDE_BIN="$cadena" DEVKIT_RUN_DIR="$tmp/run" DEVKIT_WS="$tmp" \
    DEVKIT_ROLES_FILE="$tmp/roles.toml" DEVKIT_FRONTERA_CACHE_DIR="$tmp/run/frontera" \
    bash "$HERE/devkit-run.sh" epic-plan DEVKIT-3 >/dev/null 2>&1
  espera=0
  while [ "$(grep -cE 'devkit-run "/(epic-plan|task-start)' "$tmp/run/watch.log" 2>/dev/null)" -lt 2 ] \
        && [ "$espera" -lt 40 ]; do
    sleep 0.1
    espera=$((espera + 1))
  done
  check "cadena epic-plan -> task-start: dos resúmenes con roles distintos" 2 \
    "$(grep -oE 'modelo=(modelo-barato|modelo-fuerte)' "$tmp/run/watch.log" | sort -u | wc -l | tr -d ' ')"

  # Anulación manual: --modelo/--esfuerzo pisan el rol resuelto y la línea de
  # resumen lo marca, sin comparar contra el presupuesto de roles.toml.
  DEVKIT_CLAUDE_BIN="$doble" DEVKIT_RUN_DIR="$tmp/run" DEVKIT_WS="$tmp" \
    DEVKIT_ROLES_FILE="$tmp/roles.toml" DEVKIT_FRONTERA_CACHE_DIR="$tmp/run/frontera" \
    bash "$HERE/devkit-run.sh" --modelo modelo-a-mano --esfuerzo high task-fix DEVKIT-3 >/dev/null 2>&1
  # El resumen se escribe después de crear el log (DEVKIT-388, H6).
  espera_linea "$tmp/run/watch.log" "anulación manual"
  check "anulación manual usa el modelo y esfuerzo pedidos" 'modelo=modelo-a-mano esfuerzo=high' \
    "$(grep -oE 'modelo=modelo-a-mano esfuerzo=high' "$tmp/run/watch.log" | head -1)"
  check "anulación manual queda marcada en el resumen" 'anulación manual' \
    "$(grep -oE 'anulación manual' "$tmp/run/watch.log" | head -1)"

  # DEVKIT-77: `pregunta_abierta` reconoce más formas que "termina en ?". El
  # incidente real de DEVKIT-63 cerraba con "antes de decidir.", sin "?" al
  # final, y la regla original de DEVKIT-50 no lo veía.
  check "pregunta_abierta: regla original, termina en ?" si \
    "$(pregunta_abierta '¿qué credencial uso?' && echo si || echo no)"
  check "pregunta_abierta: un cierre normal no dispara la barrera" no \
    "$(pregunta_abierta 'Completé DEVKIT-40: cambios en el Dockerfile y las notas de la versión. PR #25 abierto y en Revisión automática.' && echo si || echo no)"
  local resultado_linea resultado_frase resultado_opciones
  resultado_linea=$'Reuní el contexto necesario.\n\n¿Prefieres que continúe con el plan A o el plan B?\nDime cuál y sigo enseguida.'
  check "pregunta_abierta: línea que empieza por ¿ en el último párrafo, sin terminar en ?" si \
    "$(pregunta_abierta "$resultado_linea" && echo si || echo no)"
  resultado_frase="Terminé de revisar el conflicto. ¿Cómo quieres que siga? Antes de tocar nada, prefiero confirmarlo contigo."
  check "pregunta_abierta: frase fija ¿Cómo quieres que siga, sin terminar en ?" si \
    "$(pregunta_abierta "$resultado_frase" && echo si || echo no)"
  resultado_opciones=$'Quedan tres caminos posibles antes de seguir.\nOpciones:\n1. Seguir de todas formas\n2. Esperar al humano\n3. Bloquear la card\nAvísame antes de decidir.'
  check "pregunta_abierta: Opciones: con líneas numeradas, sin terminar en ?" si \
    "$(pregunta_abierta "$resultado_opciones" && echo si || echo no)"

  # Barrera mecánica DEVKIT-50/DEVKIT-44: un result que termina en pregunta
  # bloquea la card con task-block.sh (DEVKIT-55). Un doble del script anota
  # los argumentos que recibe, así la prueba no toca Notion.
  local pregunton bloqueo
  pregunton="$tmp/claude-pregunton"
  cat >"$pregunton" <<'FIN'
#!/usr/bin/env bash
printf '{"result":"¿qué credencial uso?","total_cost_usd":0.01,"num_turns":2}\n'
FIN
  chmod +x "$pregunton"
  bloqueo="$tmp/task-block-doble"
  printf '#!/usr/bin/env bash\nprintf "%%s|" "$@" >"%s/bloqueo.args"\n' "$tmp" >"$bloqueo"
  chmod +x "$bloqueo"
  : >"$tmp/run/watch.log"
  DEVKIT_CLAUDE_BIN="$pregunton" DEVKIT_RUN_DIR="$tmp/run" DEVKIT_WS="$tmp" \
    DEVKIT_ROLES_FILE="$tmp/roles.toml" DEVKIT_FRONTERA_CACHE_DIR="$tmp/run/frontera" \
    DEVKIT_TASK_BLOCK_BIN="$bloqueo" \
    bash "$HERE/devkit-run.sh" task-fix DEVKIT-3 >/dev/null 2>&1
  espera=0
  while [ ! -e "$tmp/bloqueo.args" ] && [ "$espera" -lt 40 ]; do
    sleep 0.1
    espera=$((espera + 1))
  done
  check "pregunta abierta bloquea la card con task-block.sh" 'bloquea la card con task-block.sh: DEVKIT-3' \
    "$(grep -oE 'bloquea la card con task-block.sh: DEVKIT-3' "$tmp/run/watch.log" | head -1)"
  check "task-block.sh recibe la Clave como primer argumento" 'DEVKIT-3' \
    "$(cut -d'|' -f1 "$tmp/bloqueo.args" 2>/dev/null)"
  check "el motivo de la pregunta abierta la nombra" 'pregunta abierta' \
    "$(cut -d'|' -f2 "$tmp/bloqueo.args" 2>/dev/null | grep -oE 'pregunta abierta|sin acceso a Notion' | head -1)"

  # DEVKIT-77, extremo a extremo: el texto real del incidente de DEVKIT-63
  # ("¿Cómo quieres que siga? Opciones: 1. [...] 2. [...] 3. [...] antes de
  # decidir.") no termina en "?", y antes de esta card no bloqueaba la card.
  local pregunton_opciones
  pregunton_opciones="$tmp/claude-pregunton-opciones"
  cat >"$pregunton_opciones" <<'FIN'
#!/usr/bin/env bash
printf '{"result":"Encontré un conflicto real de concurrencia con DEVKIT-63; el chequeo dio libre dos veces.\\n¿Cómo quieres que siga?\\nOpciones:\\n1. Seguir de todas formas\\n2. Esperar al humano\\n3. Bloquear la card\\nAvísame antes de decidir.","total_cost_usd":0.01,"num_turns":2}\n'
FIN
  chmod +x "$pregunton_opciones"
  rm -f "$tmp/bloqueo.args"
  : >"$tmp/run/watch.log"
  DEVKIT_CLAUDE_BIN="$pregunton_opciones" DEVKIT_RUN_DIR="$tmp/run" DEVKIT_WS="$tmp" \
    DEVKIT_ROLES_FILE="$tmp/roles.toml" DEVKIT_FRONTERA_CACHE_DIR="$tmp/run/frontera" \
    DEVKIT_TASK_BLOCK_BIN="$bloqueo" \
    bash "$HERE/devkit-run.sh" task-fix DEVKIT-3 >/dev/null 2>&1
  espera=0
  while [ ! -e "$tmp/bloqueo.args" ] && [ "$espera" -lt 40 ]; do
    sleep 0.1
    espera=$((espera + 1))
  done
  check "pregunta abierta sin '?' final (texto real de DEVKIT-63) también bloquea" \
    'bloquea la card con task-block.sh: DEVKIT-3' \
    "$(grep -oE 'bloquea la card con task-block.sh: DEVKIT-3' "$tmp/run/watch.log" | head -1)"

  # DEVKIT-76: `forzar_task_block` lee el Estado real antes de bloquear. Una
  # card ya Hecha que preguntó de más no se mueve a Bloqueada: solo queda la
  # alarma en watch.log y task-block.sh no se llama.
  printf '{"estado":"Hecha"}\n' >"$RONDA_DIR/card-DEVKIT-76.json"
  rm -f "$tmp/bloqueo.args"
  : >"$tmp/run/watch.log"
  DEVKIT_CLAUDE_BIN="$pregunton" DEVKIT_RUN_DIR="$tmp/run" DEVKIT_WS="$tmp" \
    DEVKIT_ROLES_FILE="$tmp/roles.toml" DEVKIT_FRONTERA_CACHE_DIR="$tmp/run/frontera" \
    DEVKIT_TASK_BLOCK_BIN="$bloqueo" \
    bash "$HERE/devkit-run.sh" task-fix DEVKIT-76 >/dev/null 2>&1
  espera=0
  while ! grep -q 'ALARMA: terminó sin estado observable sobre una card ya Hecha; no se bloquea' \
      "$tmp/run/watch.log" 2>/dev/null && [ "$espera" -lt 40 ]; do
    sleep 0.1
    espera=$((espera + 1))
  done
  check "card Hecha: no llama a task-block.sh" 1 \
    "$([ -e "$tmp/bloqueo.args" ] && echo 0 || echo 1)"
  check "card Hecha: deja la alarma sin bloquear, con el motivo real (H4)" \
    'ALARMA: terminó sin estado observable sobre una card ya Hecha; no se bloquea (terminó con una pregunta abierta' \
    "$(grep -oE 'ALARMA: terminó sin estado observable sobre una card ya Hecha; no se bloquea \(terminó con una pregunta abierta' "$tmp/run/watch.log" | head -1)"
  check "card Hecha: una sola ALARMA, no la genérica y la de Hecha (H5)" 1 \
    "$(grep -c 'ALARMA' "$tmp/run/watch.log")"

  # Card En progreso: sigue bloqueando, es el comportamiento anterior a esta
  # card y la barrera de DEVKIT-50/DEVKIT-44 sigue siendo correcta ahí.
  printf '{"estado":"En progreso"}\n' >"$RONDA_DIR/card-DEVKIT-76.json"
  rm -f "$tmp/bloqueo.args"
  : >"$tmp/run/watch.log"
  DEVKIT_CLAUDE_BIN="$pregunton" DEVKIT_RUN_DIR="$tmp/run" DEVKIT_WS="$tmp" \
    DEVKIT_ROLES_FILE="$tmp/roles.toml" DEVKIT_FRONTERA_CACHE_DIR="$tmp/run/frontera" \
    DEVKIT_TASK_BLOCK_BIN="$bloqueo" \
    bash "$HERE/devkit-run.sh" task-fix DEVKIT-76 >/dev/null 2>&1
  espera=0
  while [ ! -e "$tmp/bloqueo.args" ] && [ "$espera" -lt 40 ]; do
    sleep 0.1
    espera=$((espera + 1))
  done
  check "card En progreso: sigue bloqueando (comportamiento actual)" \
    'bloquea la card con task-block.sh: DEVKIT-76' \
    "$(grep -oE 'bloquea la card con task-block.sh: DEVKIT-76' "$tmp/run/watch.log" | head -1)"
  rm -f "$RONDA_DIR/card-DEVKIT-76.json"

  # --- --skill-crash (DEVKIT-247) --------------------------------------------
  # Un corte real y mudo -ni cuota, ni transitorio, ni tope de tiempo, el caso
  # de origen: `env`/`claude` muriendo con "Argument list too long" antes de
  # escribir una sola línea de JSON- no puede dejar la card flotando en
  # Revisión automática. `watch.sh` (run_skill) llama a este subcomando con el
  # rc y el log; debe bloquear con qué skill falló y la última línea real del
  # log, no solo el rc.
  local crash_log
  crash_log="$tmp/crash-247.log"
  printf '/usr/bin/env: Argument list too long\n' >"$crash_log"
  rm -f "$tmp/bloqueo.args"
  DEVKIT_TASK_BLOCK_BIN="$bloqueo" \
    bash "$HERE/devkit-run.sh" --skill-crash '/pr-review 41' "$crash_log" 1 DEVKIT-247 >/dev/null 2>&1
  check "--skill-crash bloquea la card con task-block.sh" 'DEVKIT-247' \
    "$(cut -d'|' -f1 "$tmp/bloqueo.args" 2>/dev/null)"
  check "--skill-crash: el motivo nombra la skill que falló" 1 \
    "$(cut -d'|' -f2 "$tmp/bloqueo.args" 2>/dev/null | grep -c 'devkit-run: pr-review')"
  check "--skill-crash: el motivo trae la última línea real del log, no solo el rc" 1 \
    "$(cut -d'|' -f2 "$tmp/bloqueo.args" 2>/dev/null | grep -c 'Argument list too long')"

  # H7 de pr-review en el PR #135: un `--worker` vivo cuando el modo pasa a
  # alto -el caso real es `vigilar_alto_once` (watch.sh) matando el
  # `skill_pid` que deja en EN_CURSO, en un proceso aparte que ya bloquea la
  # card con "alto del humano"- no debe pisar ese bloqueo real con el motivo
  # genérico de "terminó con error" cuando el `wait` de acá abajo vuelve con
  # el rc de ese corte, que no es ni cuota, ni transitorio, ni el tope de
  # tiempo propio de `watch_long_running`.
  local worker_alto_doble worker_alto_pid
  worker_alto_doble="$tmp/claude-worker-alto"
  doble_retenido "$worker_alto_doble" <<'FIN'
exit 137
FIN
  rm -f "$tmp/bloqueo.args"
  : >"$tmp/run/watch.log"
  DEVKIT_CLAUDE_BIN="$worker_alto_doble" DEVKIT_RUN_DIR="$tmp/run" DEVKIT_WS="$tmp" \
    DEVKIT_ROLES_FILE="$tmp/roles.toml" DEVKIT_FRONTERA_CACHE_DIR="$tmp/run/frontera" \
    DEVKIT_TASK_BLOCK_BIN="$bloqueo" \
    bash "$HERE/devkit-run.sh" --worker '/task-fix DEVKIT-137' "$tmp/run/worker-alto.log" \
      modelo-x high 40 >/dev/null 2>&1 &
  worker_alto_pid=$!
  # Con el doble ya arrancado: sin esto, un worker lento vería `alto` antes de
  # lanzarlo y los dos casos de abajo pasarían sin probar el corte.
  check "worker matado en modo alto: el doble había arrancado" 1 \
    "$(esperar test -s "$worker_alto_doble.vivo" && echo 1 || echo 0)"
  printf alto >"$tmp/run/modo"
  soltar_doble "$worker_alto_doble"
  wait "$worker_alto_pid" 2>/dev/null
  printf trabajo >"$tmp/run/modo"
  check "worker matado en modo alto: no pisa el bloqueo real con el motivo genérico" 0 \
    "$([ -e "$tmp/bloqueo.args" ] && echo 1 || echo 0)"
  check "worker matado en modo alto: no deja la ALARMA genérica en watch.log" 0 \
    "$(grep -c 'ALARMA: terminó con error' "$tmp/run/watch.log")"

  # DEVKIT-77: `task_start_sin_entregar` usa el mismo doble de notion.sh
  # (`card <Clave>`) para decidir si un task-start dejó la card sin resolver.
  printf '{"estado":"En progreso"}\n' >"$RONDA_DIR/card-DEVKIT-63.json"
  check "task_start_sin_entregar: card sigue En progreso" si \
    "$(task_start_sin_entregar '/task-start DEVKIT-63' DEVKIT-63 && echo si || echo no)"
  printf '{"estado":"Revisión automática"}\n' >"$RONDA_DIR/card-DEVKIT-63.json"
  check "task_start_sin_entregar: card ya en Revisión automática, no hay corte" no \
    "$(task_start_sin_entregar '/task-start DEVKIT-63' DEVKIT-63 && echo si || echo no)"
  printf '{"estado":"En progreso"}\n' >"$RONDA_DIR/card-DEVKIT-63.json"
  check "task_start_sin_entregar: solo aplica a task-start, no a task-fix" no \
    "$(task_start_sin_entregar '/task-fix DEVKIT-63' DEVKIT-63 && echo si || echo no)"

  # Extremo a extremo: un task-start "limpio" (sin pregunta abierta, con el
  # doble genérico "listo") que deja la card En progreso sin PR ni bloqueo
  # también deja su propia ALARMA en watch.log (DEVKIT-77).
  printf '{"estado":"En progreso"}\n' >"$RONDA_DIR/card-DEVKIT-63.json"
  : >"$tmp/run/watch.log"
  DEVKIT_CLAUDE_BIN="$doble" DEVKIT_RUN_DIR="$tmp/run" DEVKIT_WS="$tmp" \
    DEVKIT_ROLES_FILE="$tmp/roles.toml" DEVKIT_FRONTERA_CACHE_DIR="$tmp/run/frontera" \
    bash "$HERE/devkit-run.sh" task-start DEVKIT-63 >/dev/null 2>&1
  espera=0
  while ! grep -q 'ALARMA: terminó sin entregar ni bloquear (DEVKIT-63):' "$tmp/run/watch.log" 2>/dev/null \
        && [ "$espera" -lt 40 ]; do
    sleep 0.1
    espera=$((espera + 1))
  done
  check "task-start limpio pero sin entregar deja su propia ALARMA" \
    'ALARMA: terminó sin entregar ni bloquear (DEVKIT-63): card sigue En progreso, sin PR ni bloqueo' \
    "$(grep -oE 'ALARMA: terminó sin entregar ni bloquear \(DEVKIT-63\): card sigue En progreso, sin PR ni bloqueo' "$tmp/run/watch.log" | head -1)"

  # H2 del informe sobre el PR #64 (esta card): un comentario de la card que
  # empieza con "/" (como "/pr-review 64 dio OK") viaja en el volcado bajo
  # `## Card`, pero ese volcado solo llega a `run_claude` (`prompt_pleno`):
  # todo lo demás en `--worker` -la línea "lanzando", `forzar_task_block`,
  # `task_start_sin_entregar`- sigue usando el prompt corto, así que esa
  # línea nunca se confunde con el principio del prompt real. Antes de
  # DEVKIT-90 esto no aplicaba (task-start no llevaba volcado); el riesgo es
  # que un futuro cambio vuelva a mezclar los dos prompts.
  local tb_slash
  tb_slash="$tmp/task-begin-doble-slash"
  cat >"$tb_slash" <<'FIN'
#!/usr/bin/env bash
echo "- Clave: $1"
echo "- Título: card de prueba"
echo ""
echo "## Comentarios"
echo "/pr-review 64 dio OK, dijo el humano"
FIN
  chmod +x "$tb_slash"
  printf '{"estado":"En progreso"}\n' >"$RONDA_DIR/card-DEVKIT-9096.json"
  : >"$tmp/run/watch.log"
  DEVKIT_CLAUDE_BIN="$doble" DEVKIT_TASK_BEGIN_BIN="$tb_slash" DEVKIT_RUN_DIR="$tmp/run" DEVKIT_WS="$tmp" \
    DEVKIT_ROLES_FILE="$tmp/roles.toml" DEVKIT_FRONTERA_CACHE_DIR="$tmp/run/frontera" \
    bash "$HERE/devkit-run.sh" task-start DEVKIT-9096 >/dev/null 2>&1
  espera=0
  while ! grep -q 'ALARMA: terminó sin entregar ni bloquear (DEVKIT-9096):' "$tmp/run/watch.log" 2>/dev/null \
        && [ "$espera" -lt 40 ]; do
    sleep 0.1
    espera=$((espera + 1))
  done
  check "H2: una línea de la card que empieza con / no rompe la alarma de DEVKIT-77" \
    'ALARMA: terminó sin entregar ni bloquear (DEVKIT-9096): card sigue En progreso, sin PR ni bloqueo' \
    "$(grep -oE 'ALARMA: terminó sin entregar ni bloquear \(DEVKIT-9096\): card sigue En progreso, sin PR ni bloqueo' "$tmp/run/watch.log" | head -1)"
  check "H2: la línea \"lanzando\" queda en una sola línea de watch.log" 1 \
    "$(grep -c 'lanzando (origen=' "$tmp/run/watch.log")"

  # DEVKIT-76 + DEVKIT-90: un task-start sobre una card que ya no es tomable
  # (Hecha, Bloqueada, Revisión automática) ya ni siquiera llega a lanzar un
  # agente: task-begin.sh la detecta por Notion, antes de cualquier
  # `claude -p`, y devkit-run deja "no lanza" con su motivo, sin ALARMA y sin
  # bloquear (nada que bloquear en esos Estados). Antes de DEVKIT-90 el
  # agente llegaba a correr y respondía él mismo este mismo texto (de ahí
  # `DEVKIT_CLAUDE_BIN=/bin/false`: si el hook fallara y la llamada llegara
  # a intentar lanzar un agente, la prueba lo notaría por el fallo, no por un
  # falso positivo).
  no_lanza_terminal() {  # no_lanza_terminal <nombre> <Clave> <card JSON> <motivo esperado, con el prefijo de task-begin.sh>
    local nombre=$1 clave=$2 card_json=$3 motivo=$4
    printf '%s\n' "$card_json" >"$RONDA_DIR/card-$clave.json"
    : >"$tmp/run/watch.log"
    rm -f "$tmp/bloqueo.args"
    # Confirmación larga (DEVKIT-388, H6): con 1 s, un worker lento aún no
    # escribió "no lanza" al leer watch.log. Termina en cuanto el worker muere.
    DEVKIT_CLAUDE_BIN=/bin/false DEVKIT_TASK_BEGIN_BIN="$HERE/task-begin.sh" DEVKIT_TASK_BLOCK_BIN="$bloqueo" \
      DEVKIT_RUN_DIR="$tmp/run" DEVKIT_WS="$tmp" DEVKIT_ROLES_FILE="$tmp/roles.toml" \
      DEVKIT_FRONTERA_CACHE_DIR="$tmp/run/frontera" DEVKIT_ARRANQUE_ESPERA=20 \
      bash "$HERE/devkit-run.sh" task-start "$clave" >/dev/null 2>&1
    check "$nombre: no lanza, con el motivo de task-begin.sh" "no lanza: $motivo" \
      "$(grep -oE 'no lanza: .*' "$tmp/run/watch.log" | head -1)"
    check "$nombre: sin ALARMA de ningún tipo" 0 "$(grep -c 'ALARMA' "$tmp/run/watch.log")"
    check "$nombre: no bloquea (nada que bloquear en ese Estado)" 1 \
      "$([ -e "$tmp/bloqueo.args" ] && echo 0 || echo 1)"
    rm -f "$RONDA_DIR/card-$clave.json"
  }
  # Claves de cuatro cifras a propósito, fuera del rango de una Clave real de
  # este proyecto: `lanzamiento_duplicado` mira `ps` de verdad (no un doble),
  # y una Clave de dos cifras coincidió una vez con la propia card que esta
  # autoprueba corría en ese momento (un `task-start DEVKIT-90` real y vivo
  # en `ps` durante la corrida de la card DEVKIT-90), lo que hizo que la
  # prueba se topara con su propio lanzamiento en curso y saliera por el
  # camino de "ya hay un lanzamiento" en vez de probar task-begin.sh.
  no_lanza_terminal "relanzamiento sobre Hecha" DEVKIT-9090 \
    '{"estado":"Hecha","pr":"https://github.com/o/r/pull/9"}' \
    'task-begin: DEVKIT-9090 ya está en Hecha (PR https://github.com/o/r/pull/9); no hay nada que hacer.'
  no_lanza_terminal "relanzamiento sobre Bloqueada" DEVKIT-9091 \
    '{"estado":"Bloqueada"}' \
    'task-begin: DEVKIT-9091 está bloqueada; el humano debe moverla a En progreso antes de relanzar.'
  no_lanza_terminal "relanzamiento sobre Revisión automática" DEVKIT-9092 \
    '{"estado":"Revisión automática","pr":"https://github.com/o/r/pull/12"}' \
    'task-begin: DEVKIT-9092 ya está en Revisión automática (PR https://github.com/o/r/pull/12); no hay nada que hacer.'
  no_lanza_terminal "relanzamiento sobre Por refinar" DEVKIT-9093 \
    '{"estado":"Por refinar"}' \
    'task-begin: DEVKIT-9093 está Por refinar; el humano debe moverla a Lista o Backlog.'

  # H7 del informe sobre el PR #64 (esta card): --test solo probaba que los
  # Estados terminales de arriba no bloqueaban; la rama real de bloqueo
  # (card tomable, pero el workspace no está listo) no tenía un caso propio.
  # Workspace con cambios sin commit sobre una card Lista: task-begin.sh
  # falla por el motivo real (no por un doble) y devkit-run bloquea la card.
  printf '{"estado":"Lista","tipo":"feature","titulo":"Probar bloqueo real"}\n' \
    >"$RONDA_DIR/card-DEVKIT-9098.json"
  echo sucio >"$tmp/sucio.txt"
  rm -f "$tmp/bloqueo.args"
  : >"$tmp/run/watch.log"
  DEVKIT_CLAUDE_BIN=/bin/false DEVKIT_TASK_BEGIN_BIN="$HERE/task-begin.sh" DEVKIT_TASK_BLOCK_BIN="$bloqueo" \
    DEVKIT_RUN_DIR="$tmp/run" DEVKIT_WS="$tmp" DEVKIT_ROLES_FILE="$tmp/roles.toml" \
    DEVKIT_FRONTERA_CACHE_DIR="$tmp/run/frontera" \
    bash "$HERE/devkit-run.sh" task-start DEVKIT-9098 >/dev/null 2>&1
  espera=0
  while [ ! -e "$tmp/bloqueo.args" ] && [ "$espera" -lt 40 ]; do sleep 0.1; espera=$((espera + 1)); done
  check "H7: workspace sucio sobre una card Lista bloquea la card de verdad" \
    'bloquea la card con task-block.sh: DEVKIT-9098' \
    "$(grep -oE 'bloquea la card con task-block.sh: DEVKIT-9098' "$tmp/run/watch.log" | head -1)"
  check "H7: task-block.sh recibe el motivo real de task-begin.sh (workspace sucio)" \
    'cambios sin commit' \
    "$(cut -d'|' -f2 "$tmp/bloqueo.args" 2>/dev/null | grep -oE 'cambios sin commit')"
  rm -f "$tmp/sucio.txt" "$RONDA_DIR/card-DEVKIT-9098.json"

  # H8 del informe sobre el PR #64 (esta card): dos lanzamientos seguidos que
  # fallan en task-begin.sh no deben reutilizar el mismo id de log -si no se
  # reserva el número, el "lanzando" huérfano del primero se empareja con el
  # cierre del segundo y --costos duplica el costo del siguiente task-start
  # real (DEVKIT-89 H2 del mismo tipo, ahora sobre este camino de fallo)-.
  local h8_run="$tmp/run-h8" h8_costos="$tmp/costos-h8.log"
  mkdir -p "$h8_run"
  : >"$h8_run/ready"
  printf '{"estado":"Hecha","pr":"https://github.com/o/r/pull/9"}\n' \
    >"$RONDA_DIR/card-DEVKIT-9099.json"
  : >"$h8_run/watch.log"
  for _ in 1 2; do
    DEVKIT_CLAUDE_BIN=/bin/false DEVKIT_TASK_BEGIN_BIN="$HERE/task-begin.sh" DEVKIT_TASK_BLOCK_BIN="$bloqueo" \
      DEVKIT_RUN_DIR="$h8_run" DEVKIT_WS="$tmp" DEVKIT_ROLES_FILE="$tmp/roles.toml" \
      DEVKIT_FRONTERA_CACHE_DIR="$h8_run/frontera" DEVKIT_COSTOS_LOG="$h8_costos" \
      DEVKIT_ARRANQUE_ESPERA=20 \
      bash "$HERE/devkit-run.sh" task-start DEVKIT-9099 >/dev/null 2>&1
  done
  check "H8: dos fallos seguidos de task-begin.sh reservan dos ids de log distintos" 2 \
    "$(ls "$h8_run"/task-start-*.log 2>/dev/null | wc -l | tr -d ' ')"
  check "H8: costos.log no duplica el cierre del primer id" 1 \
    "$(grep -c 'terminado \[task-start-1\]' "$h8_costos" 2>/dev/null)"
  check "H8: el segundo fallo también queda en costos.log, con su propio id" 1 \
    "$(grep -c 'terminado \[task-start-2\]' "$h8_costos" 2>/dev/null)"
  rm -f "$RONDA_DIR/card-DEVKIT-9099.json"

  # --- task-begin.sh de verdad (no el doble), con notion.sh simulado -------
  # Lista y En progreso con Rama: los dos casos que sí tocan git y Notion,
  # de punta a punta, a través del propio `devkit-run.sh task-start` (no
  # aislado). Workspace propio, con un origin local de verdad (`git push`
  # necesita un remoto al que empujar) para no interferir con `$tmp`, que
  # usan decenas de pruebas más y no vive en la rama `main`.
  local tb_dir
  tb_dir=$(mktemp -d)
  git init -q --bare "$tb_dir/origin.git"
  git init -q "$tb_dir/ws"
  git -C "$tb_dir/ws" config user.email test@example.com
  git -C "$tb_dir/ws" config user.name test
  git -C "$tb_dir/ws" remote add origin "$tb_dir/origin.git"
  git -C "$tb_dir/ws" commit -q --allow-empty -m init --no-gpg-sign
  git -C "$tb_dir/ws" branch -q -m main
  git -C "$tb_dir/ws" push -q -u origin main
  mkdir -p "$tb_dir/run" "$tb_dir/ronda"
  : >"$tb_dir/run/ready"
  # `--otros-agentes` de verdad mira `ps`: aislado con un doble que siempre
  # dice "libre", para que estas dos pruebas no dependan de qué más corre en
  # este contenedor en el momento de la corrida (esa comprobación ya tiene su
  # propia batería de pruebas más arriba, con `filtrar_agentes`/`propio_de`).
  printf '#!/usr/bin/env bash\nexit 0\n' >"$tb_dir/otros-agentes-libre"
  chmod +x "$tb_dir/otros-agentes-libre"
  cat >"$tb_dir/notion-doble" <<FIN
#!/usr/bin/env bash
case "\$1" in
  card) cat "$tb_dir/ronda/card-\$2.json" 2>/dev/null ;;
  pagina) cat "$tb_dir/ronda/pagina-\$2.json" 2>/dev/null ;;
  set) id2=\$2; shift 2; printf '%s %s\n' "\$id2" "\$*" >>"$tb_dir/ronda/set-llamadas" ;;
  comentar) printf '%s %s\n' "\$2" "\$3" >>"$tb_dir/ronda/comentar-llamadas" ;;
  contenido) printf '## Objetivo\ncard de prueba\n' ;;
  comentarios) printf 'un comentario de prueba\n' ;;
esac
FIN
  chmod +x "$tb_dir/notion-doble"
  # DEVKIT_COSTOS_LOG fuera de `ws` a propósito: en un proyecto real
  # `.devkit/costos.log` está en `.gitignore` (DEVKIT-89), pero este
  # workspace de prueba no trae ese `.gitignore`, y sin la variable
  # `costos_log()` lo crea dentro de `ws` y ensucia el árbol para el segundo
  # lanzamiento (el de reanudación, que si ve cambios sin commit no debería).
  local tb_env=(DEVKIT_WS="$tb_dir/ws" DEVKIT_RUN_DIR="$tb_dir/run" DEVKIT_NOTION_BIN="$tb_dir/notion-doble" \
    DEVKIT_TASK_BEGIN_BIN="$HERE/task-begin.sh" DEVKIT_RUN_BIN="$tb_dir/otros-agentes-libre" \
    DEVKIT_TASK_BLOCK_BIN="$bloqueo" DEVKIT_CLAUDE_BIN="$doble" DEVKIT_ROLES_FILE="$tmp/roles.toml" \
    DEVKIT_FRONTERA_CACHE_DIR="$tb_dir/frontera" DEVKIT_ARRANQUE_ESPERA=1 \
    DEVKIT_COSTOS_LOG="$tb_dir/costos.log")

  # Lista: crea la rama desde main, la sube y deja la card En progreso con
  # Agente=claude y Rama, antes de que el agente llegue a arrancar.
  printf '{"id":"pagina-9093","estado":"Lista","tipo":"feature","titulo":"Probar rama nueva"}' \
    >"$tb_dir/ronda/card-DEVKIT-9093.json"
  env "${tb_env[@]}" bash "$HERE/devkit-run.sh" task-start DEVKIT-9093 >/dev/null 2>&1
  espera=0
  while [ ! -s "$tb_dir/run/task-start-1.log" ] && [ "$espera" -lt 40 ]; do sleep 0.1; espera=$((espera + 1)); done
  check "task-begin de verdad (Lista): crea y sube la rama feat/DEVKIT-9093-..." 1 \
    "$(git -C "$tb_dir/ws" ls-remote --heads origin 2>/dev/null | grep -c 'feat/DEVKIT-9093-probar-rama-nueva')"
  check "task-begin de verdad (Lista): deja la card En progreso, Agente=claude y Rama en Notion" 1 \
    "$(grep -c 'Estado=En progreso Agente=claude Rama=' "$tb_dir/ronda/set-llamadas" 2>/dev/null)"
  check "task-begin de verdad (Lista): el agente sí llega a arrancar (con la card ya lista)" 1 \
    "$([ -s "$tb_dir/run/task-start-1.log" ] && echo 1 || echo 0)"

  # En progreso con Rama: reanudación, cambia a la rama que ya existe en vez
  # de crear una nueva ni tocar Notion otra vez.
  git -C "$tb_dir/ws" switch -q main
  git -C "$tb_dir/ws" push -q origin main:refs/heads/feat/DEVKIT-9094-otra
  printf '{"id":"pagina-9094","estado":"En progreso","rama":"https://github.com/o/r/tree/feat/DEVKIT-9094-otra"}' \
    >"$tb_dir/ronda/card-DEVKIT-9094.json"
  env "${tb_env[@]}" bash "$HERE/devkit-run.sh" task-start DEVKIT-9094 >/dev/null 2>&1
  espera=0
  while [ ! -s "$tb_dir/run/task-start-2.log" ] && [ "$espera" -lt 40 ]; do sleep 0.1; espera=$((espera + 1)); done
  check "task-begin de verdad (En progreso con Rama): cambia a la rama existente (reanudación)" \
    "feat/DEVKIT-9094-otra" "$(git -C "$tb_dir/ws" rev-parse --abbrev-ref HEAD)"
  check "task-begin de verdad (En progreso con Rama): no crea una rama nueva ni vuelve a tocar Notion" 1 \
    "$(grep -c 'Estado=En progreso Agente=claude Rama=' "$tb_dir/ronda/set-llamadas" 2>/dev/null)"

  # DEVKIT-380: un corte deja cambios sin commit en la rama de la card; el
  # siguiente task-start de la misma card los adopta en un commit wip.
  local salida_wip
  : >"$tb_dir/ws/a-medias"
  salida_wip=$(env "${tb_env[@]}" bash "$HERE/task-begin.sh" DEVKIT-9094 2>&1)
  check "DEVKIT-380: cambios sin commit en la rama de la card: no los rechaza" 0 "$?"
  check "DEVKIT-380: quedan en un commit wip de la card, subido a origin" \
    "wip(DEVKIT-9094): adoptar cambios sin commit de una ejecución cortada" \
    "$(git -C "$tb_dir/origin.git" log -1 --format=%s feat/DEVKIT-9094-otra)"
  check "DEVKIT-380: el volcado avisa al agente del commit wip" 1 \
    "$(grep -c '^- Nota: había cambios sin commit' <<<"$salida_wip")"
  : >"$tb_dir/ws/de-otra-card"
  env "${tb_env[@]}" bash "$HERE/task-begin.sh" DEVKIT-9093 >/dev/null 2>&1
  check "DEVKIT-380: cambios sin commit en la rama de otra card: rechaza" 1 "$?"
  check "DEVKIT-380: el rechazo no toca esos cambios" "?? de-otra-card" \
    "$(git -C "$tb_dir/ws" status --porcelain)"
  rm -f "$tb_dir/ws/de-otra-card"
  # La misma card devuelta a Lista: la rama adoptada manda aunque el título
  # (y por tanto su slug) haya cambiado.
  cp "$tb_dir/ronda/set-llamadas" "$tb_dir/ronda/set-llamadas.previo"
  printf '{"id":"pagina-9094","estado":"Lista","tipo":"feature","titulo":"Otro título"}' \
    >"$tb_dir/ronda/card-DEVKIT-9094.json"
  : >"$tb_dir/ws/a-medias-2"
  env "${tb_env[@]}" bash "$HERE/task-begin.sh" DEVKIT-9094 >/dev/null 2>&1
  check "DEVKIT-380: card en Lista con cambios en su rama: los adopta y sigue en esa rama" \
    "0 feat/DEVKIT-9094-otra" "$? $(git -C "$tb_dir/ws" rev-parse --abbrev-ref HEAD)"
  mv "$tb_dir/ronda/set-llamadas.previo" "$tb_dir/ronda/set-llamadas"

  # DEVKIT-380, H1 del informe sobre el PR #190: un `task-fix` cortado con
  # cambios sin commit. `--skill-matada` los guarda antes del reintento, en el
  # workspace y en la copia `devkit-fix-<N>`; solo los sube al segundo corte.
  local rama_corte="fix/DEVKIT-9096-corte" sha_remoto
  git -C "$tb_dir/ws" switch -q -c "$rama_corte" main
  git -C "$tb_dir/ws" push -q origin "$rama_corte"
  sha_remoto=$(git -C "$tb_dir/origin.git" rev-parse "$rama_corte")
  printf '{"id":"pagina-9096","estado":"Revisión automática"}' >"$tb_dir/ronda/card-DEVKIT-9096.json"
  : >"$tb_dir/ws/a-medias-fix"
  env "${tb_env[@]}" bash "$HERE/devkit-run.sh" --skill-matada '/task-fix DEVKIT-9096' /dev/null 60 DEVKIT-9096 1
  check "DEVKIT-380: task-fix cortado: el reintento encuentra el árbol limpio y el avance en un wip" \
    "|wip(DEVKIT-9096): guardar avance de un task-fix cortado" \
    "$(git -C "$tb_dir/ws" status --porcelain)|$(git -C "$tb_dir/ws" log -1 --format=%s)"
  check "DEVKIT-380: el primer corte no sube el wip (el head revisado no cambia)" "$sha_remoto" \
    "$(git -C "$tb_dir/origin.git" rev-parse "$rama_corte")"
  git -C "$tb_dir/ws" switch -q main
  git -C "$tb_dir/ws" worktree add -q "$tb_dir/devkit-fix-9" "$rama_corte"
  : >"$tb_dir/devkit-fix-9/a-medias-copia"
  env "${tb_env[@]}" bash "$HERE/devkit-run.sh" --skill-matada '/task-fix DEVKIT-9096' /dev/null 60 DEVKIT-9096 1
  check "DEVKIT-380: task-fix cortado en su copia: la guarda y la retira" "0 a-medias-copia" \
    "$([ -e "$tb_dir/devkit-fix-9" ] && echo 1 || echo 0) $(git -C "$tb_dir/ws" show --name-only --format= "$rama_corte")"
  env "${tb_env[@]}" bash "$HERE/devkit-run.sh" --skill-matada '/task-fix DEVKIT-9096' /dev/null 60 DEVKIT-9096 2
  check "DEVKIT-380: el segundo corte sube los wip" "$(git -C "$tb_dir/ws" rev-parse "$rama_corte")" \
    "$(git -C "$tb_dir/origin.git" rev-parse "$rama_corte")"
  : >"$tb_dir/ws/ajeno"
  env "${tb_env[@]}" bash "$HERE/devkit-run.sh" --skill-matada '/task-fix DEVKIT-9096' /dev/null 60 DEVKIT-9096 1
  check "DEVKIT-380: el corte no toca cambios de otra rama" "?? ajeno" \
    "$(git -C "$tb_dir/ws" status --porcelain)"
  rm -f "$tb_dir/ws/ajeno"

  # H1 del informe sobre el PR #64 (esta card): un `claude -p` ajeno de
  # verdad -no un doble de otra skill que ya haya terminado, sino uno vivo
  # mientras dura el candado- no debe hacer que este task-start bloquee una
  # card Lista válida. Antes de este fix, task-begin.sh (con su
  # `--otros-agentes`) corría en el lanzador, sin candado: veía ese proceso
  # ajeno antes de que le tocara el turno y lo confundía con un conflicto de
  # verdad, en vez de simplemente esperar. Aquí `--otros-agentes` corre de
  # verdad, no el doble "siempre libre" de los dos casos de arriba, y el ajeno
  # es una línea del `ps` de la prueba que dura lo que el candado (DEVKIT-639).
  printf '{"id":"pagina-9095","estado":"Lista","tipo":"feature","titulo":"Probar candado real"}' \
    >"$tb_dir/ronda/card-DEVKIT-9095.json"
  local h1_ajeno='99991 claude -p --model modelo-x' h1_visto h1_rc
  retener_candado "$tb_dir/run" "$h1_ajeno"
  h1_visto=$(env "${tb_env[@]}" bash "$HERE/devkit-run.sh" --otros-agentes 2>&1)
  h1_rc=$?
  check "H1: con el candado tomado, --otros-agentes ve al ajeno" "1 $h1_ajeno" \
    "$h1_rc $(grep -v '^propio: ' <<<"$h1_visto")"
  rm -f "$tmp/bloqueo.args"
  # El lanzador se queda hasta que el worker termine (DEVKIT-388, H4): así los
  # checks de abajo leen su log ya completo y el worker no sobrevive al caso.
  env "${tb_env[@]}" DEVKIT_RUN_BIN="$HERE/devkit-run.sh" DEVKIT_ARRANQUE_ESPERA=20 \
    bash "$HERE/devkit-run.sh" task-start DEVKIT-9095 >/dev/null 2>&1
  wait "$tenedor" 2>/dev/null
  h1_visto=$(env "${tb_env[@]}" bash "$HERE/devkit-run.sh" --otros-agentes 2>&1)
  h1_rc=$?
  check "H1: con el candado suelto, --otros-agentes ya no lo ve" "0 0" \
    "$h1_rc $(grep -c "^$h1_ajeno" <<<"$h1_visto")"
  espera=0
  while ! grep -q '"result":"listo"' "$tb_dir/run/task-start-3.log" 2>/dev/null && [ "$espera" -lt 40 ]; do
    sleep 0.1
    espera=$((espera + 1))
  done
  # El log existe aunque la card termine bloqueada: lo que prueba el arranque es
  # la respuesta del doble de `claude`.
  check "H1: candado tomado por un claude -p ajeno de verdad: espera en vez de bloquear" 1 \
    "$(grep -c '"result":"listo"' "$tb_dir/run/task-start-3.log" 2>/dev/null)"
  check "H1: no llama a task-block.sh" 1 \
    "$([ -e "$tmp/bloqueo.args" ] && echo 0 || echo 1)"

  # H6 del informe sobre el PR #64 (esta card): la rama ya existe -local y en
  # origin- porque un intento anterior la creó y subió, pero el `set` de
  # Notion falló a mitad de camino y la card se quedó Lista, sin Rama. Antes,
  # `switch -c` fallaba con "¿ya existe?" y la card quedaba trabada hasta que
  # el humano borrara la rama a mano; ahora la reutiliza.
  git -C "$tb_dir/ws" switch -q main
  git -C "$tb_dir/ws" switch -q -c feat/DEVKIT-9097-probar-rama-existente
  git -C "$tb_dir/ws" push -q -u origin feat/DEVKIT-9097-probar-rama-existente
  git -C "$tb_dir/ws" switch -q main
  printf '{"id":"pagina-9097","estado":"Lista","tipo":"feature","titulo":"Probar rama existente"}' \
    >"$tb_dir/ronda/card-DEVKIT-9097.json"
  env "${tb_env[@]}" bash "$HERE/devkit-run.sh" task-start DEVKIT-9097 >/dev/null 2>&1
  espera=0
  while [ ! -s "$tb_dir/run/task-start-4.log" ] && [ "$espera" -lt 40 ]; do sleep 0.1; espera=$((espera + 1)); done
  check "H6: una rama que ya existe (intento anterior) se reutiliza en vez de fallar" \
    "feat/DEVKIT-9097-probar-rama-existente" "$(git -C "$tb_dir/ws" rev-parse --abbrev-ref HEAD)"
  # Tercera vez que este `tb_dir` deja una card lista por este camino (la
  # primera fue DEVKIT-9093, la segunda DEVKIT-9095 en el caso de H1): la
  # cuenta es acumulada sobre el mismo `set-llamadas`, no específica de esta
  # card.
  check "H6: termina de dejar la card En progreso, con Agente y Rama en Notion" 3 \
    "$(grep -c 'Estado=En progreso Agente=claude Rama=' "$tb_dir/ronda/set-llamadas" 2>/dev/null)"
  check "H6: el agente sí llega a arrancar" 1 \
    "$([ -s "$tb_dir/run/task-start-4.log" ] && echo 1 || echo 0)"

  # DEVKIT-100: el slug de la rama era el título entero (170 caracteres en el
  # caso real que motivó esta card). Con un título largo, la rama solo lleva
  # las primeras cinco palabras -sin "al", una contracción de
  # artículo+preposición- recortadas a 40 caracteres.
  printf '{"id":"pagina-9098","estado":"Lista","tipo":"feature","titulo":"PR review proporcional al diff preparación y comprobaciones mecánicas por script informe publicado desde un archivo sin worktree para PRs de solo documentación"}' \
    >"$tb_dir/ronda/card-DEVKIT-9098.json"
  env "${tb_env[@]}" bash "$HERE/devkit-run.sh" task-start DEVKIT-9098 >/dev/null 2>&1
  espera=0
  while [ ! -s "$tb_dir/run/task-start-5.log" ] && [ "$espera" -lt 40 ]; do sleep 0.1; espera=$((espera + 1)); done
  check "DEVKIT-100: título largo -> rama corta feat/DEVKIT-9098-pr-review-proporcional-diff" 1 \
    "$(git -C "$tb_dir/ws" ls-remote --heads origin 2>/dev/null | grep -c 'feat/DEVKIT-9098-pr-review-proporcional-diff$')"

  # DEVKIT-100: título con acentos, sin partir palabras al recortar.
  git -C "$tb_dir/ws" switch -q main
  printf '{"id":"pagina-9099","estado":"Lista","tipo":"bug","titulo":"Depuración rápida según el pipeline de ingestión"}' \
    >"$tb_dir/ronda/card-DEVKIT-9099.json"
  env "${tb_env[@]}" bash "$HERE/devkit-run.sh" task-start DEVKIT-9099 >/dev/null 2>&1
  espera=0
  while [ ! -s "$tb_dir/run/task-start-6.log" ] && [ "$espera" -lt 40 ]; do sleep 0.1; espera=$((espera + 1)); done
  check "DEVKIT-100: título con acentos -> rama fix/DEVKIT-9099-depuracion-rapida-segun-pipeline" 1 \
    "$(git -C "$tb_dir/ws" ls-remote --heads origin 2>/dev/null | grep -c 'fix/DEVKIT-9099-depuracion-rapida-segun-pipeline$')"

  # DEVKIT-109: al arrancar la primera hija de una Épica en Lista, la Épica
  # pasa a En progreso con un comentario de una línea; si ya estaba En
  # progreso, o la hija no tiene Padre, no la toca.
  printf '{"id":"pagina-epica-1","estado":"Lista"}' >"$tb_dir/ronda/pagina-epica-1.json"
  printf '{"id":"pagina-9200","estado":"Lista","tipo":"feature","titulo":"Hija con épica en Lista","padre":["epica-1"]}' \
    >"$tb_dir/ronda/card-DEVKIT-9200.json"
  env "${tb_env[@]}" bash "$HERE/devkit-run.sh" task-start DEVKIT-9200 >/dev/null 2>&1
  espera=0
  while [ ! -s "$tb_dir/run/task-start-7.log" ] && [ "$espera" -lt 40 ]; do sleep 0.1; espera=$((espera + 1)); done
  check "DEVKIT-109: hija con Padre en Lista deja la Épica En progreso" 1 \
    "$(grep -c '^epica-1 Estado=En progreso$' "$tb_dir/ronda/set-llamadas" 2>/dev/null)"
  check "DEVKIT-109: hija con Padre en Lista comenta en la Épica" 1 \
    "$(grep -c '^epica-1 Arrancó su primera hija (DEVKIT-9200)' "$tb_dir/ronda/comentar-llamadas" 2>/dev/null)"

  git -C "$tb_dir/ws" switch -q main
  printf '{"id":"pagina-epica-2","estado":"En progreso"}' >"$tb_dir/ronda/pagina-epica-2.json"
  printf '{"id":"pagina-9201","estado":"Lista","tipo":"feature","titulo":"Hija con épica ya en progreso","padre":["epica-2"]}' \
    >"$tb_dir/ronda/card-DEVKIT-9201.json"
  env "${tb_env[@]}" bash "$HERE/devkit-run.sh" task-start DEVKIT-9201 >/dev/null 2>&1
  espera=0
  while [ ! -s "$tb_dir/run/task-start-8.log" ] && [ "$espera" -lt 40 ]; do sleep 0.1; espera=$((espera + 1)); done
  check "DEVKIT-109: hija con Padre ya En progreso no la toca" 0 \
    "$(grep -c 'epica-2' "$tb_dir/ronda/set-llamadas" "$tb_dir/ronda/comentar-llamadas" 2>/dev/null | awk -F: '{s+=$2} END{print s+0}')"

  comentarios_antes=$(wc -l <"$tb_dir/ronda/comentar-llamadas" 2>/dev/null || echo 0)
  git -C "$tb_dir/ws" switch -q main
  printf '{"id":"pagina-9202","estado":"Lista","tipo":"feature","titulo":"Hija sin épica"}' \
    >"$tb_dir/ronda/card-DEVKIT-9202.json"
  env "${tb_env[@]}" bash "$HERE/devkit-run.sh" task-start DEVKIT-9202 >/dev/null 2>&1
  espera=0
  while [ ! -s "$tb_dir/run/task-start-9.log" ] && [ "$espera" -lt 40 ]; do sleep 0.1; espera=$((espera + 1)); done
  check "DEVKIT-109: hija sin Padre no comenta en ninguna Épica" "$comentarios_antes" \
    "$(wc -l <"$tb_dir/ronda/comentar-llamadas" 2>/dev/null || echo 0)"

  # DEVKIT-160: un proyecto recién instanciado, antes del commit de registro
  # de project-init (paso 4), nace con AGENTS.md, CLAUDE.md, el placeholder
  # de .devkit/devkit.toml y los enlaces .claude/ sin comitear -tal como los
  # deja entrypoint.sh en el primer arranque-, y eso deja el workspace sucio
  # para task-begin.sh. El registro los commitea junto con un .gitignore
  # mínimo (que incluye /.claude/, igual que el ignore global que ahora
  # escribe entrypoint.sh): tras ese commit, el workspace vuelve a quedar
  # limpio y la primera card en Lista arranca igual que en cualquier otro
  # proyecto.
  git -C "$tb_dir/ws" switch -q main
  mkdir -p "$tb_dir/ws/.claude" "$tb_dir/ws/.devkit"
  : >"$tb_dir/ws/.claude/skills"
  printf '[devkit]\ntemplate = "dev"\nproject  = "DEVKIT"\n' >"$tb_dir/ws/.devkit/devkit.toml"
  printf 'AGENTS.md de prueba\n' >"$tb_dir/ws/AGENTS.md"
  printf '@AGENTS.md\n' >"$tb_dir/ws/CLAUDE.md"
  # DEVKIT-447 (H1): el arranque también deja .devkit/verify.sh; si el registro
  # no lo commitea, task-begin.sh rechaza la primera card.
  printf '#!/usr/bin/env bash\nexit 0\n' >"$tb_dir/ws/.devkit/verify.sh"
  chmod +x "$tb_dir/ws/.devkit/verify.sh"
  check "DEVKIT-447: project-init manda commitear .devkit/verify.sh en el registro (paso 4)" si \
    "$(sed -n '/Commitea todo/,/Mensaje/p' "$HERE/../agents/skills/project-init/SKILL.md" | grep -q '\.devkit/verify\.sh' && echo si || echo no)"
  check "DEVKIT-160: workspace recién arrancado, sin el registro, está sucio" 1 \
    "$([ -n "$(git -C "$tb_dir/ws" status --porcelain --untracked-files=all)" ] && echo 1 || echo 0)"
  # H2 de pr-review (PR #123): antes solo se comprobaba `git status`, sin
  # demostrar que `task-begin.sh` rechaza de verdad ese workspace sucio.
  local salida_sucio rc_sucio
  printf '{"id":"pagina-9299","estado":"Lista","tipo":"feature","titulo":"Card sobre workspace sin registrar"}' \
    >"$tb_dir/ronda/card-DEVKIT-9299.json"
  # Confirmación larga solo aquí (DEVKIT-388, H4): con 1 s, un worker lento
  # que aún no rechazó el workspace cuenta como arranque y devuelve 0. La
  # espera termina en cuanto el worker muere.
  salida_sucio=$(env "${tb_env[@]}" DEVKIT_ARRANQUE_ESPERA=20 bash "$HERE/devkit-run.sh" task-start DEVKIT-9299 2>&1)
  rc_sucio=$?
  check "DEVKIT-160: task-begin.sh rechaza el workspace sucio antes del registro" 1 \
    "$([ "$rc_sucio" -ne 0 ] && echo 1 || echo 0)"
  check "DEVKIT-160: el rechazo no crea ninguna rama" 0 \
    "$(git -C "$tb_dir/ws" ls-remote --heads origin 2>/dev/null | grep -c 'DEVKIT-9299')"
  printf '%s\n' '/.claude/' '*.local' '.devkit/costos.log' '.devkit/pr-body.md' '.devkit/review-*.md' \
    >"$tb_dir/ws/.gitignore"
  git -C "$tb_dir/ws" add AGENTS.md CLAUDE.md .gitignore .devkit/devkit.toml .devkit/verify.sh
  git -C "$tb_dir/ws" commit -q -m "chore(DEVKIT-0): registrar proyecto" --no-gpg-sign
  git -C "$tb_dir/ws" push -q origin main
  check "DEVKIT-160: tras el commit de registro, el workspace queda limpio" "" \
    "$(git -C "$tb_dir/ws" status --porcelain --untracked-files=all)"
  printf '{"id":"pagina-9300","estado":"Lista","tipo":"feature","titulo":"Primera card tras el registro"}' \
    >"$tb_dir/ronda/card-DEVKIT-9300.json"
  env "${tb_env[@]}" bash "$HERE/devkit-run.sh" task-start DEVKIT-9300 >/dev/null 2>&1
  espera=0
  while [ ! -s "$tb_dir/run/task-start-11.log" ] && [ "$espera" -lt 40 ]; do sleep 0.1; espera=$((espera + 1)); done
  check "DEVKIT-160: task-begin.sh acepta la primera card tras el registro (crea y sube su rama)" 1 \
    "$(git -C "$tb_dir/ws" ls-remote --heads origin 2>/dev/null | grep -c 'feat/DEVKIT-9300-primera-card-tras-registro')"

  # DEVKIT-218: la rama de una reanudación se creó (DEVKIT-9301) pero se
  # bloqueó sin escribir ningún commit propio, mientras tanto main avanzó con
  # un merge ajeno (DEVKIT-9302). Reanudar debe acercar la rama vacía a ese
  # origin/main nuevo, no dejarla en el main del día en que se creó. Llama a
  # task-begin.sh directo (no a través de devkit-run.sh) para leer su
  # volcado sin depender del doble de `claude`, que no lo reproduce.
  git -C "$tb_dir/ws" switch -q main
  git -C "$tb_dir/ws" switch -q -c feat/DEVKIT-9301-rama-vacia
  git -C "$tb_dir/ws" push -q -u origin feat/DEVKIT-9301-rama-vacia
  git -C "$tb_dir/ws" switch -q main
  git -C "$tb_dir/ws" commit -q --allow-empty -m "chore(DEVKIT-9302): merge ajeno mientras DEVKIT-9301 estaba bloqueada" --no-gpg-sign
  git -C "$tb_dir/ws" push -q origin main
  sha_main_nuevo=$(git -C "$tb_dir/ws" rev-parse --short origin/main)
  git -C "$tb_dir/ws" switch -q feat/DEVKIT-9301-rama-vacia
  printf '{"id":"pagina-9301","estado":"En progreso","rama":"https://github.com/o/r/tree/feat/DEVKIT-9301-rama-vacia"}' \
    >"$tb_dir/ronda/card-DEVKIT-9301.json"
  salida_rama_vacia=$(DEVKIT_WS="$tb_dir/ws" DEVKIT_NOTION_BIN="$tb_dir/notion-doble" \
    DEVKIT_RUN_BIN="$tb_dir/otros-agentes-libre" bash "$HERE/task-begin.sh" DEVKIT-9301 2>&1)
  check "DEVKIT-218: reanudar una rama vacía la mueve a origin/main (HEAD igual)" \
    "$(git -C "$tb_dir/ws" rev-parse origin/main)" "$(git -C "$tb_dir/ws" rev-parse HEAD)"
  check "DEVKIT-218: la rama en origin también queda sobre el origin/main nuevo" \
    "$(git -C "$tb_dir/ws" rev-parse origin/main)" \
    "$(git -C "$tb_dir/ws" ls-remote origin feat/DEVKIT-9301-rama-vacia 2>/dev/null | cut -f1)"
  check "DEVKIT-218: el volcado avisa que la rama estaba vacía y a qué sha se movió" 1 \
    "$(printf '%s' "$salida_rama_vacia" | grep -c "rama vacía, movida a origin/main $sha_main_nuevo")"

  # DEVKIT-218 (revisión, H1): la rama local puede haber quedado atrás de
  # origin/<rama> -sin upstream configurado, el pull --ff-only de arriba
  # falla en silencio- aunque cuente 0 contra origin/main, como una rama
  # vacía de verdad. Si origin/<rama> sí tiene commits propios de otra
  # sesión, reanudar no debe confundir una cosa con la otra ni perderlos
  # con el force push.
  git -C "$tb_dir/ws" switch -q main
  git -C "$tb_dir/ws" switch -q -c feat/DEVKIT-9305-local-atras-de-origin
  sha_base_9305=$(git -C "$tb_dir/ws" rev-parse HEAD)
  git -C "$tb_dir/ws" push -q origin feat/DEVKIT-9305-local-atras-de-origin
  git -C "$tb_dir/ws" commit -q --allow-empty -m "feat(DEVKIT-9305): avance real de otra sesión X" --no-gpg-sign
  git -C "$tb_dir/ws" commit -q --allow-empty -m "feat(DEVKIT-9305): avance real de otra sesión Y" --no-gpg-sign
  sha_origin_rama_9305=$(git -C "$tb_dir/ws" rev-parse HEAD)
  git -C "$tb_dir/ws" push -q origin feat/DEVKIT-9305-local-atras-de-origin
  git -C "$tb_dir/ws" reset -q --hard "$sha_base_9305"
  git -C "$tb_dir/ws" switch -q main
  git -C "$tb_dir/ws" commit -q --allow-empty -m "chore(DEVKIT-9306): otro merge ajeno mientras DEVKIT-9305 estaba atrás" --no-gpg-sign
  git -C "$tb_dir/ws" push -q origin main
  git -C "$tb_dir/ws" switch -q feat/DEVKIT-9305-local-atras-de-origin
  printf '{"id":"pagina-9305","estado":"En progreso","rama":"https://github.com/o/r/tree/feat/DEVKIT-9305-local-atras-de-origin"}' \
    >"$tb_dir/ronda/card-DEVKIT-9305.json"
  DEVKIT_WS="$tb_dir/ws" DEVKIT_NOTION_BIN="$tb_dir/notion-doble" \
    DEVKIT_RUN_BIN="$tb_dir/otros-agentes-libre" bash "$HERE/task-begin.sh" DEVKIT-9305 >/dev/null 2>&1
  check "DEVKIT-218 (H1): rama local atrás de origin/<rama> no se toca, aunque cuente 0 contra origin/main" \
    "$sha_base_9305" "$(git -C "$tb_dir/ws" rev-parse HEAD)"
  check "DEVKIT-218 (H1): origin/<rama> conserva los commits que la local no vio" \
    "$sha_origin_rama_9305" \
    "$(git -C "$tb_dir/ws" ls-remote origin feat/DEVKIT-9305-local-atras-de-origin 2>/dev/null | cut -f1)"

  # DEVKIT-218 (revisión, H3): si la rama ya es igual a origin/main, no hay
  # nada que mover -el reset y el force push serían un no-op, y la nota
  # "movida a origin/main" mentiría sobre lo que pasó.
  git -C "$tb_dir/ws" switch -q main
  git -C "$tb_dir/ws" switch -q -c feat/DEVKIT-9307-rama-igual-a-main
  git -C "$tb_dir/ws" push -q -u origin feat/DEVKIT-9307-rama-igual-a-main
  sha_9307=$(git -C "$tb_dir/ws" rev-parse HEAD)
  printf '{"id":"pagina-9307","estado":"En progreso","rama":"https://github.com/o/r/tree/feat/DEVKIT-9307-rama-igual-a-main"}' \
    >"$tb_dir/ronda/card-DEVKIT-9307.json"
  salida_9307=$(DEVKIT_WS="$tb_dir/ws" DEVKIT_NOTION_BIN="$tb_dir/notion-doble" \
    DEVKIT_RUN_BIN="$tb_dir/otros-agentes-libre" bash "$HERE/task-begin.sh" DEVKIT-9307 2>&1)
  check "DEVKIT-218 (H3): una rama ya igual a origin/main no se toca" \
    "$sha_9307" "$(git -C "$tb_dir/ws" rev-parse HEAD)"
  check "DEVKIT-218 (H3): el volcado no avisa un movimiento que no ocurrió" 0 \
    "$(printf '%s' "$salida_9307" | grep -c "rama vacía, movida a origin/main")"

  # Caso contrario: la rama sí tiene un commit propio, no se toca aunque
  # origin/main avance -sigue siendo el agente quien decide si mezcla main.
  git -C "$tb_dir/ws" switch -q main
  git -C "$tb_dir/ws" switch -q -c feat/DEVKIT-9303-rama-con-commit
  git -C "$tb_dir/ws" commit -q --allow-empty -m "feat(DEVKIT-9303): avance propio" --no-gpg-sign
  git -C "$tb_dir/ws" push -q -u origin feat/DEVKIT-9303-rama-con-commit
  sha_propio=$(git -C "$tb_dir/ws" rev-parse HEAD)
  git -C "$tb_dir/ws" switch -q main
  git -C "$tb_dir/ws" commit -q --allow-empty -m "chore(DEVKIT-9304): otro merge ajeno" --no-gpg-sign
  git -C "$tb_dir/ws" push -q origin main
  git -C "$tb_dir/ws" switch -q feat/DEVKIT-9303-rama-con-commit
  printf '{"id":"pagina-9303","estado":"En progreso","rama":"https://github.com/o/r/tree/feat/DEVKIT-9303-rama-con-commit"}' \
    >"$tb_dir/ronda/card-DEVKIT-9303.json"
  DEVKIT_WS="$tb_dir/ws" DEVKIT_NOTION_BIN="$tb_dir/notion-doble" \
    DEVKIT_RUN_BIN="$tb_dir/otros-agentes-libre" bash "$HERE/task-begin.sh" DEVKIT-9303 >/dev/null 2>&1
  check "DEVKIT-218: una rama con commit propio no se toca, aunque main haya avanzado" \
    "$sha_propio" "$(git -C "$tb_dir/ws" rev-parse HEAD)"

  rm -rf "$tb_dir"

  # `devkit-run task-block` y `devkit-run task-close` delegan en el script
  # bash, en primer plano y con los argumentos tal cual (DEVKIT-55).
  rm -f "$tmp/bloqueo.args"
  DEVKIT_TASK_BLOCK_BIN="$bloqueo" bash "$HERE/devkit-run.sh" task-block DEVKIT-3 falta el token >/dev/null 2>&1
  check "devkit-run task-block delega en el script bash" 'DEVKIT-3|falta|el|token|' \
    "$(cat "$tmp/bloqueo.args" 2>/dev/null)"
  # Un watch.sh viejo pide las skills retiradas por --sync: van a los scripts
  # y no llegan a `claude`.
  rm -f "$tmp/bloqueo.args"
  DEVKIT_CLAUDE_BIN=/bin/false DEVKIT_TASK_BLOCK_BIN="$bloqueo" \
    bash "$HERE/devkit-run.sh" --sync '/task-block DEVKIT-3 tres ciclos sin OK' >/dev/null 2>&1
  check "--sync /task-block (watch.sh viejo) va al script" 'DEVKIT-3|tres ciclos sin OK|' \
    "$(cat "$tmp/bloqueo.args" 2>/dev/null)"
  rm -f "$tmp/bloqueo.args"
  DEVKIT_CLAUDE_BIN=/bin/false DEVKIT_TASK_CLOSE_BIN="$bloqueo" \
    bash "$HERE/devkit-run.sh" --sync '/task-close DEVKIT-3 https://github.com/o/r/pull/9' >/dev/null 2>&1
  check "--sync /task-close (watch.sh viejo) va al script" 'DEVKIT-3|https://github.com/o/r/pull/9|' \
    "$(cat "$tmp/bloqueo.args" 2>/dev/null)"

  # --- Marcador devkit-block en task-block.sh real (DEVKIT-246) -------------
  # task-block.sh es la única implementación del marcador que decide() de
  # watch.sh lee sin consultar Notion: cualquier bloqueo con PR -no solo el de
  # tres ciclos de block_pr- debe dejarlo. Se corre el script real (no un
  # doble) contra un `gh` y un notion.sh de mentira.
  local bloq="$tmp/bloqueo246"
  mkdir -p "$bloq/bin" "$bloq/notion" "$bloq/gh" "$bloq/run"
  cat >"$bloq/bin/gh" <<'FIN'
#!/usr/bin/env bash
d="$BLOQ246_GH"
case "$1 $2" in
  "pr view")
    case "$3" in
      *pull/41) cat "$d/pr-41.json" 2>/dev/null ;;
      *pull/50) cat "$d/pr-50.json" 2>/dev/null ;;
      *pull/70) cat "$d/pr-70.json" 2>/dev/null ;;
      feat/DEVKIT-50-dominio) cat "$d/pr-view-rama.json" 2>/dev/null ;;
      *) exit 1 ;;
    esac ;;
  "pr comment") printf '%s\n' "$*" >>"$d/comentarios" ;;
  *) exit 1 ;;
esac
FIN
  chmod +x "$bloq/bin/gh"
  cat >"$bloq/notion.sh" <<'FIN'
#!/usr/bin/env bash
d="$BLOQ246_N"
printf '%s\n' "$*" >>"$d/llamadas"
case "$1" in
  card) cat "$d/card-$2.json" 2>/dev/null || exit 1 ;;
  set|comentar) ;;
  *) exit 64 ;;
esac
FIN
  chmod +x "$bloq/notion.sh"
  # DEVKIT_GH_BIN=gh (no el valor por defecto de la función): un `export`
  # de un caso muy anterior de esta misma autoprueba (línea ~4057, sin
  # `unset`) deja `DEVKIT_GH_BIN` apuntando a un doble ajeno para el resto de
  # `run_tests`; sin pisarlo aquí, task-block.sh lo heredaría en vez de
  # resolver "gh" contra el doble de este bloque por PATH.
  local bloq_env=(BLOQ246_GH="$bloq/gh" BLOQ246_N="$bloq/notion" PATH="$bloq/bin:$PATH"
                   DEVKIT_GH_BIN=gh DEVKIT_NOTION_BIN="$bloq/notion.sh" DEVKIT_RUN_DIR="$bloq/run" \
                   DEVKIT_WS="$bloq/ws-sin-git")

  # A. La card ya trae la propiedad PR: task-block.sh la usa directo.
  printf '{"id":"card-a","estado":"En progreso","pr":"https://github.com/o/r/pull/41"}' \
    >"$bloq/notion/card-DEVKIT-40.json"
  jq -nc '{number: 41, headRefOid: "f1", comments: [], state: "OPEN"}' >"$bloq/gh/pr-41.json"
  env "${bloq_env[@]}" bash "$HERE/task-block.sh" DEVKIT-40 "necesita aprobación humana" >/dev/null 2>&1
  check "marcador: publicado con la URL de la propiedad PR" 1 \
    "$(grep -c 'devkit-block sha=f1' "$bloq/gh/comentarios")"

  # Repetir sobre el mismo head (el PR real ya tendría el comentario entre sus
  # comments; el doble de `gh` no lo refleja solo) no repite el marcador.
  jq '.comments += [{"body": "<!-- devkit-block sha=f1 -->\nya bloqueado"}]' "$bloq/gh/pr-41.json" \
    >"$bloq/gh/pr-41-2.json" && mv "$bloq/gh/pr-41-2.json" "$bloq/gh/pr-41.json"
  : >"$bloq/gh/comentarios"
  env "${bloq_env[@]}" bash "$HERE/task-block.sh" DEVKIT-40 "otro motivo, mismo head" >/dev/null 2>&1
  check "marcador: idempotente contra el head vigente" 0 \
    "$(wc -l <"$bloq/gh/comentarios" | tr -d ' ')"

  # B. Sin propiedad PR: task-block.sh la busca con `gh pr view` de la rama
  # actual, solo si coincide con la Clave que bloquea.
  printf '{"id":"card-b","estado":"En progreso","pr":""}' >"$bloq/notion/card-DEVKIT-50.json"
  jq -nc '{url: "https://github.com/o/r/pull/50"}' >"$bloq/gh/pr-view-rama.json"
  jq -nc '{number: 50, headRefOid: "a9", comments: [], state: "OPEN"}' >"$bloq/gh/pr-50.json"
  rm -rf "$bloq/ws-rama"
  git init -q "$bloq/ws-rama"
  git -C "$bloq/ws-rama" commit -q --allow-empty -m init --no-gpg-sign
  git -C "$bloq/ws-rama" checkout -q -b feat/DEVKIT-50-dominio
  : >"$bloq/gh/comentarios"
  env "${bloq_env[@]}" DEVKIT_WS="$bloq/ws-rama" \
    bash "$HERE/task-block.sh" DEVKIT-50 "dominio bloqueado" >/dev/null 2>&1
  check "marcador: sin propiedad PR, la busca en la rama actual" 1 \
    "$(grep -c 'devkit-block sha=a9' "$bloq/gh/comentarios")"

  # C. Sin PR (ni propiedad, ni rama con PR): se comporta como antes de
  # DEVKIT-246, solo Notion.
  printf '{"id":"card-c","estado":"En progreso","pr":""}' >"$bloq/notion/card-DEVKIT-60.json"
  : >"$bloq/gh/comentarios"
  env "${bloq_env[@]}" bash "$HERE/task-block.sh" DEVKIT-60 "sin PR todavía" >/dev/null 2>&1
  check "marcador: sin PR, no publica nada y bloquea igual en Notion" "0 1" \
    "$(wc -l <"$bloq/gh/comentarios" | tr -d ' ') $(grep -c '^set card-c Estado=Bloqueada$' "$bloq/notion/llamadas")"

  # D. PR cerrado sin merge (H3 de pr-review #133): no publica el marcador,
  # nadie lo va a leer.
  printf '{"id":"card-d","estado":"En progreso","pr":"https://github.com/o/r/pull/70"}' \
    >"$bloq/notion/card-DEVKIT-70.json"
  jq -nc '{number: 70, headRefOid: "c3", comments: [], state: "CLOSED"}' >"$bloq/gh/pr-70.json"
  : >"$bloq/gh/comentarios"
  env "${bloq_env[@]}" bash "$HERE/task-block.sh" DEVKIT-70 "PR ya cerrado" >/dev/null 2>&1
  check "marcador: PR cerrado, no publica nada" 0 \
    "$(wc -l <"$bloq/gh/comentarios" | tr -d ' ')"

  # Modelo vacío (DEVKIT-55): con una lista `frontera` vacía no hay modelo que
  # resolver. Antes se lanzaba `claude --model ""` y moría con un 400; ahora no
  # se lanza, sale con 65 y deja la alarma.
  printf 'frontera = []\nimplementacion.model_index = 1\nimplementacion.effort = "high"\n' >"$tmp/roles-vacio.toml"
  : >"$tmp/run/watch.log"
  DEVKIT_CLAUDE_BIN="$doble" DEVKIT_RUN_DIR="$tmp/run" DEVKIT_WS="$tmp" \
    DEVKIT_ROLES_FILE="$tmp/roles-vacio.toml" DEVKIT_FRONTERA_CACHE_DIR="$tmp/run/frontera-vacio" \
    bash "$HERE/devkit-run.sh" task-start DEVKIT-3 >/dev/null 2>&1; rc=$?
  check "modelo vacío: no lanza y sale con 65" 65 "$rc"
  check "modelo vacío: deja la alarma en watch.log" 'ALARMA: modelo vacío' \
    "$(grep -oE 'ALARMA: modelo vacío' "$tmp/run/watch.log" | head -1)"
  DEVKIT_CLAUDE_BIN="$doble" DEVKIT_RUN_DIR="$tmp/run" DEVKIT_WS="$tmp" \
    bash "$HERE/devkit-run.sh" --worker '/task-start DEVKIT-3' "$tmp/run/vacio.log" "" high 40 >/dev/null 2>&1; rc=$?
  check "modelo vacío en --worker: tampoco lanza" "65 no" \
    "$rc $([ -s "$tmp/run/vacio.log" ] && echo si || echo no)"

  # El `claude -p` recibe DEVKIT_SCRIPTS_DIR y DEVKIT_RUN_DIR del lanzador
  # (Ampliación de DEVKIT-55): sin la variable en el entorno, o con la copia
  # vieja de la imagen, una skill que invoca otro script por ruta debe llegar
  # al de este mismo directorio (el del workspace, en modo dev).
  local espejo
  espejo="$tmp/claude-espejo"
  cat >"$espejo" <<'FIN'
#!/usr/bin/env bash
printf '{"result":"%s %s","total_cost_usd":0,"num_turns":1}\n' "$DEVKIT_SCRIPTS_DIR" "$DEVKIT_RUN_DIR"
FIN
  chmod +x "$espejo"
  env -u DEVKIT_SCRIPTS_DIR DEVKIT_CLAUDE_BIN="$espejo" DEVKIT_RUN_DIR="$tmp/run" DEVKIT_WS="$tmp" \
    bash "$HERE/devkit-run.sh" --worker '/task-start DEVKIT-3' "$tmp/run/espejo-1.log" modelo-x high 40 >/dev/null 2>&1
  check "worker sin la variable exporta DEVKIT_SCRIPTS_DIR y DEVKIT_RUN_DIR" "$HERE $tmp/run" \
    "$(jq -r .result "$tmp/run/espejo-1.log" 2>/dev/null)"
  DEVKIT_SCRIPTS_DIR=/opt/devkit/scripts DEVKIT_CLAUDE_BIN="$espejo" DEVKIT_RUN_DIR="$tmp/run" DEVKIT_WS="$tmp" \
    bash "$HERE/devkit-run.sh" --worker '/task-start DEVKIT-3' "$tmp/run/espejo-2.log" modelo-x high 40 >/dev/null 2>&1
  check "worker con la copia de la imagen en el entorno usa la suya" "$HERE $tmp/run" \
    "$(jq -r .result "$tmp/run/espejo-2.log" 2>/dev/null)"
  # --worker corre el `claude -p` con el candado tomado: debe avisarlo con
  # DEVKIT_LOCK_HELD=1, o task-block.sh no guarda el wip (DEVKIT-55, H2).
  local espejo_candado
  espejo_candado="$tmp/claude-espejo-candado"
  cat >"$espejo_candado" <<'FIN'
#!/usr/bin/env bash
printf '{"result":"candado=%s","total_cost_usd":0,"num_turns":1}\n' "${DEVKIT_LOCK_HELD:-no}"
FIN
  chmod +x "$espejo_candado"
  env -u DEVKIT_LOCK_HELD DEVKIT_CLAUDE_BIN="$espejo_candado" DEVKIT_RUN_DIR="$tmp/run" DEVKIT_WS="$tmp" \
    bash "$HERE/devkit-run.sh" --worker '/task-start DEVKIT-3' "$tmp/run/espejo-candado.log" modelo-x high 40 >/dev/null 2>&1
  check "worker exporta DEVKIT_LOCK_HELD=1 al claude -p" "candado=1" \
    "$(jq -r .result "$tmp/run/espejo-candado.log" 2>/dev/null)"

  # DEVKIT_MODEL y DEVKIT_EFFORT llegan al `claude -p` con lo que se lanzó de
  # verdad (DEVKIT-58), no con lo que traiga el entorno del lanzador: un
  # task-document lanzado desde un task-start en opus no hereda su modelo.
  local espejo_modelo
  espejo_modelo="$tmp/claude-espejo-modelo"
  cat >"$espejo_modelo" <<'FIN'
#!/usr/bin/env bash
printf '{"result":"%s %s","total_cost_usd":0,"num_turns":1}\n' "${DEVKIT_MODEL:-vacío}" "${DEVKIT_EFFORT:-vacío}"
FIN
  chmod +x "$espejo_modelo"
  DEVKIT_MODEL=heredado DEVKIT_EFFORT=heredado DEVKIT_CLAUDE_BIN="$espejo_modelo" DEVKIT_RUN_DIR="$tmp/run" DEVKIT_WS="$tmp" \
    bash "$HERE/devkit-run.sh" --worker '/task-start DEVKIT-3' "$tmp/run/espejo-modelo.log" modelo-x max 40 >/dev/null 2>&1
  check "worker exporta DEVKIT_MODEL y DEVKIT_EFFORT resueltos" "modelo-x max" \
    "$(jq -r .result "$tmp/run/espejo-modelo.log" 2>/dev/null)"
  check "--sync exporta DEVKIT_MODEL y DEVKIT_EFFORT del rol" '{"result":"modelo-barato low","total_cost_usd":0,"num_turns":1}' \
    "$(env -u DEVKIT_MODELO_FORZADO DEVKIT_MODEL=heredado DEVKIT_CLAUDE_BIN="$espejo_modelo" DEVKIT_RUN_DIR="$tmp/run" DEVKIT_WS="$tmp" \
       DEVKIT_ROLES_FILE="$tmp/roles.toml" DEVKIT_FRONTERA_CACHE_DIR="$tmp/run/frontera-modelo" \
       bash "$HERE/devkit-run.sh" --sync '/task-fix DEVKIT-3' 2>/dev/null | tail -1)"
  check "--sync con modelo forzado exporta el forzado" '{"result":"modelo-forzado low","total_cost_usd":0,"num_turns":1}' \
    "$(DEVKIT_MODELO_FORZADO=modelo-forzado DEVKIT_CLAUDE_BIN="$espejo_modelo" DEVKIT_RUN_DIR="$tmp/run" DEVKIT_WS="$tmp" \
       DEVKIT_ROLES_FILE="$tmp/roles.toml" DEVKIT_FRONTERA_CACHE_DIR="$tmp/run/frontera-modelo" \
       bash "$HERE/devkit-run.sh" --sync '/task-fix DEVKIT-3' 2>/dev/null | tail -1)"

  # DEVKIT_SKILL llega al `claude -p` con el nombre de la skill lanzada
  # (DEVKIT-91): lo necesita `hook-stop.sh` para saber si corre dentro de un
  # task-start o un task-fix.
  local espejo_skill
  espejo_skill="$tmp/claude-espejo-skill"
  cat >"$espejo_skill" <<'FIN'
#!/usr/bin/env bash
printf '{"result":"%s","total_cost_usd":0,"num_turns":1}\n' "${DEVKIT_SKILL:-vacío}"
FIN
  chmod +x "$espejo_skill"
  DEVKIT_CLAUDE_BIN="$espejo_skill" DEVKIT_RUN_DIR="$tmp/run" DEVKIT_WS="$tmp" \
    bash "$HERE/devkit-run.sh" --worker '/task-fix DEVKIT-3' "$tmp/run/espejo-skill.log" modelo-x high 40 >/dev/null 2>&1
  check "worker exporta DEVKIT_SKILL con el nombre de la skill lanzada" "task-fix" \
    "$(jq -r .result "$tmp/run/espejo-skill.log" 2>/dev/null)"

  # DEVKIT-644: la Clave del lanzamiento llega igual, y es la de la primera
  # línea del prompt: ni la que nombre un comentario después, ni la heredada.
  local espejo_clave
  espejo_clave="$tmp/claude-espejo-clave"
  cat >"$espejo_clave" <<'FIN'
#!/usr/bin/env bash
printf '{"result":"%s","total_cost_usd":0,"num_turns":1}\n' "${DEVKIT_CLAVE:-vacío}"
FIN
  chmod +x "$espejo_clave"
  DEVKIT_CLAVE=DEVKIT-9 DEVKIT_CLAUDE_BIN="$espejo_clave" DEVKIT_RUN_DIR="$tmp/run" DEVKIT_WS="$tmp" \
    bash "$HERE/devkit-run.sh" --worker $'/task-fix DEVKIT-3 igual que en DEVKIT-4\nver DEVKIT-5' \
    "$tmp/run/espejo-clave.log" modelo-x high 40 >/dev/null 2>&1
  check "worker exporta DEVKIT_CLAVE con la card del lanzamiento" "DEVKIT-3" \
    "$(jq -r .result "$tmp/run/espejo-clave.log" 2>/dev/null)"
  DEVKIT_CLAVE=DEVKIT-9 DEVKIT_CLAUDE_BIN="$espejo_clave" DEVKIT_RUN_DIR="$tmp/run" DEVKIT_WS="$tmp" \
    bash "$HERE/devkit-run.sh" --worker $'/task-fix sin card\nver DEVKIT-5' \
    "$tmp/run/espejo-sin-clave.log" modelo-x high 40 >/dev/null 2>&1
  check "worker sin Clave en el prompt no hereda DEVKIT_CLAVE" "vacío" \
    "$(jq -r .result "$tmp/run/espejo-sin-clave.log" 2>/dev/null)"

  # H1 de pr-review (DEVKIT-65): DEVKIT_LANZADOR=watch, que watch.sh fija al
  # llamar a --sync para que task-fix sepa que lo lanzó el bucle y no firme
  # manual=1, debe llegar al `claude -p` hijo pese a ENV_LIMPIO=1 y su lista
  # blanca de `env -i` (no está en ENV_HEREDABLE: la copia run_claude aparte).
  local espejo_lanzador
  espejo_lanzador="$tmp/claude-espejo-lanzador"
  cat >"$espejo_lanzador" <<'FIN'
#!/usr/bin/env bash
printf '{"result":"%s","total_cost_usd":0,"num_turns":1}\n' "${DEVKIT_LANZADOR:-vacío}"
FIN
  chmod +x "$espejo_lanzador"
  check "--sync con DEVKIT_LANZADOR=watch lo pasa al claude -p pese a env -i" '{"result":"watch","total_cost_usd":0,"num_turns":1}' \
    "$(DEVKIT_LANZADOR=watch DEVKIT_ENV_LIMPIO=1 DEVKIT_CLAUDE_BIN="$espejo_lanzador" DEVKIT_RUN_DIR="$tmp/run" DEVKIT_WS="$tmp" \
       DEVKIT_ROLES_FILE="$tmp/roles.toml" DEVKIT_FRONTERA_CACHE_DIR="$tmp/run/frontera-lanzador" \
       bash "$HERE/devkit-run.sh" --sync '/task-fix DEVKIT-3' 2>/dev/null | tail -1)"

  # DEVKIT-65: hipótesis no confirmada (ver el comentario de ENV_HEREDABLE
  # más arriba, H4 de pr-review) de que un `claude -p` lanzado por otro
  # (`epic-plan` corriendo dentro de un `claude -p`) hereda del padre las
  # marcas de sesión anidada (CLAUDECODE, CLAUDE_CODE_ENTRYPOINT, ...), que le
  # cambiarían a la CLI hija el nombre con el que monta el conector de Notion
  # y romperían `--allowedTools`. Confirmada o no, `run_claude` arranca con
  # `env -i` y la lista blanca de ENV_HEREDABLE como medida defensiva: aunque
  # el padre las meta, no llegan.
  local espejo_anidado
  espejo_anidado="$tmp/claude-espejo-anidado"
  cat >"$espejo_anidado" <<'FIN'
#!/usr/bin/env bash
printf '{"result":"CLAUDECODE=%s ENTRYPOINT=%s","total_cost_usd":0,"num_turns":1}\n' \
  "${CLAUDECODE:-ausente}" "${CLAUDE_CODE_ENTRYPOINT:-ausente}"
FIN
  chmod +x "$espejo_anidado"
  CLAUDECODE=1 CLAUDE_CODE_ENTRYPOINT=sdk-cli CLAUDE_CODE_CHILD_SESSION=1 \
    DEVKIT_CLAUDE_BIN="$espejo_anidado" DEVKIT_RUN_DIR="$tmp/run" DEVKIT_WS="$tmp" \
    bash "$HERE/devkit-run.sh" --worker '/task-start DEVKIT-3' "$tmp/run/espejo-anidado.log" modelo-x high 40 >/dev/null 2>&1
  check "el claude -p hijo no hereda las marcas de sesión anidada del padre" 'CLAUDECODE=ausente ENTRYPOINT=ausente' \
    "$(jq -r .result "$tmp/run/espejo-anidado.log" 2>/dev/null)"

  # Ampliación de DEVKIT-65: `--allowedTools` trae los dos nombres con los
  # que la CLI puede montar el conector de Notion (el de la shell/bash y el
  # visto dentro de un agente anidado), por si vuelve a cambiar con una
  # versión de la CLI.
  local espejo_argv
  espejo_argv="$tmp/claude-espejo-argv"
  cat >"$espejo_argv" <<'FIN'
#!/usr/bin/env bash
printf '%s\n' "$*"
FIN
  chmod +x "$espejo_argv"
  DEVKIT_CLAUDE_BIN="$espejo_argv" DEVKIT_RUN_DIR="$tmp/run" DEVKIT_WS="$tmp" \
    bash "$HERE/devkit-run.sh" --worker '/task-start DEVKIT-3' "$tmp/run/espejo-argv.log" modelo-x high 40 >/dev/null 2>&1
  check "--allowedTools trae los dos nombres del conector de Notion" 2 \
    "$(grep -oE 'mcp__plugin_Notion_notion|mcp__claude_ai_Notion' "$tmp/run/espejo-argv.log" | sort -u | wc -l | tr -d ' ')"

  # DEVKIT-65: antes de lanzar de verdad, `run_claude` prueba con
  # `claude mcp list` que Notion está conectada en el entorno del hijo (el
  # mismo que va a usar, no el de quien llama). Conectada, todo sigue igual.
  local notion_ok
  notion_ok="$tmp/claude-notion-ok"
  cat >"$notion_ok" <<'FIN'
#!/usr/bin/env bash
if [ "$1 $2" = "mcp list" ]; then
  printf 'plugin:Notion:notion: https://mcp.notion.com/mcp (HTTP) - Connected\n'
  exit 0
fi
printf '{"result":"listo","total_cost_usd":0.01,"num_turns":1}\n'
FIN
  chmod +x "$notion_ok"
  DEVKIT_NOTION_CHECK=1 DEVKIT_CLAUDE_BIN="$notion_ok" DEVKIT_RUN_DIR="$tmp/run" DEVKIT_WS="$tmp" \
    bash "$HERE/devkit-run.sh" --worker '/task-start DEVKIT-3' "$tmp/run/notion-ok.log" modelo-x high 40 >/dev/null 2>&1
  check "Notion conectada: el lanzamiento sigue normal" 'listo' \
    "$(jq -r .result "$tmp/run/notion-ok.log" 2>/dev/null)"

  # --worker deja transcripción del claude -p real, igual que el bucle
  # (DEVKIT-102, H2): antes solo watch.sh la guardaba (dentro de run_skill),
  # así que un lanzamiento manual (`devkit-run task-fix 68`) o uno hecho por
  # task-start/task-close/epic-plan (que también usan --worker) no dejaba
  # nada que diagnosticar.
  local trans2_dir trans2_slug trans2_doble
  trans2_dir=$(mktemp -d "$tmp/trans2.XXXXXX")
  trans2_slug=$(printf '%s' "$trans2_dir" | tr '/' '-')
  mkdir -p "$trans2_dir/proyectos/$trans2_slug" "$trans2_dir/run"
  cat >"$trans2_dir/proyectos/$trans2_slug/22222222-2222-2222-2222-222222222222.jsonl" <<'FIN'
{"type":"user","message":{"role":"user","content":"/task-fix DEVKIT-94"}}
{"type":"assistant","message":{"role":"assistant","content":"trabajando"}}
FIN
  trans2_doble="$tmp/claude-worker-transcripcion"
  cat >"$trans2_doble" <<'FIN'
#!/usr/bin/env bash
printf '{"result":"listo","total_cost_usd":0.02,"num_turns":3,"session_id":"22222222-2222-2222-2222-222222222222"}\n'
FIN
  chmod +x "$trans2_doble"
  DEVKIT_CLAUDE_BIN="$trans2_doble" DEVKIT_RUN_DIR="$trans2_dir/run" DEVKIT_WS="$trans2_dir" \
    DEVKIT_CLAUDE_PROJECTS_DIR="$trans2_dir/proyectos" \
    bash "$HERE/devkit-run.sh" --worker '/task-fix DEVKIT-94' "$trans2_dir/run/task-fix-1.log" modelo-x high 40 >/dev/null 2>&1
  check "--worker deja transcripción, sin pasar por watch.sh (rc)" 1 \
    "$([ -f "$trans2_dir/run/task-fix-1-transcript.jsonl" ] && echo 1 || echo 0)"
  check "--worker: la transcripción trae el primer mensaje de usuario" 1 \
    "$(grep -c 'task-fix DEVKIT-94' "$trans2_dir/run/task-fix-1-transcript.jsonl" 2>/dev/null)"

  # --worker escribe el mismo EN_CURSO que `run_skill` en watch.sh (DEVKIT-137,
  # H2 de la revisión sobre el PR #103): antes, el vigilante de modo alto solo
  # veía lo que lanzaba el bucle con `--sync`, y un `--worker` -task-start,
  # task-close, epic-plan o un lanzamiento manual, nacido con `setsid` en su
  # propia sesión- seguía vivo en alto. Un doble retenido deja ver el
  # archivo mientras el `claude -p` sigue corriendo, y su limpieza al terminar.
  local en_curso_dir en_curso_doble en_curso_pid
  en_curso_dir=$(mktemp -d "$tmp/en-curso.XXXXXX")
  mkdir -p "$en_curso_dir/run"
  en_curso_doble="$tmp/claude-en-curso-sleep"
  doble_retenido "$en_curso_doble" <<'FIN'
printf '{"result":"listo","total_cost_usd":0.01,"num_turns":1}\n'
FIN
  DEVKIT_CLAUDE_BIN="$en_curso_doble" DEVKIT_RUN_DIR="$en_curso_dir/run" DEVKIT_WS="$en_curso_dir" \
    bash "$HERE/devkit-run.sh" --worker '/task-fix DEVKIT-137' "$en_curso_dir/run/task-fix-1.log" \
    modelo-x high 40 >/dev/null 2>&1 &
  en_curso_pid=$!
  esperar test -s "$en_curso_doble.vivo"
  esperar test -s "$en_curso_dir/run/en-curso"
  check "--worker escribe EN_CURSO con el nombre y la Clave" "task-fix-1	DEVKIT-137" \
    "$(cat "$en_curso_dir/run/en-curso" 2>/dev/null | cut -f1,2)"
  soltar_doble "$en_curso_doble"
  wait "$en_curso_pid" 2>/dev/null
  check "--worker borra EN_CURSO al terminar" 0 \
    "$([ -e "$en_curso_dir/run/en-curso" ] && echo 1 || echo 0)"

  # Sin Notion conectada (un doble que no entiende `mcp list` se ve igual que
  # un servidor caído), no corre el `claude -p` real y queda la alarma en vez
  # de gastar turnos pidiendo autorizar el conector.
  : >"$tmp/run/watch.log"
  DEVKIT_NOTION_CHECK=1 DEVKIT_CLAUDE_BIN="$doble" DEVKIT_RUN_DIR="$tmp/run" DEVKIT_WS="$tmp" \
    bash "$HERE/devkit-run.sh" --worker '/task-start DEVKIT-9' "$tmp/run/sin-notion.log" modelo-x high 40 >/dev/null 2>&1
  check "sin Notion conectada no corre el claude -p real" "" \
    "$(jq -r .result "$tmp/run/sin-notion.log" 2>/dev/null)"
  check "sin Notion conectada deja la alarma en watch.log" 'ALARMA: sin Notion conectado' \
    "$(grep -oE 'ALARMA: sin Notion conectado' "$tmp/run/watch.log" | head -1)"
  # H5 de pr-review (DEVKIT-65): una sola ALARMA por el evento, no la
  # genérica "terminó con error (rc=67)" de encima.
  check "sin Notion conectada no repite la alarma genérica de error" 0 \
    "$(grep -c 'ALARMA: terminó con error' "$tmp/run/watch.log")"

  # Notion conectada al probar, pero el final del `claude -p` dice lo
  # contrario (DEVKIT-65). H13 de pr-review: solo `permission_denials` con una
  # herramienta de Notion bloquea la card; la frase del agente deja una ALARMA
  # y nada más. `--worker` corre sincrónico, así la prueba no depende de
  # esperas. Imprime "<bloquea si|no> <cuántas ALARMA de texto>".
  caso_notion() {  # caso_notion <nombre de $tmp/result-<nombre>.json>
    local doble_real="$tmp/claude-result-$1"
    cat >"$doble_real" <<'FIN'
#!/usr/bin/env bash
if [ "$1 $2" = "mcp list" ]; then
  printf 'plugin:Notion:notion: https://mcp.notion.com/mcp (HTTP) - Connected\n'
  exit 0
fi
cat "${0/claude-result-/result-}.json"
FIN
    chmod +x "$doble_real"
    rm -f "$tmp/bloqueo.args"
    : >"$tmp/run/watch.log"
    DEVKIT_NOTION_CHECK=1 DEVKIT_CLAUDE_BIN="$doble_real" DEVKIT_RUN_DIR="$tmp/run" DEVKIT_WS="$tmp" \
      DEVKIT_TASK_BLOCK_BIN="$bloqueo" \
      bash "$HERE/devkit-run.sh" --worker '/task-fix DEVKIT-9' "$tmp/run/notion-$1.log" modelo-x high 40 >/dev/null 2>&1
    printf '%s %s' "$([ -e "$tmp/bloqueo.args" ] && echo si || echo no)" \
      "$(grep -c 'ALARMA: el resultado describe falta de acceso a Notion' "$tmp/run/watch.log")"
  }

  # Un `result` con una herramienta de Notion en `permission_denials` bloquea,
  # con su propio motivo (H11), aunque el texto no diga nada.
  cat >"$tmp/result-permission-denials.json" <<'FIN'
{"result":"card sin cambios","permission_denials":[{"tool_name":"mcp__claude_ai_Notion__notion-fetch","tool_use_id":"x","tool_input":{}}],"total_cost_usd":0.01,"num_turns":2}
FIN
  check "permission_denials con mcp__claude_ai_Notion__notion-fetch bloquea la card sin ALARMA de texto" "si 0" \
    "$(caso_notion permission-denials)"
  check "el bloqueo por permission_denials deja su ALARMA en watch.log" 'ALARMA: terminó sin acceso a Notion' \
    "$(grep -oE 'ALARMA: terminó sin acceso a Notion' "$tmp/run/watch.log" | head -1)"
  check "el bloqueo por permission_denials es de DEVKIT-9" 'DEVKIT-9' \
    "$(cut -d'|' -f1 "$tmp/bloqueo.args" 2>/dev/null)"
  check "el motivo del bloqueo dice sin acceso a Notion, no pregunta abierta" 'sin acceso a Notion|' \
    "$(cut -d'|' -f2 "$tmp/bloqueo.args" 2>/dev/null | grep -oE 'sin acceso a Notion|pregunta abierta' | tr '\n' '|')"

  # Las frases con las que la card describe los incidentes: ALARMA, sin
  # bloquear (H9 y H13).
  printf '%s\n' '{"result":"no tengo acceso a Notion en esta sesión"}' >"$tmp/result-no-tengo-acceso.json"
  printf '%s\n' '{"result":"el plugin de Notion no tiene permiso en esta sesión headless"}' >"$tmp/result-sin-permiso.json"
  printf '%s\n' '{"result":"pidió autorizar mcp__claude_ai_Notion__* en permissions.allow"}' >"$tmp/result-otro-nombre.json"
  # H14: las mismas frases como las escribe el agente, con backticks,
  # comillas y otras conjugaciones de "autorizar".
  printf '%s\n' '{"result":"Pedí autorizar `mcp__claude_ai_Notion__*` en `permissions.allow`"}' >"$tmp/result-autorizar-backticks.json"
  printf '%s\n' '{"result":"El plugin `Notion` no tiene permiso en esta sesión headless"}' >"$tmp/result-plugin-backticks.json"
  printf '%s\n' '{"result":"No pude leer la card: \"El plugin de Notion no tiene permiso en esta sesión headless\""}' >"$tmp/result-entre-comillas.json"
  printf '%s\n' '{"result":"Las herramientas mcp__claude_ai_Notion__* no están autorizadas"}' >"$tmp/result-no-estan-autorizadas.json"
  local caso_texto
  for caso_texto in no-tengo-acceso sin-permiso otro-nombre autorizar-backticks plugin-backticks \
    entre-comillas no-estan-autorizadas; do
    check "el result $caso_texto deja ALARMA y no bloquea la card" "no 1" "$(caso_notion "$caso_texto")"
  done

  # H6: un `result` que solo cita un comando bloqueado por pr-guard, sin
  # mencionar Notion, ni bloquea ni alarma.
  printf '%s\n' '{"result":"el comando gh pr merge no autorizado por pr-guard; card en Revisión automática"}' \
    >"$tmp/result-pr-guard.json"
  check "un comando no autorizado por pr-guard no se confunde con sin acceso a Notion" "no 0" \
    "$(caso_notion pr-guard)"

  # H10 y H13: `result` reales de ejecuciones que terminaron bien y describen
  # este mismo mecanismo. Pueden alarmar; nunca bloquean la card.
  cat >"$tmp/result-pr-review-46-7fdb66e.json" <<'FIN'
{"result": "PR 46, veredicto **CAMBIOS**, 3 hallazgos (1 media, 2 baja). Informe publicado sobre el head 7fdb66e; la card DEVKIT-65 sigue en `Revisión automática`.\n\nQué encontré en este segundo ciclo:\n\n- **Los seis hallazgos anteriores quedaron corregidos.** H1 y H2 se confirman en vivo: esta misma sesión la lanzó el `run_claude` de la rama y su entorno ya trae `DEVKIT_LANZADOR=watch`, `DISABLE_AUTOUPDATER` y `MCP_OAUTH_CALLBACK_PORT`. H5 lo reproduje por el camino del lanzador y queda una sola alarma en lugar de tres. Las autopruebas pasan sin fallas: 118 casos en `devkit-run.sh --test` y 114 en `watch-test.sh`.\n- **H9 (media), el motivo del veredicto.** La sonda `claude mcp list` no reproduce el fallo, así que la única red que queda es la expresión sobre el `result`. Tras H6 solo reconoce \"no tengo acceso a Notion\" y \"no tengo/estoy autorizado\". Las frases con las que la card documenta los cuatro incidentes reales (\"el plugin de Notion no tiene permiso en esta sesión headless\", \"autorizar mcp__claude_ai_Notion__* en permissions.allow\") no coinciden. Si el fallo se repite, volvería a ser silencioso. Los logs de los incidentes ya no existen, así que lo contrasté con el texto citado en la card.\n- **H7 y H8 (baja).** Una frase del README sigue describiendo el disparador viejo de H6, y un comentario del caso de prueba afirma como hecho la causa que H4 retiró del resto.\n\nDos criterios quedan `No verificado` y son del humano: la demostración de la causa, que nadie ha logrado reproducir y el PR ya documenta con honestidad como hipótesis, y la prueba real con una Épica lanzada por `epic-plan`. Copia de trabajo y temporales eliminados.", "total_cost_usd": 0.01, "num_turns": 2}
FIN
  cat >"$tmp/result-task-start-1.json" <<'FIN'
{"result": "DEVKIT-65 entregada: PR #46 abierto con auto-merge, card en Revisión automática.\n\n**Resumen del cambio:** `run_claude` en `devkit-run.sh` ahora arma el `claude -p` hijo con `env -i` y una lista blanca de entorno (en vez de heredarlo tal cual), así un `task-start` lanzado por `epic-plan` anidado no arrastra las marcas de sesión anidada del padre (`CLAUDECODE`, etc.). Antes de lanzar, prueba con `claude mcp list` que Notion está conectada; si no, avisa con `ALARMA:` y no lanza. Si el propio resultado dice \"sin acceso a Notion\" pese a que la sonda pasó, bloquea la card. `--allowedTools` y `settings.json` cubren los dos nombres conocidos del conector. Documentado en README y en la entrada de Notion; 115+114 casos de autoprueba en verde, sin regresiones.\n\n**Limitación que dejé anotada en la card y el PR:** no pude correr la prueba real de punta a punta (una Épica completa lanzada por `epic-plan` en el contenedor de producción) porque esta sesión corre en una sandbox de agente en la nube, no en el devkit Docker real con Notion/GitHub conectados. Queda para confirmar quien revise o el humano.", "total_cost_usd": 0.01, "num_turns": 2}
FIN
  cat >"$tmp/result-task-fix-46-ce49aa6.json" <<'FIN'
{"result":"PR #46: corregí los 3 hallazgos (H10, H11, H12), no descarté ninguno. Head nuevo: `61eadf8`.\n\n- **H10:** `devkit-run.sh` ahora decide que el agente se quedó sin acceso a Notion sobre todo por el campo `permission_denials` del `result`. El texto queda de respaldo: \"notion\" y la frase de falta de acceso deben ir en la misma oración. Además, hice algo que el revisor no pidió: antes de buscar, se descarta lo que va entre comillas o backticks. Sin ese paso, los dos `result` reales (`pr-review-46-7fdb66e.log` y `task-start-1.log`) seguirían bloqueando la card, porque citan entre comillas la frase \"sin acceso a Notion\". Probé la detección con los 7 logs reales de `/run/devkit` y ninguno bloquea. Sumé a la autoprueba esos dos `result` reales, que no bloquean, y un caso que sí bloquea por `permission_denials`. También actualicé el README.\n- **H11:** `forzar_task_block` recibe el motivo como tercer argumento. Cuando falta Notion, la card ya no queda bloqueada con el motivo de \"pregunta abierta\". La autoprueba comprueba el motivo en los dos casos.\n- **H12:** agregué al registro de cambios, en \"Sin publicar\", una viñeta sobre este bloqueo automático.\n\nLa autoprueba `devkit-run.sh --test` pasa con 125 casos correctos, y `bash -n` pasa sin errores. Publiqué la respuesta en el PR con el marcador que lee `pr-review`, sin `manual=1` porque me lanzó el bucle. Después avisé al bucle para que revise.\n\nPor error publiqué antes en el PR un comentario de prueba incompleto. Lo borré enseguida y no afecta al ciclo.","total_cost_usd":0.01,"num_turns":2}
FIN
  local caso_real
  for caso_real in pr-review-46-7fdb66e task-start-1 task-fix-46-ce49aa6; do
    check "el result real de $caso_real.log no bloquea la card" no \
      "$(caso_notion "$caso_real" | cut -d' ' -f1)"
  done

  # El alias `devkit-run` de zshrc no existe en el Bash no interactivo con el
  # que corre `claude -p` (DEVKIT-54: epic-plan y task-close quedaron sin
  # lanzar la siguiente hija porque sus SKILL.md invocaban el alias). La
  # ruta explícita por `DEVKIT_SCRIPTS_DIR`, que es como las llaman ahora,
  # debe resolver igual en ese Bash no interactivo y sin el alias cargado.
  check "el alias devkit-run no existe en un bash -c no interactivo" '' \
    "$(bash -c 'type devkit-run' 2>/dev/null)"
  check "la ruta explícita por DEVKIT_SCRIPTS_DIR encuentra el script sin el alias" 'lanzado: /task-start DEVKIT-9' \
    "$(DEVKIT_SCRIPTS_DIR="$HERE" DEVKIT_CLAUDE_BIN="$doble" DEVKIT_RUN_DIR="$tmp/run" DEVKIT_WS="$tmp" \
       DEVKIT_ROLES_FILE="$tmp/roles.toml" DEVKIT_FRONTERA_CACHE_DIR="$tmp/run/frontera" \
       bash -c '"${DEVKIT_SCRIPTS_DIR:-/opt/devkit/scripts}/devkit-run.sh" task-start DEVKIT-9' | head -1)"

  # --modelo/--esfuerzo sin valor deben salir con el mensaje de uso, no
  # colgar el proceso (DEVKIT-50, H3).
  local rc
  timeout 5 bash "$HERE/devkit-run.sh" --modelo >/dev/null 2>&1; rc=$?
  check "--modelo sin valor no cuelga" 64 "$rc"
  timeout 5 bash "$HERE/devkit-run.sh" --esfuerzo >/dev/null 2>&1; rc=$?
  check "--esfuerzo sin valor no cuelga" 64 "$rc"

  # DEVKIT-144: la línea de uso debe distinguir los dos sentidos de --seguir
  # (lanzar y seguir un lanzamiento vs. refrescar un monitor); antes aparecían
  # los dos sin explicación y parecían un error.
  local uso_out
  uso_out="$(bash "$HERE/devkit-run.sh" 2>&1 1>/dev/null)"
  check "uso: explica --seguir del lanzamiento" si \
    "$(printf '%s\n' "$uso_out" | grep -qF 'lanza y se queda mostrando el avance de ESTE lanzamiento' && echo si || echo no)"
  check "uso: explica --seguir del monitor" si \
    "$(printf '%s\n' "$uso_out" | grep -qF 'no lanza nada: es sinónimo del seguimiento por defecto' && echo si || echo no)"

  # .devkit/roles.toml anula la tabla del template (DEVKIT-53, H3): se prioriza
  # sobre la de ../agents y la del template fallback.
  mkdir -p "$tmp/.devkit"
  cat >"$tmp/.devkit/roles.toml" <<'FIN'
frontera = ["anulacion-proyecto"]
revision.model_index = 1
revision.effort = "high"
revision.max_turns = 99
implementacion.model_index = 1
implementacion.effort = "high"
implementacion.max_turns = 99
FIN
  check "ROLES_FILE desde .devkit/roles.toml (pr-review)" "anulacion-proyecto high 99 -" \
    "$(DEVKIT_CLAUDE_BIN="$doble" DEVKIT_WS="$tmp" DEVKIT_FRONTERA_CACHE_DIR="$tmp/frontera-anulacion-1" DEVKIT_WATCH_LOG="$tmp/sonda-watch.log" bash "$HERE/devkit-run.sh" --rol '/pr-review 9')"
  check "ROLES_FILE desde .devkit/roles.toml (task-fix)" "anulacion-proyecto high 99 1" \
    "$(DEVKIT_CLAUDE_BIN="$doble" DEVKIT_WS="$tmp" DEVKIT_FRONTERA_CACHE_DIR="$tmp/frontera-anulacion-2" DEVKIT_WATCH_LOG="$tmp/sonda-watch.log" bash "$HERE/devkit-run.sh" --rol '/task-fix DEVKIT-2')"

  # --- DEVKIT-57: quién lanzó, arranque y --estado ---------------------------
  # Origen por ancestros: el `claude -p /epic-plan` más cercano gana; los
  # lanzadores devkit-run.sh no cuentan; sin claude -p, humano.
  check "origen: claude -p /epic-plan entre los ancestros" epic-plan \
    "$(printf '%s\n' '500 bash -c devkit-run.sh task-start DEVKIT-3' \
         '400 /bin/zsh -c source snapshot; devkit-run task-start DEVKIT-3' \
         '300 claude -p /epic-plan DEVKIT-1 --model fable --effort max' \
         '200 bash /workspace/devkit/scripts/devkit-run.sh --worker /epic-plan DEVKIT-1 x.log fable max 50' \
         | origen_de)"
  check "origen: sin claude -p entre los ancestros es humano" humano \
    "$(printf '%s\n' '500 bash devkit-run.sh task-start DEVKIT-3' '400 -zsh' '1 /sbin/init' | origen_de)"
  check "origen: DEVKIT_ORIGEN declarado manda" task-close \
    "$(DEVKIT_ORIGEN=task-close origen_lanzamiento)"

  # DEVKIT-247, H1: el `claude -p` real de hoy ya no trae "-p /<skill>" en
  # `ps` (el prompt viaja por stdin), así que `origen_de` y `propio_de` deben
  # resolver la skill por `skill_de_entorno`, con un `/proc` de prueba.
  local proc_fake="$tmp/proc-origen"
  mkdir -p "$proc_fake/300" "$proc_fake/301"
  printf 'PATH=/usr/bin\0DEVKIT_SKILL=epic-plan\0DEVKIT_MODEL=fable\0' >"$proc_fake/300/environ"
  printf 'PATH=/usr/bin\0' >"$proc_fake/301/environ"
  check "origen: claude -p --model (formato nuevo) resuelve por el entorno" epic-plan \
    "$(printf '%s\n' \
         '500 bash -c devkit-run.sh task-start DEVKIT-3' \
         '300 claude -p --model fable --effort max --output-format json' \
       | DEVKIT_PROC_DIR="$proc_fake" origen_de)"
  check "origen: formato nuevo sin DEVKIT_SKILL en el entorno es humano" humano \
    "$(printf '%s\n' '301 claude -p --model fable --effort max' \
       | DEVKIT_PROC_DIR="$proc_fake" origen_de)"

  # Siguiente modelo de frontera: el que sigue, y tras el último, el primero.
  check "siguiente modelo tras modelo-barato" modelo-medio \
    "$(CLAUDE_BIN="$doble" ROLES_FILE="$tmp/roles.toml" FRONTERA_CACHE_DIR="$tmp/frontera-sig" WATCH_LOG="$tmp/sonda-watch.log" siguiente_modelo modelo-barato)"
  check "siguiente modelo tras el último vuelve al primero" modelo-barato \
    "$(CLAUDE_BIN="$doble" ROLES_FILE="$tmp/roles.toml" FRONTERA_CACHE_DIR="$tmp/frontera-sig" WATCH_LOG="$tmp/sonda-watch.log" siguiente_modelo modelo-fuerte)"

  # Arranque fallido 1: sin el marcador ready, no lanza y lo dice.
  local sin_ready salida
  sin_ready="$tmp/run-sin-ready"
  mkdir -p "$sin_ready"
  salida=$(DEVKIT_CLAUDE_BIN="$doble" DEVKIT_RUN_DIR="$sin_ready" DEVKIT_WS="$tmp" DEVKIT_READY_TIMEOUT=1 \
    DEVKIT_ROLES_FILE="$tmp/roles.toml" DEVKIT_FRONTERA_CACHE_DIR="$tmp/run/frontera" \
    bash "$HERE/devkit-run.sh" task-start DEVKIT-5 2>&1); rc=$?
  check "arranque sin terminar: sale con 69 y no lanza" "69 no" \
    "$rc $([ -e "$sin_ready/task-start-1.log" ] && echo si || echo no)"
  check "arranque sin terminar: mensaje claro" 'el arranque del contenedor no terminó en 1s' \
    "$(printf '%s' "$salida" | grep -oE 'el arranque del contenedor no terminó en 1s')"

  # Arranque fallido 2: claude -p muere enseguida con error. devkit-run no
  # vuelve con "lanzado" a secas: imprime el final del log y sale con 70.
  local muere
  muere="$tmp/claude-muere"
  printf '#!/usr/bin/env bash\necho "error: token OAuth ausente" >&2\nexit 1\n' >"$muere"
  chmod +x "$muere"
  # Confirmación larga (DEVKIT-388, H4): con 1 s, un worker lento que aún no
  # murió cuenta como arranque. La espera termina en cuanto muere.
  salida=$(DEVKIT_ARRANQUE_ESPERA=20 DEVKIT_CLAUDE_BIN="$muere" DEVKIT_RUN_DIR="$tmp/run" DEVKIT_WS="$tmp" \
    DEVKIT_ROLES_FILE="$tmp/roles.toml" DEVKIT_FRONTERA_CACHE_DIR="$tmp/run/frontera" \
    bash "$HERE/devkit-run.sh" --modelo modelo-x task-start DEVKIT-6 2>&1); rc=$?
  check "arranque fallido: sale con 70" 70 "$rc"
  check "arranque fallido: imprime las últimas líneas del log" 'error: token OAuth ausente' \
    "$(printf '%s' "$salida" | grep -oE 'error: token OAuth ausente' | head -1)"

  # DEVKIT-576: lanzar desde un shell sin CLAUDE_CODE_OAUTH_TOKEN. El doble de
  # `claude` falla al autenticarse cuando no recibe la variable, como el real.
  local sc sc_env sc_rc caso
  sc="$tmp/sin-credencial"
  mkdir -p "$sc/run" "$sc/frontera"
  : >"$sc/run/ready"
  printf secreto >"$sc/run/claude_oauth_token"
  cat >"$sc/claude" <<FIN
#!/usr/bin/env bash
case "\$*" in */usage*) exit 1 ;; esac
echo x >>"$sc/llamadas"
if [ -z "\${CLAUDE_CODE_OAUTH_TOKEN:-}" ]; then
  printf '{"type":"result","is_error":true,"terminal_reason":"api_error","num_turns":1,"total_cost_usd":0,"result":"Failed to authenticate: OAuth session expired and could not be refreshed"}\n'
  exit 1
fi
printf '{"result":"listo","total_cost_usd":0.02,"num_turns":3}\n'
FIN
  printf '#!/usr/bin/env bash\necho "$1" >>"%s"\necho "- Clave: $1"\n' "$sc/begin" >"$sc/task-begin"
  chmod +x "$sc/claude" "$sc/task-begin"
  sc_env=(DEVKIT_CLAUDE_BIN="$sc/claude" DEVKIT_TASK_BEGIN_BIN="$sc/task-begin" DEVKIT_TASK_BLOCK_BIN=/bin/true
    DEVKIT_WS="$tmp" DEVKIT_ROLES_FILE="$tmp/roles.toml" DEVKIT_FRONTERA_CACHE_DIR="$sc/frontera"
    DEVKIT_COSTOS_LOG="$sc/costos.log" DEVKIT_ARRANQUE_ESPERA=20)

  # La caché de modelos sigue vacía: si el corte llegara tarde, la sonda
  # llamaría a `claude`.
  env -u CLAUDE_CODE_OAUTH_TOKEN "${sc_env[@]}" DEVKIT_RUN_DIR="$sc/run" \
    bash "$HERE/devkit-run.sh" task-start DEVKIT-9576 >"$sc/out" 2>"$sc/err"; sc_rc=$?
  check "sin credencial: sale con 71 y no imprime 'lanzado'" "71 " "$sc_rc $(cat "$sc/out")"
  check "sin credencial: una sola línea en stderr" 1 "$(wc -l <"$sc/err" | tr -d ' ')"
  check "sin credencial: stderr dice que no lanzó y que la toma el bucle" 1 \
    "$(grep -c '^dk: "/task-start DEVKIT-9576" no lanzó: .*CLAUDE_CODE_OAUTH_TOKEN.*la toma el bucle' "$sc/err")"
  check "sin credencial: una sola línea en watch.log, con prompt y motivo" "1 1" \
    "$(wc -l <"$sc/run/watch.log" | tr -d ' ') $(grep -c '"/task-start DEVKIT-9576" no lanzó: .*la toma el bucle' "$sc/run/watch.log")"
  check "sin credencial: watch.log sin ALARMA, 'lanzando' ni sesión caducada" 0 \
    "$(grep -cE 'ALARMA|lanzando|sesión de Claude caducada' "$sc/run/watch.log")"
  check "sin credencial: no corre claude ni task-begin.sh" "no no" \
    "$([ -e "$sc/llamadas" ] && echo si || echo no) $([ -e "$sc/begin" ] && echo si || echo no)"
  check "sin credencial: sin marca de sesión caducada" no \
    "$([ -e "$sc/run/sesion-caducada" ] && echo si || echo no)"

  # Solo ese caso: con la variable, sin el secreto o con el secreto vacío, el
  # lanzamiento sigue y llega a `claude`.
  for caso in modelo-barato modelo-medio modelo-fuerte; do printf si >"$sc/frontera/$caso"; done
  CLAUDE_CODE_OAUTH_TOKEN=x env "${sc_env[@]}" DEVKIT_RUN_DIR="$sc/run" \
    bash "$HERE/devkit-run.sh" task-start DEVKIT-9577 >/dev/null 2>&1; sc_rc=$?
  check "con la variable y el secreto: lanza y llega a claude" "0 1" \
    "$sc_rc $(wc -l <"$sc/llamadas" 2>/dev/null | tr -d ' ')"
  for caso in sin-secreto secreto-vacio; do
    mkdir -p "$sc/$caso"
    : >"$sc/$caso/ready"
    [ "$caso" != secreto-vacio ] || : >"$sc/$caso/claude_oauth_token"
    rm -f "$sc/llamadas"
    env -u CLAUDE_CODE_OAUTH_TOKEN "${sc_env[@]}" DEVKIT_RUN_DIR="$sc/$caso" \
      bash "$HERE/devkit-run.sh" task-start DEVKIT-9578 >/dev/null 2>&1
    check "$caso y sin variable: lanza y llega a claude" "1 1" \
      "$(wc -l <"$sc/llamadas" 2>/dev/null | tr -d ' ') $(grep -c ' lanzando ' "$sc/$caso/watch.log")"
  done

  # `avisar_atras_de_origin` (DEVKIT-63): repo real, porque lo que mide es
  # `git rev-list --count main..origin/main`, no algo que un doble simule.
  local atras
  atras="$tmp/atras"
  mkdir -p "$atras"
  git init -q --bare "$atras/origin.git"
  git init -q "$atras/ws"
  git -C "$atras/ws" config user.email t@t.com
  git -C "$atras/ws" config user.name t
  git -C "$atras/ws" commit -q --allow-empty -m base
  git -C "$atras/ws" branch -M main
  git -C "$atras/ws" remote add origin "$atras/origin.git"
  git -C "$atras/ws" push -q origin main
  check "avisar_atras_de_origin: al día no avisa" "" \
    "$(WS="$atras/ws" WATCH_LOG="$atras/watch.log" avisar_atras_de_origin "/task-start DEVKIT-1" 2>&1)"
  check "avisar_atras_de_origin: al día no deja ALARMA" 0 \
    "$([ -f "$atras/watch.log" ] && grep -c 'ALARMA' "$atras/watch.log" || echo 0)"
  # origin/main avanza con un commit que el clon todavía no conoce.
  git -C "$atras/ws" commit -q --allow-empty -m adelante
  git -C "$atras/ws" push -q origin main
  git -C "$atras/ws" reset -q --hard HEAD^
  git -C "$atras/ws" fetch -q origin
  check "avisar_atras_de_origin: atrás lo dice por stderr" \
    'el workspace está 1 commit(s) detrás de origin/main' \
    "$(WS="$atras/ws" WATCH_LOG="$atras/watch.log" avisar_atras_de_origin "/task-start DEVKIT-1" 2>&1 >/dev/null \
        | grep -oE 'el workspace está 1 commit\(s\) detrás de origin/main')"
  check "avisar_atras_de_origin: atrás deja ALARMA en watch.log" \
    'ALARMA: workspace 1 commit(s) detrás de origin/main' \
    "$(grep -oE 'ALARMA: workspace 1 commit\(s\) detrás de origin/main' "$atras/watch.log" | head -1)"
  # H1 del PR #53: el remoto avanza otra vez desde un segundo clon y `ws`
  # nunca vuelve a hacer `git fetch` por su cuenta. Antes, la función
  # comparaba contra la referencia `origin/main` que ya tenía guardada -la
  # de la línea 2062, un commit atrás- y se quedaba corta.
  local otro_clon
  otro_clon="$tmp/atras-otro-clon"
  git clone -q "$atras/origin.git" "$otro_clon"
  git -C "$otro_clon" config user.email t@t.com
  git -C "$otro_clon" config user.name t
  git -C "$otro_clon" commit -q --allow-empty -m "avanza sin que ws se entere"
  git -C "$otro_clon" push -q origin main
  check "avisar_atras_de_origin: detecta sin fetch previo del clon" \
    'el workspace está 2 commit(s) detrás de origin/main' \
    "$(WS="$atras/ws" WATCH_LOG="$atras/watch.log" avisar_atras_de_origin "/task-start DEVKIT-1" 2>&1 >/dev/null \
        | grep -oE 'el workspace está 2 commit\(s\) detrás de origin/main')"

  # --estado con un watch.log fijo, un `ps` de mentira y una hora fija: un
  # caso por estado. Las fechas se cuentan hacia atrás desde AHORA.
  local est ahora pslist
  est="$tmp/estado"
  mkdir -p "$est"
  ahora=$(date -d '2026-09-16T12:00:00Z' +%s)
  printf '{"result":"a medias"}\n' >"$est/task-fix-2.log"
  : >"$est/task-start-2.log"
  cat >"$est/watch.log" <<FIN
2026-09-16T11:00:00Z PR #41 (DEVKIT-56) head abc1234 sin informe: lanzando pr-review
2026-09-16T11:00:00Z pr-review-41-abc1234 lanzando (origen=bucle): "/pr-review 41" log=$est/pr-review-41-abc1234.log
2026-09-16T11:05:00Z pr-review-41-abc1234 terminado: modelo=fable esfuerzo=high costo=1.0 turnos=9 :: OK
2026-09-16T11:06:00Z PR #100 (DEVKIT-100) head aaa1111 sin informe: lanzando pr-review
2026-09-16T11:06:00Z pr-review-100-aaa1111 lanzando (origen=bucle): "/pr-review 100" log=$est/pr-review-100-aaa1111.log
2026-09-16T11:07:00Z pr-review-100-aaa1111 terminado: modelo=fable esfuerzo=high costo=1.0 turnos=9 :: OK
2026-09-16T11:07:01Z PR #100 (DEVKIT-100) OK en aaa1111: task-document.sh
2026-09-16T11:07:02Z PR #999 mergeado (DEVKIT-999): cerrando con task-close.sh
2026-09-16T11:06:30Z PR #103 (DEVKIT-103) head ddd4444 sin informe: lanzando pr-review
2026-09-16T11:06:30Z pr-review-103-ddd4444 lanzando (origen=bucle): "/pr-review 103" log=$est/pr-review-103-ddd4444.log
2026-09-16T11:07:30Z pr-review-103-ddd4444 terminado: modelo=fable esfuerzo=high costo=1.0 turnos=9 :: OK
2026-09-16T11:07:31Z PR #103 (DEVKIT-103) OK en ddd4444: task-document.sh
2026-09-16T11:07:32Z PR #103 mergeado (DEVKIT-103): cerrando con task-close.sh
2026-09-16T11:08:00Z PR #101 (DEVKIT-101) head bbb2222 sin informe: lanzando pr-review
2026-09-16T11:08:00Z pr-review-101-bbb2222 lanzando (origen=bucle): "/pr-review 101" log=$est/pr-review-101-bbb2222.log
2026-09-16T11:09:00Z pr-review-101-bbb2222 terminado: modelo=fable esfuerzo=high costo=1.0 turnos=9 :: CAMBIOS
2026-09-16T11:09:01Z PR #101 (DEVKIT-101) CAMBIOS en bbb2222: lanzando task-fix
2026-09-16T11:10:00Z PR #102 (DEVKIT-102) head ccc3333 sin informe: lanzando pr-review
2026-09-16T11:10:00Z pr-review-102-ccc3333 lanzando (origen=bucle): "/pr-review 102" log=$est/pr-review-102-ccc3333.log
2026-09-16T11:11:00Z pr-review-102-ccc3333 terminado: modelo=fable esfuerzo=high costo=1.0 turnos=9 :: CAMBIOS
2026-09-16T11:11:01Z PR #102 (DEVKIT-102) 3 ciclos sin OK: bloqueando con task-block.sh
2026-09-16T11:11:02Z task-block.sh DEVKIT-102 Bloqueada desde Revisión automática: Tres ciclos de revisión y corrección sin veredicto OK en el PR https://github.com/o/r/pull/102
2026-09-16T11:11:03Z task-block-102 terminado: bash :: task-block: DEVKIT-102 Bloqueada desde Revisión automática
2026-09-16T11:08:00Z task-start-5 lanzando (origen=humano): "/task-start DEVKIT-5" log=$est/task-start-5.log
2026-09-16T11:10:00Z task-start-1 lanzando (origen=task-close): "/task-start DEVKIT-57" log=$est/task-start-1.log
2026-09-16T11:12:00Z task-block.sh DEVKIT-5 Bloqueada desde En progreso: motivo de la cinco.
2026-09-16T11:12:05Z devkit-run "/task-start DEVKIT-5" terminado [task-start-5]: modelo=opus esfuerzo=high ronda=1 :: bloqueada
2026-09-16T11:20:00Z task-fix-1 lanzando (origen=humano): "/task-fix DEVKIT-58" log=$est/task-fix-1.log
2026-09-16T11:21:00Z devkit-run "/task-fix DEVKIT-58" falló (rc=1) [task-fix-1]: modelo=opus esfuerzo=high ronda=2 :: error
2026-09-16T11:30:00Z task-start-3 lanzando (origen=epic-plan): "/task-start DEVKIT-59" log=$est/task-start-3.log
2026-09-16T11:31:00Z task-block.sh DEVKIT-59 Bloqueada desde En progreso: Qué intenté: X. Qué necesito: el token de Y.
2026-09-16T11:31:05Z devkit-run "/task-start DEVKIT-59" terminado [task-start-3]: modelo=opus esfuerzo=high :: bloqueada
2026-09-16T11:40:00Z task-start-2 lanzando (origen=humano): "/task-start DEVKIT-60" log=$est/task-start-2.log
2026-09-16T11:45:00Z task-start-4 lanzando (origen=task-close): "/task-start DEVKIT-63" log=$est/task-start-4.log
2026-09-16T11:46:00Z devkit-run "/task-start DEVKIT-63" terminado [task-start-4]: modelo=sonnet esfuerzo=high ronda=1 :: dejo la decisión a tu criterio
2026-09-16T11:46:00Z devkit-run "/task-start DEVKIT-63" ALARMA: terminó sin entregar ni bloquear (DEVKIT-63): card sigue En progreso, sin PR ni bloqueo
2026-09-16T11:59:58Z task-fix-2 lanzando (origen=humano): "/task-fix DEVKIT-61" log=$est/task-fix-2.log
FIN
  pslist="$tmp/ps-estado"
  printf '#!/usr/bin/env bash\necho "4242 bash devkit-run.sh --worker /task-start DEVKIT-57 %s/task-start-1.log opus high 40"\n' "$est" >"$pslist"
  chmod +x "$pslist"
  # Columna PR (DEVKIT-134): un doble de `gh repo view` determinista -sin él,
  # el enlace real depende de si el sandbox de la autoprueba tiene `gh`
  # autenticado o no-, con REPO_NAME_WITH_OWNER_CACHE apuntando a un archivo
  # propio: el real (poblado ya al arrancar el script, para ANCHO_PR) no debe
  # pisar esta corrida ni esta corrida pisarlo a él.
  local gh_doble_pr
  gh_doble_pr="$est/gh-doble"
  cat >"$gh_doble_pr" <<'FIN'
#!/usr/bin/env bash
case "$1 $2" in
  "repo view") echo 'o/r' ;;
  *) exit 1 ;;
esac
FIN
  chmod +x "$gh_doble_pr"
  local filas
  filas=$(REPO_NAME_WITH_OWNER_CACHE="$est/repo.cache" GH_BIN="$gh_doble_pr" PS_BIN="$pslist" LOCK="$est/skill.lock" estado_filas "$est/watch.log" "$ahora")
  fila() { printf '%s\n' "$filas" | awk -F'\t' -v c="$1" '$2 == c {print $5 "|" $3; exit}'; }
  check "estado terminó (pr-review, Clave desde la línea del PR)" "terminó|bucle" "$(fila DEVKIT-56)"
  # DEVKIT-134: columna PR, el enlace completo de la fila con PR (pr-review,
  # número tomado de su propio argumento) y "-" en la fila sin PR (task-start,
  # que crea la card sin PR todavía).
  check "columna PR: enlace completo para una fila con PR (pr-review)" \
    "https://github.com/o/r/pull/41" \
    "$(printf '%s\n' "$filas" | awk -F'\t' '$2 == "DEVKIT-56" {print $10}')"
  check "columna PR: un guion para una fila sin PR (task-start)" "-" \
    "$(printf '%s\n' "$filas" | awk -F'\t' '$2 == "DEVKIT-59" {print $10}')"
  check "estado en curso (proceso vivo)" "en curso|task-close" "$(fila DEVKIT-57)"
  check "estado error (rc distinto de cero)" "error|humano" "$(fila DEVKIT-58)"
  check "estado bloqueada, con el motivo" "bloqueada|epic-plan" "$(fila DEVKIT-59)"
  check "motivo del bloqueo en el detalle" "Qué intenté: X. Qué necesito: el token de Y." \
    "$(printf '%s\n' "$filas" | awk -F'\t' '$2 == "DEVKIT-59" {print $6}')"
  # Un lanzamiento de DEVKIT-57 entre medio no corta el bloqueo de DEVKIT-5:
  # la Clave se compara completa, no como prefijo.
  check "estado bloqueada con otra Clave que la extiende en medio" "bloqueada|humano" "$(fila DEVKIT-5)"
  check "estado no arrancó (sin proceso, log vacío, pasado el margen)" "no arrancó|humano" "$(fila DEVKIT-60)"
  # DEVKIT-77: un task-start que "terminó" pero dejó su card En progreso sin
  # PR ni bloqueo (DEVKIT-63) cuenta como error, no como avance.
  check "estado error: task-start terminó sin entregar ni bloquear" "error|task-close" "$(fila DEVKIT-63)"
  check "detalle: task-start terminó sin entregar ni bloquear" \
    "terminó sin entregar ni bloquear; card DEVKIT-63 sigue En progreso" \
    "$(printf '%s\n' "$filas" | awk -F'\t' '$2 == "DEVKIT-63" {print $6}')"
  # Evidencia del 2026-09-16: dos segundos después de "lanzando", sin ningún
  # proceso todavía, el lanzamiento ya cuenta como en curso.
  check "estado en curso desde la línea lanzando, sin proceso" "en curso|humano" "$(fila DEVKIT-61)"
  check "la tabla trae skill y hace cuánto" "task-fix 2s" \
    "$(printf '%s\n' "$filas" | awk -F'\t' '$2 == "DEVKIT-61" {print $1, $4}')"

  # DEVKIT-132: ESTADO de una fila pr-review terminada muestra el veredicto
  # del bucle, leído de la línea de decisión que watch.sh deja para ese PR y
  # head, no el genérico "terminó". DEVKIT-56 arriba ya cubre el caso "sin
  # línea de decisión todavía": sigue "terminó".
  check "pr-review terminado con OK: ESTADO Lista para merge" "Lista para merge|bucle" \
    "$(fila DEVKIT-100)"
  check "pr-review terminado con CAMBIOS: ESTADO CAMBIOS" "CAMBIOS|bucle" \
    "$(fila DEVKIT-101)"
  check "pr-review terminado y bloqueado (tres ciclos sin OK): ESTADO Bloqueada" \
    "Bloqueada|bucle" "$(fila DEVKIT-102)"
  check "detalle del bloqueo real de pr-review conserva el motivo" \
    "Tres ciclos de revisión y corrección sin veredicto OK en el PR https://github.com/o/r/pull/102" \
    "$(printf '%s\n' "$filas" | awk -F'\t' '$2 == "DEVKIT-102" {print $6}')"
  check "pr-review sin línea de decisión todavía: sigue terminó (DEVKIT-56)" \
    "terminó|bucle" "$(fila DEVKIT-56)"
  # DEVKIT-148: "Lista para merge" pasa a "Mergeado" solo si watch.log trae,
  # después de la línea de decisión de ESTE informe, la línea de merge de
  # ESTE PR y ESTA Clave. DEVKIT-100 sigue "Lista para merge" a pesar de la
  # línea de merge de PR #999 (DEVKIT-999) sumada arriba, de otro PR y otra
  # Clave: no la toca.
  check "pr-review con OK y sin línea de merge: sigue Lista para merge" \
    "Lista para merge|bucle" "$(fila DEVKIT-100)"
  check "pr-review con OK y con la línea de merge de este PR: ESTADO Mergeado" \
    "Mergeado|bucle" "$(fila DEVKIT-103)"

  # DEVKIT-248: un aviso "ya lanzada para este informe; esperando"
  # (`avisar_si_lanzada`, DEVKIT-101/108) entre el cierre del pr-review y el
  # bloqueo real no debe tapar la decisión -esa línea trae el mismo prefijo
  # "PR #<num> (<Clave>)" que las tres decisiones, pero no es ninguna de
  # ellas. Watch.log aparte, para no interferir con los conteos de
  # Épica/"bloquea a" que reutilizan el de arriba.
  local aviso_est aviso_ahora filas_aviso
  aviso_est="$tmp/aviso-bloqueo"
  mkdir -p "$aviso_est"
  aviso_ahora=$(date -d '2026-09-28T06:00:00Z' +%s)
  cat >"$aviso_est/watch.log" <<FIN
2026-09-28T05:45:00Z PR #56 (DEVKIT-248) head aaa1111 sin informe: lanzando pr-review
2026-09-28T05:45:00Z pr-review-56-aaa1111 lanzando (origen=bucle): "/pr-review 56" log=$aviso_est/pr-review-56-aaa1111.log
2026-09-28T05:46:00Z pr-review-56-aaa1111 terminado: modelo=fable esfuerzo=high costo=1.0 turnos=9 :: CAMBIOS
2026-09-28T05:46:01Z PR #56 (DEVKIT-248) revisar ya lanzada para este informe; esperando
2026-09-28T05:46:30Z PR #56 (DEVKIT-248) 3 ciclos sin OK: bloqueando con task-block.sh
2026-09-28T05:46:31Z task-block.sh DEVKIT-248 Bloqueada desde Revisión automática: Tres ciclos de revisión y corrección sin veredicto OK en el PR https://github.com/o/r/pull/56
2026-09-28T05:46:32Z task-block-56 terminado: bash :: task-block: DEVKIT-248 Bloqueada desde Revisión automática
FIN
  filas_aviso=$(REPO_NAME_WITH_OWNER_CACHE="$aviso_est/repo.cache" GH_BIN="$gh_doble_pr" LOCK="$aviso_est/skill.lock" estado_filas "$aviso_est/watch.log" "$aviso_ahora")
  fila_aviso() { printf '%s\n' "$filas_aviso" | awk -F'\t' -v c="$1" '$2 == c {print $5 "|" $3; exit}'; }
  check "aviso 'ya lanzada' antes del bloqueo real: sigue siendo el veredicto de este informe" \
    "Bloqueada|bucle" "$(fila_aviso DEVKIT-248)"

  # Caso inverso: el bloqueo llega después de un nuevo lanzamiento de la misma
  # Clave -un task-fix relanzado para DEVKIT-249 antes del bloqueo-, así que
  # ya no es el veredicto de ESTE informe. La búsqueda no debe cruzar esa
  # línea "lanzando (origen=...)": sin decisión propia que encontrar, la fila
  # se queda en el "terminó" genérico -sin la búsqueda acotada de DEVKIT-248,
  # el bloqueo ajeno se leía igual que uno propio y la fila salía "Bloqueada"
  # en negrita, el mismo bug al revés.
  cat >"$aviso_est/watch2.log" <<FIN
2026-09-28T05:45:00Z PR #57 (DEVKIT-249) head bbb2222 sin informe: lanzando pr-review
2026-09-28T05:45:00Z pr-review-57-bbb2222 lanzando (origen=bucle): "/pr-review 57" log=$aviso_est/pr-review-57-bbb2222.log
2026-09-28T05:46:00Z pr-review-57-bbb2222 terminado: modelo=fable esfuerzo=high costo=1.0 turnos=9 :: CAMBIOS
2026-09-28T05:46:30Z task-fix-99 lanzando (origen=bucle): "/task-fix DEVKIT-249" log=$aviso_est/task-fix-99.log
2026-09-28T05:47:00Z PR #57 (DEVKIT-249) 3 ciclos sin OK: bloqueando con task-block.sh
2026-09-28T05:47:01Z task-block.sh DEVKIT-249 Bloqueada desde Revisión automática: Tres ciclos de revisión y corrección sin veredicto OK en el PR https://github.com/o/r/pull/57
2026-09-28T05:47:02Z task-block-57 terminado: bash :: task-block: DEVKIT-249 Bloqueada desde Revisión automática
FIN
  filas_aviso=$(REPO_NAME_WITH_OWNER_CACHE="$aviso_est/repo.cache" GH_BIN="$gh_doble_pr" LOCK="$aviso_est/skill.lock" estado_filas "$aviso_est/watch2.log" "$aviso_ahora")
  check "bloqueo tras un nuevo lanzamiento de la Clave: no es el veredicto de este informe" \
    "terminó|bucle" "$(fila_aviso DEVKIT-249)"
  # DEVKIT-248 H2: el bloqueo real de esta secuencia sí es el veredicto de la
  # fila task-fix-99 -su propio lanzamiento, sin ningún relanzamiento de
  # DEVKIT-249 entre medio y el bloqueo-, y debe quedar "bloqueada" en
  # minúscula (genérica), no "Bloqueada" (negrita, solo para el veredicto
  # propio de un informe de pr-review).
  check "bloqueo tras un nuevo lanzamiento de la Clave: la fila del relanzamiento sale bloqueada, sin negrita" \
    "bloqueada" "$(printf '%s\n' "$filas_aviso" | awk -F'\t' '$1 == "task-fix" && $2 == "DEVKIT-249" {print $5; exit}')"

  # DEVKIT-248 H1: un relanzamiento de pr-review sobre el MISMO PR también
  # corta la búsqueda, aunque su prompt "/pr-review $arg" no lleve la Clave
  # (a diferencia de task-fix/task-start, que sí la llevan). Sin este corte,
  # la fila del informe viejo (aaa1111) heredaba en negrita el bloqueo real
  # del informe nuevo (bbb2222).
  cat >"$aviso_est/watch3.log" <<FIN
2026-09-28T05:45:00Z PR #58 (DEVKIT-251) head aaa1111 sin informe: lanzando pr-review
2026-09-28T05:45:00Z pr-review-58-aaa1111 lanzando (origen=bucle): "/pr-review 58" log=$aviso_est/pr-review-58-aaa1111.log
2026-09-28T05:46:00Z pr-review-58-aaa1111 terminado: modelo=fable esfuerzo=high costo=1.0 turnos=9 :: CAMBIOS
2026-09-28T05:46:01Z PR #58 (DEVKIT-251) revisar ya lanzada para este informe; esperando
2026-09-28T05:46:05Z PR #58 (DEVKIT-251) head bbb2222 sin informe: lanzando pr-review
2026-09-28T05:46:05Z pr-review-58-bbb2222 lanzando (origen=bucle): "/pr-review 58" log=$aviso_est/pr-review-58-bbb2222.log
2026-09-28T05:47:00Z pr-review-58-bbb2222 terminado: modelo=fable esfuerzo=high costo=1.0 turnos=9 :: CAMBIOS
2026-09-28T05:47:30Z PR #58 (DEVKIT-251) 3 ciclos sin OK: bloqueando con task-block.sh
2026-09-28T05:47:31Z task-block.sh DEVKIT-251 Bloqueada desde Revisión automática: Tres ciclos de revisión y corrección sin veredicto OK en el PR https://github.com/o/r/pull/58
2026-09-28T05:47:32Z task-block-58 terminado: bash :: task-block: DEVKIT-251 Bloqueada desde Revisión automática
FIN
  filas_aviso=$(REPO_NAME_WITH_OWNER_CACHE="$aviso_est/repo.cache" GH_BIN="$gh_doble_pr" LOCK="$aviso_est/skill.lock" estado_filas "$aviso_est/watch3.log" "$aviso_ahora")
  check "relanzamiento de pr-review sobre el mismo PR: el informe viejo no hereda el bloqueo del nuevo" \
    "terminó|bucle" "$(fila_aviso DEVKIT-251)"

  estado_de_fila() { printf '%s\n' "$filas" | awk -F'\t' -v c="$1" '$2 == c {print $5; exit}'; }
  check "icono: Lista para merge, mismo que terminó" '✔' \
    "$(glifo_estado_fila "$(estado_de_fila DEVKIT-100)" 0 1 1)"
  check "icono: Bloqueada (pr-review), mismo que bloqueada" '⊘' \
    "$(glifo_estado_fila "$(estado_de_fila DEVKIT-102)" 0 1 1)"
  check "icono: CAMBIOS, sin caso propio, cae en la alarma ámbar" '⚠' \
    "$(glifo_estado_fila "$(estado_de_fila DEVKIT-101)" 0 1 1)"
  check "icono: Mergeado, la rama ⎇" '⎇' \
    "$(glifo_estado_fila "$(estado_de_fila DEVKIT-103)" 0 1 1)"
  check "color: Lista para merge, verde y negrita" verde-negrita \
    "$(color_de_estado_fila "Lista para merge")"
  check "color: Bloqueada (pr-review), rojo y negrita" rojo-negrita \
    "$(color_de_estado_fila "Bloqueada")"
  check "color: CAMBIOS, ámbar sin negrita (el defecto de color_de_estado_fila)" ambar \
    "$(color_de_estado_fila "CAMBIOS")"
  check "color: Mergeado, morado y negrita" morado-negrita \
    "$(color_de_estado_fila "Mergeado")"
  check "colorear morado: sin COLORTERM cae a magenta estándar (35)" si \
    "$(COLORTERM= colorear morado-negrita texto 1 | grep -qF $'\033[1;35m' && echo si || echo no)"
  check "colorear morado: con COLORTERM=truecolor usa el 24 bits de GitHub" si \
    "$(COLORTERM=truecolor colorear morado-negrita texto 1 | grep -qF $'\033[1;38;2;130;80;223m' && echo si || echo no)"
  check "colorear morado: con COLORTERM=24bit usa el 24 bits de GitHub" si \
    "$(COLORTERM=24bit colorear morado texto 1 | grep -qF $'\033[38;2;130;80;223m' && echo si || echo no)"
  check "colorear: negrita sobre verde suma el atributo ANSI 1" si \
    "$(colorear verde-negrita texto 1 | grep -qF $'\033[1;32m' && echo si || echo no)"
  check "colorear: negrita sobre rojo suma el atributo ANSI 1" si \
    "$(colorear rojo-negrita texto 1 | grep -qF $'\033[1;31m' && echo si || echo no)"
  check "colorear: un color sin -negrita no suma el atributo 1" no \
    "$(colorear verde texto 1 | grep -qF $'\033[1;' && echo si || echo no)"
  check "formatear_fila: Lista para merge se pinta verde y negrita" si \
    "$(formatear_fila pr-review DEVKIT-100 - bucle 1m 1m "Lista para merge" fable/high -/40 - 0 1 1 \
        | grep -qF $'\033[1;32m' && echo si || echo no)"
  check "columna ESTADO no cambia de ancho con Lista para merge (el estado más largo)" \
    "$ANCHO_COLUMNAS_FIJAS" \
    "$(fila_ancho=$(COLUMNS=200 formatear_fila pr-review DEVKIT-100 - bucle 1m 1m "Lista para merge" fable/high -/40 - 0 1 0); echo $((${#fila_ancho} - 1)))"

  # DEVKIT-107: columnas DURÓ y TURNOS, más "no lanzó" cuando review-prep.sh
  # corta un pr-review con salida 3 (en vez de "error: murió sin resumen").
  # Watch.log aparte del de arriba: agregar filas ahí arriesgaba romper los
  # conteos de Épica/"bloquea a" que ya lo reutilizan más abajo.
  local turnos_est turnos_ahora filas_turnos
  turnos_est="$tmp/turnos"
  mkdir -p "$turnos_est"
  turnos_ahora=$(date -d '2026-09-19T12:00:10Z' +%s)
  : >"$turnos_est/pr-review-72-abc1234.log"
  printf 'nada que revisar (ya revisado en def5678)\n' >"$turnos_est/pr-review-73-def5678.log"
  cat >"$turnos_est/watch.log" <<FIN
2026-09-19T11:00:00Z task-fix-1 lanzando (origen=humano) modelo=opus esfuerzo=high ronda=1: "/task-fix DEVKIT-70" log=$turnos_est/task-fix-1.log
2026-09-19T11:10:12Z devkit-run "/task-fix DEVKIT-70" terminado [task-fix-1]: modelo=opus esfuerzo=high ronda=1 costo=0.50 turnos=45 duracion=612s :: OK
2026-09-19T11:20:00Z task-fix-2 lanzando (origen=humano) modelo=opus esfuerzo=high ronda=1: "/task-fix DEVKIT-71" log=$turnos_est/task-fix-2.log
2026-09-19T11:35:00Z devkit-run "/task-fix DEVKIT-71" terminado [task-fix-2]: modelo=opus esfuerzo=high ronda=1 costo=0.90 turnos=67 :: OK
2026-09-19T11:59:00Z PR #72 (DEVKIT-72) head abc1234 sin informe: lanzando pr-review
2026-09-19T11:59:00Z pr-review-72-abc1234 lanzando (origen=bucle) modelo=fable esfuerzo=high ronda=-: "/pr-review 72" log=$turnos_est/pr-review-72-abc1234.log
2026-09-19T12:00:00Z PR #73 (DEVKIT-73) head def5678 sin informe: lanzando pr-review
2026-09-19T12:00:00Z pr-review-73-def5678 lanzando (origen=bucle) modelo=fable esfuerzo=high ronda=-: "/pr-review 73" log=$turnos_est/pr-review-73-def5678.log
2026-09-19T12:00:05Z pr-review-73-def5678 no lanzó: nada que revisar (ya revisado en def5678)
FIN
  filas_turnos=$(estado_filas "$turnos_est/watch.log" "$turnos_ahora")
  campo() { printf '%s\n' "$filas_turnos" | awk -F'\t' -v c="$1" -v n="$2" '$2 == c {print $n; exit}'; }
  # presupuesto.task-fix = 60 en roles.toml.
  check "TURNOS dentro de la meta: usados/presupuesto, sin marca" "45/60" "$(campo DEVKIT-70 9)"
  check "TURNOS que supera la meta: usados/presupuesto con !" "67/60!" "$(campo DEVKIT-71 9)"
  check "TURNOS excedido lleva color rojo" si \
    "$(formatear_fila task-fix DEVKIT-71 - humano 15m 11m terminó opus/high '67/60!' - 0 1 1 \
        | grep -qF $'\033[31m' && echo si || echo no)"
  check "TURNOS dentro de la meta no lleva color" no \
    "$(formatear_fila task-fix DEVKIT-70 - humano 15m 10m terminó opus/high '45/60' - 0 1 1 \
        | grep -qF $'\033[31m' && echo si || echo no)"
  # presupuesto.pr-review = 40; "en curso" no tiene turnos todavía.
  check "TURNOS en curso: -/presupuesto" "-/40" "$(campo DEVKIT-72 9)"
  check "DURÓ con duracion=: mismo formato que HACE (612s -> 10m)" "10m" "$(campo DEVKIT-70 8)"
  check "DURÓ sin duracion= en la línea terminado: un guion" "-" "$(campo DEVKIT-71 8)"
  check "DURÓ en curso: crece con HACE (misma línea lanzando)" si \
    "$([ "$(campo DEVKIT-72 4)" = "$(campo DEVKIT-72 8)" ] && echo si || echo no)"
  # review-prep.sh (rc=3, "nada que revisar") no es un error: la fila queda en
  # estado normal "no lanzó", con el motivo -la única línea del log- en
  # DETALLE, no "murió sin resumen".
  check "review-prep corta con rc=3: ESTADO es 'no lanzó', no 'error'" "no lanzó" "$(campo DEVKIT-73 5)"
  check "review-prep corta con rc=3: DETALLE trae el motivo, no 'murió sin resumen'" \
    "nada que revisar (ya revisado en def5678)" "$(campo DEVKIT-73 6)"
  check "review-prep corta con rc=3: sin turnos, contra el presupuesto de pr-review" "-/40" "$(campo DEVKIT-73 9)"
  check "review-prep corta con rc=3: sin duracion=, DURÓ es un guion" "-" "$(campo DEVKIT-73 8)"
  check "icono: \"no lanzó\" también gris (mismo caso que \"no arrancó\")" gris \
    "$(color_de_estado_fila "no lanzó")"
  # DEVKIT-133 H3: "en espera" listado a propósito en el case, no dependiendo
  # del comodín `*)`, para que un case nuevo no lo pinte de otro color sin que
  # nadie lo note.
  check "icono: \"en espera\" (fila sintética de la card DEVKIT-133) color ámbar" ambar \
    "$(color_de_estado_fila "en espera")"
  # La primera columna (DEVKIT-153, el glifo de ESTADO) va sin título: un
  # bloque de espacios que `tr -s ' '` aprieta a uno solo, antes de SKILL.
  check "encabezado_tabla: orden nuevo, DURÓ junto a HACE y TURNOS antes de DETALLE, PR entre CARD y LANZÓ" \
    " SKILL CARD PR LANZÓ HACE DURÓ ESTADO MODELO TURNOS DETALLE" \
    "$(encabezado_tabla | tr -s ' ')"

  # DEVKIT-106: un icono por estado, sobre las mismas filas de arriba. `fijo=1`
  # (una sola foto) deja "en curso" quieto en ⠿; con `fijo=0` (--seguir) gira
  # una posición por <idx>.
  local estado_de
  estado_de() { printf '%s\n' "$filas" | awk -F'\t' -v c="$1" '$2 == c {print $5; exit}'; }
  check "icono: en curso, girador fijo en una sola foto" '⠿' \
    "$(glifo_estado_fila "$(estado_de DEVKIT-57)" 0 1 1)"
  # LC_ALL=C.UTF-8 fijo (DEVKIT-106 H6, reabierto): sin esto, bash corta
  # `${GIRO_BRAILLE:1:1}` por bytes bajo la locale de quien corre la
  # autoprueba y devuelve un byte suelto en vez de ⠙.
  check "icono: en curso, gira una posición por refresco de --seguir" '⠙' \
    "$(LC_ALL=C.UTF-8 glifo_estado_fila "$(estado_de DEVKIT-57)" 1 0 1)"
  # DEVKIT-186: "en curso" es la única fila activa sin resaltar frente a
  # "terminó" (verde) y "Lista para merge" (verde-negrita); ahora comparte
  # verde-negrita con esta última, y solo el glifo (girador contra ✔ fijo)
  # las distingue.
  check "color: en curso, verde y negrita" verde-negrita \
    "$(color_de_estado_fila "$(estado_de DEVKIT-57)")"
  # El girador de la primera columna sigue sin color pese a que
  # `color_de_estado_fila` ya no vuelve vacío para "en curso": es una alarma
  # aparte que se distingue por moverse, no por teñirse (ver el comentario
  # de `formatear_fila` sobre el `pintar_rango` del icono).
  local fila_en_curso_186
  fila_en_curso_186=$(LC_ALL=C.UTF-8 formatear_fila task-fix DEVKIT-57 - humano 5m 5m "en curso" opus/high -/60 - 0 1 1)
  check "formatear_fila: en curso no pinta el girador de la primera columna" no \
    "$([ "${fila_en_curso_186:0:1}" = $'\033' ] && echo si || echo no)"
  check "formatear_fila: en curso sí pinta el texto de ESTADO en verde y negrita" si \
    "$(grep -qF $'\033[1;32m' <<<"$fila_en_curso_186" && echo si || echo no)"
  unset fila_en_curso_186
  check "icono: terminó" '✔' "$(glifo_estado_fila "$(estado_de DEVKIT-56)" 0 1 1)"
  check "icono: terminó, color verde" verde "$(color_de_estado_fila "$(estado_de DEVKIT-56)")"
  check "icono: error" '✖' "$(glifo_estado_fila "$(estado_de DEVKIT-58)" 0 1 1)"
  check "icono: error, color rojo" rojo "$(color_de_estado_fila "$(estado_de DEVKIT-58)")"
  check "icono: bloqueada" '⊘' "$(glifo_estado_fila "$(estado_de DEVKIT-59)" 0 1 1)"
  check "icono: bloqueada, color rojo" rojo "$(color_de_estado_fila "$(estado_de DEVKIT-59)")"
  # DEVKIT-106 H1: `⛔` es East Asian Wide y mide dos celdas visibles aunque
  # `rellenar` la cuente como una -el icono debe medir una sola celda, igual
  # que el resto de la tabla.
  check "icono: bloqueada mide una sola celda visible, igual que terminó" si \
    "$([ "$(printf '⊘' | wc -L)" -eq "$(printf '✔' | wc -L)" ] && echo si || echo no)"
  check "icono: no arrancó (una card que nunca llegó a lanzar)" '○' \
    "$(glifo_estado_fila "$(estado_de DEVKIT-60)" 0 1 1)"
  check "icono: no arrancó, color gris" gris "$(color_de_estado_fila "$(estado_de DEVKIT-60)")"
  check "icono: \"no lanzó\" es el mismo caso que \"no arrancó\", mismo icono" '○' \
    "$(glifo_estado_fila "no lanzó" 0 1 1)"
  check "columna ESTADO no cambia de ancho con un estado corto (terminó)" "$ANCHO_COLUMNAS_FIJAS" \
    "$(fila_ancho=$(COLUMNS=200 formatear_fila task-start DEVKIT-1 - bucle 1m 9m terminó sonnet/high -/40 - 0 1 0); echo $((${#fila_ancho} - 1)))"
  # "sin registro" (12) ya no es el texto más largo de ESTADO desde DEVKIT-153
  # -sin el glifo, "lista para merge" (17) lo superó; ese es el borde real que
  # prueba el check de "Lista para merge" más arriba-, pero esta fila se deja
  # igual como cobertura adicional del caso "sin registro".
  check "columna ESTADO no cambia de ancho con el estado más largo (sin registro)" "$ANCHO_COLUMNAS_FIJAS" \
    "$(fila_ancho=$(COLUMNS=200 formatear_fila task-close DEVKIT-9 - bucle 8m 8m "sin registro" sonnet/high -/40 - 0 1 0); echo $((${#fila_ancho} - 1)))"
  check "columna ESTADO deja al menos un espacio antes de MODELO (sin registro)" si \
    "$(COLUMNS=200 formatear_fila task-close DEVKIT-9 - bucle 8m 8m "sin registro" sonnet/high -/40 - 0 1 0 \
        | grep -qF ' sonnet/high' && echo si || echo no)"
  # DEVKIT-107 H4: con CARD=11, DEVKIT-9999 (11 caracteres) llenaba toda la
  # columna y `rellenar` no agregaba el espacio de separación con la columna
  # PR que sigue (DEVKIT-134 corrió esta columna: antes era LANZÓ).
  check "columna CARD deja un espacio antes de PR con una Clave de 11 caracteres" si \
    "$(COLUMNS=200 formatear_fila task-start DEVKIT-9999 - bucle 1m 9m terminó sonnet/high -/40 - 0 1 0 \
        | grep -qF 'DEVKIT-9999 -' && echo si || echo no)"

  # DEVKIT-131: ANCHO_LANZO se fijaba a mano (8) y no le entraba "task-close"
  # (10) -la fila entera se corría dos columnas hacia la derecha, y con ella
  # el resto de la tabla-. Ahora sale de ORIGENES_LANZAMIENTO (junto a los
  # demás ANCHO_*, arriba). Esta fila prueba el caso real: task-close como
  # LANZÓ (no como SKILL, que ya cubría la fila de "estado más largo" de
  # abajo), comparando contra el mismo desplazamiento que usa `encabezado_tabla`.
  # ANCHO_PR (DEVKIT-134) suma al desplazamiento: PR se intercala entre CARD
  # y LANZÓ.
  off_hace_131=$((ANCHO_ICONO + ANCHO_SKILL + ANCHO_CARD + ANCHO_PR + ANCHO_LANZO))
  fila_lanzo_131=$(COLUMNS=200 formatear_fila task-fix DEVKIT-12 - task-close 5m 5m terminó opus/high 3/60 - 0 1 0)
  check "LANZÓ=task-close: el ancho fijo total no cambia" "$ANCHO_COLUMNAS_FIJAS" \
    "$((${#fila_lanzo_131} - 1))"
  check "LANZÓ=task-close no corre la columna HACE, alineada con la cabecera" \
    "$(rellenar 5m "$ANCHO_HACE")" "${fila_lanzo_131:$off_hace_131:$ANCHO_HACE}"

  # Misma prueba de alineación para el otro extremo: "sin registro" tampoco
  # debe correr la columna que sigue a ESTADO (MODELO) -el borde real hoy es
  # "lista para merge" (DEVKIT-153), ya cubierto más arriba.
  off_modelo_131=$((ANCHO_ICONO + ANCHO_SKILL + ANCHO_CARD + ANCHO_PR + ANCHO_LANZO + ANCHO_HACE + ANCHO_DURO + ANCHO_ESTADO))
  fila_estado_131=$(COLUMNS=200 formatear_fila task-document DEVKIT-9 - humano 8m 8m "sin registro" fable/max -/40 - 0 1 0)
  check "ESTADO=sin registro no corre la columna MODELO, alineada con la cabecera" \
    "$(rellenar fable/max "$ANCHO_MODELO")" "${fila_estado_131:$off_modelo_131:$ANCHO_MODELO}"
  unset off_hace_131 fila_lanzo_131 off_modelo_131 fila_estado_131

  # DEVKIT-131 H1/DEVKIT-251: el skill más largo se toma de
  # SKILLS_CON_LANZAMIENTO, la misma lista fija de cinco que arma ANCHO_SKILL
  # -si esa lista cambia, este caso la sigue sin tocarlo a mano-, no del
  # directorio de skills instaladas (DEVKIT-251 revirtió esa lectura: traía
  # skills que un humano corre a mano, como template-propagate, y nunca
  # aparecen en esta columna).
  skill_mas_largo_131=""
  for _skill_131 in "${SKILLS_CON_LANZAMIENTO[@]}"; do
    [ "${#_skill_131}" -gt "${#skill_mas_largo_131}" ] && skill_mas_largo_131=$_skill_131
  done
  fila_skill_131=$(COLUMNS=200 formatear_fila "$skill_mas_largo_131" DEVKIT-13 - humano 1m 1m terminó sonnet/high -/40 - 0 1 0)
  check "SKILL=<skill más largo> no corre la columna CARD, alineada con la cabecera" \
    "$(rellenar "$skill_mas_largo_131" "$ANCHO_SKILL")" "${fila_skill_131:$ANCHO_ICONO:$ANCHO_SKILL}"
  check "SKILL=<skill más largo>: el ancho fijo total no cambia" "$ANCHO_COLUMNAS_FIJAS" \
    "$((${#fila_skill_131} - 1))"
  unset _skill_131 skill_mas_largo_131 fila_skill_131

  # DEVKIT-251: SKILL y LANZÓ leyendo el directorio entero de skills, y MODELO
  # con "medium" fijo, sumaban 118 columnas antes de DETALLE en una terminal
  # de 120 -DETALLE quedaba en 2, sin espacio para el motivo de bloqueo, el
  # resultado o el aviso de lentitud. Este caso no fija un número exacto
  # -crecería con cualquier rol nuevo en roles.toml o alias más largo en
  # `frontera`- pero sí un techo: 104 deja a DETALLE al menos el mismo margen
  # que dejaba la suma propuesta en DEVKIT-251 (103) más un dígito de sobra.
  check "ANCHO_COLUMNAS_FIJAS no vuelve a comerse DETALLE (DEVKIT-251): la suma no supera 104" si \
    "$([ "$ANCHO_COLUMNAS_FIJAS" -le 104 ] && echo si || echo no)"

  # DEVKIT-251: SKILL truncado con "…" cuando alguien lanza a mano una skill
  # fuera de SKILLS_CON_LANZAMIENTO (project-status, aquí) en vez de correr el
  # resto de la fila -antes, esa skill ensanchaba la columna para siempre.
  fila_skill_251=$(COLUMNS=200 formatear_fila project-status DEVKIT-13 - humano 1m 1m terminó sonnet/high -/40 - 0 1 0)
  check "SKILL fuera de la lista fija se recorta con … sin desbordar" si \
    "$([ "${#fila_skill_251}" -eq "$((ANCHO_COLUMNAS_FIJAS + 1))" ] \
        && [[ "${fila_skill_251:$ANCHO_ICONO:$ANCHO_SKILL}" == *"…"* ]] && echo si || echo no)"
  unset fila_skill_251

  # DEVKIT-251: MODELO truncado con "…" cuando el valor real (un --esfuerzo
  # manual más largo que ESFUERZO_MAS_LARGO, por ejemplo) no entra en
  # ANCHO_MODELO, en vez de correr TURNOS y DETALLE. Un valor claramente más
  # largo que cualquier "<alias>/<esfuerzo> r<ronda>" real, no un caso límite
  # atado al "high" de hoy: sigue probando lo mismo si roles.toml cambia.
  off_modelo_251=$((ANCHO_ICONO + ANCHO_SKILL + ANCHO_CARD + ANCHO_PR + ANCHO_LANZO + ANCHO_HACE + ANCHO_DURO + ANCHO_ESTADO))
  fila_modelo_251=$(COLUMNS=200 formatear_fila task-start DEVKIT-13 - humano 1m 1m terminó "sonnet/esfuerzo-manual-mas-largo-que-cualquier-real r9" -/40 - 0 1 0)
  check "MODELO con un --esfuerzo manual más largo se recorta con … sin desbordar" si \
    "$([ "${#fila_modelo_251}" -eq "$((ANCHO_COLUMNAS_FIJAS + 1))" ] \
        && [[ "${fila_modelo_251:$off_modelo_251:$ANCHO_MODELO}" == *"…"* ]] && echo si || echo no)"
  unset off_modelo_251 fila_modelo_251

  # DEVKIT-134: columna PR (el enlace completo entre CARD y LANZÓ) y SKILL en
  # negrita para task-start. `pr_de_lanzamiento` primero: el número de PR de
  # cada skill real.
  check "pr_de_lanzamiento: pr-review lo recibe como su propio argumento" "41" \
    "$(pr_de_lanzamiento pr-review 41 pr-review-1)"
  check "pr_de_lanzamiento: task-fix lo lleva en el id (task-fix-<n>-<sha>)" "31" \
    "$(pr_de_lanzamiento task-fix DEVKIT-77 task-fix-31-abc1234)"
  check "pr_de_lanzamiento: task-document lo lleva en el id" "46" \
    "$(pr_de_lanzamiento task-document DEVKIT-9 task-document-46-def5678)"
  check "pr_de_lanzamiento: task-close lo lleva en el id (sin sha)" "31" \
    "$(pr_de_lanzamiento task-close - task-close-31)"
  check "pr_de_lanzamiento: task-start no tiene PR todavía" "-" \
    "$(pr_de_lanzamiento task-start DEVKIT-3 task-start-3)"

  # `url_de_pr`/`repo_name_with_owner`: el owner/repo real, con un doble de
  # `gh repo view` y REPO_NAME_WITH_OWNER_CACHE apuntando a un archivo propio
  # -no debe pisar ni ser pisado por el caché real de esta misma corrida de
  # `--test`, ya poblado al arrancar el script para ANCHO_PR.
  local pr_url_tmp gh_doble_pr_url gh_contador_pr
  pr_url_tmp=$(mktemp -d)
  gh_doble_pr_url="$pr_url_tmp/gh-doble"
  cat >"$gh_doble_pr_url" <<'FIN'
#!/usr/bin/env bash
case "$1 $2" in
  "repo view") echo 'byroncz/dotfiles' ;;
  *) exit 1 ;;
esac
FIN
  chmod +x "$gh_doble_pr_url"
  check "url_de_pr: arma el enlace completo con owner/repo de gh repo view" \
    "https://github.com/byroncz/dotfiles/pull/41" \
    "$(REPO_NAME_WITH_OWNER_CACHE="$pr_url_tmp/repo-1.cache" GH_BIN="$gh_doble_pr_url" url_de_pr 41)"
  check "url_de_pr: sin número de PR, un guion" "-" "$(url_de_pr -)"

  # Caché de verdad esta vez (no una nueva por llamada): dos lecturas seguidas
  # solo deben pagar una consulta a `gh`.
  gh_contador_pr="$pr_url_tmp/gh-contador"
  cat >"$gh_contador_pr" <<FIN
#!/usr/bin/env bash
echo x >> "$pr_url_tmp/llamadas"
echo 'o/r'
FIN
  chmod +x "$gh_contador_pr"
  REPO_NAME_WITH_OWNER_CACHE="$pr_url_tmp/repo-2.cache" GH_BIN="$gh_contador_pr" url_de_pr 1 >/dev/null
  REPO_NAME_WITH_OWNER_CACHE="$pr_url_tmp/repo-2.cache" GH_BIN="$gh_contador_pr" url_de_pr 2 >/dev/null
  check "repo_name_with_owner: una sola llamada a gh mientras la caché exista" 1 \
    "$(wc -l < "$pr_url_tmp/llamadas" | tr -d ' ')"

  # DEVKIT-134 H1: un fallo de `gh` no envenena la caché. Sobre el mismo
  # archivo, primero un doble que falla y después uno sano: la segunda
  # llamada debe volver a consultar `gh` y ya devolver el owner/repo.
  local gh_falla_pr repo_h1_cache
  gh_falla_pr="$pr_url_tmp/gh-falla"
  cat >"$gh_falla_pr" <<'FIN'
#!/usr/bin/env bash
exit 1
FIN
  chmod +x "$gh_falla_pr"
  repo_h1_cache="$pr_url_tmp/repo-h1.cache"
  check "repo_name_with_owner: '-' sin persistir cuando gh falla" "-" \
    "$(REPO_NAME_WITH_OWNER_CACHE="$repo_h1_cache" GH_BIN="$gh_falla_pr" repo_name_with_owner)"
  check "repo_name_with_owner: el fallo anterior no dejó caché" no \
    "$([ -s "$repo_h1_cache" ] && echo si || echo no)"
  check "repo_name_with_owner: se recupera en cuanto gh vuelve a responder" \
    "byroncz/dotfiles" \
    "$(REPO_NAME_WITH_OWNER_CACHE="$repo_h1_cache" GH_BIN="$gh_doble_pr_url" repo_name_with_owner)"
  unset gh_falla_pr repo_h1_cache
  rm -rf "$pr_url_tmp"

  # `formatear_fila` (DEVKIT-156): la columna PR muestra "#<número>" entre
  # CARD y LANZÓ -no la URL completa, que sigue entrando por <pr> y ANCHO_PR
  # ahora mide contra "#99999"- y "-" en la fila sin PR.
  local off_pr_134 pr_url_156 fila_con_pr_134 fila_sin_pr_134
  off_pr_134=$((ANCHO_ICONO + ANCHO_SKILL + ANCHO_CARD))
  pr_url_156="https://github.com/o/r/pull/41"
  fila_con_pr_134=$(COLUMNS=200 formatear_fila task-fix DEVKIT-12 "$pr_url_156" humano 5m 5m "en curso" opus/high 3/60 - 0 1 0)
  check "columna PR sin TTY: #<número> entre CARD y LANZÓ" \
    "$(rellenar '#41' "$ANCHO_PR")" \
    "${fila_con_pr_134:$off_pr_134:$ANCHO_PR}"
  check "columna PR sin TTY: sin la secuencia OSC 8" no \
    "$([[ "$fila_con_pr_134" == *$'\033]8;;'* ]] && echo si || echo no)"
  fila_sin_pr_134=$(COLUMNS=200 formatear_fila task-start DEVKIT-13 - bucle 1m 9m terminó sonnet/high -/40 - 0 1 0)
  check "columna PR: un guion en la fila sin PR (task-start)" \
    "$(rellenar - "$ANCHO_PR")" \
    "${fila_sin_pr_134:$off_pr_134:$ANCHO_PR}"

  # DEVKIT-156: con TTY (color_habilitado=1, el mismo color_tty que ya
  # decidía --estado) la columna PR se envuelve en el hipervínculo OSC 8 con
  # la URL completa que ya armó `url_de_pr`, y el ancho visible -la fila con
  # esos escapes quitados- mide exactamente lo mismo que la fila sin TTY.
  # "en curso" (DEVKIT-186, `color_de_estado_fila` verde-negrita) sí suma un
  # `\033[1;32m`/`\033[0m` sobre el texto de ESTADO, así que además del OSC 8
  # hay que pelar ese SGR con `sed` antes de comparar el ancho -si no, la
  # comparación de longitudes cuenta esos bytes de color como si fueran
  # columnas visibles.
  local abre_156 cierra_156 fila_con_pr_156_tty fila_con_pr_156_sin_osc
  abre_156=$'\033]8;;'"$pr_url_156"$'\033\\'
  cierra_156=$'\033]8;;\033\\'
  fila_con_pr_156_tty=$(COLUMNS=200 formatear_fila task-fix DEVKIT-12 "$pr_url_156" humano 5m 5m "en curso" opus/high 3/60 - 0 1 1)
  check "columna PR con TTY: trae el hipervínculo OSC 8 con la URL completa" si \
    "$([[ "$fila_con_pr_156_tty" == *"$abre_156"* ]] && echo si || echo no)"
  fila_con_pr_156_sin_osc=${fila_con_pr_156_tty//"$abre_156"/}
  fila_con_pr_156_sin_osc=${fila_con_pr_156_sin_osc//"$cierra_156"/}
  fila_con_pr_156_sin_osc=$(sed -E 's/\x1b\[[0-9;]*m//g' <<<"$fila_con_pr_156_sin_osc")
  check "columna PR con TTY: el texto visible mide lo mismo que sin el enlace" \
    "${#fila_con_pr_134}" "${#fila_con_pr_156_sin_osc}"
  check "columna PR sin PR (task-start) con TTY: sin la secuencia OSC 8" no \
    "$(COLUMNS=200 formatear_fila task-start DEVKIT-13 - bucle 1m 9m terminó sonnet/high -/40 - 0 1 1 \
        | { [[ "$(cat)" == *$'\033]8;;'* ]] && echo si || echo no; })"

  # DEVKIT-252: el hipervínculo envuelve solo "#<número>", no el relleno
  # hasta ANCHO_PR -si no, la terminal subraya los espacios de relleno como
  # si fueran parte del enlace. "#123" (3 dígitos) deja relleno de sobra
  # dentro de ANCHO_PR (7) para que el caso sea representativo.
  local pr_url_252 fila_con_pr_252_tty
  pr_url_252="https://github.com/o/r/pull/123"
  fila_con_pr_252_tty=$(COLUMNS=200 formatear_fila task-fix DEVKIT-12 "$pr_url_252" humano 5m 5m "en curso" opus/high 3/60 - 0 1 1)
  check "columna PR con TTY: el cierre OSC 8 llega justo después de #123, sin relleno adentro" si \
    "$([[ "$fila_con_pr_252_tty" == *"#123"$'\033]8;;\033\\'* ]] && echo si || echo no)"
  unset pr_url_252 fila_con_pr_252_tty

  unset off_pr_134 pr_url_156 fila_con_pr_134 fila_sin_pr_134 abre_156 cierra_156 \
    fila_con_pr_156_tty fila_con_pr_156_sin_osc

  # DEVKIT-156 H1: con PR y un ESTADO en negrita ("Lista para merge") a la
  # vez, cada envoltorio debe ir de <inicio> mayor a menor -si no, el
  # `\033[1;32m` de ESTADO se inserta dentro de la URL abierta por
  # `enlazar_rango` y el enlace sale corrupto.
  local pr_url_156h1 fila_pr_estado_156h1
  pr_url_156h1="https://github.com/o/r/pull/41"
  fila_pr_estado_156h1=$(COLUMNS=200 formatear_fila pr-review DEVKIT-12 "$pr_url_156h1" humano 5m 5m "Lista para merge" opus/high 3/60 - 0 1 1)
  check "PR + ESTADO en negrita con TTY: la apertura OSC 8 llega intacta" si \
    "$([[ "$fila_pr_estado_156h1" == *$'\033]8;;'"$pr_url_156h1"$'\033\\'* ]] && echo si || echo no)"
  # El texto de ESTADO envuelto por completo (código, relleno y reset) tiene
  # que aparecer intacto en algún punto de la fila -sin importar el corrimiento
  # que meta el color del icono en la posición 0, que también aplica para
  # "Lista para merge"-: si algo lo cortara a la mitad, esta sub-cadena exacta
  # ya no estaría presente.
  check "PR + ESTADO en negrita con TTY: \033[1;32m envuelve el texto de ESTADO intacto" si \
    "$([[ "$fila_pr_estado_156h1" == *$'\033[1;32m'"$(rellenar "lista para merge" "$ANCHO_ESTADO")"$'\033[0m'* ]] \
        && echo si || echo no)"
  unset pr_url_156h1 fila_pr_estado_156h1

  # SKILL en negrita solo para task-start (DEVKIT-134): distingue de un
  # vistazo la fila que abre una card de la que la continúa.
  check "SKILL en negrita para task-start" si \
    "$(COLUMNS=200 formatear_fila task-start DEVKIT-13 - bucle 1m 9m terminó sonnet/high -/40 - 0 1 1 \
        | grep -qF $'\033[1m' && echo si || echo no)"
  check "SKILL sin negrita para otra skill (task-fix)" no \
    "$(COLUMNS=200 formatear_fila task-fix DEVKIT-13 - bucle 1m 9m terminó sonnet/high -/40 - 0 1 1 \
        | grep -qF $'\033[1m' && echo si || echo no)"
  check "SKILL de task-start sin color habilitado: sin secuencias ANSI" no \
    "$(COLUMNS=200 formatear_fila task-start DEVKIT-13 - bucle 1m 9m terminó sonnet/high -/40 - 0 1 0 \
        | grep -qF $'\033[1m' && echo si || echo no)"

  # Respaldo ASCII (DEVKIT-106): un carácter equivalente por icono cuando
  # LANG/LC_ALL no declaran UTF-8 -bash cuenta bytes, no caracteres, fuera de
  # esa locale, y un icono multibyte desalinearía `rellenar`.
  check "utf8_disponible: LANG=C.UTF-8 cuenta como UTF-8" si \
    "$(LC_ALL= LANG=C.UTF-8 utf8_disponible && echo si || echo no)"
  check "utf8_disponible: LANG=C no cuenta como UTF-8" no \
    "$(LC_ALL= LANG=C utf8_disponible && echo si || echo no)"
  # DEVKIT-106 H8: LC_CTYPE manda sobre LANG, igual que en la libc -es lo que
  # decide cómo bash cuenta caracteres, aunque LANG declare UTF-8.
  check "utf8_disponible: LC_CTYPE=C gana a LANG=C.UTF-8" no \
    "$(LC_ALL= LANG=C.UTF-8 LC_CTYPE=C utf8_disponible && echo si || echo no)"
  check "icono ASCII: en curso" '*' "$(glifo_estado_fila "$(estado_de DEVKIT-57)" 0 1 0)"
  check "icono ASCII: terminó" 'ok' "$(glifo_estado_fila "$(estado_de DEVKIT-56)" 0 1 0)"
  check "icono ASCII: error" 'x' "$(glifo_estado_fila "$(estado_de DEVKIT-58)" 0 1 0)"
  check "icono ASCII: bloqueada" '!!' "$(glifo_estado_fila "$(estado_de DEVKIT-59)" 0 1 0)"
  check "icono ASCII: no arrancó" 'o' "$(glifo_estado_fila "$(estado_de DEVKIT-60)" 0 1 0)"

  # DEVKIT-153: primera columna (icono de ESTADO) en UTF-8 y en el respaldo
  # ASCII, y ESTADO como texto plano en minúscula, sin el glifo pegado -las
  # dos formas que puede tomar la tabla según `utf8_disponible`.
  local off_estado_153 fila_153
  off_estado_153=$((ANCHO_ICONO + ANCHO_SKILL + ANCHO_CARD + ANCHO_PR + ANCHO_LANZO + ANCHO_HACE + ANCHO_DURO))
  fila_153=$(LC_ALL=C.UTF-8 formatear_fila pr-review DEVKIT-100 - bucle 1m 1m "Lista para merge" fable/high -/40 - 0 1 0)
  check "primera columna en UTF-8: el glifo ✔ de 'Lista para merge'" '✔' \
    "${fila_153:0:1}"
  check "ESTADO en UTF-8: texto en minúscula, sin glifo" \
    "$(rellenar "lista para merge" "$ANCHO_ESTADO")" "${fila_153:$off_estado_153:$ANCHO_ESTADO}"

  fila_153=$(LC_ALL= LANG=C formatear_fila pr-review DEVKIT-102 - bucle 1m 1m Bloqueada fable/high -/40 - 0 1 0)
  check "primera columna en ASCII: el respaldo '!!' de la bloqueada de pr-review" \
    "$(rellenar '!!' "$ANCHO_ICONO")" "${fila_153:0:$ANCHO_ICONO}"
  check "ESTADO en ASCII: mismo texto en minúscula 'bloqueada' que el bloqueo genérico" \
    "$(rellenar bloqueada "$ANCHO_ESTADO")" "${fila_153:$off_estado_153:$ANCHO_ESTADO}"
  check "ASCII: el ancho fijo total no cambia" "$ANCHO_COLUMNAS_FIJAS" \
    "$((${#fila_153} - 1))"

  # "mergeado" y "cambios" (DEVKIT-148/132), los otros dos valores que
  # ESTADOS_CON_GLIFO agregó en minúscula.
  fila_153=$(LC_ALL=C.UTF-8 formatear_fila pr-review DEVKIT-103 - bucle 1m 1m Mergeado fable/high -/40 - 0 1 0)
  check "ESTADO: Mergeado en minúscula" "$(rellenar mergeado "$ANCHO_ESTADO")" \
    "${fila_153:$off_estado_153:$ANCHO_ESTADO}"
  fila_153=$(LC_ALL=C.UTF-8 formatear_fila pr-review DEVKIT-101 - bucle 1m 1m CAMBIOS fable/high -/40 - 0 1 0)
  check "ESTADO: CAMBIOS en minúscula" "$(rellenar cambios "$ANCHO_ESTADO")" \
    "${fila_153:$off_estado_153:$ANCHO_ESTADO}"

  # DEVKIT-153: la bloqueada de pr-review y la bloqueada genérica comparten
  # el mismo texto en ESTADO; lo que las distingue es la negrita del veredicto
  # (DEVKIT-132), no la palabra.
  fila_153=$(LC_ALL=C.UTF-8 formatear_fila task-fix DEVKIT-5 - humano 5m 5m bloqueada opus/high -/60 - 0 1 0)
  check "ESTADO: 'Bloqueada' (veredicto) y 'bloqueada' (genérica) muestran el mismo texto" \
    "$(rellenar bloqueada "$ANCHO_ESTADO")" "${fila_153:$off_estado_153:$ANCHO_ESTADO}"
  check "color: solo la 'Bloqueada' veredicto lleva negrita en ESTADO, la genérica no" "si|no" \
    "$(v=$(LC_ALL=C.UTF-8 formatear_fila pr-review DEVKIT-102 - bucle 1m 1m Bloqueada fable/high -/40 - 0 1 1 \
            | grep -qF $'\033[1;31m' && echo si || echo no)
       g=$(LC_ALL=C.UTF-8 formatear_fila task-fix DEVKIT-5 - humano 5m 5m bloqueada opus/high -/60 - 0 1 1 \
            | grep -qF $'\033[1;31m' && echo si || echo no)
       echo "$v|$g")"

  # Sin TTY / sin color (DEVKIT-153): la tabla debe seguir legible solo por
  # el texto, sin secuencias ANSI de por medio.
  check "sin color: ESTADO sigue legible por el texto, sin secuencias ANSI" si \
    "$(fila_153=$(LC_ALL=C.UTF-8 formatear_fila pr-review DEVKIT-100 - bucle 1m 1m "Lista para merge" fable/high -/40 - 0 1 0)
       printf '%s' "$fila_153" | grep -qF 'lista para merge' \
         && ! printf '%s' "$fila_153" | grep -qF $'\033[' \
         && echo si || echo no)"
  unset off_estado_153 fila_153

  # Punto de la cabecera (DEVKIT-106): verde con una fila en curso (aunque el
  # bucle esté MUERTO: la fila manda), ámbar sin ninguna pero con el bucle
  # vivo o esperando una skill, rojo con el bucle MUERTO o SIN SEÑAL.
  local filas_punto_en_curso filas_punto_sin
  filas_punto_en_curso=$'skill\tDEVKIT-1\torigen\t1s\ten curso\t-\tmodelo'
  filas_punto_sin=$'skill\tDEVKIT-1\torigen\t1s\tterminó\t-\tmodelo'
  check "punto: verde con una fila en curso, aunque el bucle esté MUERTO" si \
    "$(punto_estado "$filas_punto_en_curso" 'bucle: MUERTO, no encuentro watch.sh en ps' 0 1 1 1 \
        | grep -qF $'\033[32m' && echo si || echo no)"
  check "punto: ámbar sin filas en curso, con el bucle vivo" si \
    "$(punto_estado "$filas_punto_sin" 'bucle: vivo, último tick hace 3s' 0 1 1 1 \
        | grep -qF $'\033[33m' && echo si || echo no)"
  check "punto: ámbar sin filas en curso, con el bucle esperando una skill" si \
    "$(punto_estado "$filas_punto_sin" 'bucle: esperando pr-review-58 hace 10s' 0 1 1 1 \
        | grep -qF $'\033[33m' && echo si || echo no)"
  check "punto: rojo con el bucle MUERTO" si \
    "$(punto_estado "$filas_punto_sin" 'bucle: MUERTO, no encuentro watch.sh en ps' 0 1 1 1 \
        | grep -qF $'\033[31m' && echo si || echo no)"
  check "punto: rojo con el bucle SIN SEÑAL" si \
    "$(punto_estado "$filas_punto_sin" 'bucle: SIN SEÑAL hace 10m' 0 1 1 1 \
        | grep -qF $'\033[31m' && echo si || echo no)"
  check "punto: la palabra junto al punto (ejecutando/en espera/parado)" \
    "ejecutando|en espera|parado" \
    "$(printf '%s|%s|%s' \
        "$(punto_estado "$filas_punto_en_curso" 'bucle: MUERTO' 0 1 0 0 | cut -d' ' -f2-)" \
        "$(punto_estado "$filas_punto_sin" 'bucle: vivo, último tick hace 1s' 0 1 0 0 | cut -d' ' -f2-)" \
        "$(punto_estado "$filas_punto_sin" 'bucle: MUERTO' 0 1 0 0 | cut -d' ' -f2-)")"
  check "punto: alterna ● lleno y ○ hueco entre dos refrescos de --seguir" '●|○' \
    "$(printf '%s|%s' \
        "$(punto_estado "$filas_punto_en_curso" 'bucle: vivo' 0 0 1 0 | cut -d' ' -f1)" \
        "$(punto_estado "$filas_punto_en_curso" 'bucle: vivo' 1 0 1 0 | cut -d' ' -f1)")"
  check "punto: en una sola foto (--foto, o sin tty) no parpadea, siempre lleno" '●|●' \
    "$(printf '%s|%s' \
        "$(punto_estado "$filas_punto_en_curso" 'bucle: vivo' 0 1 1 0 | cut -d' ' -f1)" \
        "$(punto_estado "$filas_punto_en_curso" 'bucle: vivo' 1 1 1 0 | cut -d' ' -f1)")"
  check "punto ASCII: alterna * lleno y o hueco" '*|o' \
    "$(printf '%s|%s' \
        "$(punto_estado "$filas_punto_en_curso" 'bucle: vivo' 0 0 0 0 | cut -d' ' -f1)" \
        "$(punto_estado "$filas_punto_en_curso" 'bucle: vivo' 1 0 0 0 | cut -d' ' -f1)")"

  # Iconos de `--tablero` (DEVKIT-106): mismo set, sobre el Estado de Notion.
  check "icono tablero: En progreso gira como en curso" '⠿' "$(glifo_estado_tablero "En progreso" 0 1 1)"
  check "icono tablero: Revisión automática gira como en curso" '⠿' \
    "$(glifo_estado_tablero "Revisión automática" 0 1 1)"
  check "icono tablero: Lista para merge" '✔' "$(glifo_estado_tablero "Lista para merge" 0 1 1)"
  check "icono tablero: Lista, la cola, todavía sin lanzar" '○' "$(glifo_estado_tablero Lista 0 1 1)"
  check "icono tablero: Bloqueada" '⊘' "$(glifo_estado_tablero Bloqueada 0 1 1)"
  # DEVKIT-186: mismo verde-negrita que "en curso" en --estado, para las dos
  # cards que ya comparten el girador (`glifo_estado_tablero`).
  check "color tablero: En progreso, verde y negrita" verde-negrita \
    "$(color_de_estado_tablero "En progreso")"
  check "color tablero: Revisión automática, verde y negrita" verde-negrita \
    "$(color_de_estado_tablero "Revisión automática")"
  check "formatear_fila_tablero: En progreso pinta el girador en verde y negrita" si \
    "$(formatear_fila_tablero DEVKIT-1 "En progreso" feature - 0 1 1 \
        | grep -qF $'\033[1;32m' && echo si || echo no)"
  # DEVKIT-252: mismo patrón que en `formatear_fila` -el hipervínculo envuelve
  # solo "#<número>", no el relleno hasta ANCHO_PR.
  check "formatear_fila_tablero con TTY: el cierre OSC 8 llega justo después de #123, sin relleno adentro" si \
    "$(TERM_PROGRAM= formatear_fila_tablero DEVKIT-1 "En progreso" feature "https://github.com/o/r/pull/123" 0 1 1 \
        | { [[ "$(cat)" == *"#123"$'\033]8;;\033\\'* ]] && echo si || echo no; })"

  # `agentes_en_curso_rapido` (DEVKIT-63) cuenta lo mismo que `estado_filas`
  # sobre este mismo watch.log: DEVKIT-57 (proceso vivo) y DEVKIT-61 (gracia).
  check "agentes_en_curso_rapido coincide con las filas en curso de estado_filas" 2 \
    "$(PS_BIN="$pslist" LOCK="$est/skill.lock" agentes_en_curso_rapido "$est/watch.log" "$ahora")"

  # DEVKIT-97 (ampliación del 19:07): ESTADO describe solo el lanzamiento; un
  # bloqueo posterior a que este ya terminó es de otra corrida, no de esta
  # fila -acá, de un `task-block.sh` corrido a mano bastante después, sin
  # ningún lanzamiento entre medio que "reclame" la Clave para sí mismo y
  # corte la búsqueda antes de tiempo.
  local log_bloqueo_tardio pslist_bloqueo_tardio
  log_bloqueo_tardio="$tmp/bloqueo-tardio-watch.log"
  cat >"$log_bloqueo_tardio" <<FIN
2026-09-16T08:00:00Z task-start-94 lanzando (origen=humano) modelo=opus esfuerzo=high ronda=1: "/task-start DEVKIT-94" log=$est/task-start-94b.log
2026-09-16T08:06:00Z devkit-run "/task-start DEVKIT-94" terminado [task-start-94]: modelo=opus esfuerzo=high ronda=1 :: OK
2026-09-16T09:00:00Z task-block.sh DEVKIT-94 Bloqueada desde Lista para merge: motivo ajeno a este lanzamiento.
FIN
  pslist_bloqueo_tardio="$tmp/ps-bloqueo-tardio"
  printf '#!/usr/bin/env bash\n' >"$pslist_bloqueo_tardio"
  chmod +x "$pslist_bloqueo_tardio"
  check "ESTADO no hereda un bloqueo posterior a su propio cierre" "terminó" \
    "$(PS_BIN="$pslist_bloqueo_tardio" LOCK="$est/skill.lock" estado_filas "$log_bloqueo_tardio" "$ahora" \
        | awk -F'\t' '$2 == "DEVKIT-94" {print $5}')"

  # DEVKIT-97 H3: block_pr en watch.sh (tres ciclos sin OK, task-fix vacío dos
  # veces) siempre bloquea DESPUÉS del "terminado" del lanzamiento que cortó,
  # a diferencia de un task-block.sh corrido a mano (el caso de arriba): su
  # propia línea "PR #N (Clave) ...: bloqueando con task-block.sh" precede a
  # la de "Bloqueada" sin ningún lanzamiento nuevo entre medio, y sí debe
  # atribuirse a esta fila.
  local log_bloqueo_pr pslist_bloqueo_pr
  log_bloqueo_pr="$tmp/bloqueo-pr-watch.log"
  cat >"$log_bloqueo_pr" <<FIN
2026-09-16T11:20:00Z task-fix-61-abc lanzando (origen=bucle) modelo=opus esfuerzo=high ronda=1: "/task-fix DEVKIT-95" log=$est/task-fix-61-abc.log
2026-09-16T11:25:00Z task-fix-61-abc terminado: modelo=opus esfuerzo=high costo=1.0 turnos=9 :: nada que corregir
2026-09-16T11:25:05Z PR #61 (DEVKIT-95) 3 ciclos sin OK: bloqueando con task-block.sh
2026-09-16T11:25:10Z task-block.sh DEVKIT-95 Bloqueada desde Revisión automática: Tres ciclos de revisión y corrección sin veredicto OK en el PR https://github.com/o/r/pull/61
2026-09-16T11:25:11Z task-block-61 terminado: bash :: task-block: DEVKIT-95 Bloqueada desde Revisión automática
FIN
  pslist_bloqueo_pr="$tmp/ps-bloqueo-pr"
  printf '#!/usr/bin/env bash\n' >"$pslist_bloqueo_pr"
  chmod +x "$pslist_bloqueo_pr"
  check "block_pr: el bloqueo tras el cierre de la fila que cortó sí se le atribuye" "bloqueada" \
    "$(PS_BIN="$pslist_bloqueo_pr" LOCK="$est/skill.lock" estado_filas "$log_bloqueo_pr" "$ahora" \
        | awk -F'\t' '$2 == "DEVKIT-95" {print $5}')"
  check "block_pr: el detalle trae el motivo de Bloqueada, no el de la línea bloqueando" \
    "Tres ciclos de revisión y corrección sin veredicto OK en el PR https://github.com/o/r/pull/61" \
    "$(PS_BIN="$pslist_bloqueo_pr" LOCK="$est/skill.lock" estado_filas "$log_bloqueo_pr" "$ahora" \
        | awk -F'\t' '$2 == "DEVKIT-95" {print $6}')"

  # DEVKIT-97 H6: atender_fix reintenta task-fix sobre la misma Clave antes de
  # que block_pr corte al tercer ciclo. Un lanzamiento nuevo de la Clave debe
  # cortar la lectura del awk de arriba (como ya hace el primer awk), no solo
  # resetear su marca: si sigue leyendo, el bloqueo del último task-fix
  # también se le atribuye a la fila del primero.
  local log_bloqueo_pr_doble pslist_bloqueo_pr_doble
  log_bloqueo_pr_doble="$tmp/bloqueo-pr-doble-watch.log"
  cat >"$log_bloqueo_pr_doble" <<FIN
2026-09-16T11:20:00Z task-fix-61-abc lanzando (origen=bucle) modelo=opus esfuerzo=high ronda=1: "/task-fix DEVKIT-95" log=$est/task-fix-61-abc.log
2026-09-16T11:25:00Z task-fix-61-abc terminado: modelo=opus esfuerzo=high costo=1.0 turnos=9 :: nada que corregir
2026-09-16T11:26:00Z task-fix-62-abc lanzando (origen=bucle) modelo=opus esfuerzo=high ronda=2: "/task-fix DEVKIT-95" log=$est/task-fix-62-abc.log
2026-09-16T11:30:00Z task-fix-62-abc terminado: modelo=opus esfuerzo=high costo=1.0 turnos=9 :: nada que corregir
2026-09-16T11:30:05Z PR #61 (DEVKIT-95) 3 ciclos sin OK: bloqueando con task-block.sh
2026-09-16T11:30:10Z task-block.sh DEVKIT-95 Bloqueada desde Revisión automática: Tres ciclos de revisión y corrección sin veredicto OK en el PR https://github.com/o/r/pull/61
2026-09-16T11:30:11Z task-block-61 terminado: bash :: task-block: DEVKIT-95 Bloqueada desde Revisión automática
FIN
  pslist_bloqueo_pr_doble="$tmp/ps-bloqueo-pr-doble"
  printf '#!/usr/bin/env bash\n' >"$pslist_bloqueo_pr_doble"
  chmod +x "$pslist_bloqueo_pr_doble"
  check "block_pr con reintento: el lanzamiento anterior de la Clave no hereda el bloqueo" "terminó" \
    "$(PS_BIN="$pslist_bloqueo_pr_doble" LOCK="$est/skill.lock" estado_filas "$log_bloqueo_pr_doble" "$ahora" \
        | awk -F'\t' '$2 == "DEVKIT-95"' | sed -n '1p' | cut -f5)"
  check "block_pr con reintento: el último lanzamiento sí sale bloqueada" "bloqueada" \
    "$(PS_BIN="$pslist_bloqueo_pr_doble" LOCK="$est/skill.lock" estado_filas "$log_bloqueo_pr_doble" "$ahora" \
        | awk -F'\t' '$2 == "DEVKIT-95"' | sed -n '2p' | cut -f5)"

  # DEVKIT-247: un corte que murió antes de dejar un resumen ("murió sin
  # resumen", sin proceso vivo, sin línea de cierre en watch.log) mostraba
  # solo eso en DETALLE -ni una pista de la causa real-. Ahora suma la última
  # línea real del log, el caso de origen: `env`/`claude` muriendo con
  # "Argument list too long" antes de escribir un solo carácter de JSON.
  local log_crash_est
  log_crash_est="$tmp/crash-detalle-247.log"
  printf '/usr/bin/env: Argument list too long\n' >"$log_crash_est"
  local log_sin_resumen pslist_sin_resumen
  log_sin_resumen="$tmp/sin-resumen-247-watch.log"
  cat >"$log_sin_resumen" <<FIN
2026-09-16T11:55:00Z pr-review-247-abc lanzando (origen=bucle): "/pr-review 247" log=$log_crash_est
FIN
  pslist_sin_resumen="$tmp/ps-sin-resumen-247"
  printf '#!/usr/bin/env bash\n' >"$pslist_sin_resumen"
  chmod +x "$pslist_sin_resumen"
  check "murió sin resumen: la fila sigue como error" "error" \
    "$(PS_BIN="$pslist_sin_resumen" LOCK="$est/skill.lock" estado_filas "$log_sin_resumen" "$ahora" \
        | awk -F'\t' '$2 == "-" && $1 == "pr-review" {print $5}')"
  check "murió sin resumen: DETALLE trae la última línea real del log, no solo la frase genérica" 1 \
    "$(PS_BIN="$pslist_sin_resumen" LOCK="$est/skill.lock" estado_filas "$log_sin_resumen" "$ahora" \
        | awk -F'\t' '$2 == "-" && $1 == "pr-review" {print $6}' | grep -c 'Argument list too long')"

  # DEVKIT-185 H3 (revisión sobre el PR #129): la línea de cierre de una
  # skill matada por tope de tiempo, en sus dos formas -bucle (watch.sh,
  # "ALARMA: <id> terminó con error") y --worker (devkit-run.sh, "devkit-run
  # \"...\" falló (rc=N) [<id>]")-, deja la fila como error con "tope de
  # tiempo" en el detalle, no el rc del SIGTERM/SIGKILL.
  local log_tope_bucle pslist_tope
  log_tope_bucle="$tmp/tope-bucle-watch.log"
  cat >"$log_tope_bucle" <<FIN
2026-09-19T10:00:00Z task-fix-33-abc lanzando (origen=bucle) modelo=opus esfuerzo=high ronda=1: "/task-fix DEVKIT-96" log=$est/task-fix-33-abc.log
2026-09-19T10:20:00Z ALARMA: task-fix-33-abc terminó con error (rc=143): tope de tiempo, matada a los 20 min; ver $est/task-fix-33-abc.log
FIN
  pslist_tope="$tmp/ps-tope"
  printf '#!/usr/bin/env bash\n' >"$pslist_tope"
  chmod +x "$pslist_tope"
  check "tope de tiempo (bucle): la fila queda como error" "error" \
    "$(PS_BIN="$pslist_tope" LOCK="$est/skill.lock" estado_filas "$log_tope_bucle" "$ahora" \
        | awk -F'\t' '$2 == "DEVKIT-96" {print $5}')"
  check "tope de tiempo (bucle): el detalle es tope de tiempo, no el rc" 1 \
    "$(PS_BIN="$pslist_tope" LOCK="$est/skill.lock" estado_filas "$log_tope_bucle" "$ahora" \
        | awk -F'\t' '$2 == "DEVKIT-96" {print $6}' | grep -c '^tope de tiempo;')"

  local log_tope_worker
  log_tope_worker="$tmp/tope-worker-watch.log"
  cat >"$log_tope_worker" <<FIN
2026-09-19T11:00:00Z pr-review-9-def lanzando (origen=humano) modelo=opus esfuerzo=high ronda=1: "/pr-review 9" log=$est/pr-review-9-def.log
2026-09-19T11:15:00Z devkit-run "/pr-review 9" falló (rc=143) [pr-review-9-def]: tope de tiempo, matada a los 15 min; ver $est/pr-review-9-def.log
FIN
  check "tope de tiempo (--worker): la fila queda como error" "error" \
    "$(PS_BIN="$pslist_tope" LOCK="$est/skill.lock" estado_filas "$log_tope_worker" "$ahora" \
        | awk -F'\t' '$1 == "pr-review" {print $5}')"
  check "tope de tiempo (--worker): el detalle es tope de tiempo, no el rc" 1 \
    "$(PS_BIN="$pslist_tope" LOCK="$est/skill.lock" estado_filas "$log_tope_worker" "$ahora" \
        | awk -F'\t' '$1 == "pr-review" {print $6}' | grep -c '^tope de tiempo;')"

  # DEVKIT-81: columna modelo, con las dos formas de la línea "lanzando" en el
  # mismo log -la vieja, sin modelo=/esfuerzo=/ronda=, y la nueva.
  local modelo_log
  modelo_log="$tmp/modelo-watch.log"
  : >"$est/task-document-1.log"
  : >"$est/task-fix-3.log"
  cat >"$modelo_log" <<FIN
2026-09-16T11:55:00Z task-document-1 lanzando (origen=task-close) modelo=sonnet esfuerzo=high ronda=1: "/task-document DEVKIT-70" log=$est/task-document-1.log
2026-09-16T11:56:00Z task-fix-3 lanzando (origen=humano): "/task-fix DEVKIT-71" log=$est/task-fix-3.log
FIN
  local filas_modelo
  filas_modelo=$(PS_BIN="$pslist" LOCK="$est/skill.lock" estado_filas "$modelo_log" "$ahora")
  check "columna modelo: línea lanzando nueva, con ronda" "sonnet/high r1" \
    "$(printf '%s\n' "$filas_modelo" | awk -F'\t' '$2 == "DEVKIT-70" {print $7}')"
  check "columna modelo: línea lanzando vieja, sin modelo=, es -" "-" \
    "$(printf '%s\n' "$filas_modelo" | awk -F'\t' '$2 == "DEVKIT-71" {print $7}')"

  # DEVKIT-81, regla sin excepción: un `claude -p` vivo sin línea "lanzando"
  # aparece como fila `sin registro`. La sonda de modelo (`-p ok`) y la
  # lectura de cuota (`-p /usage`) no cuentan, aunque estén vivas.
  local pslist_reg
  pslist_reg="$tmp/ps-sinregistro"
  cat >"$pslist_reg" <<FIN
#!/usr/bin/env bash
cat <<TABLA
501 $doble -p ok --model modelo-x --output-format json
502 $doble -p /usage --output-format json
503 $doble -p /pr-review 99 --model opus --effort high --output-format json
TABLA
FIN
  chmod +x "$pslist_reg"
  local filas_reg
  filas_reg=$(PS_BIN="$pslist_reg" CLAUDE_BIN="$doble" LOCK="$est/skill.lock" estado_filas "$est/watch.log" "$ahora")
  check "sin registro: un claude -p sin línea lanzando aparece, uno solo" 1 \
    "$(printf '%s\n' "$filas_reg" | awk -F'\t' '$5 == "sin registro"' | wc -l | tr -d ' ')"
  check "sin registro: el detalle trae el pid y el prompt" \
    "$doble -p vivo (pid 503) sin línea lanzando: /pr-review 99" \
    "$(printf '%s\n' "$filas_reg" | awk -F'\t' '$5 == "sin registro" {print $6}')"
  check "sin registro: la sonda de modelo (-p ok) no cuenta" 0 \
    "$(printf '%s\n' "$filas_reg" | grep -c 'pid 501')"
  check "sin registro: la lectura de cuota (-p /usage) no cuenta" 0 \
    "$(printf '%s\n' "$filas_reg" | grep -c 'pid 502')"

  # DEVKIT-253: comparar el ejecutable resuelto contra $CLAUDE_BIN, no el
  # texto "claude": un doble de `--test`/`watch-test.sh` (`claude-doble`,
  # `claude-lento`, vivos unos segundos en /tmp mientras un agente que
  # trabaja sobre el propio devkit corre las pruebas) recibe `-p <prompt>`
  # igual que el binario real, pero no debe colar como si lo fuera.
  local pslist_doble_ajeno
  pslist_doble_ajeno="$tmp/ps-doble-ajeno"
  cat >"$pslist_doble_ajeno" <<FIN
#!/usr/bin/env bash
cat <<TABLA
504 /tmp/x/claude-doble -p /task-fix DEVKIT-9 --model opus --effort high --output-format json
TABLA
FIN
  chmod +x "$pslist_doble_ajeno"
  check "sin registro: un doble de las pruebas (ejecutable distinto de CLAUDE_BIN) no produce fila" 0 \
    "$(PS_BIN="$pslist_doble_ajeno" LOCK="$est/skill.lock" estado_filas "$est/watch.log" "$ahora" \
        | awk -F'\t' '$5 == "sin registro"' | wc -l | tr -d ' ')"
  local pslist_bin_real
  pslist_bin_real="$tmp/ps-bin-real"
  cat >"$pslist_bin_real" <<FIN
#!/usr/bin/env bash
cat <<TABLA
505 $doble -p /task-fix DEVKIT-9 --model opus --effort high --output-format json
TABLA
FIN
  chmod +x "$pslist_bin_real"
  check "sin registro: el mismo ps, con el binario real (CLAUDE_BIN), sí produce fila" 1 \
    "$(PS_BIN="$pslist_bin_real" CLAUDE_BIN="$doble" LOCK="$est/skill.lock" estado_filas "$est/watch.log" "$ahora" \
        | awk -F'\t' '$5 == "sin registro"' | wc -l | tr -d ' ')"
  check "sin registro: el detalle de un ejecutable real incluye la ruta y el pid" \
    "$doble -p vivo (pid 505) sin línea lanzando: /task-fix DEVKIT-9" \
    "$(PS_BIN="$pslist_bin_real" CLAUDE_BIN="$doble" LOCK="$est/skill.lock" estado_filas "$est/watch.log" "$ahora" \
        | awk -F'\t' '$5 == "sin registro" {print $6}')"

  # H9 de pr-review en el PR #135: el `claude -p --model ...` sin prompt en
  # argv (DEVKIT-247, el `case` de arriba en `filas_sin_registro`) sigue la
  # misma regla sin excepción cuando no hay ningún lanzamiento activo, y no
  # duplica un lanzamiento real cuando sí lo hay -`skill.lock` nunca deja
  # correr más de un `claude -p` real a la vez, así que ese `pid` ya es el de
  # ese lanzamiento activo, aunque no se pueda decir cuál con más de uno-.
  local pslist_stdin log_stdin_sin log_stdin_activo
  pslist_stdin="$tmp/ps-sinregistro-stdin"
  cat >"$pslist_stdin" <<FIN
#!/usr/bin/env bash
cat <<TABLA
601 $doble -p --model opus --effort high --output-format json
TABLA
FIN
  chmod +x "$pslist_stdin"
  log_stdin_sin="$tmp/sin-activos-watch.log"
  : >"$log_stdin_sin"
  local filas_stdin_sin
  filas_stdin_sin=$(PS_BIN="$pslist_stdin" CLAUDE_BIN="$doble" LOCK="$est/skill.lock" estado_filas "$log_stdin_sin" "$ahora")
  check "sin registro (DEVKIT-247, prompt por stdin): sin lanzamientos activos, aparece" 1 \
    "$(printf '%s\n' "$filas_stdin_sin" | awk -F'\t' '$5 == "sin registro"' | wc -l | tr -d ' ')"
  check "sin registro (DEVKIT-247, prompt por stdin): el detalle nombra el pid, sin prompt" \
    "$doble -p vivo (pid 601) sin línea lanzando (prompt por stdin)" \
    "$(printf '%s\n' "$filas_stdin_sin" | awk -F'\t' '$5 == "sin registro" {print $6}')"

  log_stdin_activo="$tmp/con-activo-watch.log"
  : >"$est/task-fix-stdin.log"
  printf '%s task-fix-stdin lanzando (origen=humano) modelo=opus esfuerzo=high ronda=1: "/task-fix DEVKIT-247" log=%s/task-fix-stdin.log\n' \
    "$(date -u -d "@$ahora" +%FT%TZ)" "$est" >"$log_stdin_activo"
  check "sin registro (DEVKIT-247, prompt por stdin): con un lanzamiento activo, no duplica la fila" 0 \
    "$(PS_BIN="$pslist_stdin" CLAUDE_BIN="$doble" LOCK="$est/skill.lock" estado_filas "$log_stdin_activo" "$ahora" \
        | awk -F'\t' '$5 == "sin registro"' | wc -l | tr -d ' ')"

  # DEVKIT-81 H2: un prompt de más de 120 caracteres queda cortado en la
  # línea "lanzando" (`prompt_en_linea`); comparar el `ps` crudo, sin cortar,
  # contra esa forma daba un falso "sin registro".
  local comentario_largo prompt_largo log_largo pslist_largo
  comentario_largo="comentario humano bastante extenso que agrega contexto de sobra para superar el corte de ciento veinte caracteres que aplica prompt_en_linea sobre la línea lanzando"
  prompt_largo="/task-fix DEVKIT-99 $comentario_largo"
  log_largo="$tmp/largo-watch.log"
  : >"$est/task-fix-99.log"
  printf '%s task-fix-99 lanzando (origen=humano) modelo=opus esfuerzo=high ronda=1: "%s" log=%s/task-fix-99.log\n' \
    "$(date -u -d "@$ahora" +%FT%TZ)" "$(prompt_en_linea "$prompt_largo")" "$est" >"$log_largo"
  pslist_largo="$tmp/ps-largo"
  cat >"$pslist_largo" <<FIN
#!/usr/bin/env bash
cat <<TABLA
701 $doble -p $prompt_largo --model opus --effort high --output-format json
TABLA
FIN
  chmod +x "$pslist_largo"
  check "sin registro: un prompt de más de 120 caracteres no cae en sin registro" 0 \
    "$(PS_BIN="$pslist_largo" CLAUDE_BIN="$doble" LOCK="$est/skill.lock" estado_filas "$log_largo" "$ahora" \
        | awk -F'\t' '$5 == "sin registro"' | wc -l | tr -d ' ')"

  # DEVKIT-81 H2: comillas en el prompt (un comentario humano puede traerlas)
  # se convierten en espacios al escribir la línea "lanzando"
  # (`prompt_en_linea`); el `ps` crudo las conserva. Sin normalizar el lado
  # de `ps` antes de comparar, esto también daba un falso "sin registro".
  local comentario_comillas prompt_comillas log_comillas pslist_comillas
  comentario_comillas='dice "cuidado con esto" en el comentario'
  prompt_comillas="/task-fix DEVKIT-88 $comentario_comillas"
  log_comillas="$tmp/comillas-watch.log"
  : >"$est/task-fix-88.log"
  printf '%s task-fix-88 lanzando (origen=humano) modelo=opus esfuerzo=high ronda=1: "%s" log=%s/task-fix-88.log\n' \
    "$(date -u -d "@$ahora" +%FT%TZ)" "$(prompt_en_linea "$prompt_comillas")" "$est" >"$log_comillas"
  pslist_comillas="$tmp/ps-comillas"
  cat >"$pslist_comillas" <<FIN
#!/usr/bin/env bash
cat <<TABLA
702 $doble -p $prompt_comillas --model opus --effort high --output-format json
TABLA
FIN
  chmod +x "$pslist_comillas"
  check "sin registro: un prompt con comillas normaliza igual que la línea lanzando" 0 \
    "$(PS_BIN="$pslist_comillas" CLAUDE_BIN="$doble" LOCK="$est/skill.lock" estado_filas "$log_comillas" "$ahora" \
        | awk -F'\t' '$5 == "sin registro"' | wc -l | tr -d ' ')"

  # DEVKIT-81 H10: un comentario humano que trae " --" (por ejemplo "no uses
  # --forzar aquí") no debe cortarse ahí: en el `claude -p <prompt> --model
  # ...` con el prompt en argv (`modelo_disponible`, o un binario viejo
  # todavía vivo en medio de un `devkit recreate`, DEVKIT-247) `--model` va
  # justo después del prompt, así que cortar en el primer " --" partía el
  # prompt antes de tiempo y daba un falso "sin registro".
  local comentario_guiones prompt_guiones log_guiones pslist_guiones
  comentario_guiones="no uses --forzar aquí"
  prompt_guiones="/task-fix DEVKIT-91 $comentario_guiones"
  log_guiones="$tmp/guiones-watch.log"
  : >"$est/task-fix-91.log"
  printf '%s task-fix-91 lanzando (origen=humano) modelo=opus esfuerzo=high ronda=1: "%s" log=%s/task-fix-91.log\n' \
    "$(date -u -d "@$ahora" +%FT%TZ)" "$(prompt_en_linea "$prompt_guiones")" "$est" >"$log_guiones"
  pslist_guiones="$tmp/ps-guiones"
  cat >"$pslist_guiones" <<FIN
#!/usr/bin/env bash
cat <<TABLA
703 $doble -p $prompt_guiones --model opus --effort high --output-format json
TABLA
FIN
  chmod +x "$pslist_guiones"
  check "sin registro: un comentario humano con -- no se corta ahí" 0 \
    "$(PS_BIN="$pslist_guiones" CLAUDE_BIN="$doble" LOCK="$est/skill.lock" estado_filas "$log_guiones" "$ahora" \
        | awk -F'\t' '$5 == "sin registro"' | wc -l | tr -d ' ')"

  # DEVKIT-81 H2: un lanzamiento fuera de la cola visible (ESTADO_FILAS, 20
  # por defecto) sigue vivo y no debe salir como "sin registro"; antes,
  # `prompts_vistos` solo se llenaba con la cola recortada.
  local log_cola pslist_cola i
  log_cola="$tmp/cola-watch.log"
  : >"$est/task-vieja.log"
  printf '%s task-vieja lanzando (origen=humano) modelo=opus esfuerzo=high ronda=1: "/task-fix DEVKIT-77" log=%s/task-vieja.log\n' \
    "$(date -u -d "@$((ahora - 3600))" +%FT%TZ)" "$est" >"$log_cola"
  for i in $(seq 1 25); do
    printf '%s relleno-%d lanzando (origen=humano) modelo=opus esfuerzo=high ronda=1: "/task-fix DEVKIT-%d" log=%s/relleno-%d.log\n' \
      "$(date -u -d "@$((ahora - 3600 + i))" +%FT%TZ)" "$i" "$((900 + i))" "$est" "$i" >>"$log_cola"
    printf '%s devkit-run "/task-fix DEVKIT-%d" terminado [relleno-%d]: modelo=opus esfuerzo=high ronda=1 :: ok\n' \
      "$(date -u -d "@$((ahora - 3600 + i + 1))" +%FT%TZ)" "$((900 + i))" "$i" >>"$log_cola"
  done
  pslist_cola="$tmp/ps-cola"
  cat >"$pslist_cola" <<FIN
#!/usr/bin/env bash
cat <<TABLA
801 $doble -p /task-fix DEVKIT-77 --model opus --effort high --output-format json
TABLA
FIN
  chmod +x "$pslist_cola"
  check "sin registro: un lanzamiento fuera de la cola visible sigue contando como activo" 0 \
    "$(PS_BIN="$pslist_cola" CLAUDE_BIN="$doble" LOCK="$est/skill.lock" estado_filas "$log_cola" "$ahora" \
        | awk -F'\t' '$5 == "sin registro"' | wc -l | tr -d ' ')"

  # DEVKIT-97 (ampliación del 17:11 sobre DEVKIT-94): desde DEVKIT-90,
  # `--worker` arma `prompt_pleno` para task-start con el volcado de la card
  # bajo "## Card", y eso es lo que llega al `claude -p` real -no el prompt
  # corto que quedó en la línea "lanzando"-. Comparar por identidad
  # (skill+primer argumento) evita el falso "sin registro" con un prompt de
  # miles de caracteres, y evita el propio motivo largo en su DETALLE
  # -que antes ocupaba muchas líneas de pantalla- porque directamente no
  # aparece esa fila.
  local card_larga prompt_card log_card pslist_card
  card_larga="- Clave: DEVKIT-94
- Objetivo: $(printf 'texto de relleno de la card real %.0s' $(seq 1 100))"
  prompt_card=$(printf '/task-start DEVKIT-94  ## Card %s' "$(printf '%s' "$card_larga" | tr '\n' ' ')")
  check "el prompt de la card de prueba supera los 3000 caracteres" si \
    "$([ "${#prompt_card}" -gt 3000 ] && echo si || echo no)"
  log_card="$tmp/card-watch.log"
  : >"$est/task-start-94.log"
  printf '%s task-start-94 lanzando (origen=humano) modelo=opus esfuerzo=high ronda=1: "/task-start DEVKIT-94" log=%s/task-start-94.log\n' \
    "$(date -u -d "@$ahora" +%FT%TZ)" "$est" >"$log_card"
  pslist_card="$tmp/ps-card"
  cat >"$pslist_card" <<FIN
#!/usr/bin/env bash
cat <<TABLA
701 bash devkit-run.sh --worker /task-start DEVKIT-94 $est/task-start-94.log opus high 40
801 $doble -p $prompt_card --model opus --effort high --output-format json
TABLA
FIN
  chmod +x "$pslist_card"
  local filas_card
  filas_card=$(PS_BIN="$pslist_card" CLAUDE_BIN="$doble" LOCK="$est/skill.lock" estado_filas "$log_card" "$ahora")
  check "task-start con la card completa en ps: una sola fila, sin sin registro" "1|0" \
    "$(printf '%s\n' "$filas_card" | awk -F'\t' '$2 == "DEVKIT-94" {c++} $5 == "sin registro" {s++} END{print (c+0)"|"(s+0)}')"
  check "task-start con la card completa en ps: la fila queda en curso" "en curso" \
    "$(printf '%s\n' "$filas_card" | awk -F'\t' '$2 == "DEVKIT-94" {print $5}')"

  # DEVKIT-81 H11: un lanzamiento que ya terminó no debe seguir "cubriendo"
  # a un `claude -p` vivo que repite su mismo prompt -por ejemplo, la misma
  # revisión relanzada a mano después de que la primera terminó.
  local log_repetido pslist_repetido
  log_repetido="$tmp/repetido-watch.log"
  : >"$est/pr-review-58.log"
  printf '%s pr-review-58 lanzando (origen=humano) modelo=opus esfuerzo=high ronda=1: "/pr-review 58" log=%s/pr-review-58.log\n' \
    "$(date -u -d "@$((ahora - 60))" +%FT%TZ)" "$est" >"$log_repetido"
  printf '%s devkit-run "/pr-review 58" terminado [pr-review-58]: modelo=opus esfuerzo=high ronda=1 :: ok\n' \
    "$(date -u -d "@$((ahora - 30))" +%FT%TZ)" >>"$log_repetido"
  pslist_repetido="$tmp/ps-repetido"
  cat >"$pslist_repetido" <<FIN
#!/usr/bin/env bash
cat <<TABLA
901 $doble -p /pr-review 58 --model opus --effort high --output-format json
TABLA
FIN
  chmod +x "$pslist_repetido"
  check "sin registro: un lanzamiento ya terminado no cubre un claude -p vivo que repite su prompt" 1 \
    "$(PS_BIN="$pslist_repetido" CLAUDE_BIN="$doble" LOCK="$est/skill.lock" estado_filas "$log_repetido" "$ahora" \
        | awk -F'\t' '$5 == "sin registro"' | wc -l | tr -d ' ')"

  # DEVKIT-81 H6: `lanzamientos()` filtra primero con `grep -nF` antes del
  # `while`/`BASH_REMATCH` en bash puro. Con 20 000 líneas, la versión sin
  # filtrar tardaba cerca de 1 s; `agentes_en_curso_rapido` la llama en cada
  # prompt del shell, con un presupuesto de 50 ms (`prompt-status.sh`).
  local log_grande t0_grande t1_grande ms_grande
  log_grande="$tmp/grande-watch.log"
  : >"$log_grande"
  for i in $(seq 1 19980); do printf '2026-09-16T11:00:00Z ruido de relleno %s\n' "$i"; done >>"$log_grande"
  printf '2026-09-16T11:59:58Z task-fix-grande lanzando (origen=humano) modelo=opus esfuerzo=high ronda=1: "/task-fix DEVKIT-88" log=%s/task-fix-grande.log\n' \
    "$est" >>"$log_grande"
  t0_grande=$(date +%s%N)
  lanzamientos "$log_grande" >/dev/null
  t1_grande=$(date +%s%N)
  ms_grande=$(( (t1_grande - t0_grande) / 1000000 ))
  check "lanzamientos con 20 000 líneas corre bajo 300ms" si \
    "$([ "$ms_grande" -lt 300 ] && echo si || echo "no (${ms_grande}ms)")"

  # DEVKIT-81: una fila `en curso` que pasa SKILL_TIMEOUT se marca `lento`,
  # igual que la alarma de watch_long_running en watch.sh.
  local lento_log lento_ts pslist_lento
  lento_log="$tmp/lento-watch.log"
  lento_ts=$(date -u -d "@$((ahora - SKILL_TIMEOUT - 100))" +%FT%TZ)
  printf '%s task-fix-9 lanzando (origen=humano) modelo=opus esfuerzo=high ronda=1: "/task-fix DEVKIT-90" log=%s/task-fix-9.log\n' \
    "$lento_ts" "$est" >"$lento_log"
  pslist_lento="$tmp/ps-lento"
  printf '#!/usr/bin/env bash\necho "601 bash devkit-run.sh --worker /task-fix DEVKIT-90 %s/task-fix-9.log opus high 40"\n' "$est" >"$pslist_lento"
  chmod +x "$pslist_lento"
  check "lento: una fila en curso que pasa SKILL_TIMEOUT se marca" "en curso|lento" \
    "$(PS_BIN="$pslist_lento" LOCK="$est/skill.lock" estado_filas "$lento_log" "$ahora" \
        | awk -F'\t' '$2 == "DEVKIT-90" {print $5"|"$6}')"
  # DEVKIT-106: "lento" suma su propio icono ámbar delante del detalle,
  # aparte del girador de ESTADO -son dos alarmas distintas, sigue en curso
  # pero además va lento. LC_ALL=C.UTF-8 fijo (DEVKIT-106 H6): sin esto, con
  # la locale de quien corre la autoprueba en C -sin UTF-8-, `utf8_disponible`
  # cae a ASCII y estos casos prueban la rama equivocada.
  local fila_lento off_estado_lento
  off_estado_lento=$((ANCHO_ICONO + ANCHO_SKILL + ANCHO_CARD + ANCHO_PR + ANCHO_LANZO + ANCHO_HACE + ANCHO_DURO))
  fila_lento=$(LC_ALL=C.UTF-8 formatear_fila task-fix DEVKIT-90 - humano 5m 5m "en curso" opus/high -/60 lento 0 1 0)
  # DEVKIT-153: el girador vive en la primera columna, ESTADO queda como
  # texto plano -ya no van pegados en la misma columna.
  check "icono: el girador de 'en curso' va en la primera columna" '⠿' \
    "${fila_lento:0:1}"
  check "ESTADO sin glifo: solo el texto 'en curso', alineado con la cabecera" \
    "$(rellenar "en curso" "$ANCHO_ESTADO")" "${fila_lento:$off_estado_lento:$ANCHO_ESTADO}"
  check "icono: lento se suma al detalle, aparte del girador de ESTADO" si \
    "$(printf '%s' "$fila_lento" | grep -qF '⚠ lento' && echo si || echo no)"
  unset off_estado_lento
  check "icono: lento lleva color ámbar" si \
    "$(LC_ALL=C.UTF-8 formatear_fila task-fix DEVKIT-90 - humano 5m 5m "en curso" opus/high -/60 lento 0 1 1 | grep -qF $'\033[33m' && echo si || echo no)"
  # DEVKIT-106 H3: el color se pinta después de recortar, no antes -antes,
  # con poco espacio para DETALLE, el corte caía en medio de `\033[33m` y el
  # ámbar quedaba sin su `\033[0m`, filtrándose a las filas siguientes.
  # `$ANCHO_COLUMNAS_FIJAS + 5` (no un número a mano, DEVKIT-134 le sumó
  # ANCHO_PR y desactualizaría cualquier cifra fija): pocas celdas para
  # DETALLE, cada apertura de color debe tener su cierre igual. Desde
  # DEVKIT-186 esta fila lleva dos pares de color, no uno solo -el ámbar de
  # "lento" y el verde-negrita de "en curso" en ESTADO-, así que se cuentan
  # todas las aperturas (cualquier SGR que no sea el reset) contra todos los
  # `\033[0m`, no solo las de `\033[33m`.
  check "icono: lento con poco espacio no deja un color sin cerrar" 1 \
    "$(fila_lento_angosta=$(COLUMNS=$((ANCHO_COLUMNAS_FIJAS + 5)) LC_ALL=C.UTF-8 formatear_fila task-fix DEVKIT-90 - humano 5m 5m "en curso" opus/high -/60 lento 0 1 1)
       abre=$(grep -oE $'\033\[[0-9;]+m' <<<"$fila_lento_angosta" | grep -vF $'\033[0m' | wc -l)
       cierra=$(grep -o $'\033\[0m' <<<"$fila_lento_angosta" | wc -l)
       [ "$abre" -eq "$cierra" ] && echo 1 || echo 0)"

  # DEVKIT-97: DETALLE se recorta al ancho disponible de la terminal -sin
  # esto, un motivo largo (una card completa, un "murió sin resumen; ver
  # <log>") desbordaba una sola fila a varias líneas de pantalla, y el
  # redibujo en el sitio de `--seguir` apilaba cuadros en vez de refrescar
  # uno solo.
  check "recortar: entra entero, sin cambios" "hola" "$(recortar hola 10)"
  check "recortar: exacto al ancho, sin cambios" "hola" "$(recortar hola 4)"
  check "recortar: más largo que el ancho, con puntos suspensivos" "hol…" "$(recortar holaa 4)"
  check "recortar: ancho 0 o negativo nunca revienta" '…' "$(recortar hola 0)"
  local motivo_largo fila_ancha
  motivo_largo=$(printf 'motivo bien largo %.0s' $(seq 1 20))
  fila_ancha=$(COLUMNS=100 formatear_fila task-fix DEVKIT-1 - humano 5m - "no arrancó" opus/high -/60 "$motivo_largo")
  check "formatear_fila: la fila entera no pasa del ancho de la terminal" 1 \
    "$([ "${#fila_ancha}" -le 100 ] && echo 1 || echo 0)"
  check "formatear_fila: DETALLE recortado termina en puntos suspensivos" '…' \
    "${fila_ancha: -1}"
  check "formatear_fila: sin recorte, un DETALLE corto queda entero" "$motivo_largo" \
    "$(COLUMNS=1000 formatear_fila task-fix DEVKIT-1 - humano 5m - "no arrancó" opus/high -/60 "$motivo_largo" \
        | sed -E "s/^.{$ANCHO_COLUMNAS_FIJAS}//")"

  # DEVKIT-107 H1: con las columnas fijas angostadas (89, antes 97) una
  # terminal de 80 columnas -menos que las columnas fijas más un DETALLE
  # mínimo- todavía desbordaba una fila a dos líneas, rompiendo el ajuste al
  # alto de `--seguir` (DEVKIT-97). La fila entera se recorta al ancho de la
  # terminal como último recurso, después de angostar las columnas.
  check "formatear_fila: con COLUMNS=80, ninguna fila pasa de 80 caracteres visibles" 1 \
    "$(fila_80=$(COLUMNS=80 formatear_fila task-fix DEVKIT-71 - humano 15m 11m terminó opus/high '67/60!' - 0 1 1)
       visible=$(printf '%s' "$fila_80" | sed -E $'s/\x1b\\[[0-9;]*m//g')
       [ "${#visible}" -le 80 ] && echo 1 || echo 0)"
  check "formatear_fila: con COLUMNS=80, los colores siguen balanceados (sin uno sin cerrar)" 1 \
    "$(fila_80=$(COLUMNS=80 formatear_fila task-fix DEVKIT-71 - humano 15m 11m terminó opus/high '67/60!' - 0 1 1)
       abre=$(grep -oE $'\x1b\\[(31|32)m' <<<"$fila_80" | wc -l)
       cierra=$(grep -o $'\033\[0m' <<<"$fila_80" | wc -l)
       [ "$abre" -eq "$cierra" ] && echo 1 || echo 0)"

  # DEVKIT-97 H1: sin COLUMNS/LINES pero con TERM definido (el contenedor,
  # watch.sh, cron con TERM heredado, `--estado | grep`) no hay tty real, y
  # antes de este hallazgo `ancho_terminal`/`alto_terminal` caían a `tput`, que
  # sin tty pero con TERM devuelve 80/24 en vez del respaldo ancho: DETALLE
  # quedaba en 3 caracteres.
  local motivo_medio="bloquea a: DEVKIT-61, DEVKIT-99"
  check "ancho_terminal: sin COLUMNS, con TERM definido, no cae a tput (respaldo ancho)" 200 \
    "$(unset COLUMNS; TERM=xterm ancho_terminal)"
  check "alto_terminal: sin LINES, con TERM definido, no cae a tput (respaldo alto)" 1000 \
    "$(unset LINES; TERM=xterm alto_terminal)"
  check "formatear_fila: TERM definido sin COLUMNS no trunca DETALLE a 3 caracteres" \
    "$motivo_medio" \
    "$(unset COLUMNS; TERM=xterm formatear_fila task-fix DEVKIT-1 - humano 5m - "no arrancó" opus/high -/60 "$motivo_medio" \
        | sed -E "s/^.{$ANCHO_COLUMNAS_FIJAS}//")"

  # DEVKIT-97: la tabla se recorta al alto de la terminal -las filas más
  # recientes, con un resumen de cuántas quedaron afuera- y `--todo`
  # (`DEVKIT_ESTADO_TODO`) lo desactiva para verlas todas. `imprimir_tabla`
  # directo, no `mostrar_estado`: así 40 lanzamientos de prueba no chocan con
  # `ESTADO_FILAS` (20 por defecto), que ya recorta cuántos lanzamientos del
  # log entran a la tabla, antes y aparte de este recorte por alto.
  local -a filas_40=()
  for i in $(seq 1 40); do filas_40+=("fila-$i"); done
  local salida_40
  salida_40=$(LINES=20 imprimir_tabla "${filas_40[@]}")
  check "imprimir_tabla: con 40 filas en una terminal de 20 líneas, la más vieja no aparece" 0 \
    "$(printf '%s\n' "$salida_40" | grep -c '^fila-1$')"
  check "imprimir_tabla: se queda con las más recientes" 1 \
    "$(printf '%s\n' "$salida_40" | grep -c '^fila-40$')"
  check "imprimir_tabla: línea de resumen con cuántas quedaron afuera" 1 \
    "$(printf '%s\n' "$salida_40" | grep -c '… 30 filas más antiguas (dk --estado --todo para verlas)')"
  local salida_40_todo
  salida_40_todo=$(LINES=20 DEVKIT_ESTADO_TODO=1 imprimir_tabla "${filas_40[@]}")
  check "imprimir_tabla: --todo desactiva el recorte, aparecen todas" "1|1|0" \
    "$(printf '%s\n' "$salida_40_todo" | grep -c '^fila-1$')|$(printf '%s\n' "$salida_40_todo" | grep -c '^fila-40$')|$(printf '%s\n' "$salida_40_todo" | grep -c 'filas más antiguas')"

  # DEVKIT-97 H4: RESERVA_LINEAS_TABLA solo contaba 1 línea para el bloque
  # Consumo, que en realidad imprime 4 (en blanco, título, sesión, semana), y
  # ninguna para la línea de resumen "… N filas más antiguas": con LINES=20 el
  # cuadro completo de `--seguir` (3 líneas de cabecera, afuera de
  # mostrar_estado) desbordaba. Cuenta las líneas reales de `mostrar_estado`
  # -títulos, filas, resumen y Consumo con cuota oficial (el caso de 4 líneas,
  # el peor)- y verifica que, sumadas a esas 3 de cabecera, no pasan de LINES.
  local muchas_log pslist_muchas cuota_h4 salida_muchas total_muchas i
  muchas_log="$tmp/muchas-filas-watch.log"
  : >"$muchas_log"
  for i in $(seq 1 20); do
    printf '2026-09-16T11:00:00Z task-fix-%s lanzando (origen=humano) modelo=opus esfuerzo=high ronda=1: "/task-fix DEVKIT-1%02d" log=%s/task-fix-%s.log\n' \
      "$i" "$i" "$est" "$i" >>"$muchas_log"
    printf '2026-09-16T11:01:00Z task-fix-%s terminado: modelo=opus esfuerzo=high costo=1.0 turnos=1 :: OK\n' "$i" >>"$muchas_log"
  done
  pslist_muchas="$tmp/ps-muchas-filas"
  printf '#!/usr/bin/env bash\n' >"$pslist_muchas"
  chmod +x "$pslist_muchas"
  cuota_h4="$tmp/cuota-h4"
  mkdir -p "$cuota_h4"
  printf '%s\tok\t42\tSep 17, 5:10pm (UTC)\t7\tSep 22, 11pm (UTC)\n' "$(date +%s)" >"$cuota_h4/cuota.cache"
  salida_muchas=$(PS_BIN="$pslist_muchas" LOCK="$est/skill.lock" LINES=20 \
    CLAUDE_BIN=/bin/false CUOTA_TTL=9999 CUOTA_CACHE="$cuota_h4/cuota.cache" CUOTA_LOCK="$cuota_h4/cuota.lock" \
    WATCH_LOG="$muchas_log" DEVKIT_AHORA="$ahora" mostrar_estado)
  total_muchas=$(printf '%s\n' "$salida_muchas" | wc -l | tr -d ' ')
  check "H4: mostrar_estado con muchas filas y LINES=20 no desborda el cuadro de --seguir" 1 \
    "$([ "$total_muchas" -le $((20 - 3)) ] && echo 1 || echo 0)"

  # DEVKIT-81: señal de vida del bucle en la cabecera de `--estado --seguir`.
  # `senal_bucle` lee el modo (DEVKIT-494): sin un MODO_FILE inexistente, un
  # /run/devkit/modo en alto del host rompería estas pruebas.
  MODO_FILE="$tmp/senal-sin-modo"
  local pslist_bucle_vivo pslist_sin_bucle tick_log tick_viejo_log
  pslist_bucle_vivo="$tmp/ps-bucle-vivo"
  printf '#!/usr/bin/env bash\necho "1 bash /workspace/devkit/scripts/watch.sh"\n' >"$pslist_bucle_vivo"
  chmod +x "$pslist_bucle_vivo"
  pslist_sin_bucle="$tmp/ps-sin-bucle"
  printf '#!/usr/bin/env bash\necho "1 bash algo-que-no-es-el-bucle"\n' >"$pslist_sin_bucle"
  chmod +x "$pslist_sin_bucle"
  tick_log="$tmp/tick-watch.log"
  printf '%s consultando GitHub\n' "$(date -u -d "@$((ahora - 60))" +%FT%TZ)" >"$tick_log"
  check "senal_bucle: vivo con un tick reciente" "bucle: vivo, último tick hace 1m" \
    "$(PS_BIN="$pslist_bucle_vivo" senal_bucle "$tick_log" "$ahora")"
  tick_viejo_log="$tmp/tick-viejo-watch.log"
  printf '%s consultando GitHub\n' "$(date -u -d "@$((ahora - 2 * INTERVALO_BUCLE - 60))" +%FT%TZ)" >"$tick_viejo_log"
  check "senal_bucle: SIN SEÑAL con un tick viejo (más del doble del intervalo)" 1 \
    "$(PS_BIN="$pslist_bucle_vivo" senal_bucle "$tick_viejo_log" "$ahora" | grep -c 'SIN SEÑAL hace')"
  # DEVKIT-97: caso 1, `pgrep -f watch.sh` vacío es `MUERTO`, no `SIN SEÑAL`
  # -son cosas distintas: acá no hay bucle del que esperar nada.
  check "senal_bucle: MUERTO si watch.sh no está en ps" 1 \
    "$(PS_BIN="$pslist_sin_bucle" senal_bucle "$tick_log" "$ahora" | grep -c 'MUERTO, no encuentro watch.sh en ps')"
  # DEVKIT-81 H4: con color pedido (terminal), MUERTO y las dos ramas SIN
  # SEÑAL van en rojo; sin él (autoprueba, sin terminal), sin códigos de color
  # -ya cubierto por los checks de arriba, que no piden color.
  check "senal_bucle: MUERTO en rojo si se pide" \
    $'\033[31mbucle: MUERTO, no encuentro watch.sh en ps\033[0m' \
    "$(PS_BIN="$pslist_sin_bucle" senal_bucle "$tick_log" "$ahora" 1)"
  local sin_tick_log
  sin_tick_log="$tmp/sin-tick-watch.log"
  : >"$sin_tick_log"
  check "senal_bucle: SIN SEÑAL sin ningún tick, en rojo si se pide" \
    $'\033[31mbucle: SIN SEÑAL, watch.sh vive pero sin ningún tick "consultando GitHub" todavía\033[0m' \
    "$(PS_BIN="$pslist_bucle_vivo" senal_bucle "$sin_tick_log" "$ahora" 1)"
  check "senal_bucle: SIN SEÑAL con un tick viejo, en rojo si se pide" \
    $'\033[31mbucle: SIN SEÑAL hace 5m\033[0m' \
    "$(PS_BIN="$pslist_bucle_vivo" senal_bucle "$tick_viejo_log" "$ahora" 1)"
  check "senal_bucle: vivo no se pinta aunque se pida color" "bucle: vivo, último tick hace 1m" \
    "$(PS_BIN="$pslist_bucle_vivo" senal_bucle "$tick_log" "$ahora" 1)"

  # DEVKIT-494: un bucle vivo que no consulta GitHub no se presenta como
  # caído. Cada caso arma lo que ve la cabecera de `--estado` (línea del bucle
  # y punto) y la fila (en espera), con la misma foto de `ps` y watch.log.
  visto_494() {  # visto_494 <ps> <watch.log> -> "<bucle> | <palabra del punto> | <DETALLE>"
    local bucle
    bucle=$(PS_BIN="$1" senal_bucle "$2" "$ahora")
    printf '%s | %s | %s' "$bucle" \
      "$(punto_estado "" "$bucle" 0 1 0 0 | cut -d' ' -f2-)" \
      "$(ESPERA_CACHE="$tmp/494-espera" ESPERA_LOCK="$tmp/494-espera.lock" COLA_BIN=false \
          fila_en_espera "$2" "$ahora" "$bucle" | awk -F'\t' '{print $6}')"
  }
  printf '%s\t0\t0\t0\t-\n' "$(date +%s)" >"$tmp/494-espera"
  local alto_494="modo alto: no se toma la siguiente card de la cola hasta reanudar"
  printf '%s vigilancia iniciada (cada 120s)\n' "$(date -u -d "@$((ahora - 3600))" +%FT%TZ)" >"$tmp/494-sin-tick.log"
  { cat "$tmp/494-sin-tick.log"; cat "$tick_viejo_log"; } >"$tmp/494-tick-viejo.log"
  MODO_FILE="$tmp/494-modo"
  echo alto >"$MODO_FILE"
  check "DEVKIT-494: alto con watch.sh vivo y tick viejo, nombra el modo y no está parado" \
    "bucle: vivo, en modo alto no consulta GitHub | en espera | $alto_494" \
    "$(visto_494 "$pslist_bucle_vivo" "$tmp/494-tick-viejo.log")"
  check "DEVKIT-494: alto con watch.sh vivo y ningún tick, igual" \
    "bucle: vivo, en modo alto no consulta GitHub | en espera | $alto_494" \
    "$(visto_494 "$pslist_bucle_vivo" "$tmp/494-sin-tick.log")"
  local modo_494
  for modo_494 in trabajo pausa alto; do
    echo "$modo_494" >"$MODO_FILE"
    check "DEVKIT-494: sin watch.sh en ps, MUERTO y bucle parado en modo $modo_494" \
      "bucle: MUERTO, no encuentro watch.sh en ps | parado | bucle parado" \
      "$(visto_494 "$pslist_sin_bucle" "$tmp/494-tick-viejo.log")"
  done
  echo trabajo >"$MODO_FILE"
  check "DEVKIT-494: trabajo con watch.sh vivo y tick viejo, sigue SIN SEÑAL" \
    "bucle: SIN SEÑAL hace 5m | parado | bucle parado" \
    "$(visto_494 "$pslist_bucle_vivo" "$tmp/494-tick-viejo.log")"
  printf '%s sin consultar GitHub: falta GH_TOKEN o .git\n' "$(date -u -d "@$((ahora - 60))" +%FT%TZ)" \
    >"$tmp/494-sin-github.log"
  check "DEVKIT-494: sin GH_TOKEN con tick reciente, vivo sin GitHub" \
    "bucle: vivo sin GitHub (falta GH_TOKEN o .git), último tick hace 1m" \
    "$(PS_BIN="$pslist_bucle_vivo" senal_bucle "$tmp/494-sin-github.log" "$ahora")"
  printf '%s sin consultar GitHub: falta GH_TOKEN o .git\n' \
    "$(date -u -d "@$((ahora - 2 * INTERVALO_BUCLE - 60))" +%FT%TZ)" >"$tmp/494-sin-github-viejo.log"
  check "DEVKIT-494: sin GH_TOKEN con tick viejo, SIN SEÑAL" "bucle: SIN SEÑAL hace 5m" \
    "$(PS_BIN="$pslist_bucle_vivo" senal_bucle "$tmp/494-sin-github-viejo.log" "$ahora")"
  printf '%s sin consultar GitHub: modo alto\n' "$(date -u -d "@$((ahora - 60))" +%FT%TZ)" >"$tmp/494-reanudado.log"
  check "DEVKIT-494: recién reanudado, el tick dado en alto vale como señal" "bucle: vivo, último tick hace 1m" \
    "$(PS_BIN="$pslist_bucle_vivo" senal_bucle "$tmp/494-reanudado.log" "$ahora")"
  MODO_FILE="$tmp/494-sin-modo"
  unset -f visto_494

  # DEVKIT-97: caso 2, una fila en curso de origen bucle explica por qué el
  # tick no llegó -`run_skill` en watch.sh espera de forma síncrona a que la
  # skill termine antes de seguir con el próximo PR, así que una corrección
  # larga (13 min con DEVKIT-87) no puede dejar un tick nuevo mientras corre.
  # Sin tick alguno en el log: igual gana "esperando" sobre "sin ningún tick".
  local esperando_log pslist_esperando
  esperando_log="$tmp/esperando-watch.log"
  printf '%s task-fix-50 lanzando (origen=bucle) modelo=x esfuerzo=high ronda=1: "/task-fix DEVKIT-87" log=%s/task-fix-50.log\n' \
    "$(date -u -d "@$((ahora - 300))" +%FT%TZ)" "$est" >"$esperando_log"
  pslist_esperando="$tmp/ps-esperando"
  printf '#!/usr/bin/env bash\ncat <<TABLA\n1 bash /workspace/devkit/scripts/watch.sh\n999 bash devkit-run.sh --sync /task-fix DEVKIT-87\nTABLA\n' >"$pslist_esperando"
  chmod +x "$pslist_esperando"
  check "senal_bucle: esperando una skill de origen bucle, sin alarma" \
    "bucle: esperando task-fix-87 hace 5m" \
    "$(PS_BIN="$pslist_esperando" LOCK="$est/skill.lock" senal_bucle "$esperando_log" "$ahora")"
  check "senal_bucle: esperando no se pinta aunque se pida color" \
    "bucle: esperando task-fix-87 hace 5m" \
    "$(PS_BIN="$pslist_esperando" LOCK="$est/skill.lock" senal_bucle "$esperando_log" "$ahora" 1)"
  # El caso 2 no oculta la marca "lento" de la fila: sigue siendo la alarma de
  # la skill, no del bucle (criterio de aceptación de DEVKIT-97).
  local esperando_lento_log
  esperando_lento_log="$tmp/esperando-lento-watch.log"
  printf '%s task-fix-51 lanzando (origen=bucle) modelo=x esfuerzo=high ronda=1: "/task-fix DEVKIT-87" log=%s/task-fix-51.log\n' \
    "$(date -u -d "@$((ahora - SKILL_TIMEOUT - 100))" +%FT%TZ)" "$est" >"$esperando_lento_log"
  check "senal_bucle: esperando, sin alarma, aunque la fila esté lenta" \
    "bucle: esperando task-fix-87 hace $(hace $((SKILL_TIMEOUT + 100)))" \
    "$(PS_BIN="$pslist_esperando" LOCK="$est/skill.lock" senal_bucle "$esperando_lento_log" "$ahora")"
  check "senal_bucle: esperando lento: la fila conserva su propia marca lento" \
    "en curso|lento" \
    "$(PS_BIN="$pslist_esperando" LOCK="$est/skill.lock" estado_filas "$esperando_lento_log" "$ahora" \
        | awk -F'\t' '$2 == "DEVKIT-87" {print $5"|"$6}')"

  # DEVKIT-97 H2: task-start con origen bucle viene de `lanzar_cola` ->
  # `cola.sh` -> `devkit-run.sh task-start`, un worker `nohup setsid` que
  # no bloquea a `watch.sh` -a diferencia de `run_skill` (pr-review/task-fix/
  # task-close/task-document), que corre con `--sync` y `wait`. Con el worker
  # todavía en `ps` (fila `en curso`) pero sin `--sync /task-start` y un tick
  # viejo, el caso 2 no debe tapar el SIN SEÑAL real.
  local ts_esperando_log pslist_ts_esperando
  ts_esperando_log="$tmp/task-start-esperando-watch.log"
  printf '%s task-start-90 lanzando (origen=bucle) modelo=x esfuerzo=high ronda=-: "/task-start DEVKIT-90" log=%s/task-start-90.log\n' \
    "$(date -u -d "@$((ahora - 300))" +%FT%TZ)" "$est" >"$ts_esperando_log"
  printf '%s consultando GitHub\n' "$(date -u -d "@$((ahora - 2 * INTERVALO_BUCLE - 60))" +%FT%TZ)" \
    >>"$ts_esperando_log"
  pslist_ts_esperando="$tmp/ps-task-start-esperando"
  printf '#!/usr/bin/env bash\ncat <<TABLA\n1 bash /workspace/devkit/scripts/watch.sh\n999 bash devkit-run.sh --worker /task-start DEVKIT-90 %s/task-start-90.log opus high 40\nTABLA\n' \
    "$est" >"$pslist_ts_esperando"
  chmod +x "$pslist_ts_esperando"
  check "senal_bucle: task-start en curso con origen bucle, sin --sync en ps y tick viejo, no tapa SIN SEÑAL" 1 \
    "$(PS_BIN="$pslist_ts_esperando" LOCK="$est/skill.lock" senal_bucle "$ts_esperando_log" "$ahora" \
        | grep -c 'SIN SEÑAL hace')"

  # DEVKIT-81 H5, regla sin excepción: un `claude -p` vivo de cada origen real
  # -humano (terminal), bucle (run_skill lanza pr-review/task-fix/
  # task-document, y watch.sh también lanza cola.sh con este origen tras el
  # OK y en cada pasada sin nada en curso), task-close (task-close.sh lo
  # declara, y lanza cola.sh con el mismo origen tras el merge) y epic-plan
  # (detectado por ancestro)-
  # aparece `en curso` con su origen, nunca `sin registro`. `ps` trae las dos
  # entradas de un lanzamiento real: el `bash devkit-run.sh --worker` con el
  # log (lo que ve la fila principal) y el `claude -p` hijo (lo que ve
  # `filas_sin_registro`).
  local origen_prueba
  for origen_prueba in humano bucle task-close epic-plan; do
    local log_origen pslist_origen logf_origen
    logf_origen="$est/task-fix-origen-$origen_prueba.log"
    : >"$logf_origen"
    log_origen="$tmp/origen-$origen_prueba-watch.log"
    printf '%s task-fix-origen-%s lanzando (origen=%s) modelo=opus esfuerzo=high ronda=1: "/task-fix DEVKIT-155" log=%s\n' \
      "$(date -u -d "@$((ahora - ESTADO_GRACIA - 10))" +%FT%TZ)" "$origen_prueba" "$origen_prueba" "$logf_origen" >"$log_origen"
    pslist_origen="$tmp/ps-origen-$origen_prueba"
    cat >"$pslist_origen" <<FIN
#!/usr/bin/env bash
cat <<TABLA
701 bash devkit-run.sh --worker /task-fix DEVKIT-155 $logf_origen opus high 40
702 $doble -p /task-fix DEVKIT-155 --model opus --effort high --output-format json
TABLA
FIN
    chmod +x "$pslist_origen"
    check "origen $origen_prueba: en curso con su origen, sin sin registro" "en curso|$origen_prueba|0" \
      "$(PS_BIN="$pslist_origen" CLAUDE_BIN="$doble" LOCK="$est/skill.lock" estado_filas "$log_origen" "$ahora" \
          | awk -F'\t' -v c=DEVKIT-155 'BEGIN{estado="";origen="";sr=0} $2==c{estado=$5;origen=$3} $5=="sin registro"{sr++} END{print estado"|"origen"|"sr}')"
  done

  # DEVKIT-81 H3: cada renglón del cuadro lleva `\033[K` al final -incluido el
  # último, antes del salto de línea que agrega `printf`-, para que un
  # renglón más corto que en el cuadro anterior no deje texto viejo pegado a
  # la derecha; `\033[J` solo limpia debajo del último renglón, no a la
  # derecha de uno más corto.
  check "cuadro_sin_parpadeo: \\033[H al inicio, \\033[K por renglón (incluido el último) y \\033[J al final" \
    $'\033[Hlinea uno\033[K\nlinea dos\033[K\n\033[J' \
    "$(cuadro_sin_parpadeo $'linea uno\nlinea dos')"

  # DEVKIT-79: con COLUMNS en el entorno (una terminal integrada lo
  # exporta) `ps` sin `-ww` recorta la línea y estado_filas deja
  # de ver el proceso. Este caso usa el `ps` real del sistema (PS_BIN por
  # defecto), no un doble que ignore la variable: sin `-ww` en `estado_filas`
  # fallaría con COLUMNS=60.
  local sleeper_ww logf_larga_ww ww_pid watch_ww tabla_ww
  sleeper_ww="$tmp/sleeper-ww"
  doble_retenido "$sleeper_ww" </dev/null
  logf_larga_ww="$tmp/ww/relleno-$(printf 'x%.0s' $(seq 1 80))/task-start-1.log"
  mkdir -p "$(dirname "$logf_larga_ww")"
  "$sleeper_ww" --worker /task-start DEVKIT-9 "$logf_larga_ww" opus high 40 &
  ww_pid=$!
  watch_ww="$tmp/ww/watch.log"
  printf '%s task-start-1 lanzando (origen=humano): "/task-start DEVKIT-9" log=%s\n' \
    "$(date -u +%FT%T%:z)" "$logf_larga_ww" >"$watch_ww"
  # Con `.vivo` escrito, `ps` ya lo muestra con sus argumentos.
  esperar test -s "$sleeper_ww.vivo"
  tabla_ww=$(COLUMNS=60 estado_filas "$watch_ww" "$(date +%s)")
  kill "$ww_pid" 2>/dev/null; wait "$ww_pid" 2>/dev/null
  check "estado_filas con COLUMNS=60 y ps real: sigue viendo el proceso (-ww)" "en curso" \
    "$(printf '%s\n' "$tabla_ww" | awk -F'\t' '$2 == "DEVKIT-9" {print $5}')"

  # DEVKIT-79: confirmar_arranque elige el `claude -p` que de verdad
  # desciende del worker recién lanzado, no el primero que `ps` liste con el
  # mismo prompt (podría ser el de un lanzamiento anterior, todavía vivo).
  # `sleep` real como raíz -confirmar_arranque solo comprueba con `kill -0`
  # que el worker sigue vivo-, y una tabla de `ps` de mentira con dos
  # `claude -p` del mismo prompt: uno bajo un worker viejo (55500), otro bajo
  # la raíz real.
  local root_pid pslist_conf salida_conf claude_nuevo_pid
  sleep 300 &  # vive hasta el `kill` de abajo
  root_pid=$!
  claude_nuevo_pid=$((root_pid + 20000))
  pslist_conf="$tmp/ps-confirmar"
  cat >"$pslist_conf" <<FIN
#!/usr/bin/env bash
cat <<TABLA
55500 1 bash /workspace/devkit/scripts/devkit-run.sh --worker /task-start DEVKIT-9 /run/devkit/task-start-1.log opus high 40
55501 55500 claude -p /task-start DEVKIT-9 --model opus --effort high --output-format json
$root_pid 1 bash /workspace/devkit/scripts/devkit-run.sh --worker /task-start DEVKIT-9 /run/devkit/task-start-2.log opus high 40
$claude_nuevo_pid $root_pid claude -p /task-start DEVKIT-9 --model opus --effort high --output-format json
TABLA
FIN
  chmod +x "$pslist_conf"
  salida_conf=$(PS_BIN="$pslist_conf" ARRANQUE_ESPERA=1 confirmar_arranque "$root_pid" "/task-start DEVKIT-9" "$tmp/confirmar.log")
  kill "$root_pid" 2>/dev/null; wait "$root_pid" 2>/dev/null
  check "confirmar_arranque elige el claude -p del worker nuevo, no el viejo" \
    "arrancó: claude -p vivo (pid $claude_nuevo_pid)" "$salida_conf"

  # H1 de pr-review en el PR #56: mismo caso que lanzamiento_duplicado, pero
  # para claude_descendiente, que comparte el mismo patrón.
  local tabla_desc
  tabla_desc='90000 1 bash /workspace/devkit/scripts/devkit-run.sh --worker /task-start DEVKIT-79 /run/devkit/task-start-1.log opus high 40
90001 90000 claude -p /task-start DEVKIT-79 --model opus --effort high --output-format json'
  check "claude_descendiente: Clave prefijo de otra no da falso positivo" "" \
    "$(printf '%s\n' "$tabla_desc" | claude_descendiente 90000 '/task-start DEVKIT-7')"

  # DEVKIT-247, H1: el `claude -p` real de hoy no trae ningún prompt en `ps`,
  # solo "-p --model ...". `claude_descendiente` ya cubre ese patrón genérico
  # -acotado a los descendientes de la raíz, así que no hay con qué
  # confundirse-, aquí solo falta el caso de prueba.
  local tabla_desc_nuevo
  tabla_desc_nuevo='90002 1 bash /workspace/devkit/scripts/devkit-run.sh --worker /task-start DEVKIT-80 /run/devkit/task-start-1.log opus high 40
90003 90002 claude -p --model opus --effort high --output-format json'
  check "claude_descendiente: formato nuevo (sin prompt en argv)" 90003 \
    "$(printf '%s\n' "$tabla_desc_nuevo" | claude_descendiente 90002 '/task-start DEVKIT-80')"

  # El doble genérico no trae "Current session"/"Current week": mostrar_estado
  # no se cae por eso, solo agrega el bloque Consumo con el aviso de que
  # todavía no hay lectura en caché. `head -1` porque, desde DEVKIT-62,
  # mostrar_estado siempre agrega ese bloque al final, con o sin lanzamientos.
  # PS_BIN de mentira, vacío: sin él, `filas_sin_registro` (DEVKIT-81) vería
  # los `claude -p` reales de esta misma sesión con el `ps` de verdad.
  local pslist_vacio
  pslist_vacio="$tmp/ps-vacio"
  printf '#!/usr/bin/env bash\n' >"$pslist_vacio"
  chmod +x "$pslist_vacio"
  check "--estado sin lanzamientos lo dice" "sin lanzamientos registrados en $est/vacio.log" \
    "$(PS_BIN="$pslist_vacio" CLAUDE_BIN="$doble" CUOTA_CACHE="$tmp/cuota-vacio/cuota.cache" CUOTA_LOCK="$tmp/cuota-vacio/cuota.lock" \
        WATCH_LOG="$est/vacio.log" mostrar_estado | head -1)"

  # Columna "bloquea a" (ampliación de la card): caché ya tibia, sin llamar a
  # notion.sh en el propio check -el refresco es en segundo plano y no debe
  # bloquear la lectura (H1 de pr-review, mismo criterio que Consumo).
  local bloq
  bloq="$tmp/bloqueos"
  mkdir -p "$bloq"
  printf '%s\t%s\n' "$(date +%s)" '[{"clave":"DEVKIT-57","bloquea_a":["DEVKIT-61","DEVKIT-99"]}]' \
    >"$bloq/bloqueos.cache"
  check "bloquea_a: card en Lista para merge lista a quién frena" "bloquea a: DEVKIT-61, DEVKIT-99" \
    "$(BLOQUEOS_CACHE="$bloq/bloqueos.cache" BLOQUEOS_LOCK="$bloq/bloqueos.lock" bloquea_a DEVKIT-57)"
  check "bloquea_a: card que no frena a nadie, vacío" "" \
    "$(BLOQUEOS_CACHE="$bloq/bloqueos.cache" BLOQUEOS_LOCK="$bloq/bloqueos.lock" bloquea_a DEVKIT-999)"
  check "--estado suma la columna a la fila que corresponde" "bloquea a: DEVKIT-61, DEVKIT-99" \
    "$(BLOQUEOS_CACHE="$bloq/bloqueos.cache" BLOQUEOS_LOCK="$bloq/bloqueos.lock" \
        CLAUDE_BIN="$doble" CUOTA_CACHE="$tmp/cuota-vacio2/cuota.cache" CUOTA_LOCK="$tmp/cuota-vacio2/cuota.lock" \
        PS_BIN="$pslist" LOCK="$est/skill.lock" DEVKIT_AHORA="$ahora" \
        WATCH_LOG="$est/watch.log" mostrar_estado | grep 'DEVKIT-57' | grep -oE 'bloquea a: DEVKIT-61, DEVKIT-99')"

  # Agrupar por Épica de origen (DEVKIT-80): DEVKIT-57 y DEVKIT-58 son hijas
  # de la Épica DEVKIT-50 En progreso, DEVKIT-59 y DEVKIT-60 de la Épica
  # DEVKIT-51 En progreso, ambas presentes en el mismo watch.log de arriba.
  # Caché ya tibia, mismo criterio que Bloqueos: sin llamar a notion.sh en el
  # propio check.
  local epic salida_epicas bloque_50 bloque_51 bloque_sin
  epic="$tmp/epicas"
  mkdir -p "$epic"
  printf '%s\t%s\n' "$(date +%s)" \
    '[{"clave":"DEVKIT-57","epica":"DEVKIT-50","epica_titulo":"Alfa"},{"clave":"DEVKIT-58","epica":"DEVKIT-50","epica_titulo":"Alfa"},{"clave":"DEVKIT-59","epica":"DEVKIT-51","epica_titulo":"Beta"},{"clave":"DEVKIT-60","epica":"DEVKIT-51","epica_titulo":"Beta"}]' \
    >"$epic/epicas.cache"
  check "epica_de: Clave con Épica activa" "Épica DEVKIT-50: Alfa" \
    "$(EPICAS_CACHE="$epic/epicas.cache" EPICAS_LOCK="$epic/epicas.lock" epica_de DEVKIT-57)"
  check "epica_de: Clave sin Épica activa, vacío" "" \
    "$(EPICAS_CACHE="$epic/epicas.cache" EPICAS_LOCK="$epic/epicas.lock" epica_de DEVKIT-56)"
  salida_epicas=$(EPICAS_CACHE="$epic/epicas.cache" EPICAS_LOCK="$epic/epicas.lock" \
      BLOQUEOS_CACHE="$bloq/bloqueos.cache" BLOQUEOS_LOCK="$bloq/bloqueos.lock" \
      CLAUDE_BIN="$doble" CUOTA_CACHE="$tmp/cuota-epicas/cuota.cache" CUOTA_LOCK="$tmp/cuota-epicas/cuota.lock" \
      PS_BIN="$pslist" LOCK="$est/skill.lock" DEVKIT_AHORA="$ahora" \
      WATCH_LOG="$est/watch.log" mostrar_estado)
  check "--estado con dos Épicas En progreso: un encabezado por Épica, en orden de aparición" \
    "Épica DEVKIT-50: Alfa
Épica DEVKIT-51: Beta" \
    "$(printf '%s\n' "$salida_epicas" | grep '^Épica ')"
  bloque_50=$(printf '%s\n' "$salida_epicas" | sed -n '/^Épica DEVKIT-50:/,/^$/p')
  bloque_51=$(printf '%s\n' "$salida_epicas" | sed -n '/^Épica DEVKIT-51:/,/^$/p')
  bloque_sin=$(printf '%s\n' "$salida_epicas" | sed -n '/^(sin Épica)/,/^$/p')
  check "grupo de DEVKIT-50: sus dos Tareas, no las de la otra Épica" "1 1 0" \
    "$(printf '%s' "$bloque_50" | grep -c 'DEVKIT-57 ') $(printf '%s' "$bloque_50" | grep -c 'DEVKIT-58 ') $(printf '%s' "$bloque_50" | grep -c 'DEVKIT-59 ')"
  check "grupo de DEVKIT-51: sus dos Tareas, no las de la otra Épica" "1 1 0" \
    "$(printf '%s' "$bloque_51" | grep -c 'DEVKIT-59 ') $(printf '%s' "$bloque_51" | grep -c 'DEVKIT-60 ') $(printf '%s' "$bloque_51" | grep -c 'DEVKIT-57 ')"
  check "(sin Épica) trae las Claves sin Épica activa, no las agrupadas" "1 1 1 1 0" \
    "$(printf '%s' "$bloque_sin" | grep -c 'DEVKIT-56 ') $(printf '%s' "$bloque_sin" | grep -c 'DEVKIT-5 ') \
$(printf '%s' "$bloque_sin" | grep -c 'DEVKIT-63 ') $(printf '%s' "$bloque_sin" | grep -c 'DEVKIT-61 ') \
$(printf '%s' "$bloque_sin" | grep -c 'DEVKIT-57 ')"
  local epic_sola
  epic_sola="$tmp/epicas-sola"
  mkdir -p "$epic_sola"
  printf '%s\t%s\n' "$(date +%s)" '[{"clave":"DEVKIT-57","epica":"DEVKIT-50","epica_titulo":"Alfa"}]' \
    >"$epic_sola/epicas.cache"
  check "--estado con una sola Épica En progreso: tabla plana, sin encabezados" 0 \
    "$(EPICAS_CACHE="$epic_sola/epicas.cache" EPICAS_LOCK="$epic_sola/epicas.lock" \
        BLOQUEOS_CACHE="$bloq/bloqueos.cache" BLOQUEOS_LOCK="$bloq/bloqueos.lock" \
        CLAUDE_BIN="$doble" CUOTA_CACHE="$tmp/cuota-epica-sola/cuota.cache" CUOTA_LOCK="$tmp/cuota-epica-sola/cuota.lock" \
        PS_BIN="$pslist" LOCK="$est/skill.lock" DEVKIT_AHORA="$ahora" \
        WATCH_LOG="$est/watch.log" mostrar_estado | grep -c '^Épica ')"

  # --- DEVKIT-133: fila "(en espera)" cuando nada está en curso -----------
  # watch.log aparte del de arriba (`$est`, que sí tiene DEVKIT-57 en curso):
  # sin ningún "en curso", solo un cierre "terminado" y, antes, la línea de
  # arranque del bucle.
  local espera_est espera_ahora salida_espera pslist_espera
  espera_est="$tmp/en-espera"
  mkdir -p "$espera_est"
  # `fila_en_espera` lee el modo real (DEVKIT-269, H2): sin este archivo
  # inexistente, un /run/devkit/modo en pausa del host rompería estas pruebas.
  MODO_FILE="$espera_est/sin-modo"
  cat >"$espera_est/watch.log" <<FIN
2026-09-20T09:00:00Z vigilancia iniciada (cada 30s, guardia de 200 ciclos; PRs mergeados cada 300s)
2026-09-20T09:05:00Z task-fix-1 lanzando (origen=humano) modelo=opus esfuerzo=high ronda=1: "/task-fix DEVKIT-70" log=$espera_est/task-fix-1.log
2026-09-20T09:10:00Z task-fix-1 terminado: modelo=opus esfuerzo=high ronda=1 costo=0.10 turnos=5 duracion=300s :: OK
FIN
  espera_ahora=$(date -d '2026-09-20T09:25:00Z' +%s)
  check "ultima_actividad_ts: la última línea terminado, no la de lanzando" \
    "$(date -d '2026-09-20T09:10:00Z' +%s)" "$(ultima_actividad_ts "$espera_est/watch.log")"
  check "arranque_bucle_ts: la línea de vigilancia iniciada" \
    "$(date -d '2026-09-20T09:00:00Z' +%s)" "$(arranque_bucle_ts "$espera_est/watch.log")"

  local espera_solo_arranque
  espera_solo_arranque="$tmp/en-espera-arranque"
  mkdir -p "$espera_solo_arranque"
  printf '2026-09-20T09:00:00Z vigilancia iniciada (cada 30s, guardia de 200 ciclos; PRs mergeados cada 300s)\n' \
    >"$espera_solo_arranque/watch.log"
  check "ultima_actividad_ts: sin ningún cierre todavía, vacío (rc=1)" 1 \
    "$(ultima_actividad_ts "$espera_solo_arranque/watch.log" >/dev/null 2>&1; echo $?)"

  # ESPERA_CACHE de `cola.sh --espera`: sin nada que la detenga, y detenida
  # por DEVKIT-30, en Lista para merge (DEVKIT-474).
  local espera_vacia espera_frena
  espera_vacia="$tmp/espera-vacia.cache"
  printf '%s\t0\t0\t0\t-\n' "$(date +%s)" >"$espera_vacia"
  espera_frena="$tmp/espera-frena.cache"
  printf '%s\t0\t1\t0\tDEVKIT-30\n' "$(date +%s)" >"$espera_frena"

  check "fila_en_espera: HACE y DURÓ iguales, desde el último terminado (15m)" "15m|15m|en espera|cola vacía" \
    "$(ESPERA_CACHE="$espera_vacia" ESPERA_LOCK="$espera_vacia.lock" \
        fila_en_espera "$espera_est/watch.log" "$espera_ahora" | awk -F'\t' '{print $4"|"$8"|"$5"|"$6}')"
  check "fila_en_espera: DETALLE con la cola detenida y la Clave que espera" \
    "cola detenida: esperando aprobación de DEVKIT-30" \
    "$(ESPERA_CACHE="$espera_frena" ESPERA_LOCK="$espera_frena.lock" \
        fila_en_espera "$espera_est/watch.log" "$espera_ahora" | awk -F'\t' '{print $6}')"
  # DEVKIT-467: con la cola sin nada ejecutable, DETALLE dice cuántas esperan.
  local ret_est="$tmp/en-espera-retenidas"
  mkdir -p "$ret_est"
  detalle_con_cuentas() {  # detalle_con_cuentas <ejecutables> <retenidas> <excluidas> [Clave que frena]
    printf '%s\t%s\t%s\t%s\t%s\n' "$(date +%s)" "$1" "$2" "$3" "${4:--}" >"$ret_est/espera.cache"
    ESPERA_CACHE="$ret_est/espera.cache" ESPERA_LOCK="$ret_est/espera.lock" \
      fila_en_espera "$espera_est/watch.log" "$espera_ahora" | awk -F'\t' '{print $6}'
  }
  check "fila_en_espera: retenida por una card sin mergear, la nombra" \
    "cola detenida: esperando aprobación de DEVKIT-30" "$(detalle_con_cuentas 0 1 0 DEVKIT-30)"
  check "fila_en_espera: con trabajo que tomar no dice cola detenida" "cola vacía" \
    "$(detalle_con_cuentas 1 1 0)"
  check "fila_en_espera: dos retenidas, las cuenta en vez de cola vacía a secas" \
    "cola vacía: 2 retenidas por dependencia (ver dk --cola)" "$(detalle_con_cuentas 0 2 0)"
  check "fila_en_espera: una retenida y una excluida" \
    "cola vacía: 1 retenida por dependencia, 1 excluida por filtro (ver dk --cola)" \
    "$(detalle_con_cuentas 0 1 1)"
  check "fila_en_espera: sin nada en Lista, cola vacía" "cola vacía" "$(detalle_con_cuentas 0 0 0)"
  check "fila_en_espera: con una ejecutable no anuncia retenidas" "cola vacía" "$(detalle_con_cuentas 1 2 0)"
  local cola_cuentas="$tmp/cola-cuentas"
  printf '#!/usr/bin/env bash\n[ "$1" = --espera ] && printf "0\\t3\\t0\\tDEVKIT-30\\n"\n' >"$cola_cuentas"
  chmod +x "$cola_cuentas"
  check "asegurar_espera_cache: caché fría, la llena con cola.sh --espera" "0 3 0 DEVKIT-30" \
    "$(COLA_BIN="$cola_cuentas" ESPERA_CACHE="$ret_est/fria.cache" ESPERA_LOCK="$ret_est/fria.lock" \
        asegurar_espera_cache; cut -f2- "$ret_est/fria.cache" | tr '\t' ' ')"

  check "fila_en_espera: columna PR (10.º campo) en -, no vacía" "-" \
    "$(ESPERA_CACHE="$espera_vacia" ESPERA_LOCK="$espera_vacia.lock" \
        fila_en_espera "$espera_est/watch.log" "$espera_ahora" | awk -F'\t' '{print $10}')"
  check "fila_en_espera: sin watch.log, vacío (rc=1)" 1 \
    "$(fila_en_espera "$tmp/en-espera-inexistente/watch.log" "$espera_ahora" >/dev/null 2>&1; echo $?)"
  check "fila_en_espera: DETALLE bucle parado con el bucle MUERTO, no cola vacía" "bucle parado" \
    "$(ESPERA_CACHE="$espera_vacia" ESPERA_LOCK="$espera_vacia.lock" \
        fila_en_espera "$espera_est/watch.log" "$espera_ahora" 'bucle: MUERTO, no encuentro watch.sh en ps' \
        | awk -F'\t' '{print $6}')"
  check "fila_en_espera: DETALLE bucle parado con SIN SEÑAL, ni con card esperando aprobación" "bucle parado" \
    "$(ESPERA_CACHE="$espera_frena" ESPERA_LOCK="$espera_frena.lock" \
        fila_en_espera "$espera_est/watch.log" "$espera_ahora" 'bucle: SIN SEÑAL hace 10m' \
        | awk -F'\t' '{print $6}')"

  # --- DEVKIT-288: card desbloqueada sin comentario en el PR ----------------
  local com_run="$tmp/espera-comentario"
  mkdir -p "$com_run/esperando-comentario"
  echo 73 >"$com_run/esperando-comentario/DEVKIT-31"
  check "fila_en_espera: DETALLE esperando comentario en el PR, con su Clave" \
    "esperando comentario en el PR: DEVKIT-31" \
    "$(ESPERA_COMENTARIO_DIR="$com_run/esperando-comentario" ESPERA_CACHE="$espera_vacia" \
        ESPERA_LOCK="$espera_vacia.lock" \
        fila_en_espera "$espera_est/watch.log" "$espera_ahora" | awk -F'\t' '{print $6}')"
  local com_filas
  com_filas=$(printf '%s\t%s\tbucle\t1m\t%s\t%s\t-\t-\t-\t-\n' \
    task-start DEVKIT-31 terminó - pr-review DEVKIT-31 bloqueada motivo pr-review DEVKIT-32 terminó - \
    task-fix DEVKIT-33 "en curso" -)
  echo 74 >"$com_run/esperando-comentario/DEVKIT-33"
  check "anotar_esperando_comentario: solo la fila más reciente de la card, nunca una en curso" \
    "-|esperando comentario en el PR|-|-" \
    "$(ESPERA_COMENTARIO_DIR="$com_run/esperando-comentario" anotar_esperando_comentario "$com_filas" \
        | cut -f6 | paste -sd'|' -)"

  # --- DEVKIT-269: DETALLE con el motivo por el que el bucle no toma la cola -
  # Mismo log que arriba más una línea de motivo posterior al último cierre,
  # tal como la escribe `lanzar_cola` (con el doble espacio de `git status
  # --porcelain` tras "sucio:"). "modo pausa"/"modo alto" no salen del log
  # sino de MODO_FILE: el log de `pausa` trae, además, los cierres que
  # escriben `task-close.sh` y un `dk <skill>` a mano después de entrar en
  # pausa, y no deben taparlo (H2).
  local motivo_est motivo_modo motivo_alto
  motivo_est="$tmp/en-espera-motivo"
  mkdir -p "$motivo_est/sucio" "$motivo_est/pausa" "$motivo_est/lanzado" "$motivo_est/reinicio" \
    "$motivo_est/merge" "$motivo_est/cola-terminado" "$motivo_est/cola-fallo" "$motivo_est/sin-cards"
  motivo_modo="$motivo_est/modo"
  printf pausa >"$motivo_modo"
  motivo_alto="$motivo_est/modo-alto"
  printf alto >"$motivo_alto"
  cp "$espera_est/watch.log" "$motivo_est/sucio/watch.log"
  printf '2026-09-20T09:12:00Z cola-1790727085 espera: workspace sucio:  M .devkit/devkit.toml \n' \
    >>"$motivo_est/sucio/watch.log"
  cp "$espera_est/watch.log" "$motivo_est/pausa/watch.log"
  cat >>"$motivo_est/pausa/watch.log" <<FIN
2026-09-20T09:12:00Z modo pausa: no se toma la siguiente card de la cola hasta reanudar
2026-09-20T09:12:30Z cola-150 no se llama: modo pausa
2026-09-20T09:12:31Z task-close-150 terminado: bash, cerrada la card DEVKIT-150 :: OK
2026-09-20T09:13:00Z pr-review-151-abc1234 terminado: modelo=fable esfuerzo=high costo=1.0 turnos=9 :: OK
FIN
  # Un merge con el workspace sucio (H1): `task-close.sh` deja "cola-<PR>
  # espera: ..." y enseguida `watch.sh` deja "task-close-<PR> terminado", más
  # el cierre de otras skills. Ninguno de esos cierres lanza la cola.
  cp "$motivo_est/sucio/watch.log" "$motivo_est/merge/watch.log"
  cat >>"$motivo_est/merge/watch.log" <<FIN
2026-09-20T09:12:30Z cola-150 espera: workspace sucio:  M .devkit/devkit.toml
2026-09-20T09:12:31Z task-close-150 terminado: bash, cerrada la card DEVKIT-150 :: OK
2026-09-20T09:13:00Z task-fix-3 terminado: modelo=opus esfuerzo=high costo=1.0 turnos=9 :: OK
2026-09-20T09:13:30Z pr-review-151-abc1234 terminado: modelo=fable esfuerzo=high costo=1.0 turnos=9 :: OK
2026-09-20T09:14:00Z devkit-run "/task-document DEVKIT-150" terminado [task-document-4]: modelo=opus esfuerzo=high ronda=1 :: OK
FIN
  # El lanzamiento de `lanzar_cola` sí lo borra, con éxito o con error.
  cp "$motivo_est/sucio/watch.log" "$motivo_est/cola-terminado/watch.log"
  printf '2026-09-20T09:13:00Z cola-1790727090 terminado: bash, lanzada la siguiente card: task-start DEVKIT-71 :: OK\n' \
    >>"$motivo_est/cola-terminado/watch.log"
  cp "$motivo_est/sucio/watch.log" "$motivo_est/cola-fallo/watch.log"
  printf '2026-09-20T09:13:00Z cola-1790727090 falló (rc=1): bash, lanzada la siguiente card: task-start DEVKIT-71 :: mal\n' \
    >>"$motivo_est/cola-fallo/watch.log"
  # El motivo es anterior a un lanzamiento y a su cierre: ya no rige.
  cp "$motivo_est/sucio/watch.log" "$motivo_est/lanzado/watch.log"
  cat >>"$motivo_est/lanzado/watch.log" <<FIN
2026-09-20T09:13:00Z task-start-2 lanzando (origen=bucle) modelo=opus esfuerzo=high ronda=1: "/task-start DEVKIT-71" log=$motivo_est/task-start-2.log
FIN
  # ... o a `cola-<n> sin cards` (H3): el humano lanzó `dk task-start` a mano
  # mientras la cola esperaba por "otro agente"; la card pasó a En progreso, la
  # cola quedó sin nada que lanzar y `lanzar_cola` dejó esa línea.
  cat >"$motivo_est/sin-cards/watch.log" <<FIN2
2026-09-20T09:00:00Z vigilancia iniciada (cada 30s, guardia de 200 ciclos; PRs mergeados cada 300s)
2026-09-20T09:12:00Z cola-1790727085 espera: otro agente: 4242 claude -p /task-start DEVKIT-71
2026-09-20T09:12:40Z task-start-7 terminado: modelo=opus esfuerzo=high ronda=1 costo=0.10 turnos=5 duracion=40s :: OK
2026-09-20T09:13:00Z cola-1790727130 sin cards: la cola no tiene qué lanzar, ya no rige ningún motivo de espera anterior
FIN2
  # ... o a un reinicio del bucle, que olvida el último motivo avisado.
  cp "$motivo_est/sucio/watch.log" "$motivo_est/reinicio/watch.log"
  printf '2026-09-20T09:13:00Z vigilancia iniciada (cada 30s, guardia de 200 ciclos; PRs mergeados cada 300s)\n' \
    >>"$motivo_est/reinicio/watch.log"
  check "fila_en_espera: DETALLE muestra el motivo de workspace sucio, no cola vacía" \
    "workspace sucio: M .devkit/devkit.toml" \
    "$(ESPERA_CACHE="$espera_vacia" ESPERA_LOCK="$espera_vacia.lock" \
        fila_en_espera "$motivo_est/sucio/watch.log" "$espera_ahora" | awk -F'\t' '{print $6}')"
  check "fila_en_espera: el motivo gana a cola detenida" \
    "workspace sucio: M .devkit/devkit.toml" \
    "$(ESPERA_CACHE="$espera_frena" ESPERA_LOCK="$espera_frena.lock" \
        fila_en_espera "$motivo_est/sucio/watch.log" "$espera_ahora" | awk -F'\t' '{print $6}')"
  check "fila_en_espera: el motivo no cambia HACE (sigue desde el último cierre, 15m)" 15m \
    "$(ESPERA_CACHE="$espera_vacia" ESPERA_LOCK="$espera_vacia.lock" \
        fila_en_espera "$motivo_est/sucio/watch.log" "$espera_ahora" | awk -F'\t' '{print $4}')"
  check "fila_en_espera: DETALLE muestra el motivo de modo pausa" \
    "modo pausa: no se toma la siguiente card de la cola hasta reanudar" \
    "$(MODO_FILE="$motivo_modo" ESPERA_CACHE="$espera_vacia" ESPERA_LOCK="$espera_vacia.lock" \
        fila_en_espera "$motivo_est/pausa/watch.log" "$espera_ahora" | awk -F'\t' '{print $6}')"
  check "fila_en_espera: modo pausa ya reanudado, vuelve a cola vacía" "cola vacía" \
    "$(MODO_FILE="$motivo_est/no-existe" ESPERA_CACHE="$espera_vacia" ESPERA_LOCK="$espera_vacia.lock" \
        fila_en_espera "$motivo_est/pausa/watch.log" "$espera_ahora" | awk -F'\t' '{print $6}')"
  check "fila_en_espera: modo pausa sin ninguna línea de aviso en el log, igual lo muestra" \
    "modo pausa: no se toma la siguiente card de la cola hasta reanudar" \
    "$(MODO_FILE="$motivo_modo" ESPERA_CACHE="$espera_vacia" ESPERA_LOCK="$espera_vacia.lock" \
        fila_en_espera "$espera_est/watch.log" "$espera_ahora" | awk -F'\t' '{print $6}')"
  check "fila_en_espera: modo alto también muestra su motivo, no cola vacía" \
    "modo alto: no se toma la siguiente card de la cola hasta reanudar" \
    "$(MODO_FILE="$motivo_alto" ESPERA_CACHE="$espera_vacia" ESPERA_LOCK="$espera_vacia.lock" \
        fila_en_espera "$espera_est/watch.log" "$espera_ahora" | awk -F'\t' '{print $6}')"
  check "fila_en_espera: motivo seguido de task-close y otros cierres (merge), sigue vigente" \
    "workspace sucio: M .devkit/devkit.toml" \
    "$(ESPERA_CACHE="$espera_vacia" ESPERA_LOCK="$espera_vacia.lock" \
        fila_en_espera "$motivo_est/merge/watch.log" "$espera_ahora" | awk -F'\t' '{print $6}')"
  check "fila_en_espera: motivo anterior a cola-<n> terminado (lanzar_cola), se ignora" "cola vacía" \
    "$(ESPERA_CACHE="$espera_vacia" ESPERA_LOCK="$espera_vacia.lock" \
        fila_en_espera "$motivo_est/cola-terminado/watch.log" "$espera_ahora" | awk -F'\t' '{print $6}')"
  check "fila_en_espera: motivo anterior a cola-<n> falló (lanzar_cola), se ignora" "cola vacía" \
    "$(ESPERA_CACHE="$espera_vacia" ESPERA_LOCK="$espera_vacia.lock" \
        fila_en_espera "$motivo_est/cola-fallo/watch.log" "$espera_ahora" | awk -F'\t' '{print $6}')"
  check "fila_en_espera: motivo anterior a un lanzamiento posterior, se ignora (cola vacía)" "cola vacía" \
    "$(ESPERA_CACHE="$espera_vacia" ESPERA_LOCK="$espera_vacia.lock" \
        fila_en_espera "$motivo_est/lanzado/watch.log" "$espera_ahora" | awk -F'\t' '{print $6}')"
  check "fila_en_espera: motivo anterior a un reinicio del bucle, se ignora (cola vacía)" "cola vacía" \
    "$(ESPERA_CACHE="$espera_vacia" ESPERA_LOCK="$espera_vacia.lock" \
        fila_en_espera "$motivo_est/reinicio/watch.log" "$espera_ahora" | awk -F'\t' '{print $6}')"
  check "fila_en_espera: motivo anterior a cola-<n> sin cards, se ignora (cola vacía)" "cola vacía" \
    "$(ESPERA_CACHE="$espera_vacia" ESPERA_LOCK="$espera_vacia.lock" \
        fila_en_espera "$motivo_est/sin-cards/watch.log" "$espera_ahora" | awk -F'\t' '{print $6}')"
  check "fila_en_espera: motivo anterior a cola-<n> sin cards, vuelve a cola detenida" \
    "cola detenida: esperando aprobación de DEVKIT-30" \
    "$(ESPERA_CACHE="$espera_frena" ESPERA_LOCK="$espera_frena.lock" \
        fila_en_espera "$motivo_est/sin-cards/watch.log" "$espera_ahora" | awk -F'\t' '{print $6}')"
  check "fila_en_espera: bucle MUERTO con un motivo en el log, sigue bucle parado" "bucle parado" \
    "$(ESPERA_CACHE="$espera_vacia" ESPERA_LOCK="$espera_vacia.lock" \
        fila_en_espera "$motivo_est/sucio/watch.log" "$espera_ahora" 'bucle: MUERTO, no encuentro watch.sh en ps' \
        | awk -F'\t' '{print $6}')"
  check "fila_en_espera: bucle SIN SEÑAL con un motivo en el log, sigue bucle parado" "bucle parado" \
    "$(ESPERA_CACHE="$espera_vacia" ESPERA_LOCK="$espera_vacia.lock" \
        fila_en_espera "$motivo_est/pausa/watch.log" "$espera_ahora" 'bucle: SIN SEÑAL hace 10m' \
        | awk -F'\t' '{print $6}')"
  check "fila_en_espera: ESTADO sigue siendo \"en espera\" (ámbar) con motivo" "en espera|ambar" \
    "$(ESPERA_CACHE="$espera_vacia" ESPERA_LOCK="$espera_vacia.lock" \
        fila_en_espera "$motivo_est/sucio/watch.log" "$espera_ahora" \
        | awk -F'\t' '{print $5}' | { read -r e; printf '%s|%s' "$e" "$(color_de_estado_fila "$e")"; })"

  pslist_espera="$tmp/ps-en-espera"
  printf '#!/usr/bin/env bash\n' >"$pslist_espera"
  chmod +x "$pslist_espera"
  salida_espera=$(PS_BIN="$pslist_espera" LOCK="$espera_est/skill.lock" CLAUDE_BIN="$doble" \
      CUOTA_CACHE="$tmp/cuota-espera/cuota.cache" CUOTA_LOCK="$tmp/cuota-espera/cuota.lock" \
      ESPERA_CACHE="$espera_vacia" ESPERA_LOCK="$espera_vacia.lock" \
      DEVKIT_AHORA="$espera_ahora" WATCH_LOG="$espera_est/watch.log" mostrar_estado)
  # Última línea de la tabla, antes del bloque Consumo que `mostrar_estado`
  # agrega siempre después de una línea en blanco (DEVKIT-62).
  check "--estado sin nada en curso: agrega la fila (en espera) al final de la tabla" si \
    "$(printf '%s\n' "$salida_espera" | awk '/^$/{exit} {l=$0} END{print l}' | grep -qF '(en espera)' && echo si || echo no)"
  check "--estado sin nada en curso: HACE y DURÓ, ambos 15m" si \
    "$(printf '%s\n' "$salida_espera" | grep '(en espera)' | grep -qE '15m +15m' && echo si || echo no)"
  check "--estado sin nada en curso: DETALLE cola vacía" si \
    "$(printf '%s\n' "$salida_espera" | grep '(en espera)' | grep -qF 'cola vacía' && echo si || echo no)"
  check "--estado con un motivo de espera: DETALLE lo muestra en la fila (en espera)" si \
    "$(PS_BIN="$pslist_espera" LOCK="$espera_est/skill.lock" CLAUDE_BIN="$doble" \
        CUOTA_CACHE="$tmp/cuota-motivo/cuota.cache" CUOTA_LOCK="$tmp/cuota-motivo/cuota.lock" \
        ESPERA_CACHE="$espera_vacia" ESPERA_LOCK="$espera_vacia.lock" \
        DEVKIT_AHORA="$espera_ahora" WATCH_LOG="$motivo_est/sucio/watch.log" mostrar_estado \
        | grep '(en espera)' | grep -qF 'workspace sucio: M .devkit/devkit.toml' && echo si || echo no)"
  check "--estado con una skill en curso: sin fila (en espera)" no \
    "$(PS_BIN="$pslist" LOCK="$est/skill.lock" CLAUDE_BIN="$doble" \
        CUOTA_CACHE="$tmp/cuota-con-curso/cuota.cache" CUOTA_LOCK="$tmp/cuota-con-curso/cuota.lock" \
        ESPERA_CACHE="$espera_vacia" ESPERA_LOCK="$espera_vacia.lock" \
        DEVKIT_AHORA="$ahora" WATCH_LOG="$est/watch.log" mostrar_estado \
        | grep -qF '(en espera)' && echo si || echo no)"

  # --- DEVKIT-135: filas de una misma CARD agrupadas, con fondo alterno ---
  # Dos cards (DEVKIT-900 y DEVKIT-901) con dos lanzamientos cada una,
  # intercaladas en el log (A1 B1 A2 B2): agrupar cambia el orden cronológico
  # puro -A1 B1 A2 B2- al de las Notas de la card -A1 A2 B1 B2-, con el grupo
  # de actividad más reciente (B, su última fila es la más nueva) al final,
  # igual que ya quedaba con el orden cronológico. Un `claude -p` sin línea
  # "lanzando" (DEVKIT-81, "sin registro") de yapa, para probar que esa fila
  # -sin Clave- queda fuera de la agrupación, al final de todo.
  local grupo_dir grupo_ahora salida_grupo salida_grupo_sin pslist_grupo
  grupo_dir="$tmp/grupo-card"
  mkdir -p "$grupo_dir"
  cat >"$grupo_dir/watch.log" <<FIN
2026-09-16T10:00:00Z task-start-900 lanzando (origen=humano): "/task-start DEVKIT-900" log=$grupo_dir/task-start-900.log
2026-09-16T10:01:00Z devkit-run "/task-start DEVKIT-900" terminado [task-start-900]: modelo=opus esfuerzo=high ronda=1 :: OK
2026-09-16T10:02:00Z task-start-901 lanzando (origen=humano): "/task-start DEVKIT-901" log=$grupo_dir/task-start-901.log
2026-09-16T10:03:00Z devkit-run "/task-start DEVKIT-901" terminado [task-start-901]: modelo=opus esfuerzo=high ronda=1 :: OK
2026-09-16T10:04:00Z PR #900 (DEVKIT-900) head aaa1111 sin informe: lanzando pr-review
2026-09-16T10:04:00Z pr-review-900-aaa1111 lanzando (origen=bucle): "/pr-review 900" log=$grupo_dir/pr-review-900.log
2026-09-16T10:05:00Z pr-review-900-aaa1111 terminado: modelo=fable esfuerzo=high costo=1.0 turnos=9 :: OK
2026-09-16T10:06:00Z PR #901 (DEVKIT-901) head bbb2222 sin informe: lanzando pr-review
2026-09-16T10:06:00Z pr-review-901-bbb2222 lanzando (origen=bucle): "/pr-review 901" log=$grupo_dir/pr-review-901.log
2026-09-16T10:07:00Z pr-review-901-bbb2222 terminado: modelo=fable esfuerzo=high costo=1.0 turnos=9 :: OK
FIN
  grupo_ahora=$(date -d '2026-09-16T10:10:00Z' +%s)
  pslist_grupo="$tmp/ps-grupo-card"
  cat >"$pslist_grupo" <<FIN
#!/usr/bin/env bash
cat <<TABLA
601 $doble -p /pr-review 999 --model opus --effort high --output-format json
TABLA
FIN
  chmod +x "$pslist_grupo"
  local filas_grupo
  filas_grupo=$(PS_BIN="$pslist_grupo" CLAUDE_BIN="$doble" LOCK="$grupo_dir/skill.lock" DEVKIT_AHORA="$grupo_ahora" \
      estado_filas "$grupo_dir/watch.log" "$grupo_ahora")
  check "agrupar_por_card: A1 B1 A2 B2 (cronológico) pasa a A1 A2 B1 B2 (agrupado por CARD)" \
    "DEVKIT-900
DEVKIT-900
DEVKIT-901
DEVKIT-901
-" \
    "$(agrupar_por_card "$filas_grupo" | awk -F'\t' '{print $2}')"
  salida_grupo=$(EPICAS_CACHE="$tmp/cache-vacia-epicas" EPICAS_LOCK="$tmp/cache-vacia-epicas.lock" \
      BLOQUEOS_CACHE="$tmp/cache-vacia-bloqueos" BLOQUEOS_LOCK="$tmp/cache-vacia-bloqueos.lock" \
      CLAUDE_BIN="$doble" CUOTA_CACHE="$tmp/cuota-grupo/cuota.cache" CUOTA_LOCK="$tmp/cuota-grupo/cuota.lock" \
      PS_BIN="$pslist_grupo" LOCK="$grupo_dir/skill.lock" DEVKIT_AHORA="$grupo_ahora" \
      WATCH_LOG="$grupo_dir/watch.log" mostrar_estado 1 0 1 1)
  check "--estado con color: filas reordenadas por CARD (A1 A2 B1 B2), sin registro al final" \
    "DEVKIT-900
DEVKIT-900
DEVKIT-901
DEVKIT-901
-" \
    "$(printf '%s\n' "$salida_grupo" | grep -oE 'DEVKIT-90[01]|sin registro' \
        | sed 's/sin registro/-/')"
  check "--estado con color: el grupo A (DEVKIT-900) no lleva fondo alterno" 0 \
    "$(printf '%s\n' "$salida_grupo" | grep 'DEVKIT-900' | grep -cF "$FONDO_GRUPO")"
  check "--estado con color: el grupo B (DEVKIT-901) alterna fondo, sus dos filas" 2 \
    "$(printf '%s\n' "$salida_grupo" | grep 'DEVKIT-901' | grep -cF "$FONDO_GRUPO")"
  check "--estado con color: la fila sin registro (fuera de la agrupación) sin fondo" 0 \
    "$(printf '%s\n' "$salida_grupo" | grep 'sin registro' | grep -cF "$FONDO_GRUPO")"
  salida_grupo_sin=$(EPICAS_CACHE="$tmp/cache-vacia-epicas" EPICAS_LOCK="$tmp/cache-vacia-epicas.lock" \
      BLOQUEOS_CACHE="$tmp/cache-vacia-bloqueos" BLOQUEOS_LOCK="$tmp/cache-vacia-bloqueos.lock" \
      CLAUDE_BIN="$doble" CUOTA_CACHE="$tmp/cuota-grupo-sin/cuota.cache" CUOTA_LOCK="$tmp/cuota-grupo-sin/cuota.lock" \
      PS_BIN="$pslist_grupo" LOCK="$grupo_dir/skill.lock" DEVKIT_AHORA="$grupo_ahora" \
      WATCH_LOG="$grupo_dir/watch.log" mostrar_estado 1 0 1)
  check "sin color: una sola línea de guiones, justo en el cambio de card" 1 \
    "$(printf '%s\n' "$salida_grupo_sin" | grep -cE '^-{20,}$')"
  # Sin intervalos `{n,}`: un awk que no los entiende no ve la línea de guiones
  # (DEVKIT-640). Con mawk instalado, se comprueba además en modo tradicional; la
  # línea `nota ` deja en el log de CI si ese caso corrió.
  local awk_separa='
        /DEVKIT-900/ { a = NR }
        /^-+$/ && length($0) >= 20 { g = NR }
        /DEVKIT-901/ && !b { b = NR }
        END { print (g - a - 1), (b - g - 1) }'
  check "sin color: la línea de guiones separa la última fila de A de la primera de B" \
    "0 0" "$(printf '%s\n' "$salida_grupo_sin" | awk "$awk_separa")"
  if command -v mawk >/dev/null 2>&1; then
    local separa_mawk
    separa_mawk=$(printf '%s\n' "$salida_grupo_sin" | mawk -W traditional "$awk_separa")
    check "sin color: la misma separación con mawk -W traditional" "0 0" "$separa_mawk"
    echo "nota sin color con mawk -W traditional: $separa_mawk"
  else
    echo "nota sin color con mawk -W traditional: sin probar, no hay mawk"
  fi

  # DEVKIT-135 H1: con dos Épicas `En progreso`, el bloque de cada Épica
  # también agrupa sus filas por CARD y alterna fondo -antes de este
  # hallazgo, esos bloques imprimían en el orden cronológico del log (A1 B1
  # A2 B2), sin pasar por `agrupar_por_card`. Mismas cards DEVKIT-900/901 de
  # arriba, ambas en la Épica DEVKIT-950, más una tercera card (DEVKIT-902,
  # una sola fila) en la Épica DEVKIT-951 para forzar el camino de "dos
  # Épicas" (orden_epicas >= 2) sin tocar la agrupación dentro del bloque.
  local grupo_epic_log grupo_epic salida_grupo_epic bloque_950
  grupo_epic_log="$tmp/grupo-card-epicas-watch.log"
  cat >"$grupo_epic_log" <<FIN
2026-09-16T10:00:00Z task-start-900 lanzando (origen=humano): "/task-start DEVKIT-900" log=$grupo_dir/task-start-900.log
2026-09-16T10:01:00Z devkit-run "/task-start DEVKIT-900" terminado [task-start-900]: modelo=opus esfuerzo=high ronda=1 :: OK
2026-09-16T10:02:00Z task-start-901 lanzando (origen=humano): "/task-start DEVKIT-901" log=$grupo_dir/task-start-901.log
2026-09-16T10:03:00Z devkit-run "/task-start DEVKIT-901" terminado [task-start-901]: modelo=opus esfuerzo=high ronda=1 :: OK
2026-09-16T10:04:00Z PR #900 (DEVKIT-900) head aaa1111 sin informe: lanzando pr-review
2026-09-16T10:04:00Z pr-review-900-aaa1111 lanzando (origen=bucle): "/pr-review 900" log=$grupo_dir/pr-review-900.log
2026-09-16T10:05:00Z pr-review-900-aaa1111 terminado: modelo=fable esfuerzo=high costo=1.0 turnos=9 :: OK
2026-09-16T10:06:00Z PR #901 (DEVKIT-901) head bbb2222 sin informe: lanzando pr-review
2026-09-16T10:06:00Z pr-review-901-bbb2222 lanzando (origen=bucle): "/pr-review 901" log=$grupo_dir/pr-review-901.log
2026-09-16T10:07:00Z pr-review-901-bbb2222 terminado: modelo=fable esfuerzo=high costo=1.0 turnos=9 :: OK
2026-09-16T10:08:00Z task-start-902 lanzando (origen=humano): "/task-start DEVKIT-902" log=$grupo_dir/task-start-902.log
2026-09-16T10:09:00Z devkit-run "/task-start DEVKIT-902" terminado [task-start-902]: modelo=opus esfuerzo=high ronda=1 :: OK
FIN
  grupo_epic="$tmp/grupo-card-epicas"
  mkdir -p "$grupo_epic"
  printf '%s\t%s\n' "$(date +%s)" \
    '[{"clave":"DEVKIT-900","epica":"DEVKIT-950","epica_titulo":"Gama"},{"clave":"DEVKIT-901","epica":"DEVKIT-950","epica_titulo":"Gama"},{"clave":"DEVKIT-902","epica":"DEVKIT-951","epica_titulo":"Delta"}]' \
    >"$grupo_epic/epicas.cache"
  salida_grupo_epic=$(EPICAS_CACHE="$grupo_epic/epicas.cache" EPICAS_LOCK="$grupo_epic/epicas.lock" \
      BLOQUEOS_CACHE="$tmp/cache-vacia-bloqueos" BLOQUEOS_LOCK="$tmp/cache-vacia-bloqueos.lock" \
      CLAUDE_BIN="$doble" CUOTA_CACHE="$tmp/cuota-grupo-epic/cuota.cache" CUOTA_LOCK="$tmp/cuota-grupo-epic/cuota.lock" \
      PS_BIN="$pslist_grupo" LOCK="$grupo_dir/skill.lock" DEVKIT_AHORA="$grupo_ahora" \
      WATCH_LOG="$grupo_epic_log" mostrar_estado 1 0 1 1)
  bloque_950=$(printf '%s\n' "$salida_grupo_epic" | sed -n '/^Épica DEVKIT-950:/,/^$/p')
  check "H1: dentro del bloque de Épica DEVKIT-950, DEVKIT-900 y DEVKIT-901 quedan agrupados (A1 A2 B1 B2)" \
    "DEVKIT-900
DEVKIT-900
DEVKIT-901
DEVKIT-901" \
    "$(printf '%s' "$bloque_950" | grep -oE 'DEVKIT-90[01]')"
  check "H1: dentro del bloque de Épica DEVKIT-950, el grupo DEVKIT-900 no lleva fondo alterno" 0 \
    "$(printf '%s' "$bloque_950" | grep 'DEVKIT-900' | grep -cF "$FONDO_GRUPO")"
  check "H1: dentro del bloque de Épica DEVKIT-950, el grupo DEVKIT-901 alterna fondo, sus dos filas" 2 \
    "$(printf '%s' "$bloque_950" | grep 'DEVKIT-901' | grep -cF "$FONDO_GRUPO")"

  # --- DEVKIT-62: cuota en vivo con `claude -p "/usage"` -----------------
  # La compuerta de la card probó que el campo `result` de
  # `claude -p "/usage" --output-format json` trae el mismo texto que la
  # sesión interactiva. Un doble que lo imita, para probar la extracción sin
  # gastar cuota ni depender de una sesión real.
  local doble_cuota resultado_cuota
  doble_cuota="$tmp/claude-usage"
  cat >"$doble_cuota" <<'FIN'
#!/usr/bin/env bash
cat <<'JSON'
{"result":"You are currently using your subscription to power your Claude Code usage\n\nCurrent session: 42% used · resets Sep 17, 5:10pm (UTC)\nCurrent week (all models): 7% used · resets Sep 22, 11pm (UTC)\n","total_cost_usd":0}
JSON
FIN
  chmod +x "$doble_cuota"
  resultado_cuota=$(CLAUDE_BIN="$doble_cuota" leer_cuota)
  check "leer_cuota extrae el porcentaje de sesión" "42" "$(printf '%s' "$resultado_cuota" | cut -f1)"
  check "leer_cuota extrae cuándo reinicia la sesión" "Sep 17, 5:10pm (UTC)" \
    "$(printf '%s' "$resultado_cuota" | cut -f2)"
  check "leer_cuota extrae el porcentaje de semana" "7" "$(printf '%s' "$resultado_cuota" | cut -f3)"
  check "leer_cuota extrae cuándo reinicia la semana" "Sep 22, 11pm (UTC)" \
    "$(printf '%s' "$resultado_cuota" | cut -f4)"

  # DEVKIT-78/DEVKIT-255: el texto de /cost en vez del de /usage (visto de
  # verdad el 2026-09-17) y el resumen de costo que `/usage` responde en
  # modo headless (visto de verdad el 2026-09-28, con Claude Code 2.1.284:
  # `local_command: usage` sin líneas de porcentaje) tienen la misma forma
  # -sin las líneas "Current session"/"Current week"- y ya no se tratan como
  # un fallo genérico de lectura (rc=1): leer_cuota los reconoce con rc=2,
  # "headless", para que `mostrar_consumo` muestre el consumo local en vez de
  # insistir con "no se pudo leer".
  local doble_cuota_costo
  doble_cuota_costo="$tmp/claude-usage-costo"
  cat >"$doble_cuota_costo" <<'FIN'
#!/usr/bin/env bash
cat <<'JSON'
{"result":"Total cost:            $0.0000\nTotal duration (API):  0s\nTotal duration (wall): 0s\nTotal code changes:    0 lines added, 0 lines removed\nUsage by model:\n\nUsage: 0 input, 0 output, 0 cache read, 0 cache write","total_cost_usd":0}
JSON
FIN
  chmod +x "$doble_cuota_costo"
  check "leer_cuota no confunde el texto de /cost con una lectura de /usage (rc=2, headless)" 2 \
    "$(CLAUDE_BIN="$doble_cuota_costo" leer_cuota >/dev/null 2>&1; echo $?)"

  # rc=1 sigue siendo el fallo genérico -sin respuesta en absoluto, por
  # ejemplo un binario roto- distinto de rc=2 (respuesta sin porcentaje).
  check "leer_cuota sin ninguna respuesta falla con rc=1, no rc=2" 1 \
    "$(CLAUDE_BIN=/bin/false leer_cuota >/dev/null 2>&1; echo $?)"

  # H3 de pr-review en el PR#142 (DEVKIT-255): un error de la CLI que llega
  # como `.result` -acá un 429, con `is_error:true`- no es el resumen de
  # costo verificado de `local_command: usage`, así que sigue siendo rc=1
  # (fallo pasajero, con reintento), no rc=2 (`headless`, sin reintento).
  local doble_cuota_error
  doble_cuota_error="$tmp/claude-usage-error"
  cat >"$doble_cuota_error" <<'FIN'
#!/usr/bin/env bash
cat <<'JSON'
{"is_error":true,"result":"API Error: 429 {\"error\":{\"type\":\"rate_limit_error\"}}"}
JSON
FIN
  chmod +x "$doble_cuota_error"
  check "leer_cuota con un error de la CLI (429) falla con rc=1, no rc=2" 1 \
    "$(CLAUDE_BIN="$doble_cuota_error" leer_cuota >/dev/null 2>&1; echo $?)"

  # H2 de pr-review: leer_cuota no debe dejar una sesión propia de Claude
  # Code en ~/.claude/projects/ (con --seguir serían miles por hora).
  local doble_cuota_args args_cuota
  doble_cuota_args="$tmp/claude-usage-args"
  cat >"$doble_cuota_args" <<'FIN'
#!/usr/bin/env bash
printf '%s\n' "$*" >"$DEVKIT_TEST_ARGS_FILE"
cat <<'JSON'
{"result":"Current session: 1% used · resets nunca\nCurrent week (all models): 1% used · resets nunca\n","total_cost_usd":0}
JSON
FIN
  chmod +x "$doble_cuota_args"
  args_cuota="$tmp/args-cuota.txt"
  DEVKIT_TEST_ARGS_FILE="$args_cuota" CLAUDE_BIN="$doble_cuota_args" leer_cuota >/dev/null
  check "leer_cuota pide --no-session-persistence a claude -p /usage" 1 \
    "$(grep -c -- '--no-session-persistence' "$args_cuota")"

  # H1 de pr-review: --estado no espera nunca la lectura de la cuota. Con
  # caché fresca, muestra la lectura sin volver a invocar `claude` (CLAUDE_BIN
  # apunta a un binario roto: si mostrar_consumo lo llamara, este caso caería).
  local cuota_fresca
  cuota_fresca="$tmp/cuota-fresca"
  mkdir -p "$cuota_fresca"
  printf '%s\tok\t42\tSep 17, 5:10pm (UTC)\t7\tSep 22, 11pm (UTC)\n' "$(date +%s)" >"$cuota_fresca/cuota.cache"
  check "con caché fresca, el bloque Consumo trae el encabezado con la cuota oficial" \
    "Consumo (cuota oficial, leída" \
    "$(CLAUDE_BIN=/bin/false CUOTA_TTL=9999 CUOTA_CACHE="$cuota_fresca/cuota.cache" CUOTA_LOCK="$cuota_fresca/cuota.lock" \
        WATCH_LOG="$est/vacio.log" mostrar_estado | grep -oE '^Consumo \(cuota oficial, leída')"
  check "con caché fresca, el bloque Consumo trae sesión y semana sin invocar claude" \
    "sesión: 42% usada, reinicia Sep 17, 5:10pm (UTC)|semana: 7% usada, reinicia Sep 22, 11pm (UTC)" \
    "$(CLAUDE_BIN=/bin/false CUOTA_TTL=9999 CUOTA_CACHE="$cuota_fresca/cuota.cache" CUOTA_LOCK="$cuota_fresca/cuota.lock" \
        WATCH_LOG="$est/vacio.log" mostrar_estado | sed -nE '/^  (sesión|semana):/ s/^  //p' | paste -sd'|')"

  # Con la caché en fail (una lectura anterior sin fuente), --estado lo dice
  # sin romper el resto, tampoco esperando un nuevo intento.
  local cuota_fail
  cuota_fail="$tmp/cuota-fail"
  mkdir -p "$cuota_fail"
  printf '%s\tfail\n' "$(date +%s)" >"$cuota_fail/cuota.cache"
  check "con la caché en fail, --estado avisa sin colgarse" \
    'Consumo: no se pudo leer la cuota oficial con `claude -p "/usage"` ahora' \
    "$(CLAUDE_BIN=/bin/false CUOTA_TTL=9999 CUOTA_CACHE="$cuota_fail/cuota.cache" CUOTA_LOCK="$cuota_fail/cuota.lock" \
        WATCH_LOG="$est/vacio.log" mostrar_estado | tail -1)"

  # --- DEVKIT-255: Consumo en modo headless, sin cuota oficial -------------
  # `refrescar_cuota_bg` con `leer_cuota` en rc=2 (el doble de costo de más
  # arriba, `doble_cuota_costo`) deja `headless` en la caché, no `fail`.
  local cuota_headless_bg
  cuota_headless_bg="$tmp/cuota-headless-bg"
  mkdir -p "$cuota_headless_bg"
  CLAUDE_BIN="$doble_cuota_costo" CUOTA_CACHE="$cuota_headless_bg/cuota.cache" \
    CUOTA_LOCK="$cuota_headless_bg/cuota.lock" refrescar_cuota_bg
  local headless_bg_ok=0
  for intento in 1 2 3 4 5 6 7 8 9 10; do
    [ "$(cut -f2 "$cuota_headless_bg/cuota.cache" 2>/dev/null)" = headless ] && { headless_bg_ok=1; break; }
    sleep 0.3
  done
  check "refrescar_cuota_bg con leer_cuota en rc=2 deja 'headless' en la caché, no 'fail'" 1 "$headless_bg_ok"

  # Fixture de costos.log con lanzamientos a distintas distancias de "ahora"
  # (DEVKIT_AHORA fijo, para que la prueba no dependa del reloj real): uno
  # dentro de las últimas 24 h, uno fuera de las 24 h pero dentro de los 7
  # días, y uno fuera de los 7 días. costos_periodo debe sumar solo lo que
  # corresponde a cada ventana.
  local costos_headless=$tmp/costos-headless ahora_headless
  mkdir -p "$costos_headless"
  cat >"$costos_headless/costos.log" <<'FIN'
2026-09-20T11:00:00-00:00 task-start-501 lanzando (origen=humano) modelo=m esfuerzo=low ronda=1: "/task-start DEVKIT-500" log=/run/devkit/task-start-501.log
2026-09-20T11:00:30-00:00 task-start-501 terminado: modelo=m esfuerzo=low ronda=1 costo=0.05 turnos=2 duracion=30s tokens: entrada=1 cache=1 salida=1 :: listo
2026-09-19T10:00:00-00:00 task-start-502 lanzando (origen=humano) modelo=m esfuerzo=low ronda=1: "/task-start DEVKIT-501" log=/run/devkit/task-start-502.log
2026-09-19T10:00:30-00:00 task-start-502 terminado: modelo=m esfuerzo=low ronda=1 costo=0.10 turnos=3 duracion=30s tokens: entrada=1 cache=1 salida=1 :: listo
2026-09-01T00:00:00-00:00 task-start-503 lanzando (origen=humano) modelo=m esfuerzo=low ronda=1: "/task-start DEVKIT-502" log=/run/devkit/task-start-503.log
2026-09-01T00:00:30-00:00 task-start-503 terminado: modelo=m esfuerzo=low ronda=1 costo=0.01 turnos=1 duracion=30s tokens: entrada=1 cache=1 salida=1 :: listo
FIN
  ahora_headless=$(date -d '2026-09-20T12:00:00Z' +%s)
  check "costos_periodo suma solo lo del día (24h) en turnos_dia/costo_dia" "2	0.0500" \
    "$(DEVKIT_AHORA="$ahora_headless" COSTOS_LOG="$costos_headless/costos.log" costos_periodo | cut -f1,2)"
  check "costos_periodo suma lo de la semana (7 días), día incluido" "5	0.1500" \
    "$(DEVKIT_AHORA="$ahora_headless" COSTOS_LOG="$costos_headless/costos.log" costos_periodo | cut -f3,4)"

  # H1 de pr-review en el PR#142 (DEVKIT-255): costos_periodo no filtra por
  # Clave, así que no debería resolverla -y con ella, nunca llamar a `gh`-
  # para las filas de pr-review/task-close, aunque el historial las traiga.
  # Fixture aparte, no la de arriba: no debe alterar las sumas que ya
  # verifican las pruebas de `mostrar_estado` con `costos_headless` más abajo.
  local costos_gh=$tmp/costos-gh
  mkdir -p "$costos_gh"
  cat >"$costos_gh/costos.log" <<'FIN'
2026-09-20T11:00:00-00:00 task-start-501 lanzando (origen=humano) modelo=m esfuerzo=low ronda=1: "/task-start DEVKIT-500" log=/run/devkit/task-start-501.log
2026-09-20T11:00:30-00:00 task-start-501 terminado: modelo=m esfuerzo=low ronda=1 costo=0.05 turnos=2 duracion=30s tokens: entrada=1 cache=1 salida=1 :: listo
2026-09-20T11:30:00-00:00 pr-review-77-abc1234 lanzando (origen=bucle) modelo=fable esfuerzo=high ronda=1: "/pr-review 31" log=/run/devkit/pr-review-77.log
2026-09-20T11:30:20-00:00 pr-review-77-abc1234 terminado: modelo=fable esfuerzo=high ronda=1 costo=0.20 turnos=4 duracion=20s :: CAMBIOS
2026-09-20T11:40:00-00:00 task-close-31 terminado: bash, cerrado 15s después del merge :: cerrada
FIN
  local gh_contador_periodo
  gh_contador_periodo="$tmp/gh-contador-periodo"
  cat >"$gh_contador_periodo" <<FIN
#!/usr/bin/env bash
echo llamada >>"$costos_gh/gh-llamadas"
FIN
  chmod +x "$gh_contador_periodo"
  check "costos_periodo suma el turno/costo de pr-review sin resolver su Clave" "6	0.2500" \
    "$(DEVKIT_AHORA="$ahora_headless" GH_BIN="$gh_contador_periodo" COSTOS_LOG="$costos_gh/costos.log" costos_periodo | cut -f1,2)"
  check "costos_periodo no llama a gh pese a filas pr-review/task-close en el historial" 0 \
    "$(wc -l <"$costos_gh/gh-llamadas" 2>/dev/null || echo 0)"

  # Caché en `headless`: --estado muestra el consumo local en vez de "no se
  # pudo leer", con la etiqueta que aclara que no es la cuota del plan. La
  # explicación de por qué no hay cuota oficial sale una sola vez por sesión
  # de `--seguir` (H2 de pr-review en el PR#142), no por vida del contenedor:
  # `DEVKIT_CONSUMO_AVISO` simula acá el archivo propio de sesión que exportan
  # `seguir_estado`/`seguir_lanzamiento`. Dos llamadas con el mismo archivo
  # (misma sesión) no repiten la explicación; con uno distinto (sesión nueva),
  # sí, aunque la caché de cuota sea la misma.
  local cuota_headless
  cuota_headless="$tmp/cuota-headless"
  mkdir -p "$cuota_headless"
  printf '%s\theadless\n' "$(date +%s)" >"$cuota_headless/cuota.cache"
  local aviso_sesion_1
  aviso_sesion_1="$cuota_headless/aviso-sesion-1"
  local salida_headless_1
  salida_headless_1=$(CLAUDE_BIN=/bin/false CUOTA_TTL=9999 CUOTA_CACHE="$cuota_headless/cuota.cache" \
    CUOTA_LOCK="$cuota_headless/cuota.lock" COSTOS_LOG="$costos_headless/costos.log" \
    DEVKIT_CONSUMO_AVISO="$aviso_sesion_1" \
    DEVKIT_AHORA="$ahora_headless" WATCH_LOG="$est/vacio.log" mostrar_estado)
  check "caché 'headless', primera vez en la sesión: explica por qué no hay cuota oficial" 1 \
    "$(printf '%s\n' "$salida_headless_1" | grep -c 'sin cuota oficial en headless')"
  check "caché 'headless': muestra el consumo local con hoy y semana" \
    'hoy: 2 turnos, $0.0500|semana: 5 turnos, $0.1500' \
    "$(printf '%s\n' "$salida_headless_1" | sed -nE '/^  (hoy|semana):/ s/^  //p' | paste -sd'|')"
  local salida_headless_2
  salida_headless_2=$(CLAUDE_BIN=/bin/false CUOTA_TTL=9999 CUOTA_CACHE="$cuota_headless/cuota.cache" \
    CUOTA_LOCK="$cuota_headless/cuota.lock" COSTOS_LOG="$costos_headless/costos.log" \
    DEVKIT_CONSUMO_AVISO="$aviso_sesion_1" \
    DEVKIT_AHORA="$ahora_headless" WATCH_LOG="$est/vacio.log" mostrar_estado)
  check "caché 'headless', segunda vez en la misma sesión: no repite la explicación" 0 \
    "$(printf '%s\n' "$salida_headless_2" | grep -c 'sin cuota oficial en headless')"
  check "caché 'headless', segunda vez: sigue mostrando el consumo local" 1 \
    "$(printf '%s\n' "$salida_headless_2" | grep -c 'hoy: 2 turnos, \$0.0500')"
  local salida_headless_otra_sesion
  salida_headless_otra_sesion=$(CLAUDE_BIN=/bin/false CUOTA_TTL=9999 CUOTA_CACHE="$cuota_headless/cuota.cache" \
    CUOTA_LOCK="$cuota_headless/cuota.lock" COSTOS_LOG="$costos_headless/costos.log" \
    DEVKIT_CONSUMO_AVISO="$cuota_headless/aviso-sesion-2" \
    DEVKIT_AHORA="$ahora_headless" WATCH_LOG="$est/vacio.log" mostrar_estado)
  check "caché 'headless', otra sesión (misma caché de cuota): repite la explicación" 1 \
    "$(printf '%s\n' "$salida_headless_otra_sesion" | grep -c 'sin cuota oficial en headless')"
  local salida_headless_sin_seguir
  salida_headless_sin_seguir=$(CLAUDE_BIN=/bin/false CUOTA_TTL=9999 CUOTA_CACHE="$cuota_headless/cuota.cache" \
    CUOTA_LOCK="$cuota_headless/cuota.lock" COSTOS_LOG="$costos_headless/costos.log" \
    DEVKIT_AHORA="$ahora_headless" WATCH_LOG="$est/vacio.log" mostrar_estado)
  check "caché 'headless', --estado suelto sin DEVKIT_CONSUMO_AVISO: siempre explica" 1 \
    "$(printf '%s\n' "$salida_headless_sin_seguir" | grep -c 'sin cuota oficial en headless')"

  # DEVKIT-302: el directorio de la marca ya no existe. La primera llamada la
  # recrea sin escribir en stderr y la segunda ya no repite la explicación.
  local aviso_sin_dir aviso_salida_1 aviso_salida_2
  aviso_sin_dir="$tmp/aviso-sin-dir/borrado/aviso"
  aviso_salida_1=$(CUOTA_CACHE="$cuota_headless/cuota.cache" COSTOS_LOG="$costos_headless/costos.log" \
    DEVKIT_CONSUMO_AVISO="$aviso_sin_dir" mostrar_consumo 2>"$tmp/aviso-sin-dir.err")
  check "DEVKIT-302: marca en un directorio inexistente, nada en stderr" '' \
    "$(cat "$tmp/aviso-sin-dir.err")"
  check "DEVKIT-302: marca en un directorio inexistente, la crea" si \
    "$([ -f "$aviso_sin_dir" ] && echo si || echo no)"
  check "DEVKIT-302: marca en un directorio inexistente, la primera llamada explica" 1 \
    "$(printf '%s\n' "$aviso_salida_1" | grep -c 'sin cuota oficial en headless')"
  aviso_salida_2=$(CUOTA_CACHE="$cuota_headless/cuota.cache" COSTOS_LOG="$costos_headless/costos.log" \
    DEVKIT_CONSUMO_AVISO="$aviso_sin_dir" mostrar_consumo 2>&1)
  check "DEVKIT-302: marca recreada, la segunda llamada no repite la explicación" 0 \
    "$(printf '%s\n' "$aviso_salida_2" | grep -c 'sin cuota oficial en headless')"

  # H7/H9 de pr-review en el PR#142 (DEVKIT-255): la marca de sesión la arma
  # la función real, no la prueba. `seguir_lanzamiento` con un PID ya muerto y
  # MARGEN_LANZAMIENTO_MUERTO=1 dibuja dos frames (mismo patrón que H3 de
  # DEVKIT-82, más abajo) y sale; sin DEVKIT_CONSUMO_AVISO heredado, la marca
  # es la que exporta ella misma. La explicación tiene que salir exactamente
  # una vez: con `mktemp` a secas (marca ya creada) saldría cero veces, y sin
  # marca de sesión, una vez por frame. Sin DEVKIT_AHORA, que congelaría el
  # reloj y el margen de PID muerto no se cumpliría nunca.
  local seguir_headless seguir_headless_pid seguir_headless_salida
  seguir_headless="$tmp/seguir-headless"
  mkdir -p "$seguir_headless"
  printf '%s\theadless\n' "$(date +%s)" >"$seguir_headless/cuota.cache"
  : >"$seguir_headless/watch.log"
  (: ) & seguir_headless_pid=$!
  wait "$seguir_headless_pid" 2>/dev/null
  seguir_headless_salida=$(unset DEVKIT_CONSUMO_AVISO DEVKIT_AHORA
    CLAUDE_BIN="$doble" PS_BIN="$pslist_vacio" CUOTA_TTL=9999 \
    CUOTA_CACHE="$seguir_headless/cuota.cache" CUOTA_LOCK="$seguir_headless/cuota.lock" \
    BLOQUEOS_CACHE="$seguir_headless/bloqueos.cache" BLOQUEOS_LOCK="$seguir_headless/bloqueos.lock" \
    EPICAS_CACHE="$seguir_headless/epicas.cache" EPICAS_LOCK="$seguir_headless/epicas.lock" \
    COSTOS_LOG="$costos_headless/costos.log" WATCH_LOG="$seguir_headless/watch.log" \
    ESTADO_INTERVALO=1 MARGEN_LANZAMIENTO_MUERTO=1 \
    seguir_lanzamiento seguir-headless "$seguir_headless_pid" 2>&1)
  check "caché 'headless', seguir_lanzamiento real: dibuja más de un frame" 1 \
    "$([ "$(printf '%s\n' "$seguir_headless_salida" | grep -c '^dk --seguir seguir-headless ')" -gt 1 ] && echo 1 || echo 0)"
  check "caché 'headless', seguir_lanzamiento real: explica una sola vez en la sesión" 1 \
    "$(printf '%s\n' "$seguir_headless_salida" | grep -c 'sin cuota oficial en headless')"

  # `headless` no reintenta nunca (Nota de la card): CLAUDE_BIN roto no
  # importa, `mostrar_estado` ni siquiera debería llamar a `refrescar_cuota_bg`
  # -si lo hiciera, la caché pasaría a `fail` en vez de seguir en `headless`.
  # `ts` viejo, no "ahora" (H5 de pr-review en el PR#142): con `ts` fresco, la
  # prueba pasaba igual aunque se quitara la guarda `estado != headless`,
  # porque `edad` ya daba 0 y nunca llegaba a compararse contra CUOTA_TTL.
  printf '%s\theadless\n' "$(( $(date +%s) - 3600 ))" >"$cuota_headless/cuota.cache"
  CLAUDE_BIN=/bin/false CUOTA_TTL=1 CUOTA_TTL_FALLO=1 CUOTA_CACHE="$cuota_headless/cuota.cache" \
    CUOTA_LOCK="$cuota_headless/cuota.lock" WATCH_LOG="$est/vacio.log" mostrar_estado_y_fondo
  check "caché 'headless' no dispara un reintento pese a CUOTA_TTL/CUOTA_TTL_FALLO vencidos" "0 headless" \
    "$? $(cut -f2 "$cuota_headless/cuota.cache" 2>/dev/null)"

  # Sin costos.log todavía, mostrar_consumo_local avisa 0 en vez de reventar.
  check "mostrar_consumo_local sin costos.log muestra 0 turnos, no revienta" 1 \
    "$(COSTOS_LOG="$tmp/sin-costos-headless/costos.log" mostrar_consumo_local | grep -c 'hoy: 0 turnos, \$0.0000')"

  # Caché vencida: se sigue mostrando la última lectura al instante, y se
  # dispara un refresco en segundo plano que la reemplaza sin que --estado lo
  # espere.
  local doble_cuota_lento cuota_vieja intento
  doble_cuota_lento="$tmp/claude-usage-lento"
  printf '#!/usr/bin/env bash\nsleep 5\n' >"$doble_cuota_lento"
  chmod +x "$doble_cuota_lento"
  cuota_vieja="$tmp/cuota-vieja"
  mkdir -p "$cuota_vieja"
  printf '%s\tok\t10\tya\t10\tya\n' "$(( $(date +%s) - 120 ))" >"$cuota_vieja/cuota.cache"
  check "caché vencida: se muestra igual, sin esperar el refresco" \
    "sesión: 10% usada, reinicia ya|semana: 10% usada, reinicia ya" \
    "$(CLAUDE_BIN="$doble_cuota" CUOTA_TTL=60 CUOTA_CACHE="$cuota_vieja/cuota.cache" CUOTA_LOCK="$cuota_vieja/cuota.lock" \
        WATCH_LOG="$est/vacio.log" mostrar_estado | sed -nE '/^  (sesión|semana):/ s/^  //p' | paste -sd'|')"
  local refrescada=0
  for intento in 1 2 3 4 5 6 7 8 9 10; do
    [ "$(cut -f2,3 "$cuota_vieja/cuota.cache" 2>/dev/null)" = "$(printf 'ok\t42')" ] && { refrescada=1; break; }
    sleep 0.3
  done
  check "el refresco en segundo plano reemplaza la caché vencida" 1 "$refrescada"

  # H4 de pr-review DEVKIT-78: una caché `ok` del formato viejo, de 6 campos
  # sin `ts_ok` (la que ya existe en `.devkit/run/` al actualizar el devkit),
  # es su propia lectura buena. El primer fallo tras el cambio no debe
  # borrarla -antes caía en la rama sin `prev_tsok` y perdía el porcentaje.
  local cuota_vieja_h4 ts_vieja_h4 refrescada_h4
  cuota_vieja_h4="$tmp/cuota-vieja-h4"
  mkdir -p "$cuota_vieja_h4"
  ts_vieja_h4=$(( $(date +%s) - 120 ))
  printf '%s\tok\t10\tya\t10\tya\n' "$ts_vieja_h4" >"$cuota_vieja_h4/cuota.cache"
  CLAUDE_BIN=/bin/false CUOTA_TTL=60 CUOTA_CACHE="$cuota_vieja_h4/cuota.cache" \
    CUOTA_LOCK="$cuota_vieja_h4/cuota.lock" WATCH_LOG="$est/vacio.log" mostrar_estado >/dev/null
  refrescada_h4=0
  for intento in 1 2 3 4 5 6 7 8 9 10; do
    [ "$(cut -f2 "$cuota_vieja_h4/cuota.cache" 2>/dev/null)" = fail ] && { refrescada_h4=1; break; }
    sleep 0.3
  done
  check "H4: el primer fallo tras una caché ok de 6 campos corre" 1 "$refrescada_h4"
  check "H4: ese fallo conserva ts_ok con la hora de la lectura ok vieja, no la borra" "$ts_vieja_h4" \
    "$(cut -f7 "$cuota_vieja_h4/cuota.cache" 2>/dev/null)"

  # DEVKIT-78: un fallo con una lectura buena previa (más vieja que CUOTA_TTL,
  # el caso del criterio de aceptación) no borra esa lectura: --estado sigue
  # mostrando el último porcentaje bueno, con su hora y desde cuándo no se
  # refresca, en vez de "no se pudo leer".
  local cuota_fail_con_buena
  cuota_fail_con_buena="$tmp/cuota-fail-con-buena"
  mkdir -p "$cuota_fail_con_buena"
  printf '%s\tfail\t10\tya\t10\tya\t%s\n' "$(( $(date +%s) - 120 ))" "$(( $(date +%s) - 200 ))" \
    >"$cuota_fail_con_buena/cuota.cache"
  check "última lectura buena más vieja que el TTL: se sigue mostrando, no 'no se pudo leer'" \
    "Consumo (última cuota oficial leída" \
    "$(CLAUDE_BIN=/bin/false CUOTA_TTL=60 CUOTA_CACHE="$cuota_fail_con_buena/cuota.cache" \
        CUOTA_LOCK="$cuota_fail_con_buena/cuota.lock" WATCH_LOG="$est/vacio.log" mostrar_estado \
        | grep -oE "Consumo \(última cuota oficial leída")"
  check "última lectura buena más vieja que el TTL: trae sesión y semana" \
    "sesión: 10% usada, reinicia ya|semana: 10% usada, reinicia ya" \
    "$(CLAUDE_BIN=/bin/false CUOTA_TTL=60 CUOTA_CACHE="$cuota_fail_con_buena/cuota.cache" \
        CUOTA_LOCK="$cuota_fail_con_buena/cuota.lock" WATCH_LOG="$est/vacio.log" mostrar_estado \
        | sed -nE '/^  (sesión|semana):/ s/^  //p' | paste -sd'|')"

  # H2 de pr-review DEVKIT-78: el segundo dato de esa línea es la hora del
  # último intento fallido, no "sin refrescar desde" -esa frase usaba la
  # misma hora y, con fallos repetidos, afirmaba algo falso.
  check "última lectura buena más vieja que el TTL: dice 'último intento fallido', no 'sin refrescar desde'" \
    1 \
    "$(CLAUDE_BIN=/bin/false CUOTA_TTL=60 CUOTA_CACHE="$cuota_fail_con_buena/cuota.cache" \
        CUOTA_LOCK="$cuota_fail_con_buena/cuota.lock" WATCH_LOG="$est/vacio.log" mostrar_estado \
        | grep -c -E 'Consumo \(última cuota oficial leída [0-9:]+, último intento fallido [0-9:]+\)')"

  # H1 de pr-review DEVKIT-78: un fallo espera CUOTA_TTL_FALLO, no CUOTA_TTL,
  # antes de reintentar. Con CUOTA_TTL=60 vencido pero CUOTA_TTL_FALLO=1800
  # sin vencer, no debe disparar `refrescar_cuota_bg` -si lo hiciera, el
  # primer campo (ts) cambiaría a "ahora".
  local cuota_ttl_fallo ts_sin_vencer
  cuota_ttl_fallo="$tmp/cuota-ttl-fallo"
  mkdir -p "$cuota_ttl_fallo"
  ts_sin_vencer=$(( $(date +%s) - 90 ))
  printf '%s\tfail\t10\tya\t10\tya\t%s\n' "$ts_sin_vencer" "$(( $(date +%s) - 200 ))" \
    >"$cuota_ttl_fallo/cuota.cache"
  CLAUDE_BIN=/bin/false CUOTA_TTL=60 CUOTA_TTL_FALLO=1800 CUOTA_CACHE="$cuota_ttl_fallo/cuota.cache" \
    CUOTA_LOCK="$cuota_ttl_fallo/cuota.lock" WATCH_LOG="$est/vacio.log" mostrar_estado_y_fondo
  check "un fallo no reintenta antes de CUOTA_TTL_FALLO, aunque venció CUOTA_TTL" "0 $ts_sin_vencer" \
    "$? $(cut -f1 "$cuota_ttl_fallo/cuota.cache" 2>/dev/null)"

  # Pasado CUOTA_TTL_FALLO, el fallo sí vuelve a intentar.
  local cuota_ttl_fallo_vencido ts_vencido refrescado_fallo intento
  cuota_ttl_fallo_vencido="$tmp/cuota-ttl-fallo-vencido"
  mkdir -p "$cuota_ttl_fallo_vencido"
  ts_vencido=$(( $(date +%s) - 90 ))
  printf '%s\tfail\t10\tya\t10\tya\t%s\n' "$ts_vencido" "$(( $(date +%s) - 200 ))" \
    >"$cuota_ttl_fallo_vencido/cuota.cache"
  CLAUDE_BIN=/bin/false CUOTA_TTL=60 CUOTA_TTL_FALLO=1 CUOTA_CACHE="$cuota_ttl_fallo_vencido/cuota.cache" \
    CUOTA_LOCK="$cuota_ttl_fallo_vencido/cuota.lock" WATCH_LOG="$est/vacio.log" mostrar_estado >/dev/null
  refrescado_fallo=0
  for intento in 1 2 3 4 5 6 7 8 9 10; do
    [ "$(cut -f1 "$cuota_ttl_fallo_vencido/cuota.cache" 2>/dev/null)" != "$ts_vencido" ] && { refrescado_fallo=1; break; }
    sleep 0.3
  done
  check "pasado CUOTA_TTL_FALLO, un fallo sí reintenta" 1 "$refrescado_fallo"

  # DEVKIT-78: `permitir_refresco_cuota=0` (lo que pasan `seguir_estado` y
  # `seguir_lanzamiento` pasado CUOTA_DESATENDIDO) muestra la caché vencida
  # igual, pero no dispara `refrescar_cuota_bg` -- CLAUDE_BIN apunta a un
  # binario roto: si igual refrescara, quedaría "fail" en la caché.
  local cuota_desatendida
  cuota_desatendida="$tmp/cuota-desatendida"
  mkdir -p "$cuota_desatendida"
  printf '%s\tok\t10\tya\t10\tya\n' "$(( $(date +%s) - 120 ))" >"$cuota_desatendida/cuota.cache"
  CLAUDE_BIN=/bin/false CUOTA_TTL=60 CUOTA_CACHE="$cuota_desatendida/cuota.cache" \
    CUOTA_LOCK="$cuota_desatendida/cuota.lock" WATCH_LOG="$est/vacio.log" mostrar_estado_y_fondo 0
  check "permitir_refresco_cuota=0: no dispara un refresco de fondo con la caché vencida" "0 ok" \
    "$? $(cut -f2 "$cuota_desatendida/cuota.cache" 2>/dev/null)"

  # H3 de pr-review DEVKIT-78: calcular_permitir_refresco_cuota es la función
  # compartida por seguir_estado y seguir_lanzamiento -- antes solo el primero
  # cortaba el refresco pasado CUOTA_DESATENDIDO.
  check "calcular_permitir_refresco_cuota: recién arrancado, permite refrescar" 1 \
    "$(CUOTA_DESATENDIDO=900 calcular_permitir_refresco_cuota 1000 1000)"
  check "calcular_permitir_refresco_cuota: pasado CUOTA_DESATENDIDO, ya no permite" 0 \
    "$(CUOTA_DESATENDIDO=900 calcular_permitir_refresco_cuota 1000 2000)"

  # H3 de pr-review: la subshell de refrescar_cuota_bg no debe heredar los
  # descriptores del llamador. Antes de cerrarlos, leer --estado por pipe (o
  # `$(...)`, como aquí con `tail -1`) esperaba a que el refresco de fondo
  # terminara, hasta CUOTA_TIMEOUT.
  local cuota_pipe salida_pipe t0_pipe t1_pipe ms_pipe
  cuota_pipe="$tmp/cuota-pipe"
  mkdir -p "$cuota_pipe"
  printf '%s\tok\t10\tya\t10\tya\n' "$(( $(date +%s) - 120 ))" >"$cuota_pipe/cuota.cache"
  t0_pipe=$(date +%s%N)
  salida_pipe=$(CLAUDE_BIN="$doble_cuota_lento" CUOTA_TIMEOUT=3 CUOTA_TTL=60 \
    CUOTA_CACHE="$cuota_pipe/cuota.cache" CUOTA_LOCK="$cuota_pipe/cuota.lock" \
    WATCH_LOG="$est/vacio.log" mostrar_estado | tail -1)
  t1_pipe=$(date +%s%N)
  ms_pipe=$(( (t1_pipe - t0_pipe) / 1000000 ))
  check "leído por pipe, --estado no espera el refresco de fondo" si \
    "$([ "$ms_pipe" -lt 1000 ] && echo si || echo "no (${ms_pipe}ms)")"
  check "leído por pipe, el bloque Consumo igual llega completo" \
    "semana: 10% usada, reinicia ya" \
    "$(printf '%s\n' "$salida_pipe" | grep -oE 'semana: 10% usada, reinicia ya')"

  # El criterio de la card: sin caché y con un `claude -p "/usage"` que no
  # responde, --estado sigue respondiendo bajo un segundo, incluso con un
  # watch.log de mil líneas.
  local watch_mil cuota_lenta t0 t1 ms salida_mil
  watch_mil="$tmp/watch-mil.log"
  : >"$watch_mil"
  for i in $(seq 1000); do printf '2026-09-16T11:00:00Z ruido de relleno %s\n' "$i"; done >>"$watch_mil"
  cuota_lenta="$tmp/cuota-lenta"
  salida_mil="$tmp/salida-mil.txt"
  t0=$(date +%s%N)
  CLAUDE_BIN="$doble_cuota_lento" CUOTA_TIMEOUT=1 \
    CUOTA_CACHE="$cuota_lenta/cuota.cache" CUOTA_LOCK="$cuota_lenta/cuota.lock" \
    WATCH_LOG="$watch_mil" mostrar_estado >"$salida_mil"
  t1=$(date +%s%N)
  ms=$(( (t1 - t0) / 1000000 ))
  check "--estado responde bajo 1s con un /usage lento y un watch.log de mil líneas" si \
    "$([ "$ms" -lt 1000 ] && echo si || echo "no (${ms}ms)")"
  check "sin caché, --estado avisa que va a refrescar en segundo plano" \
    "Consumo: todavía no hay una lectura de la cuota oficial, refrescando en segundo plano" \
    "$(tail -1 "$salida_mil")"
  for intento in 1 2 3 4 5 6 7 8 9 10; do
    [ -s "$cuota_lenta/cuota.cache" ] && break
    sleep 0.3
  done
  check "el refresco en segundo plano respeta CUOTA_TIMEOUT y deja fail en la caché" fail \
    "$(cut -f2 "$cuota_lenta/cuota.cache" 2>/dev/null)"

  # De punta a punta: un lanzamiento real deja su línea lanzando y --estado
  # lo muestra terminado. El origen esperado se calcula aquí y no se fija en
  # `humano`: esta prueba puede correr dentro de un `claude -p /task-start`
  # de verdad, y entonces ese es el origen correcto.
  local origen_esperado
  origen_esperado=$(unset DEVKIT_ORIGEN; origen_lanzamiento)
  : >"$tmp/run/watch.log"
  env -u DEVKIT_ORIGEN DEVKIT_CLAUDE_BIN="$doble" DEVKIT_RUN_DIR="$tmp/run" DEVKIT_WS="$tmp" \
    DEVKIT_ROLES_FILE="$tmp/roles.toml" DEVKIT_FRONTERA_CACHE_DIR="$tmp/run/frontera" \
    bash "$HERE/devkit-run.sh" task-submit DEVKIT-7 >/dev/null 2>&1
  check "lanzamiento real: línea lanzando con el origen de sus ancestros" \
    "lanzando (origen=${origen_esperado:-?}): \"/task-submit DEVKIT-7\"" \
    "$(grep -oE 'lanzando \(origen=[^)]*\)( modelo=[^ ]+ esfuerzo=[^ ]+ ronda=[^:]+)?: "/task-submit DEVKIT-7"' "$tmp/run/watch.log" \
        | sed -E 's/\) modelo=[^:]+:/):/' | head -1)"
  # DEVKIT-106: la columna ESTADO ahora lleva un icono delante ("✔ terminó"),
  # así que el 5º campo por espacios ya no es la palabra -se busca la palabra
  # en la fila entera, sin fijarse en su posición.
  check "lanzamiento real: --estado lo muestra terminado" si \
    "$(DEVKIT_CLAUDE_BIN="$doble" DEVKIT_RUN_DIR="$tmp/run" DEVKIT_WS="$tmp" \
        bash "$HERE/devkit-run.sh" --estado | awk '/DEVKIT-7/' | grep -qF 'terminó' && echo si || echo no)"
  # DEVKIT-106 H4: una foto de `--estado` (`--foto`, o sin tty) también
  # muestra la cabecera con el punto fijo, no solo la tabla.
  check "--estado (foto única) muestra la cabecera con el punto" si \
    "$(DEVKIT_CLAUDE_BIN="$doble" DEVKIT_RUN_DIR="$tmp/run" DEVKIT_WS="$tmp" \
        bash "$HERE/devkit-run.sh" --estado | head -1 | grep -qE '^dk --estado  .*[●*]' && echo si || echo no)"

  # DEVKIT-256: en una tty, `--estado`/`--tablero` a secas entran en
  # seguimiento por defecto; `--foto` fuerza la foto única (lo que hacían
  # antes sin bandera) y sin tty siempre es foto -para `--estado` ya cubierto
  # arriba, la llamada de más arriba corre dentro de un pipe; `--tablero` y
  # `--estado --seguir` sin tty se cubren más abajo. `script`
  # (util-linux, ya en la imagen base) le da una tty real al subproceso para
  # que `[ -t 1 ]` la vea como tal. La foto termina sola. El seguimiento no
  # sale nunca, así que `dk256_seguimiento` lo corta al ver su cabecera
  # ("(cada Ns; Ctrl-C para salir)", que la foto no lleva). Los 30 s de
  # `timeout` son solo el tope: un corte fijo de 5 s podía llegar antes del
  # primer cuadro con la máquina cargada (DEVKIT-474).
  # DEVKIT_ESTADO_INTERVALO/DEVKIT_TABLERO_INTERVALO en 60 evitan un segundo
  # cuadro antes del corte.
  dk256_seguimiento() { # $1: archivo de salida; $2: argumentos de devkit-run.sh
    local pid i
    timeout 30 script -qfc "bash '$HERE/devkit-run.sh' $2" "$1" </dev/null >/dev/null 2>&1 &
    pid=$!
    for ((i = 0; i < 300; i++)); do
      grep -qF 'Ctrl-C para salir' "$1" 2>/dev/null && break
      kill -0 "$pid" 2>/dev/null || break
      sleep 0.1
    done
    kill "$pid" 2>/dev/null
    wait "$pid" 2>/dev/null
  }
  local dk256_tmp dk256_run dk256_out
  dk256_tmp=$(mktemp -d)
  dk256_run="$dk256_tmp/run"
  mkdir -p "$dk256_run"
  : >"$dk256_run/watch.log"
  # H1 (pr-review PR#150): sin esto, el RUN_DIR nuevo no trae `cuota.cache` y
  # `mostrar_consumo` dispara `refrescar_cuota_bg` con el `claude` real (sin
  # `DEVKIT_CLAUDE_BIN`) en cada llamada a `--estado`. Sembrar la caché en
  # `headless` evita cualquier refresco, igual que hace `leer_cuota` de
  # verdad en modo headless (DEVKIT-255).
  printf '%s\theadless\n' "$(date +%s)" >"$dk256_run/cuota.cache"

  dk256_out="$dk256_tmp/estado-seguir.out"
  DEVKIT_RUN_DIR="$dk256_run" DEVKIT_WS="$dk256_tmp" DEVKIT_ESTADO_INTERVALO=60 \
    dk256_seguimiento "$dk256_out" "--estado"
  check "DEVKIT-256: tty simulada, --estado sin bandera entra en seguimiento" 1 \
    "$(grep -cF 'Ctrl-C para salir' "$dk256_out")"

  dk256_out="$dk256_tmp/estado-seguir-sinonimo.out"
  DEVKIT_RUN_DIR="$dk256_run" DEVKIT_WS="$dk256_tmp" DEVKIT_ESTADO_INTERVALO=60 \
    dk256_seguimiento "$dk256_out" "--estado --seguir"
  check "DEVKIT-256: tty simulada, --estado --seguir (sinónimo) también sigue" 1 \
    "$(grep -cF 'Ctrl-C para salir' "$dk256_out")"

  dk256_out="$dk256_tmp/estado-foto.out"
  DEVKIT_RUN_DIR="$dk256_run" DEVKIT_WS="$dk256_tmp" \
    timeout 30 script -qc "bash '$HERE/devkit-run.sh' --estado --foto" "$dk256_out" </dev/null >/dev/null 2>&1
  check "DEVKIT-256: tty simulada, --estado --foto imprime una sola vez" 0 \
    "$(grep -cF 'Ctrl-C para salir' "$dk256_out")"
  # H2 (pr-review PR#150): que falte "Ctrl-C para salir" no basta -si el
  # comando revienta y deja el archivo vacío, el check de arriba pasa igual-.
  # Se comprueba también que trae la cabecera propia de la foto.
  check "DEVKIT-256: tty simulada, --estado --foto trae la cabecera" si \
    "$(grep -qE '^dk --estado  .*[●*]' "$dk256_out" && echo si || echo no)"

  dk256_out="$dk256_tmp/estado-todo-tty.out"
  DEVKIT_RUN_DIR="$dk256_run" DEVKIT_WS="$dk256_tmp" DEVKIT_ESTADO_INTERVALO=60 \
    dk256_seguimiento "$dk256_out" "--estado --todo"
  check "DEVKIT-256: tty simulada, --estado --todo también entra en seguimiento" 1 \
    "$(grep -cF 'Ctrl-C para salir' "$dk256_out")"

  dk256_out="$dk256_tmp/tablero-seguir.out"
  DEVKIT_RUN_DIR="$dk256_run" DEVKIT_WS="$dk256_tmp" DEVKIT_TABLERO_INTERVALO=60 \
    dk256_seguimiento "$dk256_out" "--tablero"
  check "DEVKIT-256: tty simulada, --tablero sin bandera entra en seguimiento" 1 \
    "$(grep -cF 'Ctrl-C para salir' "$dk256_out")"

  dk256_out="$dk256_tmp/tablero-foto.out"
  DEVKIT_RUN_DIR="$dk256_run" DEVKIT_WS="$dk256_tmp" \
    timeout 30 script -qc "bash '$HERE/devkit-run.sh' --tablero --foto" "$dk256_out" </dev/null >/dev/null 2>&1
  check "DEVKIT-256: tty simulada, --tablero --foto imprime una sola vez" 0 \
    "$(grep -cF 'Ctrl-C para salir' "$dk256_out")"
  check "DEVKIT-256: tty simulada, --tablero --foto trae la cabecera" si \
    "$(grep -qE '^dk --tablero  .*[●*]' "$dk256_out" && echo si || echo no)"

  # H2 (pr-review PR#150): sin tty, --tablero y --estado --seguir también
  # deben quedar en una sola foto -antes solo estaba cubierto --estado a
  # secas, línea arriba-. Sin `script` de por medio: el pipe ya hace que
  # `[ -t 1 ]` sea falso.
  dk256_out="$dk256_tmp/tablero-sintty.out"
  DEVKIT_RUN_DIR="$dk256_run" DEVKIT_WS="$dk256_tmp" \
    bash "$HERE/devkit-run.sh" --tablero >"$dk256_out" 2>&1 </dev/null
  check "DEVKIT-256: --tablero sin tty es una sola foto (sin Ctrl-C)" 0 \
    "$(grep -cF 'Ctrl-C para salir' "$dk256_out")"
  check "DEVKIT-256: --tablero sin tty trae la cabecera de foto" si \
    "$(grep -qE '^dk --tablero  .*[●*]' "$dk256_out" && echo si || echo no)"

  dk256_out="$dk256_tmp/estado-seguir-sintty.out"
  DEVKIT_RUN_DIR="$dk256_run" DEVKIT_WS="$dk256_tmp" \
    bash "$HERE/devkit-run.sh" --estado --seguir >"$dk256_out" 2>&1 </dev/null
  check "DEVKIT-256: --estado --seguir sin tty es una sola foto (sin Ctrl-C)" 0 \
    "$(grep -cF 'Ctrl-C para salir' "$dk256_out")"
  check "DEVKIT-256: --estado --seguir sin tty trae la cabecera de foto" si \
    "$(grep -qE '^dk --estado  .*[●*]' "$dk256_out" && echo si || echo no)"
  rm -rf "$dk256_tmp"

  # --seguir <skill> <Clave> (DEVKIT-82): lanza igual que el uso normal y se
  # queda mostrando --estado hasta que termina; la última línea es el
  # resumen de watch.log de ese lanzamiento. DEVKIT_ESTADO_INTERVALO baja a
  # 1 s para no esperar los 3 s de verdad; el doble de claude responde al
  # instante, así que el propio lanzamiento ya terminó cuando entra al bucle.
  local seguir_out
  seguir_out=$(DEVKIT_CLAUDE_BIN="$doble" DEVKIT_RUN_DIR="$tmp/run" DEVKIT_WS="$tmp" \
    DEVKIT_ROLES_FILE="$tmp/roles.toml" DEVKIT_FRONTERA_CACHE_DIR="$tmp/run/frontera" \
    DEVKIT_ESTADO_INTERVALO=1 \
    timeout 15 bash "$HERE/devkit-run.sh" --seguir task-start DEVKIT-97 2>&1)
  # El prompt entre comillas ya no es solo "/task-start DEVKIT-97": lleva el
  # volcado de task-begin.sh bajo "## Card" (DEVKIT-90), así que la
  # comparación es por prefijo, no por el prompt completo.
  check "--seguir <skill> <Clave>: la última línea es el resumen terminado del lanzamiento" si \
    "$(printf '%s\n' "$seguir_out" | tail -1 \
        | grep -qE 'devkit-run "/task-start DEVKIT-97.*terminado \[task-start-[0-9]+\]: modelo=.*costo=' \
        && echo si || echo no)"

  # Ctrl-C durante --seguir no mata al agente (DEVKIT-82): una señal al
  # monitor solo lo cierra, con un aviso; el doble de "claude" -retenido, para
  # que siga vivo cuando llega la señal- sigue corriendo.
  # El lanzamiento real ya nace con `setsid` (más arriba en el script), así
  # que ni siquiera una señal de la terminal entera lo alcanzaría; esta
  # prueba cubre la parte que sí se puede probar sin una tty real: que el
  # propio monitor no lo toca.
  local doble_lento pid_seguir out_seguir rc_seguir vivo_tras
  doble_lento="$tmp/claude-seguir-lento"
  doble_retenido "$doble_lento" <<'FIN'
printf '{"result":"listo","total_cost_usd":0.02,"num_turns":3}\n'
FIN
  out_seguir="$tmp/seguir-ctrlc.out"
  : >"$out_seguir"
  # Un `&` de un shell no interactivo puede entregar SIGINT ignorado, y bash
  # no deja atrapar una señal que llegó así: perl le devuelve la disposición
  # por defecto antes del `exec` (DEVKIT-488).
  (
    DEVKIT_CLAUDE_BIN="$doble_lento" DEVKIT_RUN_DIR="$tmp/run" DEVKIT_WS="$tmp" \
      DEVKIT_ROLES_FILE="$tmp/roles.toml" DEVKIT_FRONTERA_CACHE_DIR="$tmp/run/frontera" \
      DEVKIT_ESTADO_INTERVALO=1 DEVKIT_ARRANQUE_ESPERA=1 \
      exec perl -e '$SIG{INT} = "DEFAULT"; exec @ARGV' \
      bash "$HERE/devkit-run.sh" --seguir task-start DEVKIT-98 >"$out_seguir" 2>&1
  ) &
  pid_seguir=$!
  espera_linea "$out_seguir" 'dk --seguir task-start-[0-9]+'
  esperar test -s "$doble_lento.vivo"
  kill -INT "$pid_seguir" 2>/dev/null
  wait "$pid_seguir" 2>/dev/null; rc_seguir=$?
  vivo_tras=$(pgrep -f "$doble_lento" >/dev/null 2>&1 && echo si || echo no)
  check "Ctrl-C en --seguir: sale con 130" 130 "$rc_seguir"
  check "Ctrl-C en --seguir: avisa que cierra el monitor sin matar el lanzamiento" si \
    "$(grep -qE 'Ctrl-C cierra el monitor.*sigue en curso.*dk --estado' "$out_seguir" && echo si || echo no)"
  check "Ctrl-C en --seguir: el agente (doble de claude) sigue vivo" si "$vivo_tras"
  soltar_doble "$doble_lento"
  # El worker no es hijo de la suite: que termine antes del caso siguiente.
  sin_proceso() { ! pgrep -f -- "$1" >/dev/null 2>&1; }
  esperar sin_proceso "--worker .*$tmp/run/task-start-"
  wait 2>/dev/null

  # DEVKIT-250: un PR draft no es una alarma ni un paso pendiente del ciclo.
  # `glifo_estado_fila`/`color_de_estado_fila` reconocen "borrador" con el
  # mismo ○ gris que "no arrancó", nunca el ⚠ ámbar por defecto; lo mismo su
  # par de `--tablero` con "Borrador".
  check "glifo_estado_fila: borrador usa el mismo ○ que 'no arrancó'" \
    "$(glifo_estado_fila "no arrancó" 0 1 1)" "$(glifo_estado_fila borrador 0 1 1)"
  check "color_de_estado_fila: borrador es gris, no la alarma ámbar por defecto" gris \
    "$(color_de_estado_fila borrador)"
  check "glifo_estado_tablero: Borrador usa el mismo ○ que 'no arrancó'" \
    "$(glifo_estado_tablero "Lista" 0 1 1)" "$(glifo_estado_tablero Borrador 0 1 1)"
  check "color_de_estado_tablero: Borrador es gris, no la alarma ámbar por defecto" gris \
    "$(color_de_estado_tablero Borrador)"

  # DEVKIT-262: "Conflicto con main" no tiene caso propio en
  # `glifo_estado_tablero`/`color_de_estado_tablero` -a diferencia de
  # "Borrador"-, así que cae en el mismo ⚠ ámbar por defecto que cualquier
  # Estado que esas dos funciones no reconocen.
  check "glifo_estado_tablero: Conflicto con main cae en el ⚠ ámbar por defecto" \
    "$(glifo_estado_tablero "no reconocido" 0 1 1)" "$(glifo_estado_tablero "Conflicto con main" 0 1 1)"
  check "color_de_estado_tablero: Conflicto con main es ámbar" ambar \
    "$(color_de_estado_tablero "Conflicto con main")"

  # `--estado` con un PR draft (DEVKIT-250): un veredicto CAMBIOS ya resuelto
  # -normalmente ⚠ ámbar, algo que "necesita atención"- deja de mostrarse así
  # apenas GitHub dice que el PR está en draft: watch.sh no va a actuar sobre
  # él, así que la fila no debe sugerir lo contrario. La fila de una skill
  # que sigue realmente en curso (un proceso vivo, lanzada antes de marcarse
  # draft) no se toca: esa sí es actividad real.
  local draft_est draft_ahora draft_pslist draft_filas
  draft_est="$tmp/estado-draft"
  mkdir -p "$draft_est"
  draft_ahora=$(date -d '2026-09-16T12:00:00Z' +%s)
  cat >"$draft_est/watch.log" <<FIN
2026-09-16T11:00:00Z PR #201 (DEVKIT-201) head e1e1e1e sin informe: lanzando pr-review
2026-09-16T11:00:00Z pr-review-201-e1e1e1e lanzando (origen=bucle): "/pr-review 201" log=$draft_est/pr-review-201-e1e1e1e.log
2026-09-16T11:01:00Z pr-review-201-e1e1e1e terminado: modelo=fable esfuerzo=high costo=1.0 turnos=9 :: CAMBIOS
2026-09-16T11:01:01Z PR #201 (DEVKIT-201) CAMBIOS en e1e1e1e: lanzando task-fix
2026-09-16T11:05:00Z task-fix-202-f2f2f2f lanzando (origen=bucle): "/task-fix DEVKIT-202" log=$draft_est/task-fix-202-f2f2f2f.log
FIN
  draft_pslist="$draft_est/ps"
  printf '#!/usr/bin/env bash\necho "4343 bash devkit-run.sh --sync /task-fix DEVKIT-202 %s/task-fix-202-f2f2f2f.log"\n' \
    "$draft_est" >"$draft_pslist"
  chmod +x "$draft_pslist"
  # Los dos PR abiertos del fixture, marcados draft: 201 (CAMBIOS, ya
  # terminado) y 202 (el task-fix de más arriba, todavía "en curso").
  printf '%s\t%s\n' "$(date +%s)" '[201,202]' >"$draft_est/draft.cache"
  draft_filas=$(REPO_NAME_WITH_OWNER_CACHE="$draft_est/repo.cache" GH_BIN="$gh_doble_pr" \
    PS_BIN="$draft_pslist" LOCK="$draft_est/skill.lock" \
    DRAFT_CACHE="$draft_est/draft.cache" DRAFT_LOCK="$draft_est/draft.lock" \
    estado_filas "$draft_est/watch.log" "$draft_ahora")
  check "--estado: PR draft pisa un veredicto CAMBIOS ya resuelto (ESTADO)" borrador \
    "$(printf '%s\n' "$draft_filas" | awk -F'\t' '$2 == "DEVKIT-201" {print $5; exit}')"
  check "--estado: PR draft pisa un veredicto CAMBIOS ya resuelto (DETALLE)" borrador \
    "$(printf '%s\n' "$draft_filas" | awk -F'\t' '$2 == "DEVKIT-201" {print $6; exit}')"
  check "--estado: PR draft con la skill todavía en curso no se pisa" "en curso" \
    "$(printf '%s\n' "$draft_filas" | awk -F'\t' '$2 == "DEVKIT-202" {print $5; exit}')"

  # `--estado` con un PR en conflicto con main (DEVKIT-262): a diferencia de
  # un draft, sigue siendo un paso pendiente del ciclo -watch.sh va a lanzar
  # task-fix a mezclar-, así que no pisa ESTADO (sigue diciendo CAMBIOS, el
  # veredicto ya resuelto) y solo suma "conflicto con main" a DETALLE. Mismo
  # fixture que el draft, con CONFLICT_CACHE en vez de DRAFT_CACHE.
  local conflicto_est conflicto_filas
  conflicto_est="$tmp/estado-conflicto"
  mkdir -p "$conflicto_est"
  printf '%s\t%s\n' "$(date +%s)" '[201,202]' >"$conflicto_est/conflict.cache"
  conflicto_filas=$(REPO_NAME_WITH_OWNER_CACHE="$conflicto_est/repo.cache" GH_BIN="$gh_doble_pr" \
    PS_BIN="$draft_pslist" LOCK="$conflicto_est/skill.lock" \
    CONFLICT_CACHE="$conflicto_est/conflict.cache" CONFLICT_LOCK="$conflicto_est/conflict.lock" \
    estado_filas "$draft_est/watch.log" "$draft_ahora")
  check "--estado: PR en conflicto con main no pisa el veredicto CAMBIOS (ESTADO)" CAMBIOS \
    "$(printf '%s\n' "$conflicto_filas" | awk -F'\t' '$2 == "DEVKIT-201" {print $5; exit}')"
  check "--estado: PR en conflicto con main suma el detalle" "conflicto con main" \
    "$(printf '%s\n' "$conflicto_filas" | awk -F'\t' '$2 == "DEVKIT-201" {print $6; exit}')"
  check "--estado: PR en conflicto con main, la skill en curso no se pisa" "en curso" \
    "$(printf '%s\n' "$conflicto_filas" | awk -F'\t' '$2 == "DEVKIT-202" {print $5; exit}')"

  # `--estado` con un PR aprobado sin auto-merge (DEVKIT-274): lee la marca
  # que deja watch.sh, una por número de PR. Mismo fixture que el draft.
  local sam_est sam_filas
  sam_est="$tmp/estado-sin-automerge"
  mkdir -p "$sam_est/marcas"
  : >"$sam_est/marcas/201"
  : >"$sam_est/marcas/202"
  sam_filas=$(REPO_NAME_WITH_OWNER_CACHE="$sam_est/repo.cache" GH_BIN="$gh_doble_pr" \
    PS_BIN="$draft_pslist" LOCK="$sam_est/skill.lock" SIN_AUTOMERGE_DIR="$sam_est/marcas" \
    CONFLICT_CACHE="$sam_est/conflict.cache" CONFLICT_LOCK="$sam_est/conflict.lock" \
    estado_filas "$draft_est/watch.log" "$draft_ahora")
  check "--estado: PR aprobado sin auto-merge, ESTADO" "sin auto-merge" \
    "$(printf '%s\n' "$sam_filas" | awk -F'\t' '$2 == "DEVKIT-201" {print $5; exit}')"
  check "--estado: sin auto-merge, la skill en curso no se pisa" "en curso" \
    "$(printf '%s\n' "$sam_filas" | awk -F'\t' '$2 == "DEVKIT-202" {print $5; exit}')"
  check "color_de_estado_fila: sin auto-merge en ámbar" ambar \
    "$(color_de_estado_fila "sin auto-merge")"

  # PRs sin Clave (DEVKIT-273): salen de las líneas de watch.log, sin gh.
  local sc_est sc_ahora sc_filas sc_tabla
  sc_est="$tmp/estado-sin-clave"
  mkdir -p "$sc_est"
  sc_ahora=$(date -d '2026-09-16T12:00:00Z' +%s)
  cat >"$sc_est/watch.log" <<'FIN'
2026-09-16T11:00:00Z PR #162 sin Clave reconocible en el título; el bucle no lo toca: fijar VERSION 1.2.0
2026-09-16T11:01:00Z PR #163 sin Clave reconocible en el título; el bucle no lo toca: ya renombrado
2026-09-16T11:02:00Z PR #163 deja de estar sin Clave: el título ya trae la Clave DEVKIT-5
FIN
  printf 'o/r' >"$sc_est/repo.cache"
  sc_filas=$(REPO_NAME_WITH_OWNER_CACHE="$sc_est/repo.cache" filas_sin_clave "$sc_est/watch.log" "$sc_ahora")
  check "--estado: una fila por PR que sigue sin Clave" \
    "sin Clave|fijar VERSION 1.2.0|https://github.com/o/r/pull/162" \
    "$(printf '%s\n' "$sc_filas" | awk -F'\t' '{print $5 "|" $6 "|" $10}')"
  sc_tabla=$(REPO_NAME_WITH_OWNER_CACHE="$sc_est/repo.cache" WATCH_LOG="$sc_est/watch.log" \
    DEVKIT_AHORA="$sc_ahora" ALARMAS_VISTAS="$sc_est/alarmas" ESPERA_CACHE="$espera_vacia" \
    ESPERA_LOCK="$espera_vacia.lock" mostrar_estado 0 0 1 "" "" 2>/dev/null)
  check "--estado: la tabla trae la fila sin Clave con el número del PR" si \
    "$(printf '%s\n' "$sc_tabla" | grep -qE '#162 .*sin Clave .*fijar VERSION' && echo si || echo no)"
  check "--estado: ESTADO sin Clave va en ámbar" si \
    "$(formatear_fila - - 162 bucle 1h - "sin Clave" - - titulo 0 1 1 \
        | grep -qF "$(colorear ambar "$(rellenar "sin Clave" "$ANCHO_ESTADO")" 1)" && echo si || echo no)"
  check "--estado: sin owner/repo la columna PR conserva el número" si \
    "$(formatear_fila - - 162 bucle 1h - "sin Clave" - - titulo | grep -qF '#162' && echo si || echo no)"

  # --tablero (DEVKIT-82): una sola consulta a notion.sh `activas`, con
  # "bloquea a" (misma caché de DEVKIT-63) y agrupada por Épica de origen
  # cuando hay más de una Épica En progreso (misma caché de DEVKIT-80).
  # Cachés ya tibias, mismo criterio que las pruebas de --estado de arriba:
  # sin llamar a Notion en el propio check.
  local tablero_ws tablero_fixture notion_tablero tablero_bloq tablero_epic salida_tablero
  tablero_ws="$tmp/tablero-ws"
  mkdir -p "$tablero_ws/.devkit"
  printf 'project = "DEVKIT"\n' >"$tablero_ws/.devkit/devkit.toml"
  tablero_fixture="$tmp/tablero-activas.json"
  cat >"$tablero_fixture" <<'JSON'
[{"clave":"DEVKIT-57","estado":"En progreso","tipo":"feature","pr":""},{"clave":"DEVKIT-58","estado":"Lista para merge","tipo":"bug","pr":"https://github.com/o/r/pull/9"},{"clave":"DEVKIT-59","estado":"En progreso","tipo":"chore","pr":""}]
JSON
  notion_tablero="$tmp/notion-tablero"
  cat >"$notion_tablero" <<FIN
#!/usr/bin/env bash
[ "\$1" = activas ] && cat "$tablero_fixture"
FIN
  chmod +x "$notion_tablero"
  tablero_bloq="$tmp/tablero-bloqueos"
  mkdir -p "$tablero_bloq"
  printf '%s\t%s\n' "$(date +%s)" '[{"clave":"DEVKIT-58","bloquea_a":["DEVKIT-61"]}]' >"$tablero_bloq/bloqueos.cache"
  tablero_epic="$tmp/tablero-epicas"
  mkdir -p "$tablero_epic"
  printf '%s\t%s\n' "$(date +%s)" \
    '[{"clave":"DEVKIT-57","epica":"DEVKIT-50","epica_titulo":"Alfa"},{"clave":"DEVKIT-58","epica":"DEVKIT-51","epica_titulo":"Beta"}]' \
    >"$tablero_epic/epicas.cache"
  # LC_ALL=C.UTF-8 fijo (DEVKIT-106 H6): mismo motivo que en las pruebas de
  # "lento" -sin esto, con la locale de quien corre la autoprueba en C, los
  # casos de icono de abajo prueban la rama ASCII en vez de la UTF-8.
  salida_tablero=$(LC_ALL=C.UTF-8 NOTION_BIN="$notion_tablero" WS="$tablero_ws" \
    BLOQUEOS_CACHE="$tablero_bloq/bloqueos.cache" BLOQUEOS_LOCK="$tablero_bloq/bloqueos.lock" \
    EPICAS_CACHE="$tablero_epic/epicas.cache" EPICAS_LOCK="$tablero_epic/epicas.lock" \
    mostrar_tablero)
  check "--tablero: agrupa por Épica de origen con más de una En progreso" \
    "Épica DEVKIT-50: Alfa
Épica DEVKIT-51: Beta" \
    "$(printf '%s\n' "$salida_tablero" | grep '^Épica ')"
  check "--tablero: DEVKIT-58 trae bloquea a en su fila" si \
    "$(printf '%s\n' "$salida_tablero" | grep 'DEVKIT-58' | grep -q 'DEVKIT-61' && echo si || echo no)"
  check "--tablero: DEVKIT-59 sin Épica activa cae en el bloque final" si \
    "$(printf '%s\n' "$salida_tablero" | awk '/^\(sin Épica\)$/{f=1} f' | grep -q 'DEVKIT-59' && echo si || echo no)"
  # DEVKIT-106: --tablero reutiliza los mismos iconos que --estado.
  check "--tablero: DEVKIT-57 En progreso lleva el girador de en curso" si \
    "$(printf '%s\n' "$salida_tablero" | grep 'DEVKIT-57' | grep -qF '⠿' && echo si || echo no)"
  check "--tablero: DEVKIT-58 Lista para merge lleva ✔" si \
    "$(printf '%s\n' "$salida_tablero" | grep 'DEVKIT-58' | grep -qF '✔' && echo si || echo no)"

  # DEVKIT-156: mismo formato de columna PR que --estado -"#<número>", no la
  # URL completa que trae Notion-, y el mismo hipervínculo OSC 8 cuando hay
  # TTY (color_habilitado=1).
  check "--tablero: columna PR muestra #<número>, no la URL completa" si \
    "$(printf '%s\n' "$salida_tablero" | grep 'DEVKIT-58' | grep -qF '#9' && echo si || echo no)"
  check "--tablero sin TTY: columna PR sin la secuencia OSC 8" no \
    "$([[ "$salida_tablero" == *$'\033]8;;'* ]] && echo si || echo no)"
  local salida_tablero_tty
  # TERM_PROGRAM= explícito, mismo motivo que en `formatear_fila` más arriba:
  # este caso prueba la rama que SÍ lleva OSC 8.
  salida_tablero_tty=$(TERM_PROGRAM= LC_ALL=C.UTF-8 NOTION_BIN="$notion_tablero" WS="$tablero_ws" \
    BLOQUEOS_CACHE="$tablero_bloq/bloqueos.cache" BLOQUEOS_LOCK="$tablero_bloq/bloqueos.lock" \
    EPICAS_CACHE="$tablero_epic/epicas.cache" EPICAS_LOCK="$tablero_epic/epicas.lock" \
    mostrar_tablero 0 1 1)
  check "--tablero con TTY: columna PR trae el hipervínculo OSC 8 con la URL completa" si \
    "$(printf '%s\n' "$salida_tablero_tty" | grep 'DEVKIT-58' \
        | grep -qF $'\033]8;;https://github.com/o/r/pull/9\033\\' && echo si || echo no)"
  check "--tablero con TTY: DEVKIT-57 sin PR sigue sin secuencia OSC 8" no \
    "$(printf '%s\n' "$salida_tablero_tty" | grep 'DEVKIT-57' | grep -qF $'\033]8;;' && echo si || echo no)"
  unset salida_tablero_tty

  # H1 (pr-review sobre DEVKIT-82): con las cachés de bloqueos/epicas vacías
  # -contenedor recién arrancado, sin ningún `--estado` previo-, `--tablero`
  # las asegura en primer plano antes de pintar, así que agrupa y trae
  # "bloquea a" desde la primera llamada, no la segunda.
  local notion_tablero_frio tablero_bloq_frio tablero_epic_frio salida_tablero_frio
  notion_tablero_frio="$tmp/notion-tablero-frio"
  cat >"$notion_tablero_frio" <<FIN
#!/usr/bin/env bash
case "\$1" in
  activas) cat "$tablero_fixture" ;;
  bloqueos) echo '[{"clave":"DEVKIT-58","bloquea_a":["DEVKIT-61"]}]' ;;
  epicas) echo '[{"clave":"DEVKIT-57","epica":"DEVKIT-50","epica_titulo":"Alfa"},{"clave":"DEVKIT-58","epica":"DEVKIT-51","epica_titulo":"Beta"}]' ;;
esac
FIN
  chmod +x "$notion_tablero_frio"
  tablero_bloq_frio="$tmp/tablero-bloqueos-frio"
  tablero_epic_frio="$tmp/tablero-epicas-frio"
  salida_tablero_frio=$(NOTION_BIN="$notion_tablero_frio" WS="$tablero_ws" \
    BLOQUEOS_CACHE="$tablero_bloq_frio/bloqueos.cache" BLOQUEOS_LOCK="$tablero_bloq_frio/bloqueos.lock" \
    EPICAS_CACHE="$tablero_epic_frio/epicas.cache" EPICAS_LOCK="$tablero_epic_frio/epicas.lock" \
    mostrar_tablero)
  check "--tablero H1: agrupa por Épica desde la primera llamada con cachés vacías" \
    "Épica DEVKIT-50: Alfa
Épica DEVKIT-51: Beta" \
    "$(printf '%s\n' "$salida_tablero_frio" | grep '^Épica ')"
  check "--tablero H1: trae bloquea a desde la primera llamada con cachés vacías" si \
    "$(printf '%s\n' "$salida_tablero_frio" | grep 'DEVKIT-58' | grep -q 'DEVKIT-61' && echo si || echo no)"

  # H2 (pr-review sobre DEVKIT-82): una card sin Tipo (null) y sin PR (cadena
  # vacía, lo que devuelve `activas` de verdad, no null) no corre el PR a la
  # columna Tipo: el jq convierte ambos campos vacíos en "-" antes del `@tsv`,
  # así que `IFS=$'\t'` -que colapsa tabulaciones consecutivas como cualquier
  # separador en blanco- ya no ve un campo vacío que saltarse.
  local h2_json h2_linea h2_tipo h2_pr
  h2_json='[{"clave":"DEVKIT-70","estado":"Lista","tipo":null,"pr":""}]'
  h2_linea=$(jq -r '.[] | [.clave, .estado, (.tipo // "" | if . == "" then "-" else . end), (.pr // "" | if . == "" then "-" else . end)] | @tsv' <<<"$h2_json")
  IFS=$'\t' read -r _ _ h2_tipo h2_pr <<<"$h2_linea"
  check "--tablero H2: Tipo null se muestra como guion, no como el PR" "-" "$h2_tipo"
  check "--tablero H2: PR vacío también se muestra como guion" "-" "$h2_pr"

  local notion_tablero_vacio
  notion_tablero_vacio="$tmp/notion-tablero-vacio"
  cat >"$notion_tablero_vacio" <<'FIN'
#!/usr/bin/env bash
[ "$1" = activas ] && echo '[]'
FIN
  chmod +x "$notion_tablero_vacio"
  check "--tablero sin cards activas lo dice" "sin cards activas en el proyecto DEVKIT" \
    "$(NOTION_BIN="$notion_tablero_vacio" WS="$tablero_ws" mostrar_tablero)"

  local ws_sin_proyecto tablero_err rc_sin_proyecto
  ws_sin_proyecto="$tmp/sin-proyecto"
  mkdir -p "$ws_sin_proyecto"
  tablero_err=$(WS="$ws_sin_proyecto" mostrar_tablero); rc_sin_proyecto=$?
  check "--tablero sin \"project\" en devkit.toml: sale con error" 1 "$rc_sin_proyecto"
  check "--tablero sin \"project\" en devkit.toml: lo avisa" si \
    "$(printf '%s' "$tablero_err" | grep -q 'no encuentro' && echo si || echo no)"

  # --tablero con un PR draft (DEVKIT-250): reusa el fixture de arriba -
  # DEVKIT-58 trae el PR #9-, con ese número en DRAFT_CACHE. La fila deja de
  # mostrar el Estado real de Notion ("Lista para merge", con su ✔ verde) y
  # muestra "Borrador" en gris, sin el girador de "en curso" ni la alarma
  # ámbar por defecto; una card sin PR (DEVKIT-57) no se ve afectada.
  local tablero_draft salida_tablero_draft salida_tablero_draft_color
  tablero_draft="$tmp/tablero-draft"
  mkdir -p "$tablero_draft"
  printf '%s\t%s\n' "$(date +%s)" '[9]' >"$tablero_draft/draft.cache"
  salida_tablero_draft=$(LC_ALL=C.UTF-8 NOTION_BIN="$notion_tablero" WS="$tablero_ws" \
    BLOQUEOS_CACHE="$tablero_bloq/bloqueos.cache" BLOQUEOS_LOCK="$tablero_bloq/bloqueos.lock" \
    EPICAS_CACHE="$tablero_epic/epicas.cache" EPICAS_LOCK="$tablero_epic/epicas.lock" \
    DRAFT_CACHE="$tablero_draft/draft.cache" DRAFT_LOCK="$tablero_draft/draft.lock" \
    mostrar_tablero)
  check "--tablero: PR draft muestra Borrador, no el Estado real de Notion" si \
    "$(printf '%s\n' "$salida_tablero_draft" | grep 'DEVKIT-58' | grep -q 'Borrador' && echo si || echo no)"
  check "--tablero: PR draft no lleva el girador ni el ✔ de 'Lista para merge'" no \
    "$(printf '%s\n' "$salida_tablero_draft" | grep 'DEVKIT-58' | grep -qE '⠿|✔' && echo si || echo no)"
  check "--tablero: una card sin PR no se ve afectada por la caché de drafts" si \
    "$(printf '%s\n' "$salida_tablero_draft" | grep 'DEVKIT-57' | grep -qF '⠿' && echo si || echo no)"
  salida_tablero_draft_color=$(LC_ALL=C.UTF-8 NOTION_BIN="$notion_tablero" WS="$tablero_ws" \
    BLOQUEOS_CACHE="$tablero_bloq/bloqueos.cache" BLOQUEOS_LOCK="$tablero_bloq/bloqueos.lock" \
    EPICAS_CACHE="$tablero_epic/epicas.cache" EPICAS_LOCK="$tablero_epic/epicas.lock" \
    DRAFT_CACHE="$tablero_draft/draft.cache" DRAFT_LOCK="$tablero_draft/draft.lock" \
    mostrar_tablero 0 1 1)
  check "--tablero: PR draft en gris (código ANSI 90), no ámbar ni verde" si \
    "$(printf '%s\n' "$salida_tablero_draft_color" | grep 'DEVKIT-58' | grep -qF $'\033[90m' && echo si || echo no)"

  # --tablero con un PR en conflicto con main (DEVKIT-262): mismo fixture que
  # el draft -DEVKIT-58 trae el PR #9-, pero con ese número en CONFLICT_CACHE
  # en vez de DRAFT_CACHE. La fila deja de mostrar el Estado real de Notion
  # ("Lista para merge", con su ✔ verde) y muestra "Conflicto con main": sin
  # caso propio en `glifo_estado_tablero`/`color_de_estado_tablero`, cae en
  # el mismo ⚠ ámbar por defecto que "CAMBIOS" en `--estado`.
  local tablero_conflicto salida_tablero_conflicto salida_tablero_conflicto_color
  tablero_conflicto="$tmp/tablero-conflicto"
  mkdir -p "$tablero_conflicto"
  printf '%s\t%s\n' "$(date +%s)" '[9]' >"$tablero_conflicto/conflict.cache"
  salida_tablero_conflicto=$(LC_ALL=C.UTF-8 NOTION_BIN="$notion_tablero" WS="$tablero_ws" \
    BLOQUEOS_CACHE="$tablero_bloq/bloqueos.cache" BLOQUEOS_LOCK="$tablero_bloq/bloqueos.lock" \
    EPICAS_CACHE="$tablero_epic/epicas.cache" EPICAS_LOCK="$tablero_epic/epicas.lock" \
    CONFLICT_CACHE="$tablero_conflicto/conflict.cache" CONFLICT_LOCK="$tablero_conflicto/conflict.lock" \
    mostrar_tablero)
  check "--tablero: PR en conflicto con main muestra 'Conflicto con main', no el Estado real de Notion" si \
    "$(printf '%s\n' "$salida_tablero_conflicto" | grep 'DEVKIT-58' | grep -q 'Conflicto con main' && echo si || echo no)"
  salida_tablero_conflicto_color=$(LC_ALL=C.UTF-8 NOTION_BIN="$notion_tablero" WS="$tablero_ws" \
    BLOQUEOS_CACHE="$tablero_bloq/bloqueos.cache" BLOQUEOS_LOCK="$tablero_bloq/bloqueos.lock" \
    EPICAS_CACHE="$tablero_epic/epicas.cache" EPICAS_LOCK="$tablero_epic/epicas.lock" \
    CONFLICT_CACHE="$tablero_conflicto/conflict.cache" CONFLICT_LOCK="$tablero_conflicto/conflict.lock" \
    mostrar_tablero 0 1 1)
  check "--tablero: PR en conflicto con main en ámbar (código ANSI 33)" si \
    "$(printf '%s\n' "$salida_tablero_conflicto_color" | grep 'DEVKIT-58' | grep -qF $'\033[33m' && echo si || echo no)"

  # --cola (DEVKIT-119): un paso al costado, `cola.sh --lista`. Doble que
  # anota sus argumentos, para comprobar que se llama con --lista y que
  # devkit-run se limita a mostrar su salida, sin tocar Notion por su cuenta.
  local cola_doble cola_llamadas cola_salida
  cola_doble="$tmp/cola-doble"
  cola_llamadas="$tmp/cola-llamadas"
  cat >"$cola_doble" <<FIN
#!/usr/bin/env bash
echo "\$*" >>"$cola_llamadas"
echo "DEVKIT-51 DEVKIT-50 hija de prueba"
FIN
  chmod +x "$cola_doble"
  cola_salida=$(DEVKIT_COLA_BIN="$cola_doble" bash "$HERE/devkit-run.sh" --cola)
  check "--cola: llama a cola.sh --lista" "--lista" "$(cat "$cola_llamadas")"
  check "--cola: muestra la salida de cola.sh --lista" "DEVKIT-51 DEVKIT-50 hija de prueba" "$cola_salida"

  # H3 (pr-review sobre DEVKIT-82): si el worker muere sin dejar su línea de
  # cierre en watch.log (SIGKILL, OOM), `seguir_lanzamiento` no espera para
  # siempre: pasado MARGEN_LANZAMIENTO_MUERTO desde que `kill -0` empieza a
  # fallar, lo dice y sale con un código distinto de cero. `h3_pid_muerto` es
  # un PID real ya cosechado con `wait`, así que `kill -0` falla desde ya.
  local h3_watch h3_pid_muerto h3_salida h3_rc
  h3_watch="$tmp/h3-watch.log"
  : >"$h3_watch"
  (: ) & h3_pid_muerto=$!
  wait "$h3_pid_muerto" 2>/dev/null
  h3_salida=$(CLAUDE_BIN="$doble" PS_BIN="$pslist_vacio" \
    CUOTA_CACHE="$tmp/cuota-h3/cuota.cache" CUOTA_LOCK="$tmp/cuota-h3/cuota.lock" \
    BLOQUEOS_CACHE="$tmp/bloqueos-h3/bloqueos.cache" BLOQUEOS_LOCK="$tmp/bloqueos-h3/bloqueos.lock" \
    EPICAS_CACHE="$tmp/epicas-h3/epicas.cache" EPICAS_LOCK="$tmp/epicas-h3/epicas.lock" \
    WATCH_LOG="$h3_watch" ESTADO_INTERVALO=1 MARGEN_LANZAMIENTO_MUERTO=1 \
    seguir_lanzamiento h3-lanzamiento "$h3_pid_muerto" 2>&1)
  h3_rc=$?
  check "--seguir H3: worker muerto sin resumen sale con error" 1 "$([ "$h3_rc" -ne 0 ] && echo 1 || echo 0)"
  check "--seguir H3: worker muerto sin resumen lo dice" si \
    "$(printf '%s\n' "$h3_salida" | grep -q 'murió sin dejar resumen' && echo si || echo no)"

  # DEVKIT-79: un lanzamiento duplicado (mismo prompt, worker vivo o
  # esperando el candado) no se lanza dos veces. Doble de `ps` que informa un
  # worker ya corriendo para "/task-start DEVKIT-9"; sin --forzar, el
  # lanzamiento se rechaza antes de escribir la línea "lanzando".
  local pslist_dup dup_out dup_rc
  pslist_dup="$tmp/ps-dup"
  printf '#!/usr/bin/env bash\necho "9001 bash /workspace/devkit/scripts/devkit-run.sh --worker /task-start DEVKIT-9 %s/task-start-9.log opus high 40"\n' \
    "$tmp/run" >"$pslist_dup"
  chmod +x "$pslist_dup"
  printf '%s task-start-9 lanzando (origen=humano) modelo=opus esfuerzo=high ronda=1: "/task-start DEVKIT-9" log=%s/task-start-9.log\n' \
    "$(date +%FT%T%:z)" "$tmp/run" >"$tmp/run/watch.log"
  dup_out=$(DEVKIT_PS_BIN="$pslist_dup" DEVKIT_CLAUDE_BIN="$doble" DEVKIT_RUN_DIR="$tmp/run" DEVKIT_WS="$tmp" \
    DEVKIT_ROLES_FILE="$tmp/roles.toml" DEVKIT_FRONTERA_CACHE_DIR="$tmp/run/frontera" \
    bash "$HERE/devkit-run.sh" task-start DEVKIT-9 2>&1); dup_rc=$?
  check "lanzamiento duplicado: sale con error" 68 "$dup_rc"
  check "lanzamiento duplicado: avisa con el pid y el log del lanzamiento vivo (línea nueva con modelo/esfuerzo/ronda)" 1 \
    "$(printf '%s' "$dup_out" | grep -c "ya hay un lanzamiento de \"/task-start DEVKIT-9\" en curso (pid 9001, log $tmp/run/task-start-9.log)")"
  check "lanzamiento duplicado: no agrega una segunda línea lanzando" 1 \
    "$(grep -c 'lanzando' "$tmp/run/watch.log" 2>/dev/null)"
  check "lanzamiento duplicado: --forzar sí lanza (agrega su propia línea lanzando)" 2 \
    "$(DEVKIT_PS_BIN="$pslist_dup" DEVKIT_CLAUDE_BIN="$doble" DEVKIT_RUN_DIR="$tmp/run" DEVKIT_WS="$tmp" \
        DEVKIT_ROLES_FILE="$tmp/roles.toml" DEVKIT_FRONTERA_CACHE_DIR="$tmp/run/frontera" \
        bash "$HERE/devkit-run.sh" --forzar task-start DEVKIT-9 >/dev/null 2>&1
      grep -c 'lanzando' "$tmp/run/watch.log")"

  # DEVKIT-138: `--agentes-vivos` lista PID, Clave y paso de cada `--worker`/
  # `--sync` en curso, para que host/devkit.sh (recreate/rebuild) decida si
  # aborta. Mismo doble de `ps` que agentes_vivos en watch-test.sh.
  # DEVKIT_WATCH_LOG apunta a un archivo que no existe: aísla estos casos del
  # watch.log real, que la lectura de lanzamientos en curso (H1 más abajo)
  # también consulta.
  local pslist_vivos watch_log_vacio
  pslist_vivos="$tmp/ps-vivos"
  watch_log_vacio="$tmp/agentes-vivos-sin-watch-log"
  printf '#!/usr/bin/env bash\necho "4242 bash devkit-run.sh --worker /task-fix DEVKIT-46 /run/devkit/task-fix-1.log opus high 40"\n' \
    >"$pslist_vivos"
  chmod +x "$pslist_vivos"
  check "--agentes-vivos: lista PID, Clave y paso" "$(printf '4242\tDEVKIT-46\ttask-fix')" \
    "$(DEVKIT_PS_BIN="$pslist_vivos" DEVKIT_WATCH_LOG="$watch_log_vacio" bash "$HERE/devkit-run.sh" --agentes-vivos 2>&1)"
  check "--agentes-vivos: sin agentes vivos lo dice" "sin agentes vivos" \
    "$(DEVKIT_PS_BIN="$pslist_vacio" DEVKIT_WATCH_LOG="$watch_log_vacio" bash "$HERE/devkit-run.sh" --agentes-vivos 2>&1)"

  # DEVKIT-138 H1: un lanzamiento recién anunciado en watch.log, sin proceso
  # todavía visible en `ps` -la misma ventana de ESTADO_GRACIA que documenta
  # su comentario, mientras corren la sonda de modelo y `esperar_arranque`-
  # cuenta como agente vivo; si no, `devkit recreate` justo después de
  # "lanzando" no se negaba.
  local log_recien_lanzado ahora_recien
  log_recien_lanzado="$tmp/agentes-vivos-recien-lanzado.log"
  ahora_recien=$(date +%s)
  printf '%s task-fix-1 lanzando (origen=humano) modelo=opus esfuerzo=high ronda=1: "/task-fix DEVKIT-46" log=%s/task-fix-1.log\n' \
    "$(date -u -d "@$((ahora_recien - 10))" +%FT%TZ)" "$tmp" >"$log_recien_lanzado"
  check "--agentes-vivos: lanzamiento reciente sin proceso en ps cuenta como vivo" \
    "$(printf -- '-\tDEVKIT-46\ttask-fix')" \
    "$(DEVKIT_PS_BIN="$pslist_vacio" DEVKIT_WATCH_LOG="$log_recien_lanzado" DEVKIT_AHORA="$ahora_recien" \
        bash "$HERE/devkit-run.sh" --agentes-vivos 2>&1)"

  # DEVKIT-138 H3: la Clave de un `--sync` de pr-review es el número de PR,
  # no cualquier Clave citada en el resto del prompt -el material con el
  # diff que le agrega el bucle puede mencionar otra card.
  local pslist_pr_review
  pslist_pr_review="$tmp/ps-pr-review-vivo"
  printf '#!/usr/bin/env bash\necho "9001 bash devkit-run.sh --sync /pr-review 41 ## Material: revisa esto de DEVKIT-99 tambien"\n' \
    >"$pslist_pr_review"
  chmod +x "$pslist_pr_review"
  check "--agentes-vivos: pr-review por --sync muestra PR, no una Clave del material" \
    "$(printf '9001\tPR 41\tpr-review')" \
    "$(DEVKIT_PS_BIN="$pslist_pr_review" DEVKIT_WATCH_LOG="$watch_log_vacio" bash "$HERE/devkit-run.sh" --agentes-vivos 2>&1)"

  # DEVKIT-459: `--ocioso` de punta a punta, con el cola.sh real y un doble de
  # Notion que lee sus respuestas de `$oc`; cada caso cambia solo lo que prueba.
  local oc="$tmp/ocioso" oc_salida oc_rc
  mkdir -p "$oc/ws/.devkit"
  printf 'project = "DEVKIT"\n' >"$oc/ws/.devkit/devkit.toml"
  cat >"$oc/notion" <<'FIN'
#!/usr/bin/env bash
echo "$*" >>"$OC_DIR/llamadas"
if [ -f "$OC_DIR/falla-$1" ]; then echo "notion.sh: HTTP 000: sin red" >&2; exit 1; fi
if [ -f "$OC_DIR/$1.json" ]; then cat "$OC_DIR/$1.json"; else echo '[]'; fi
FIN
  chmod +x "$oc/notion"
  oc_limpiar() { rm -f "$oc"/*.json "$oc"/falla-* "$oc/llamadas"; }
  oc_correr() {  # oc_correr [VAR=valor...]; deja oc_salida y oc_rc
    oc_salida=$(env OC_DIR="$oc" DEVKIT_NOTION_BIN="$oc/notion" DEVKIT_WS="$oc/ws" \
      DEVKIT_COLA_BIN="$HERE/cola.sh" DEVKIT_PS_BIN="$pslist_vacio" DEVKIT_WATCH_LOG="$watch_log_vacio" \
      "$@" bash "$HERE/devkit-run.sh" --ocioso 2>&1)
    oc_rc=$?
  }
  local oc_nada="ocioso: sin agentes vivos, sin cards en vuelo y cola vacía"
  local oc_suelta='[{"id":"card-90","clave":"DEVKIT-90","estado":"Lista","agente":"claude","depende":[]}]'

  oc_limpiar; oc_correr
  check "--ocioso: sin nada sale 0 y lo dice" "0 $oc_nada" "$oc_rc $oc_salida"

  oc_limpiar; echo "$oc_suelta" >"$oc/sueltas.json"; oc_correr
  check "--ocioso: cola con card sale 1 y la nombra" "1 hay trabajo: en cola DEVKIT-90 (Lista)" "$oc_rc $oc_salida"

  printf '#!/usr/bin/env bash\nfor p in 4242 4243; do echo "$p bash devkit-run.sh --worker /task-fix DEVKIT-46 x.log"; done\n' >"$oc/ps-subshells"
  chmod +x "$oc/ps-subshells"
  oc_limpiar; oc_correr DEVKIT_PS_BIN="$oc/ps-subshells"
  check "--ocioso: agente vivo con cola vacía sale 1 y lo nombra" \
    "1 hay trabajo: agente vivo: task-fix DEVKIT-46 (pid 4242)" "$oc_rc $oc_salida"

  local oc_estado
  for oc_estado in "En progreso" "Revisión automática"; do
    oc_limpiar
    printf '[{"clave":"DEVKIT-70","estado":"%s","nivel":"Tarea"}]\n' "$oc_estado" >"$oc/activas.json"
    oc_correr
    check "--ocioso: card en $oc_estado sin agente sale 1 con Clave y Estado" \
      "1 hay trabajo atascado, sin agente vivo: DEVKIT-70 está en $oc_estado" "$oc_rc $oc_salida"
  done

  oc_limpiar
  echo '[{"clave":"DEVKIT-70","estado":"En progreso"}]' >"$oc/activas.json"; oc_correr
  check "--ocioso: una card en vuelo sin Nivel tampoco deja apagar" 1 "$oc_rc"

  # DEVKIT-511, el caso medido: la Épica sigue En progreso, unas hijas esperan
  # el merge y las demás dependen de ellas. Nadie trabaja.
  local oc_en_curso='{"clave":"DEVKIT-60","estado":"En progreso","nivel":"Épica"}'
  local oc_por_mergear='{"id":"card-91","clave":"DEVKIT-91","estado":"Lista para merge","nivel":"Tarea","agente":"claude","depende":[]}'
  local oc_retenida='{"id":"card-92","clave":"DEVKIT-92","estado":"Lista","nivel":"Tarea","agente":"claude","depende":["card-91"]}'
  oc_con_hijas() {  # oc_con_hijas <hija>...; la Épica En progreso y sus hijas
    local IFS=,
    oc_limpiar
    echo "[$oc_en_curso,$*]" >"$oc/activas.json"
    echo "[$*]" >"$oc/hijas.json"
    echo '{"id":"epica-60","clave":"DEVKIT-60","estado":"En progreso","nivel":"Épica"}' >"$oc/card.json"
    echo "$oc_por_mergear" >"$oc/pagina.json"
  }
  oc_con_hijas "$oc_por_mergear" "$oc_retenida"; oc_correr
  check "--ocioso: Épica En progreso con hijas por mergear y retenidas sale 0" \
    "0 $oc_nada" "$oc_rc $oc_salida"
  # Sin la dependencia la misma hija es trabajo: el caso de arriba no sale 0
  # porque las hijas no se lean.
  oc_con_hijas "$oc_por_mergear" "${oc_retenida/'["card-91"]'/'[]'}"; oc_correr
  check "--ocioso: Épica En progreso con una hija ejecutable en Lista sale 1" \
    "1 hay trabajo: en cola DEVKIT-92 (Lista)" "$oc_rc $oc_salida"
  for oc_estado in "En progreso" "Revisión automática"; do
    oc_con_hijas "${oc_por_mergear/Lista para merge/$oc_estado}" "$oc_retenida"; oc_correr
    check "--ocioso: Épica con una hija en $oc_estado nombra la hija, no la Épica" \
      "1 hay trabajo atascado, sin agente vivo: DEVKIT-91 está en $oc_estado" "$oc_rc $oc_salida"
  done

  oc_limpiar
  echo '[{"clave":"DEVKIT-61","estado":"Lista para merge","nivel":"Tarea"},
         {"clave":"DEVKIT-62","estado":"Bloqueada","nivel":"Tarea"}]' >"$oc/activas.json"; oc_correr
  check "--ocioso: solo cards que esperan al humano sale 0" "0 $oc_nada" "$oc_rc $oc_salida"

  # Una card de Backlog es trabajo, pero preguntar no la toma.
  oc_limpiar
  echo "${oc_suelta/Lista/Backlog}" >"$oc/sueltas-backlog.json"
  echo "criterio" >"$oc/criterios.json"
  oc_correr
  check "--ocioso: card de Backlog sale 1" "1 hay trabajo: en cola DEVKIT-90 (Backlog)" "$oc_rc $oc_salida"
  check "--ocioso: no mueve ni comenta ninguna card" 0 "$(grep -cE '^(set|comentar) ' "$oc/llamadas")"

  local oc_falla
  for oc_falla in activas sueltas epicas-backlog sueltas-backlog; do
    oc_limpiar; : >"$oc/falla-$oc_falla"; oc_correr
    check "--ocioso: fallo de Notion ($oc_falla) sale 2" 2 "$oc_rc"
  done
  check "--ocioso: el fallo de Notion se explica en una sola línea" 1 "$(printf '%s\n' "$oc_salida" | grep -c .)"

  oc_limpiar; echo "$oc_suelta" >"$oc/sueltas-backlog.json"; : >"$oc/falla-criterios"; oc_correr
  check "--ocioso: fallo al leer Criterios no se confunde con cola vacía" 2 "$oc_rc"

  oc_limpiar
  echo "${oc_suelta/'"depende":[]'/'"depende":["card-40"]'}" >"$oc/sueltas.json"
  printf '#!/usr/bin/env bash\n[ "$1 $2" != "pagina card-40" ] || exit 1\nexec "%s" "$@"\n' \
    "$oc/notion" >"$oc/notion-dep"
  chmod +x "$oc/notion-dep"
  oc_correr DEVKIT_NOTION_BIN="$oc/notion-dep"
  check "--ocioso: dependencia ilegible no se confunde con cola vacía" 2 "$oc_rc"

  # H1 de pr-review: rc 0 con la respuesta vacía no es una cola vacía.
  for oc_falla in activas sueltas epicas-backlog sueltas-backlog; do
    oc_limpiar; : >"$oc/$oc_falla.json"; oc_correr
    check "--ocioso: respuesta vacía con rc 0 ($oc_falla) sale 2" 2 "$oc_rc"
  done
  local oc_epica='[{"clave":"DEVKIT-60","estado":"Lista","nivel":"Épica"}]'
  local oc_card='{"id":"epica-60","clave":"DEVKIT-60","estado":"Lista","nivel":"Épica"}'
  for oc_falla in card hijas; do
    oc_limpiar; echo "$oc_epica" >"$oc/activas.json"; echo "$oc_card" >"$oc/card.json"
    : >"$oc/$oc_falla.json"; oc_correr
    check "--ocioso: respuesta vacía con rc 0 ($oc_falla) sale 2" 2 "$oc_rc"
  done
  oc_limpiar; echo "${oc_suelta/'"depende":[]'/'"depende":["card-40"]'}" >"$oc/sueltas.json"
  : >"$oc/pagina.json"; oc_correr
  check "--ocioso: respuesta vacía con rc 0 (pagina) sale 2" 2 "$oc_rc"

  # H2 de pr-review: la hija en Backlog de una Épica en Lista la arrastra el
  # bucle a Lista, así que ya es trabajo aprobado.
  local oc_hija='[{"id":"card-91","clave":"DEVKIT-91","estado":"Backlog","nivel":"Tarea","agente":"claude","depende":[]}]'
  oc_limpiar; echo "$oc_epica" >"$oc/activas.json"; echo "$oc_card" >"$oc/card.json"
  echo "$oc_hija" >"$oc/hijas.json"; echo "criterio" >"$oc/criterios.json"; oc_correr
  check "--ocioso: hija en Backlog de una Épica en Lista sale 1" \
    "1 hay trabajo: en cola DEVKIT-91 (Backlog)" "$oc_rc $oc_salida"
  check "--ocioso: esa hija tampoco se mueve" 0 "$(grep -cE '^(set|comentar) ' "$oc/llamadas")"
  echo "pendientes de definir" >"$oc/criterios.json"; oc_correr
  check "--ocioso: hija sin Criterios definidos no cuenta" 0 "$oc_rc"
  echo "criterio" >"$oc/criterios.json"; echo "${oc_hija/claude/humano}" >"$oc/hijas.json"; oc_correr
  check "--ocioso: hija con Agente humano no cuenta" 0 "$oc_rc"

  oc_limpiar; oc_correr DEVKIT_COLA_BIN=/bin/true
  check "--ocioso: cola.sh sin respuesta (salida vacía) sale 2" 2 "$oc_rc"
  oc_correr DEVKIT_PS_BIN=/bin/false
  check "--ocioso: si ps falla sale 2" 2 "$oc_rc"

  # DEVKIT-533: con GitHub, la pregunta es `watch.sh --pendiente`. watch.sh y
  # cola.sh reales; el doble de `gh` aplica el `--jq` de watch.sh sobre JSON.
  mkdir -p "$oc/gh-ws/.devkit" "$oc/gh-ws/.git" "$oc/bin"
  cp "$oc/ws/.devkit/devkit.toml" "$oc/gh-ws/.devkit/"
  cat >"$oc/bin/gh" <<'FIN'
#!/usr/bin/env bash
echo "$1 $2" >>"$OC_DIR/gh-llamadas"
[ ! -f "$OC_DIR/falla-gh" ] || exit 1
case "$1 $2" in
  "api user") echo bot ;;
  "pr list") case "$*" in
      *"--state merged"*)
        if [ -f "$OC_DIR/mergeado" ]; then
          printf '[{"number":207,"title":"DEVKIT-500 x","url":"u","mergedAt":"%s"}]' "$(date -u +%FT%TZ)"
        else echo '[]'; fi | jq -r "${@: -1}" ;;
      *)
        if [ -f "$OC_DIR/pr-view.json" ]; then
          echo '[{"number":208,"title":"DEVKIT-501 y","url":"u","isDraft":false}]'
        else echo '[]'; fi | jq -r "${@: -1}" ;;
    esac ;;
  "pr view") cat "$OC_DIR/pr-view.json" 2>/dev/null || echo '{"comments":[]}' ;;
  *) exit 1 ;;
esac
FIN
  chmod +x "$oc/bin/gh"
  oc_gh() {  # oc_gh [VAR=valor...]; como oc_correr, con GitHub a la vista
    rm -f "$oc/gh-llamadas"
    oc_correr PATH="$oc/bin:$PATH" GH_TOKEN=x DEVKIT_WS="$oc/gh-ws" DEVKIT_WATCH_BOT= \
      DEVKIT_WATCH_BIN="$HERE/watch.sh" DEVKIT_WATCH_MAX_CYCLES=3 "$@"
  }

  oc_limpiar; rm -f "$oc/mergeado"; oc_gh
  check "--ocioso: sin trabajo en Notion ni PRs sale 0" "0 $oc_nada" "$oc_rc $oc_salida"
  check "--ocioso: y para decirlo miró los PRs" 2 "$(grep -c '^pr list' "$oc/gh-llamadas")"

  : >"$oc/mergeado"; oc_gh
  check "--ocioso: PR mergeado sin cerrar sale 1 y lo nombra" \
    "1 hay trabajo: PR #207 de DEVKIT-500 por cerrar" "$oc_rc $oc_salida"

  : >"$oc/falla-gh"; oc_gh
  check "--ocioso: si GitHub no responde sale 2" 2 "$oc_rc"
  rm -f "$oc/falla-gh"

  oc_limpiar; echo "$oc_suelta" >"$oc/sueltas.json"; oc_gh
  check "--ocioso: con GitHub, la cola responde igual" \
    "1 hay trabajo: en cola DEVKIT-90 (Lista)" "$oc_rc $oc_salida"
  oc_limpiar; echo '[{"clave":"DEVKIT-70","estado":"En progreso"}]' >"$oc/activas.json"; oc_gh
  check "--ocioso: con GitHub, la card en vuelo responde igual" \
    "1 hay trabajo atascado, sin agente vivo: DEVKIT-70 está en En progreso" "$oc_rc $oc_salida"

  : >"$oc/watch-mudo"; echo "exit 1" >"$oc/watch-falla"
  oc_limpiar; oc_gh DEVKIT_WATCH_BIN="$oc/watch-mudo"
  check "--ocioso: watch.sh sin respuesta (salida vacía) sale 2" 2 "$oc_rc"
  oc_gh DEVKIT_WATCH_BIN="$oc/watch-falla"
  check "--ocioso: si watch.sh falla sale 2" 2 "$oc_rc"

  # Sin GH_TOKEN el bucle no mira los PRs: responde Notion, como antes.
  : >"$oc/mergeado"; oc_gh GH_TOKEN=
  check "--ocioso: sin GH_TOKEN no mira los PRs y sale 0" "0 $oc_nada:" \
    "$oc_rc $oc_salida:$(cat "$oc/gh-llamadas" 2>/dev/null)"

  # Un PR abierto y una acción de `decide` por caso: la fija el JSON de
  # `gh pr view`. El head vigente es siempre `abc4`.
  oc_rev() {  # oc_rev <sha> <veredicto> <hora>
    printf '{"author":{"login":"bot"},"state":"COMMENTED","submittedAt":"2026-01-01T%s:00Z","body":"<!-- devkit-review sha=%s verdict=%s -->"}' "$3" "$1" "$2"
  }
  oc_com() {  # oc_com <login> <hora> <texto>
    printf '{"author":{"login":"%s"},"createdAt":"2026-01-01T%s:00Z","body":"%s"}' "$1" "$2" "$3"
  }
  oc_pr() {  # oc_pr <acción> <texto> <reviews> <comments> [mergeable]
    oc_limpiar
    printf '{"headRefOid":"abc4","mergeable":"%s","reviews":[%s],"comments":[%s]}' \
      "${5:-MERGEABLE}" "$3" "$4" >"$oc/pr-view.json"
    oc_gh
    check "--ocioso: PR abierto en $1 sale 1 y lo nombra" \
      "1 hay trabajo: PR #208 de DEVKIT-501 $2" "$oc_rc $oc_salida"
  }
  rm -f "$oc/mergeado"
  oc_pr revisar "por revisar" "" ""
  oc_pr fix "por corregir" "$(oc_rev abc4 CAMBIOS 01:00)" ""
  oc_pr fix-humano "por corregir" "$(oc_rev abc4 OK 01:00)" "$(oc_com humano 02:00 cambia)"
  oc_pr mezclar "por mezclar con main" "" "" CONFLICTING
  oc_pr documentar "por documentar" "$(oc_rev abc4 OK 01:00)" ""
  # Tres ciclos respondidos y otro CAMBIOS sobre el head vigente.
  oc_pr bloquear "por bloquear" \
    "$(oc_rev abc1 CAMBIOS 01:00),$(oc_rev abc2 CAMBIOS 03:00),$(oc_rev abc3 CAMBIOS 05:00),$(oc_rev abc4 CAMBIOS 07:00)" \
    "$(oc_com bot 02:00 '<!-- devkit-fix sha=abc2 review=abc1 -->'),$(oc_com bot 04:00 '<!-- devkit-fix sha=abc3 review=abc2 -->'),$(oc_com bot 06:00 '<!-- devkit-fix sha=abc4 review=abc3 -->')"

  # El respaldo del `case`: una acción sin texto propio, que `decide` no tiene.
  printf '%s\n' "printf 'pr\tDEVKIT-501\tnueva #208\n'" >"$oc/watch-nueva"
  oc_limpiar; oc_gh DEVKIT_WATCH_BIN="$oc/watch-nueva"
  check "--ocioso: PR con una acción sin texto propio sale 1 y la nombra" \
    "1 hay trabajo: PR #208 de DEVKIT-501 con nueva pendiente" "$oc_rc $oc_salida"

  # DEVKIT-81 H1: el aviso de duplicado también debe encontrar el log de una
  # línea "lanzando" del formato viejo, sin modelo/esfuerzo/ronda, que puede
  # seguir en watch.log tras una actualización del devkit.
  local pslist_dup_viejo dup_out_viejo tmp_viejo
  tmp_viejo="$tmp/dup-viejo"
  mkdir -p "$tmp_viejo/run"
  pslist_dup_viejo="$tmp/ps-dup-viejo"
  printf '#!/usr/bin/env bash\necho "9002 bash /workspace/devkit/scripts/devkit-run.sh --worker /task-start DEVKIT-9 %s/task-start-9.log opus high 40"\n' \
    "$tmp_viejo/run" >"$pslist_dup_viejo"
  chmod +x "$pslist_dup_viejo"
  printf '%s task-start-9 lanzando (origen=humano): "/task-start DEVKIT-9" log=%s/task-start-9.log\n' \
    "$(date +%FT%T%:z)" "$tmp_viejo/run" >"$tmp_viejo/run/watch.log"
  dup_out_viejo=$(DEVKIT_PS_BIN="$pslist_dup_viejo" DEVKIT_CLAUDE_BIN="$doble" DEVKIT_RUN_DIR="$tmp_viejo/run" DEVKIT_WS="$tmp" \
    DEVKIT_ROLES_FILE="$tmp/roles.toml" DEVKIT_FRONTERA_CACHE_DIR="$tmp_viejo/run/frontera" \
    bash "$HERE/devkit-run.sh" task-start DEVKIT-9 2>&1)
  check "lanzamiento duplicado: avisa con el pid y el log del lanzamiento vivo (línea vieja sin modelo/esfuerzo/ronda)" 1 \
    "$(printf '%s' "$dup_out_viejo" | grep -c "ya hay un lanzamiento de \"/task-start DEVKIT-9\" en curso (pid 9002, log $tmp_viejo/run/task-start-9.log)")"

  # --- DEVKIT-136: interruptor de tres posiciones (--pausa/--alto/--reanudar) ---
  local modo_run
  modo_run="$tmp/modo"
  mkdir -p "$modo_run"
  : >"$modo_run/ready"  # sin esto, esperar_arranque espera 120s de verdad

  check "modo_actual sin archivo: trabajo" trabajo "$(MODO_FILE="$modo_run/modo" modo_actual)"
  check "color_de_modo: trabajo verde" verde "$(color_de_modo trabajo)"
  check "color_de_modo: pausa ámbar" ambar "$(color_de_modo pausa)"
  check "color_de_modo: alto rojo y negrita" rojo-negrita "$(color_de_modo alto)"

  check "--pausa deja pausa en MODO_FILE y dice qué implica" "pausa 1" \
    "$(DEVKIT_RUN_DIR="$modo_run" bash "$HERE/devkit-run.sh" --pausa >"$modo_run/pausa.out"
       printf '%s %s' "$(cat "$modo_run/modo")" \
         "$(grep -c '^modo: pausa —.*lanzamientos manuales.*permitidos' "$modo_run/pausa.out")")"

  check "--alto deja alto en MODO_FILE y dice qué implica" "alto 1" \
    "$(DEVKIT_RUN_DIR="$modo_run" bash "$HERE/devkit-run.sh" --alto >"$modo_run/alto.out"
       printf '%s %s' "$(cat "$modo_run/modo")" \
         "$(grep -c '^modo: alto —.*se rechaza' "$modo_run/alto.out")")"

  check "--reanudar deja trabajo en MODO_FILE y dice qué implica" "trabajo 1" \
    "$(DEVKIT_RUN_DIR="$modo_run" bash "$HERE/devkit-run.sh" --reanudar >"$modo_run/reanudar.out"
       printf '%s %s' "$(cat "$modo_run/modo")" \
         "$(grep -c '^modo: trabajo —.*normal' "$modo_run/reanudar.out")")"

  # `--estado`/`--tablero`, en foto única, muestran el modo junto al punto de
  # la cabecera. $modo_run sigue en trabajo, la última escritura de arriba.
  check "--estado (foto única) muestra el modo junto al punto" si \
    "$(DEVKIT_CLAUDE_BIN="$doble" DEVKIT_RUN_DIR="$modo_run" DEVKIT_WS="$tmp" \
        bash "$HERE/devkit-run.sh" --estado | head -1 | grep -qE '[●*].*modo: trabajo' && echo si || echo no)"
  check "--tablero (foto única) muestra el modo junto al punto" si \
    "$(DEVKIT_NOTION_BIN="$notion_tablero_vacio" DEVKIT_WS="$tablero_ws" DEVKIT_RUN_DIR="$modo_run" \
        bash "$HERE/devkit-run.sh" --tablero | head -1 \
        | grep -qE '^dk --tablero  .*[●*].*modo: trabajo' && echo si || echo no)"

  # En alto, `devkit-run <skill> <Clave>` lanzado a mano por un humano se
  # rechaza con el motivo, antes de escribir la línea "lanzando"; en pausa
  # sigue permitido. DEVKIT_ORIGEN=humano fuerza el origen (igual que el
  # DEVKIT_ORIGEN=task-close de más abajo): esta prueba puede correr dentro
  # de un `claude -p /task-fix` de verdad (DEVKIT-136, revisión), y sin
  # forzarlo origen_lanzamiento vería ese ancestro y no "humano".
  printf alto >"$modo_run/modo"
  : >"$modo_run/watch.log"
  local modo_alto_out modo_alto_rc
  modo_alto_out=$(DEVKIT_ORIGEN=humano DEVKIT_RUN_DIR="$modo_run" DEVKIT_CLAUDE_BIN="$doble" DEVKIT_WS="$tmp" \
    DEVKIT_ROLES_FILE="$tmp/roles.toml" DEVKIT_FRONTERA_CACHE_DIR="$modo_run/frontera" \
    bash "$HERE/devkit-run.sh" task-fix DEVKIT-9 2>&1); modo_alto_rc=$?
  check "modo alto: un lanzamiento manual se rechaza (código propio, no 0)" 66 "$modo_alto_rc"
  check "modo alto: el rechazo trae el motivo" 1 \
    "$(printf '%s' "$modo_alto_out" | grep -c 'modo alto, no se lanza "/task-fix DEVKIT-9" a mano')"
  check "modo alto: no llega a escribir la línea lanzando" 0 \
    "$(grep -c 'lanzando' "$modo_run/watch.log" 2>/dev/null)"

  printf pausa >"$modo_run/modo"
  : >"$modo_run/watch.log"
  DEVKIT_RUN_DIR="$modo_run" DEVKIT_CLAUDE_BIN="$doble" DEVKIT_WS="$tmp" \
    DEVKIT_ROLES_FILE="$tmp/roles.toml" DEVKIT_FRONTERA_CACHE_DIR="$modo_run/frontera" \
    bash "$HERE/devkit-run.sh" task-fix DEVKIT-9 >/dev/null 2>&1
  check "modo pausa: un lanzamiento manual sigue permitido" 1 \
    "$(grep -c 'lanzando' "$modo_run/watch.log" 2>/dev/null)"

  # En alto, el bucle (DEVKIT_ORIGEN=bucle, lanzar_cola/encadenar en
  # watch.sh) y task-close.sh (DEVKIT_ORIGEN=task-close, al lanzar
  # task-document o la siguiente card) no se rechazan: solo un origen
  # "humano" lo hace (revisión de DEVKIT-136, H1/H2).
  printf alto >"$modo_run/modo"
  : >"$modo_run/watch.log"
  DEVKIT_ORIGEN=bucle DEVKIT_RUN_DIR="$modo_run" DEVKIT_CLAUDE_BIN="$doble" DEVKIT_WS="$tmp" \
    DEVKIT_ROLES_FILE="$tmp/roles.toml" DEVKIT_FRONTERA_CACHE_DIR="$modo_run/frontera" \
    bash "$HERE/devkit-run.sh" task-fix DEVKIT-9 >/dev/null 2>&1
  check "modo alto: DEVKIT_ORIGEN=bucle no se rechaza (H1)" 1 \
    "$(grep -c 'lanzando' "$modo_run/watch.log" 2>/dev/null)"

  printf alto >"$modo_run/modo"
  : >"$modo_run/watch.log"
  DEVKIT_ORIGEN=task-close DEVKIT_RUN_DIR="$modo_run" DEVKIT_CLAUDE_BIN="$doble" DEVKIT_WS="$tmp" \
    DEVKIT_ROLES_FILE="$tmp/roles.toml" DEVKIT_FRONTERA_CACHE_DIR="$modo_run/frontera" \
    bash "$HERE/devkit-run.sh" task-fix DEVKIT-9 >/dev/null 2>&1
  check "modo alto: DEVKIT_ORIGEN=task-close no se rechaza (H2)" 1 \
    "$(grep -c 'lanzando' "$modo_run/watch.log" 2>/dev/null)"

  # --- DEVKIT-89: costos.log y devkit-run --costos --------------------------
  check "resumen incluye duracion= desde duration_ms del JSON" "duracion=12s" \
    "$(printf '{"result":"listo","total_cost_usd":0.02,"num_turns":3,"duration_ms":12345}\n' >"$tmp/dur.log"
       resumen "$tmp/dur.log" m e 99 | grep -oE 'duracion=[0-9]+s')"
  check "resumen usa ? en duracion= cuando falta duration_ms, no un 0 inventado (H4)" "duracion=?s" \
    "$(printf '{"result":"listo","total_cost_usd":0.02,"num_turns":3}\n' >"$tmp/sindur.log"
       resumen "$tmp/sindur.log" m e 99 | grep -oE 'duracion=\?s')"

  check "costos_log_candidata acepta un lanzamiento de las seis skills" 0 \
    "$(costos_log_candidata '2026-09-10T10:00:00-05:00 task-start-1 lanzando (origen=humano) modelo=m esfuerzo=e ronda=1: "/task-start DEVKIT-1" log=/x.log'; echo $?)"
  check "costos_log_candidata rechaza una línea narrativa del bucle" 1 \
    "$(costos_log_candidata '2026-09-10T10:00:00-05:00 PR #31 (DEVKIT-1) head abc1234 sin informe: lanzando pr-review'; echo $?)"
  check "costos_log_candidata rechaza task-block, fuera de la tabla de --costos" 1 \
    "$(costos_log_candidata '2026-09-10T10:00:00-05:00 task-block-31 terminado: bash :: bloqueada'; echo $?)"
  check "costos_log_candidata acepta el ALARMA de un cierre con error de run_skill" 0 \
    "$(costos_log_candidata '2026-09-10T10:00:00-05:00 ALARMA: task-fix-1 terminó con error (rc=1): modelo=m esfuerzo=e ronda=1 costo=0.05 turnos=3 duracion=10s tokens: entrada=1 cache=1 salida=1 :: error; ver /x.log'; echo $?)"
  check "costos_log_candidata acepta el falló (rc=) de devkit-run.sh --worker" 0 \
    "$(costos_log_candidata '2026-09-10T10:00:00-05:00 devkit-run "/task-fix DEVKIT-1" falló (rc=1) [task-fix-1]: modelo=m esfuerzo=e ronda=1 costo=0.05 turnos=3 duracion=10s :: error'; echo $?)"
  check "costos_log_candidata acepta el falló (rc=) de task-close-N en bash" 0 \
    "$(costos_log_candidata '2026-09-10T10:00:00-05:00 task-close-31 falló (rc=1): bash, cerrado 15s después del merge :: error'; echo $?)"

  # Una card completa: task-start, una revisión de pr-review (sin Clave en su
  # prompt, se resuelve por el título del PR con un doble de gh), un
  # task-fix y el cierre bash de task-close (sin línea "lanzando").
  local costos_tmp=$tmp/costos
  mkdir -p "$costos_tmp"
  cat >"$costos_tmp/costos.log" <<'FIN'
2026-09-10T10:00:00-05:00 task-start-1 lanzando (origen=humano) modelo=modelo-barato esfuerzo=low ronda=1: "/task-start DEVKIT-77" log=/run/devkit/task-start-1.log
2026-09-10T10:00:30-05:00 task-start-1 terminado: modelo=modelo-barato esfuerzo=low ronda=1 costo=0.01 turnos=1 duracion=30s tokens: entrada=1 cache=1 salida=1 :: listo
2026-09-10T10:05:00-05:00 pr-review-31-abc1234 lanzando (origen=bucle) modelo=modelo-fuerte esfuerzo=high ronda=-: "/pr-review 31" log=/run/devkit/pr-review-31-abc1234.log
2026-09-10T10:06:00-05:00 pr-review-31-abc1234 terminado: modelo=modelo-fuerte esfuerzo=high ronda=- costo=0.20 turnos=5 duracion=60s tokens: entrada=1 cache=1 salida=1 :: revisado
2026-09-10T10:10:00-05:00 task-fix-31-abc1234 lanzando (origen=bucle) modelo=modelo-medio esfuerzo=medium ronda=2: "/task-fix DEVKIT-77" log=/run/devkit/task-fix-31-abc1234.log
2026-09-10T10:11:30-05:00 task-fix-31-abc1234 terminado: modelo=modelo-medio esfuerzo=medium ronda=2 costo=0.15 turnos=8 duracion=90s tokens: entrada=1 cache=1 salida=1 :: corregido
2026-09-10T10:20:00-05:00 task-close-31 terminado: bash, cerrado 15s después del merge :: cerrada
FIN
  cat >"$costos_tmp/gh-doble" <<'FIN'
#!/usr/bin/env bash
if [ "$1" = pr ] && [ "$2" = view ] && [ "$3" = 31 ]; then
  echo "DEVKIT-77 algo de prueba"
  exit 0
fi
exit 1
FIN
  chmod +x "$costos_tmp/gh-doble"
  GH_BIN="$costos_tmp/gh-doble" COSTOS_LOG="$costos_tmp/costos.log"

  check "clave_de_lanzamiento la toma del prompt cuando está" "DEVKIT-77" \
    "$(clave_de_lanzamiento '/task-fix DEVKIT-77' task-fix-31-abc1234)"
  check "clave_de_lanzamiento resuelve pr-review por el título del PR (gh)" "DEVKIT-77" \
    "$(GH_BIN="$costos_tmp/gh-doble" clave_de_lanzamiento '/pr-review 31' pr-review-31-abc1234)"

  check "costos_filas trae las cuatro filas de la card (task-close incluido)" 4 \
    "$(costos_filas "$COSTOS_LOG" DEVKIT-77 | wc -l)"

  # DEVKIT-94: `--costos <Clave>` marca con "!" la fila cuyos turnos pasaron
  # el presupuesto vigente en roles.toml para ese skill. task-fix-31 gastó 8
  # turnos; con `presupuesto.task-fix = 5` queda marcado, task-start (1
  # turno, tope 40 por defecto) y pr-review (5 turnos, tope 50 por defecto)
  # no.
  cat >"$costos_tmp/roles.toml" <<'FIN'
frontera = ["modelo-barato"]
implementacion.model_index = 1
implementacion.effort = "low"
implementacion.max_turns = 40
revision.model_index = 1
revision.effort = "high"
revision.max_turns = 50
presupuesto.task-fix = 5
FIN
  check "--costos <Clave> marca con ! la fila que superó el presupuesto" 1 \
    "$(ROLES_FILE="$costos_tmp/roles.toml" costos_tabla_card DEVKIT-77 | grep -c '8!')"
  check "--costos <Clave> no marca las filas dentro del presupuesto" 0 \
    "$(ROLES_FILE="$costos_tmp/roles.toml" costos_tabla_card DEVKIT-77 | grep -cE '\b(1|5)!')"

  # H3 de pr-review en DEVKIT-89: pr-review-31 y task-close-31 comparten el
  # PR 31; con CLAVE_DE_PR_CACHE, la segunda resolución sale del archivo y no
  # de un segundo `gh pr view`.
  local llamadas_gh=$costos_tmp/llamadas-gh cache_pr
  : > "$llamadas_gh"
  cat >"$costos_tmp/gh-contador" <<FIN
#!/usr/bin/env bash
echo x >> "$llamadas_gh"
if [ "\$1" = pr ] && [ "\$2" = view ] && [ "\$3" = 31 ]; then
  echo "DEVKIT-77 algo de prueba"
  exit 0
fi
exit 1
FIN
  chmod +x "$costos_tmp/gh-contador"
  cache_pr=$(mktemp)
  GH_BIN="$costos_tmp/gh-contador" CLAVE_DE_PR_CACHE="$cache_pr" costos_filas "$COSTOS_LOG" DEVKIT-77 >/dev/null
  rm -f "$cache_pr"
  GH_BIN="$costos_tmp/gh-doble"
  check "clave_de_pr con caché llama a gh una sola vez pese a dos líneas del mismo PR" 1 \
    "$(wc -l < "$llamadas_gh")"

  # H3 de pr-review en DEVKIT-89, segunda vuelta: dos cards de PR distinto en
  # el mismo log. Sin poblar_cache_pr, costos_filas resolvería la Clave de
  # las dos (antes de filtrar) con dos `gh pr view`; con la caché poblada por
  # una sola `gh pr list`, el total de llamadas a gh es 1, no 2.
  local llamadas_gh2=$costos_tmp/llamadas-gh2 cache_pr2 dos_prs_log=$costos_tmp/dos-prs.log
  : > "$llamadas_gh2"
  cat >"$costos_tmp/gh-contador2" <<FIN
#!/usr/bin/env bash
echo x >> "$llamadas_gh2"
if [ "\$1" = pr ] && [ "\$2" = list ]; then
  echo '[{"number":101,"title":"DEVKIT-101 algo"},{"number":102,"title":"DEVKIT-102 otra cosa"}]'
  exit 0
fi
exit 1
FIN
  chmod +x "$costos_tmp/gh-contador2"
  cat >"$dos_prs_log" <<'FIN'
2026-09-18T10:00:00-05:00 pr-review-101 lanzando (origen=bucle) modelo=modelo-fuerte esfuerzo=high ronda=-: "/pr-review 101" log=/run/devkit/pr-review-101.log
2026-09-18T10:01:00-05:00 pr-review-101 terminado: modelo=modelo-fuerte esfuerzo=high ronda=- costo=0.10 turnos=2 duracion=30s tokens: entrada=1 cache=1 salida=1 :: revisado
2026-09-18T10:02:00-05:00 pr-review-102 lanzando (origen=bucle) modelo=modelo-fuerte esfuerzo=high ronda=-: "/pr-review 102" log=/run/devkit/pr-review-102.log
2026-09-18T10:03:00-05:00 pr-review-102 terminado: modelo=modelo-fuerte esfuerzo=high ronda=- costo=0.20 turnos=3 duracion=40s tokens: entrada=1 cache=1 salida=1 :: revisado
FIN
  cache_pr2=$(mktemp)
  GH_BIN="$costos_tmp/gh-contador2" poblar_cache_pr "$cache_pr2"
  GH_BIN="$costos_tmp/gh-contador2" CLAVE_DE_PR_CACHE="$cache_pr2" costos_filas "$dos_prs_log" DEVKIT-101 >/dev/null
  rm -f "$cache_pr2"
  GH_BIN="$costos_tmp/gh-doble"
  check "poblar_cache_pr resuelve dos PR distintos con una sola llamada a gh" 1 \
    "$(wc -l < "$llamadas_gh2")"

  check "costos_totales_card suma turnos, costo y minutos; cuenta 1 revisión" \
    "14	0.3600	3	1" \
    "$(costos_totales_card DEVKIT-77)"
  check "costos_totales_card sin filas no inventa un 0 turnos, 0 USD (H5)" 1 \
    "$(costos_totales_card DEVKIT-999 >/dev/null 2>&1; echo $?)"

  check "costos_tabla_card muestra la fila TOTAL con lo mismo que costos_totales_card" 1 \
    "$(costos_tabla_card DEVKIT-77 | grep -c '^TOTAL.*14.*0.3600.*3 (1 revisiones)')"
  check "costos_tabla_card muestra modelo/esfuerzo/ronda por fila" 1 \
    "$(costos_tabla_card DEVKIT-77 | grep -c 'modelo-medio/medium r2')"
  check "costos_tabla_card no pega la fecha con zona horaria a la columna siguiente (H7)" 1 \
    "$(costos_tabla_card DEVKIT-77 | grep -c '2026-09-10T10:00:00-05:00 ')"

  check "costos_tabla_card de una Clave sin lanzamientos no revienta" 1 \
    "$(costos_tabla_card DEVKIT-999 | grep -c 'Sin lanzamientos de DEVKIT-999')"

  check "mostrar_costos sin costos.log avisa en vez de fallar" 1 \
    "$(COSTOS_LOG="$tmp/no-existe/costos.log" mostrar_costos | grep -c 'Sin costos.log todavía')"

  # H2 de pr-review en DEVKIT-89: un cierre con error también gastó turnos y
  # costo, y no debe perderse ni contarse como card cerrada.
  local costos_error=$tmp/costos-error
  mkdir -p "$costos_error"
  cat >"$costos_error/costos.log" <<'FIN'
2026-09-11T10:00:00-05:00 task-fix-40 lanzando (origen=bucle) modelo=modelo-medio esfuerzo=medium ronda=1: "/task-fix DEVKIT-80" log=/run/devkit/task-fix-40.log
2026-09-11T10:01:00-05:00 ALARMA: task-fix-40 terminó con error (rc=1): modelo=modelo-medio esfuerzo=medium ronda=1 costo=0.07 turnos=4 duracion=20s tokens: entrada=1 cache=1 salida=1 :: error; ver /run/devkit/task-fix-40.log
2026-09-11T10:05:00-05:00 task-close-40 falló (rc=1): bash, cerrado 5s después del merge :: error
FIN
  check "costos_cierre_de empareja el ALARMA de un cierre con error" 1 \
    "$(costos_cierre_de "$costos_error/costos.log" 1 task-fix-40 | grep -c 'costo=0.07 turnos=4')"
  check "costos_filas no pierde el costo de un lanzamiento que terminó con error" "0.07" \
    "$(costos_filas "$costos_error/costos.log" DEVKIT-80 | cut -f9)"
  check "costos_resumen_proyecto no cuenta un task-close-N falló como card cerrada" 1 \
    "$(COSTOS_LOG="$costos_error/costos.log" costos_resumen_proyecto | grep -c 'Sin cards cerradas')"

  # DEVKIT-107 H2: un pr-review que no lanzó ("ya revisado en <sha>") y que
  # luego se relanza con el mismo id (mismo head, tras un devkit-fix sin
  # push) no debe emparejar el cierre del primer lanzamiento con el
  # "terminado" del segundo, ni contar ese costo dos veces.
  local no_lanzo_log=$tmp/no-lanzo-costos.log cache_no_lanzo
  cache_no_lanzo=$(mktemp)
  printf '73\tDEVKIT-73\n' >"$cache_no_lanzo"
  rm -f "$no_lanzo_log"
  # Las líneas pasan por costos_log_candidata/costos_log, no se escriben a
  # mano: así la prueba cubre también que "no lanzó" sí llegue a costos.log
  # (reabierto en la segunda vuelta de DEVKIT-107 H2, antes descartada ahí).
  (
    COSTOS_LOG=$no_lanzo_log
    costos_log '2026-09-19T12:00:00-05:00 pr-review-73-abc1234 lanzando (origen=bucle) modelo=modelo-fuerte esfuerzo=high ronda=-: "/pr-review 73" log=/run/devkit/pr-review-73-abc1234.log'
    costos_log '2026-09-19T12:00:05-05:00 pr-review-73-abc1234 no lanzó: nada que revisar (ya revisado en abc1234)'
    costos_log '2026-09-19T12:05:00-05:00 pr-review-73-abc1234 lanzando (origen=bucle) modelo=modelo-fuerte esfuerzo=high ronda=-: "/pr-review 73" log=/run/devkit/pr-review-73-abc1234.log'
    costos_log '2026-09-19T12:10:00-05:00 pr-review-73-abc1234 terminado: modelo=modelo-fuerte esfuerzo=high ronda=- costo=0.20 turnos=10 duracion=30s tokens: entrada=1 cache=1 salida=1 :: revisado'
  )
  check "costos_log copia 'no lanzó' a costos.log (H2 reabierto: antes se descartaba)" 4 \
    "$(wc -l <"$no_lanzo_log")"
  check "costos_cierre_de empareja 'no lanzó' como cierre, sin saltar al del relanzamiento" 1 \
    "$(costos_cierre_de "$no_lanzo_log" 1 pr-review-73-abc1234 | grep -c 'no lanzó')"
  check "costos_filas no cuenta dos veces el costo de un id relanzado tras 'no lanzó'" 1 \
    "$(CLAVE_DE_PR_CACHE="$cache_no_lanzo" costos_filas "$no_lanzo_log" DEVKIT-73 | wc -l)"
  check "costos_filas: la única fila trae el costo del relanzamiento, no uno vacío" 0.20 \
    "$(CLAVE_DE_PR_CACHE="$cache_no_lanzo" costos_filas "$no_lanzo_log" DEVKIT-73 | cut -f9)"
  rm -f "$cache_no_lanzo"

  check "--costos-totales de la card, por línea de comandos" "14	0.3600	3	1" \
    "$(DEVKIT_GH_BIN="$costos_tmp/gh-doble" DEVKIT_COSTOS_LOG="$costos_tmp/costos.log" \
       bash "$HERE/devkit-run.sh" --costos-totales DEVKIT-77)"

  # DEVKIT-89 criterio 1: watch.sh y devkit-run.sh copian lanzando/terminado a
  # costos.log de verdad, no solo en la teoría de costos_log_candidata.
  local costos_real=$tmp/costos-real
  mkdir -p "$costos_real/run"
  touch "$costos_real/run/ready"  # sin esto, esperar_arranque espera 120s de verdad
  DEVKIT_WS="$costos_real" DEVKIT_RUN_DIR="$costos_real/run" DEVKIT_CLAUDE_BIN="$doble" \
    DEVKIT_ROLES_FILE="$tmp/roles.toml" DEVKIT_FRONTERA_CACHE_DIR="$costos_real/run/frontera" \
    DEVKIT_NOTION_CHECK=0 bash "$HERE/devkit-run.sh" task-start DEVKIT-30 >/dev/null 2>&1
  local intentos=0
  while ! grep -q 'terminado' "$costos_real/.devkit/costos.log" 2>/dev/null && [ "$intentos" -lt 100 ]; do
    sleep 0.05; intentos=$((intentos + 1))
  done
  check "devkit-run.sh escribe lanzando y terminado en .devkit/costos.log" 2 \
    "$(grep -cE '(task-start-1 lanzando|terminado \[task-start-1\])' "$costos_real/.devkit/costos.log" 2>/dev/null)"

  # --- task-submit.sh (DEVKIT-91), con gh y notion.sh simulados -------------
  # `--mensaje` sin valor (H6): antes entraba en bucle infinito por un
  # `shift 2` que fallaba sin desplazar; el `timeout` es la red por si
  # regresa.
  timeout 5 bash "$HERE/task-submit.sh" --mensaje >/dev/null 2>&1
  check "task-submit (--mensaje sin valor): sale con 64, no cuelga" 64 "$?"

  # Workspace propio con un origin local de verdad, mismo patrón que la
  # batería de task-begin.sh de más arriba: `git push` necesita un remoto al
  # que empujar.
  local ts_dir
  ts_dir=$(mktemp -d)
  git init -q --bare "$ts_dir/origin.git"
  git init -q "$ts_dir/ws"
  git -C "$ts_dir/ws" config user.email test@example.com
  git -C "$ts_dir/ws" config user.name test
  git -C "$ts_dir/ws" remote add origin "$ts_dir/origin.git"
  git -C "$ts_dir/ws" commit -q --allow-empty -m init --no-gpg-sign
  git -C "$ts_dir/ws" branch -q -m main
  git -C "$ts_dir/ws" push -q -u origin main
  git -C "$ts_dir/ws" switch -q -c feat/DEVKIT-9301-probar-task-submit
  git -C "$ts_dir/ws" push -q -u origin feat/DEVKIT-9301-probar-task-submit
  mkdir -p "$ts_dir/run" "$ts_dir/ws/.devkit"
  cat >"$ts_dir/notion-doble" <<'FIN'
#!/usr/bin/env bash
case "$1" in
  card) printf '{"id":"card-1","url":"https://notion.so/card1","estado":"En progreso","titulo":"Probar task-submit"}' ;;
  set) shift; echo "notion set" >>"$FAKE_DIR/orden"; printf '%s\n' "$*" >>"$FAKE_DIR/set-llamadas" ;;
  comentar) shift; echo "notion comentar" >>"$FAKE_DIR/orden"; printf '%s\n' "$*" >>"$FAKE_DIR/comentar-llamadas" ;;
esac
FIN
  chmod +x "$ts_dir/notion-doble"
  cat >"$ts_dir/gh-doble" <<'FIN'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$FAKE_DIR/llamadas-gh"
echo "$1 $2" >>"$FAKE_DIR/orden"
case "$1 $2" in
  "pr view")
    # `ci-pr.sh esperar` pide el head: el doble ya lo da por actualizado.
    case "$*" in
      *"--json headRefOid")
        printf '{"headRefOid":"%s"}' "$(git -C "$DEVKIT_WS" rev-parse HEAD)"; exit 0 ;;
      *headRefOid*)
        # task-block.sh, para el marcador devkit-block (DEVKIT-508).
        jq -c --arg h "$(git -C "$DEVKIT_WS" rev-parse HEAD)" '. + {state: "OPEN", headRefOid: $h}' \
          "$FAKE_DIR/pr-existe"; exit ;;
    esac
    if [ -s "$FAKE_DIR/pr-existe" ]; then cat "$FAKE_DIR/pr-existe"; exit 0; else exit 1; fi ;;
  "pr checks")
    # Un gh colgado: solo lo corta el `timeout` de task-submit.sh (DEVKIT-508).
    [ -z "${FAKE_CHECKS_COLGADO:-}" ] || exec sleep 20
    sleep "${FAKE_CHECKS_DEMORA:-0}"
    cat "$FAKE_DIR/checks"
    if grep -q '"fail"' "$FAKE_DIR/checks"; then exit 1; else exit 0; fi ;;
  "pr ready")
    # Como GitHub, el PR recuerda si quedó en borrador (DEVKIT-507).
    case "$*" in *--undo*) borrador=true ;; *) borrador=false ;; esac
    jq -c ".isDraft = $borrador" "$FAKE_DIR/pr-existe" >"$FAKE_DIR/pr-nuevo" &&
      mv "$FAKE_DIR/pr-nuevo" "$FAKE_DIR/pr-existe"
    exit 0 ;;
  "pr create")
    cat >"$FAKE_DIR/cuerpo-create"
    echo "https://github.com/o/r/pull/42"
    case "$*" in *--draft*) borrador=true ;; *) borrador=false ;; esac
    printf '{"url":"https://github.com/o/r/pull/42","number":42,"isDraft":%s}' "$borrador" >"$FAKE_DIR/pr-existe"
    exit 0 ;;
  "pr edit")
    cat >"$FAKE_DIR/cuerpo-edit"
    exit 0 ;;
  "pr comment")
    printf '%s\n' "$*" >>"$FAKE_DIR/pr-comentarios"; exit 0 ;;
  "pr merge")
    # Falla las primeras N veces que diga merge-fallos (DEVKIT-274).
    n=$(cat "$FAKE_DIR/merge-fallos" 2>/dev/null || echo 0)
    [ "$n" -gt 0 ] || exit 0
    echo $((n - 1)) >"$FAKE_DIR/merge-fallos"
    echo 'GraphQL: Pull request is in unstable status (enablePullRequestAutoMerge)' >&2
    exit 1 ;;
  *) exit 1 ;;
esac
FIN
  chmod +x "$ts_dir/gh-doble"
  local ts_env=(FAKE_DIR="$ts_dir" DEVKIT_WS="$ts_dir/ws" DEVKIT_RUN_DIR="$ts_dir/run" \
    DEVKIT_NOTION_BIN="$ts_dir/notion-doble" DEVKIT_GH_BIN="$ts_dir/gh-doble" \
    DEVKIT_WATCH_LOG="$ts_dir/run/watch.log" DEVKIT_LOCK="$ts_dir/run/skill.lock")

  cat >"$ts_dir/ws/.devkit/pr-body.md" <<'FIN'
## Qué cambia
Primera línea del cambio.
Segunda línea del cambio.

## Cómo probarlo
bash -n devkit/scripts/task-submit.sh

## Cambios requeridos
Ninguno.
FIN
  echo "algo nuevo" >"$ts_dir/ws/archivo.txt"
  ts_out=$(env "${ts_env[@]}" bash "$HERE/task-submit.sh" --mensaje "feat(DEVKIT-9301): probar task-submit" 2>/dev/null)
  check "task-submit (PR nuevo): sale con 0" 0 "$?"
  # DEVKIT-448: sin .devkit/verify.sh no se verifica nada del proyecto, y lo dice.
  check "task-submit (sin verify.sh): lo dice en su salida" 1 \
    "$(printf '%s' "$ts_out" | grep -c 'no hay .devkit/verify.sh; no se verifica nada del proyecto')"
  check "task-submit (PR nuevo): comitea con el mensaje recibido" "feat(DEVKIT-9301): probar task-submit" \
    "$(git -C "$ts_dir/ws" log -1 --format=%s)"
  check "task-submit (PR nuevo): el commit no incluye .devkit/pr-body.md" 0 \
    "$(git -C "$ts_dir/ws" show --name-only --format= HEAD | grep -c 'pr-body.md')"
  check "task-submit (PR nuevo): sube el commit a origin" 1 \
    "$(git -C "$ts_dir/ws" ls-remote --heads origin 2>/dev/null | grep -c 'feat/DEVKIT-9301')"
  check "task-submit (PR nuevo): crea el PR (no lo edita)" 1 \
    "$([ -e "$ts_dir/cuerpo-create" ] && echo 1 || echo 0)"
  check "task-submit (PR nuevo): el cuerpo trae la sección Card y la marca de modelo" 1 \
    "$(grep -cE '^Implementado con .+, esfuerzo .+' "$ts_dir/cuerpo-create")"
  check "task-submit (PR nuevo): activa auto-merge" 1 \
    "$(grep -c '^pr merge --auto --squash' "$ts_dir/llamadas-gh")"
  check "task-submit (PR nuevo): deja PR y Estado=Revisión automática en la card" \
    'card-1 PR=https://github.com/o/r/pull/42 Estado=Revisión automática' \
    "$(cat "$ts_dir/set-llamadas")"
  check "task-submit (PR nuevo): comenta las dos primeras líneas de Qué cambia" \
    'card-1 Primera línea del cambio.
Segunda línea del cambio.' "$(grep -v '^Entrega: ' "$ts_dir/comentar-llamadas")"
  check "task-submit (PR nuevo): toca /run/devkit/poke" 1 "$([ -e "$ts_dir/run/poke" ] && echo 1 || echo 0)"
  check "task-submit (PR nuevo): borra .devkit/pr-body.md" 1 \
    "$([ -e "$ts_dir/ws/.devkit/pr-body.md" ] && echo 0 || echo 1)"
  # DEVKIT-506: este workspace no tiene workflows.
  check "task-submit (sin CI): lo dice en su salida" 1 \
    "$(printf '%s' "$ts_out" | grep -c 'no tiene CI de pull request')"
  check "task-submit (sin CI): ni borrador ni espera" 0 \
    "$(grep -cE -- '--draft|^pr ready|^pr checks' "$ts_dir/llamadas-gh")"
  # DEVKIT-509: la duración de la entrega, al final de "## Card" y en la card.
  local ts_sin_ci='^Entrega: verificación local [0-9]+ s, sin CI de PR$'
  check "task-submit (sin CI): el cuerpo cierra con la duración de la entrega" 1 \
    "$(tail -n 1 "$ts_dir/cuerpo-create" | grep -cE "$ts_sin_ci")"
  check "task-submit (sin CI): el comentario de la card trae la duración" 1 \
    "$(grep -cE "$ts_sin_ci" "$ts_dir/comentar-llamadas")"

  # PR existente: no vuelve a crear, edita el mismo número.
  rm -f "$ts_dir/set-llamadas" "$ts_dir/comentar-llamadas"
  cat >"$ts_dir/ws/.devkit/pr-body.md" <<'FIN'
## Qué cambia
Cambio nuevo sobre el PR existente.

## Cómo probarlo
Nada nuevo.

## Cambios requeridos
Ninguno.
FIN
  echo "otro cambio" >>"$ts_dir/ws/archivo.txt"
  env "${ts_env[@]}" bash "$HERE/task-submit.sh" --mensaje "feat(DEVKIT-9301): segundo cambio" >/dev/null 2>&1
  check "task-submit (PR existente): sale con 0" 0 "$?"
  check "task-submit (PR existente): edita el PR en vez de crear otro" 1 \
    "$(grep -c '^pr create' "$ts_dir/llamadas-gh")"
  check "task-submit (PR existente): el cuerpo editado trae el cambio nuevo" 1 \
    "$(grep -c 'Cambio nuevo sobre el PR existente' "$ts_dir/cuerpo-edit")"
  check "task-submit (PR sin bloqueo): no publica devkit-resume" 0 \
    "$(grep -c '^pr comment' "$ts_dir/llamadas-gh")"

  # PR existente con un devkit-block (DEVKIT-288): entregar de nuevo lo
  # levanta, una sola vez.
  local ts_pr='{"url":"https://github.com/o/r/pull/42","number":42,"comments":[{"body":"<!-- devkit-block sha=a1 -->","createdAt":"T01"}]}'
  local ts_caso
  for ts_caso in bloqueado levantado; do
    printf '%s' "$ts_pr" >"$ts_dir/pr-existe"
    : >"$ts_dir/llamadas-gh"
    printf '## Qué cambia\nReentrega %s.\n\n## Cómo probarlo\nN/A\n\n## Cambios requeridos\nNinguno.\n' "$ts_caso" \
      >"$ts_dir/ws/.devkit/pr-body.md"
    echo "$ts_caso" >>"$ts_dir/ws/archivo.txt"
    env "${ts_env[@]}" bash "$HERE/task-submit.sh" --mensaje "feat(DEVKIT-9301): $ts_caso" >/dev/null 2>&1
    case "$ts_caso" in
      bloqueado)
        check "task-submit (PR bloqueado): publica devkit-resume con el head nuevo" 1 \
          "$(grep -c "devkit-resume sha=$(git -C "$ts_dir/ws" rev-parse HEAD)" "$ts_dir/llamadas-gh")" ;;
      levantado)
        check "task-submit (bloqueo ya levantado): no repite devkit-resume" 0 \
          "$(grep -c '^pr comment' "$ts_dir/llamadas-gh")" ;;
    esac
    ts_pr=$(jq -c '.comments += [{"body":"<!-- devkit-resume sha=a2 -->","createdAt":"T02"}]' <<<"$ts_pr")
  done
  printf '{"url":"https://github.com/o/r/pull/42","number":42}' >"$ts_dir/pr-existe"
  rm -f "$ts_dir/set-llamadas" "$ts_dir/comentar-llamadas"

  # El auto-merge falla (DEVKIT-274). Un `sleep` doble anota las esperas.
  mkdir -p "$ts_dir/bin-sleep"
  printf '#!/usr/bin/env bash\necho "$1" >>"$FAKE_DIR/esperas"\n' >"$ts_dir/bin-sleep/sleep"
  chmod +x "$ts_dir/bin-sleep/sleep"
  # ts_merge <fallos>: una reentrega en la que gh falla <fallos> veces.
  ts_merge() {
    rm -f "$ts_dir/set-llamadas" "$ts_dir/comentar-llamadas" "$ts_dir/pr-comentarios" \
      "$ts_dir/esperas"
    : >"$ts_dir/llamadas-gh"
    echo "$1" >"$ts_dir/merge-fallos"
    printf '## Qué cambia\nAuto-merge %s.\n\n## Cómo probarlo\nN/A\n\n## Cambios requeridos\nNinguno.\n' "$1" \
      >"$ts_dir/ws/.devkit/pr-body.md"
    echo "auto-merge $1" >>"$ts_dir/ws/archivo.txt"
    env "${ts_env[@]}" PATH="$ts_dir/bin-sleep:$PATH" \
      bash "$HERE/task-submit.sh" --mensaje "feat(DEVKIT-9301): auto-merge $1" >/dev/null 2>&1
    ts_rc=$?
  }
  local ts_rc
  ts_merge 1
  check "task-submit (auto-merge, un fallo): sale con 0" 0 "$ts_rc"
  check "task-submit (auto-merge, un fallo): reintenta una vez, tras 2 s" "2 2" \
    "$(grep -c '^pr merge --auto --squash' "$ts_dir/llamadas-gh") $(paste -sd' ' "$ts_dir/esperas")"
  check "task-submit (auto-merge, un fallo): sin aviso en card ni PR" "0 0" \
    "$(grep -c 'auto-merge de' "$ts_dir/comentar-llamadas") $([ -e "$ts_dir/pr-comentarios" ] && echo 1 || echo 0)"

  ts_merge 9
  check "task-submit (auto-merge, fallo persistente): sale con 0, sin bloquear la card" \
    "0 card-1 PR=https://github.com/o/r/pull/42 Estado=Revisión automática" \
    "$ts_rc $(cat "$ts_dir/set-llamadas")"
  check "task-submit (auto-merge, fallo persistente): tres reintentos con 2, 4 y 8 s" "4 2 4 8" \
    "$(grep -c '^pr merge --auto --squash' "$ts_dir/llamadas-gh") $(paste -sd' ' "$ts_dir/esperas")"
  local ts_stderr='^GraphQL: Pull request is in unstable status \(enablePullRequestAutoMerge\)'
  check "task-submit (auto-merge, fallo persistente): el stderr de gh, tal cual, en la card" 1 \
    "$(grep -cE "$ts_stderr\$" "$ts_dir/comentar-llamadas")"
  check "task-submit (auto-merge, fallo persistente): y en el PR" 1 \
    "$(grep -cE "$ts_stderr" "$ts_dir/pr-comentarios")"
  rm -f "$ts_dir/merge-fallos" "$ts_dir/set-llamadas" "$ts_dir/comentar-llamadas"

  # Diff grande (DEVKIT-94, H2 del informe sobre el PR #68): el aviso va
  # después de "## Card", nunca dentro de "## Cambios requeridos" -esa
  # sección la copia tal cual `task-document.sh` (`seccion`) a la entrada de
  # Documentación y, de ahí, a la card de release.
  rm -f "$ts_dir/set-llamadas" "$ts_dir/comentar-llamadas" "$ts_dir/cuerpo-edit"
  seq 1 400 >"$ts_dir/ws/archivo-grande.txt"
  cat >"$ts_dir/ws/.devkit/pr-body.md" <<'FIN'
## Qué cambia
Un archivo grande.

## Cómo probarlo
N/A

## Cambios requeridos
Ninguno.
FIN
  env "${ts_env[@]}" bash "$HERE/task-submit.sh" --mensaje "feat(DEVKIT-9301): diff grande" >/dev/null 2>&1
  check "task-submit (diff grande): avisa en el cuerpo" 1 \
    "$(grep -cE '^Diff grande: [0-9]+ líneas$' "$ts_dir/cuerpo-edit")"
  check "task-submit (diff grande): el aviso queda después de \"## Card\", no antes" 1 \
    "$([ "$(grep -n '^Diff grande:' "$ts_dir/cuerpo-edit" | head -1 | cut -d: -f1)" -gt \
        "$(grep -n '^## Card' "$ts_dir/cuerpo-edit" | head -1 | cut -d: -f1)" ] 2>/dev/null && echo 1 || echo 0)"
  check "task-submit (diff grande): \"Cambios requeridos\" no lo incluye" "Ninguno." \
    "$(awk '/^## Cambios requeridos/{c=1;next} /^## /{c=0} c && NF' "$ts_dir/cuerpo-edit")"
  # La duración (DEVKIT-509) cierra "## Card" también con el aviso.
  check "task-submit (diff grande): la duración queda al final, después del aviso" 1 \
    "$(tail -n 1 "$ts_dir/cuerpo-edit" | grep -c '^Entrega: verificación local ')"

  # .devkit/verify.sh (DEVKIT-448): la verificación local es un contrato del
  # proyecto. El script registra el directorio desde el que corrió, para
  # probar que arranca en la raíz del workspace.
  cat >"$ts_dir/pr-body-verify.md" <<'FIN'
## Qué cambia
Prueba de verify.sh.

## Cómo probarlo
N/A

## Cambios requeridos
Ninguno.
FIN
  # Script que pasa: se ejecuta desde la raíz, y la entrega sigue.
  rm -f "$ts_dir/set-llamadas" "$ts_dir/comentar-llamadas" "$ts_dir/cuerpo-edit"
  cat >"$ts_dir/ws/.devkit/verify.sh" <<'FIN'
#!/usr/bin/env bash
pwd >>"$FAKE_DIR/verify-pwd"
exit 0
FIN
  cp "$ts_dir/pr-body-verify.md" "$ts_dir/ws/.devkit/pr-body.md"
  echo "cambio con verify.sh que pasa" >>"$ts_dir/ws/archivo.txt"
  ts_out=$(env "${ts_env[@]}" bash "$HERE/task-submit.sh" --mensaje "feat(DEVKIT-9301): verify.sh pasa" 2>&1)
  ts_rc=$?
  check "task-submit (verify.sh pasa): sale con 0" 0 "$ts_rc"
  check "task-submit (verify.sh pasa): lo dice en su salida" 1 \
    "$(printf '%s' "$ts_out" | grep -c 'verify.sh pasó')"
  check "task-submit (verify.sh pasa): no dice que falta" 0 \
    "$(printf '%s' "$ts_out" | grep -c 'no hay .devkit/verify.sh')"
  check "task-submit (verify.sh pasa): corre desde la raíz del workspace" "$(cd "$ts_dir/ws" && pwd -P)" \
    "$(cd "$(cat "$ts_dir/verify-pwd")" && pwd -P)"
  check "task-submit (verify.sh pasa): comitea y entrega" "feat(DEVKIT-9301): verify.sh pasa" \
    "$(git -C "$ts_dir/ws" log -1 --format=%s)"
  check "task-submit (verify.sh pasa): deja la card en Revisión automática" 1 \
    "$(grep -c 'Estado=Revisión automática' "$ts_dir/set-llamadas")"

  # Script que falla: no comitea, no sube, no toca el PR ni la card, y deja
  # su salida en stderr.
  rm -f "$ts_dir/set-llamadas" "$ts_dir/comentar-llamadas" "$ts_dir/verify-pwd"
  cat >"$ts_dir/ws/.devkit/verify.sh" <<'FIN'
#!/usr/bin/env bash
echo "pytest en rojo simulado" >&2
exit 3
FIN
  cp "$ts_dir/pr-body-verify.md" "$ts_dir/ws/.devkit/pr-body.md"
  echo "cambio que no debería subirse" >>"$ts_dir/ws/archivo.txt"
  cabeza_previa=$(git -C "$ts_dir/ws" rev-parse HEAD)
  remoto_previo=$(git -C "$ts_dir/ws" ls-remote origin "feat/DEVKIT-9301-probar-task-submit" | cut -f1)
  gh_lineas_previas=$(wc -l <"$ts_dir/llamadas-gh")
  ts_err=$(env "${ts_env[@]}" bash "$HERE/task-submit.sh" --mensaje "feat(DEVKIT-9301): no debería pasar" 2>&1 >/dev/null)
  ts_rc=$?
  check "task-submit (verify.sh falla): sale con 1" 1 "$ts_rc"
  check "task-submit (verify.sh falla): el error nombra el script y trae su salida" 2 \
    "$(printf '%s' "$ts_err" | grep -cE 'verify.sh falló|pytest en rojo simulado')"
  check "task-submit (verify.sh falla): no comitea" "$cabeza_previa" "$(git -C "$ts_dir/ws" rev-parse HEAD)"
  check "task-submit (verify.sh falla): lo pendiente sigue sin comitear" 1 \
    "$(git -C "$ts_dir/ws" status --porcelain | grep -c archivo.txt)"
  check "task-submit (verify.sh falla): no sube la rama" "$remoto_previo" \
    "$(git -C "$ts_dir/ws" ls-remote origin "feat/DEVKIT-9301-probar-task-submit" | cut -f1)"
  check "task-submit (verify.sh falla): no llama a gh" "$gh_lineas_previas" "$(wc -l <"$ts_dir/llamadas-gh")"
  check "task-submit (verify.sh falla): no toca la card" 1 \
    "$([ -e "$ts_dir/set-llamadas" ] && echo 0 || echo 1)"
  check "task-submit (verify.sh falla): conserva .devkit/pr-body.md" 1 \
    "$([ -e "$ts_dir/ws/.devkit/pr-body.md" ] && echo 1 || echo 0)"
  check "task-submit (verify.sh falla): no lo confunde con un timeout" 0 \
    "$(printf '%s' "$ts_err" | grep -c 'TIMEOUT')"
  # Limpieza: vuelve al último commit (trae el verify.sh que pasa) y lo quita.
  git -C "$ts_dir/ws" reset -q --hard HEAD
  git -C "$ts_dir/ws" rm -q -f .devkit/verify.sh
  git -C "$ts_dir/ws" commit -q -m "quita verify.sh" --no-gpg-sign

  # Proyecto recién instanciado (DEVKIT-447): el arranque deja el
  # .devkit/verify.sh por defecto con verify-seed.sh y task-submit lo corre,
  # sin que el proyecto haya escrito nada. Primero con el script tal cual
  # (pasa), luego con un .sh de sintaxis rota (la entrega se detiene).
  rm -f "$ts_dir/set-llamadas" "$ts_dir/comentar-llamadas" "$ts_dir/cuerpo-edit"
  bash "$HERE/verify-seed.sh" "$ts_dir/ws" "$HERE/.." >/dev/null
  check "task-submit (verify.sh por defecto): el arranque lo deja ejecutable" 1 \
    "$([ -x "$ts_dir/ws/.devkit/verify.sh" ] && echo 1 || echo 0)"
  cp "$ts_dir/pr-body-verify.md" "$ts_dir/ws/.devkit/pr-body.md"
  echo "cambio con el verify.sh por defecto" >>"$ts_dir/ws/archivo.txt"
  ts_out=$(env "${ts_env[@]}" bash "$HERE/task-submit.sh" --mensaje "feat(DEVKIT-9301): verify.sh por defecto" 2>&1)
  ts_rc=$?
  check "task-submit (verify.sh por defecto): sale con 0" 0 "$ts_rc"
  check "task-submit (verify.sh por defecto): lo corre" 1 \
    "$(printf '%s' "$ts_out" | grep -c 'verify.sh pasó')"
  check "task-submit (verify.sh por defecto): no dice que falta" 0 \
    "$(printf '%s' "$ts_out" | grep -c 'no hay .devkit/verify.sh')"
  printf '#!/usr/bin/env bash\nif then\n' >"$ts_dir/ws/roto.sh"
  cp "$ts_dir/pr-body-verify.md" "$ts_dir/ws/.devkit/pr-body.md"
  cabeza_previa=$(git -C "$ts_dir/ws" rev-parse HEAD)
  ts_err=$(env "${ts_env[@]}" bash "$HERE/task-submit.sh" --mensaje "feat(DEVKIT-9301): .sh roto" 2>&1 >/dev/null)
  ts_rc=$?
  check "task-submit (verify.sh por defecto): un .sh roto detiene la entrega" 1 "$ts_rc"
  check "task-submit (verify.sh por defecto): nombra el .sh roto" 1 \
    "$(printf '%s' "$ts_err" | grep -c 'bash -n falló en roto.sh')"
  check "task-submit (verify.sh por defecto): no comitea" "$cabeza_previa" "$(git -C "$ts_dir/ws" rev-parse HEAD)"
  rm -f "$ts_dir/ws/roto.sh"
  git -C "$ts_dir/ws" rm -q -f .devkit/verify.sh
  git -C "$ts_dir/ws" commit -q -m "quita verify.sh por defecto" --no-gpg-sign

  # verify.sh que se cuelga (DEVKIT-449): vence el timeout, la entrega se
  # detiene con un mensaje de timeout (límite y duración), distinto del de una
  # verificación que falló, y no queda ningún proceso huérfano. El script
  # lanza un hijo en segundo plano para probar que muere todo el grupo.
  rm -f "$ts_dir/set-llamadas" "$ts_dir/comentar-llamadas"
  cat >"$ts_dir/ws/.devkit/verify.sh" <<'FIN'
#!/usr/bin/env bash
echo "paso 1 ok"
sleep 61 &
echo $! >"$FAKE_DIR/verify-hijo-pid"
wait
FIN
  printf '[devkit]\nproject = "DEVKIT"\nverify_timeout = 2  # el proyecto declara 2 s\n' >"$ts_dir/ws/.devkit/devkit.toml"
  cp "$ts_dir/pr-body-verify.md" "$ts_dir/ws/.devkit/pr-body.md"
  echo "cambio con verify.sh colgado" >>"$ts_dir/ws/archivo.txt"
  cabeza_previa=$(git -C "$ts_dir/ws" rev-parse HEAD)
  remoto_previo=$(git -C "$ts_dir/ws" ls-remote origin "feat/DEVKIT-9301-probar-task-submit" | cut -f1)
  gh_lineas_previas=$(wc -l <"$ts_dir/llamadas-gh")
  ts_t0=$SECONDS
  ts_err=$(env "${ts_env[@]}" DEVKIT_VERIFY_KILL_AFTER=1 bash "$HERE/task-submit.sh" --mensaje "feat(DEVKIT-9301): colgado" 2>&1 >/dev/null)
  ts_rc=$?
  ts_dur=$((SECONDS - ts_t0))
  check "task-submit (verify.sh colgado): sale con 1" 1 "$ts_rc"
  check "task-submit (verify.sh colgado): corta en el límite, no espera al script" 1 \
    "$([ "$ts_dur" -lt 30 ] && echo 1 || echo 0)"
  check "task-submit (verify.sh colgado): dice que fue el timeout" 1 \
    "$(printf '%s' "$ts_err" | grep -c 'TIMEOUT')"
  check "task-submit (verify.sh colgado): dice el límite declarado" 1 \
    "$(printf '%s' "$ts_err" | grep -c 'límite de 2 s')"
  check "task-submit (verify.sh colgado): dice cuánto duró" 1 \
    "$(printf '%s' "$ts_err" | grep -cE 'se detuvo a los [2-9] s')"
  check "task-submit (verify.sh colgado): no lo presenta como verificación fallida" 0 \
    "$(printf '%s' "$ts_err" | grep -c 'verify.sh falló')"
  check "task-submit (verify.sh colgado): muestra la salida hasta el corte" 1 \
    "$(printf '%s' "$ts_err" | grep -c 'paso 1 ok')"
  check "task-submit (verify.sh colgado): no comitea" "$cabeza_previa" "$(git -C "$ts_dir/ws" rev-parse HEAD)"
  check "task-submit (verify.sh colgado): no sube la rama" "$remoto_previo" \
    "$(git -C "$ts_dir/ws" ls-remote origin "feat/DEVKIT-9301-probar-task-submit" | cut -f1)"
  check "task-submit (verify.sh colgado): no llama a gh" "$gh_lineas_previas" "$(wc -l <"$ts_dir/llamadas-gh")"
  check "task-submit (verify.sh colgado): no toca la card" 1 \
    "$([ -e "$ts_dir/set-llamadas" ] && echo 0 || echo 1)"
  # La señal al grupo puede no haber llegado todavía cuando task-submit vuelve.
  hijo_muerto() { ! kill -0 "$1" 2>/dev/null; }
  check "task-submit (verify.sh colgado): mata también al proceso hijo" 1 \
    "$(esperar hijo_muerto "$(cat "$ts_dir/verify-hijo-pid")" && echo 1 || echo 0)"
  kill "$(cat "$ts_dir/verify-hijo-pid")" 2>/dev/null

  # Los demás casos del límite, directo contra verify-run.sh: tope del
  # template, valor por defecto, valor inválido, script que ignora SIGTERM y
  # un script que sale con 124 sin haber agotado el tiempo.
  local vr_dir vr_err vr_rc vr_env vr_out
  vr_dir=$(mktemp -d)
  mkdir -p "$vr_dir/.devkit"
  vr_env=(DEVKIT_WS="$vr_dir" DEVKIT_VERIFY_KILL_AFTER=1)
  printf '#!/usr/bin/env bash\nsleep 61\n' >"$vr_dir/.devkit/verify.sh"

  printf '[devkit]\nverify_timeout = 600\n' >"$vr_dir/.devkit/devkit.toml"
  vr_err=$(env "${vr_env[@]}" DEVKIT_VERIFY_TIMEOUT_MAX=2 bash "$HERE/verify-run.sh" 2>&1 >/dev/null)
  vr_rc=$?
  check "verify-run (declara más que el tope): vence en el tope" 124 "$vr_rc"
  check "verify-run (declara más que el tope): avisa del tope y de lo declarado" 1 \
    "$(printf '%s' "$vr_err" | grep -c 'verify_timeout = 600 s supera el tope del template (2 s)')"
  check "verify-run (declara más que el tope): el límite efectivo es el tope" 1 \
    "$(printf '%s' "$vr_err" | grep -c 'límite de 2 s')"

  printf '[devkit]\nproject = "X"\n' >"$vr_dir/.devkit/devkit.toml"
  vr_err=$(env "${vr_env[@]}" DEVKIT_VERIFY_TIMEOUT_DEFAULT=1 bash "$HERE/verify-run.sh" 2>&1 >/dev/null)
  vr_rc=$?
  check "verify-run (sin verify_timeout): rige el valor por defecto" 124 "$vr_rc"
  check "verify-run (sin verify_timeout): el límite es el por defecto" 1 \
    "$(printf '%s' "$vr_err" | grep -c 'límite de 1 s')"

  for vr_malo in "0" "-5" '"abc"' "1.5" ""; do
    printf '[devkit]\nverify_timeout = %s\n' "$vr_malo" >"$vr_dir/.devkit/devkit.toml"
    vr_err=$(env "${vr_env[@]}" DEVKIT_VERIFY_TIMEOUT_DEFAULT=1 bash "$HERE/verify-run.sh" 2>&1 >/dev/null)
    vr_rc=$?
    check "verify-run (verify_timeout = '$vr_malo'): nunca es sin límite, usa el por defecto" 124 "$vr_rc"
    check "verify-run (verify_timeout = '$vr_malo'): avisa que lo ignora" 1 \
      "$(printf '%s' "$vr_err" | grep -c 'verify_timeout en .devkit/devkit.toml no es un entero positivo')"
  done

  printf '[devkit]\nverify_timeout = 1\n' >"$vr_dir/.devkit/devkit.toml"
  printf '#!/usr/bin/env bash\ntrap "" TERM\nwhile :; do sleep 1; done\n' >"$vr_dir/.devkit/verify.sh"
  vr_t0=$SECONDS
  vr_err=$(env "${vr_env[@]}" bash "$HERE/verify-run.sh" 2>&1 >/dev/null)
  vr_rc=$?
  check "verify-run (ignora SIGTERM): el timeout igual lo detiene (SIGKILL)" 124 "$vr_rc"
  check "verify-run (ignora SIGTERM): no espera a que el script quiera salir" 1 \
    "$([ $((SECONDS - vr_t0)) -lt 30 ] && echo 1 || echo 0)"

  # Un `timeout` propio dentro del script, que sale con 124 enseguida, es una
  # verificación fallida: no agotó el tiempo del proyecto.
  printf '#!/usr/bin/env bash\necho "mi timeout interno"\nexit 124\n' >"$vr_dir/.devkit/verify.sh"
  printf '[devkit]\nverify_timeout = 30\n' >"$vr_dir/.devkit/devkit.toml"
  vr_err=$(env "${vr_env[@]}" bash "$HERE/verify-run.sh" 2>&1 >/dev/null)
  vr_rc=$?
  check "verify-run (sale con 124 por su cuenta): es un fallo, no el timeout" 1 "$vr_rc"
  check "verify-run (sale con 124 por su cuenta): dice que falló, sin TIMEOUT" "1 0" \
    "$(printf '%s' "$vr_err" | grep -c 'verify.sh falló') $(printf '%s' "$vr_err" | grep -c 'TIMEOUT')"

  # Sin stdin: un script que lee de la entrada no se queda esperando.
  printf '#!/usr/bin/env bash\nread -r linea || exit 7\n' >"$vr_dir/.devkit/verify.sh"
  vr_err=$(env "${vr_env[@]}" bash "$HERE/verify-run.sh" 2>&1 >/dev/null </dev/zero)
  check "verify-run (lee stdin): recibe la entrada cerrada y termina" 1 "$?"

  # Clave indentada y clave bajo otra tabla (H2 de DEVKIT-449): la indentada
  # rige; la de otra tabla no es del proyecto y cae al valor por defecto.
  printf '#!/usr/bin/env bash\nsleep 61\n' >"$vr_dir/.devkit/verify.sh"
  printf '[devkit]\n  verify_timeout = 2\n' >"$vr_dir/.devkit/devkit.toml"
  vr_err=$(env "${vr_env[@]}" DEVKIT_VERIFY_TIMEOUT_DEFAULT=30 bash "$HERE/verify-run.sh" 2>&1 >/dev/null)
  vr_rc=$?
  check "verify-run (clave indentada): rige el límite declarado" 124 "$vr_rc"
  check "verify-run (clave indentada): el límite es el declarado" 1 \
    "$(printf '%s' "$vr_err" | grep -c 'límite de 2 s')"
  printf '[otra]\nverify_timeout = 2\n[devkit]\nproject = "X"\n' >"$vr_dir/.devkit/devkit.toml"
  printf '#!/usr/bin/env bash\nexit 0\n' >"$vr_dir/.devkit/verify.sh"
  vr_out=$(env "${vr_env[@]}" DEVKIT_VERIFY_TIMEOUT_DEFAULT=30 bash "$HERE/verify-run.sh" 2>&1)
  check "verify-run (clave en otra tabla): se ignora y rige el por defecto" 1 \
    "$(printf '%s' "$vr_out" | grep -c 'límite 30 s: por defecto del template')"
  # Encabezado con comentario al final, TOML válido (H4 de DEVKIT-449): la
  # tabla sigue siendo [devkit] y su verify_timeout rige.
  printf '[devkit] # config del proyecto\nverify_timeout = 2\n' >"$vr_dir/.devkit/devkit.toml"
  vr_out=$(env "${vr_env[@]}" DEVKIT_VERIFY_TIMEOUT_DEFAULT=30 bash "$HERE/verify-run.sh" 2>&1)
  check "verify-run (encabezado con comentario): rige el límite declarado" 1 \
    "$(printf '%s' "$vr_out" | grep -c 'límite 2 s: verify_timeout de .devkit/devkit.toml')"
  rm -rf "$vr_dir"

  # El corte de la herramienta Bash de Claude Code (H1 de DEVKIT-449) debe
  # quedar por encima del tope de verify-run.sh más la gracia, o el agente
  # recibiría un error genérico en vez de TIMEOUT.
  local vr_tope vr_gracia vr_cfg
  vr_tope=$(sed -n 's/.*DEVKIT_VERIFY_TIMEOUT_MAX:-\([0-9]*\)}.*/\1/p' "$HERE/verify-run.sh" | head -1)
  vr_gracia=$(sed -n 's/.*DEVKIT_VERIFY_KILL_AFTER:-\([0-9]*\)}.*/\1/p' "$HERE/verify-run.sh" | head -1)
  vr_cfg=BASH_MAX_TIMEOUT_MS
  check "settings.json: $vr_cfg supera el tope de verify-run más la gracia" 1 \
    "$(jq -r --arg k "$vr_cfg" --argjson m "$(( (vr_tope + vr_gracia) * 1000 ))" \
      '(.env[$k] // "0" | tonumber) > $m | if . then 1 else 0 end' "$HERE/../agents/settings.json")"
  # El corte por defecto no se alarga: aplica a todos los comandos, y un
  # `git push` colgado debe morir pronto (120 s de Claude Code, o menos).
  check "settings.json: BASH_DEFAULT_TIMEOUT_MS no supera 120 s" 1 \
    "$(jq -r '(.env.BASH_DEFAULT_TIMEOUT_MS // "120000" | tonumber) <= 120000 | if . then 1 else 0 end' "$HERE/../agents/settings.json")"

  # Limpieza de los fixtures de esta sección.
  git -C "$ts_dir/ws" reset -q --hard HEAD
  rm -f "$ts_dir/ws/.devkit/verify.sh" "$ts_dir/ws/.devkit/devkit.toml"

  # Clave explícita que no coincide con la rama actual (H5): rechaza antes de
  # tocar Notion o hacer push, no solo cuando falta en el nombre de la rama.
  rm -f "$ts_dir/set-llamadas"
  ts_err=$(env "${ts_env[@]}" bash "$HERE/task-submit.sh" DEVKIT-9999 --mensaje "feat(DEVKIT-9999): no debería pasar" 2>&1 >/dev/null)
  check "task-submit (Clave no coincide con la rama): sale con 1" 1 "$?"
  check "task-submit (Clave no coincide con la rama): lo dice en el error" 1 \
    "$(printf '%s' "$ts_err" | grep -c 'no es una rama de card válida')"
  check "task-submit (Clave no coincide con la rama): no toca la card" 1 \
    "$([ -e "$ts_dir/set-llamadas" ] && echo 0 || echo 1)"

  # Rama main (H5): el script nunca debe entregar directo desde main.
  git -C "$ts_dir/ws" switch -q main
  ts_err=$(env "${ts_env[@]}" bash "$HERE/task-submit.sh" DEVKIT-9301 --mensaje "feat(DEVKIT-9301): no debería pasar" 2>&1 >/dev/null)
  check "task-submit (rama main): sale con 1" 1 "$?"
  check "task-submit (rama main): lo dice en el error" 1 \
    "$(printf '%s' "$ts_err" | grep -c 'no es una rama de card válida')"
  git -C "$ts_dir/ws" switch -q feat/DEVKIT-9301-probar-task-submit

  # Rama sin commits ni cambios (DEVKIT-217): antes moría más tarde y peor,
  # en "falta pr-body.md" (o, si ese archivo existiera, en un push que no
  # sube nada y un gh pr create sin diff). Ahora sale apenas pasa el paso 1,
  # sin verificar ni tocar Notion. Para que la prueba lo distinga de verdad
  # (H2, informe sobre el PR #137: un fixture sin nada que verificar pasaba
  # igual con la guarda puesta después de la verificación), main comitea un
  # .devkit/verify.sh (DEVKIT-448) que registra cada llamada, antes de crear
  # la rama.
  git -C "$ts_dir/ws" switch -q main
  cat >"$ts_dir/ws/.devkit/verify.sh" <<'FIN'
#!/usr/bin/env bash
echo llamado >>"$FAKE_DIR/llamadas-verify"
FIN
  git -C "$ts_dir/ws" add .devkit/verify.sh
  git -C "$ts_dir/ws" commit -q -m "fixture: verify.sh" --no-gpg-sign
  git -C "$ts_dir/ws" push -q origin main
  git -C "$ts_dir/ws" fetch -q origin main
  git -C "$ts_dir/ws" switch -q -c feat/DEVKIT-9302-probar-rama-vacia origin/main
  git -C "$ts_dir/ws" push -q -u origin feat/DEVKIT-9302-probar-rama-vacia
  local gh_lineas_previas
  gh_lineas_previas=$(wc -l <"$ts_dir/llamadas-gh")
  ts_err=$(env "${ts_env[@]}" \
    bash "$HERE/task-submit.sh" --mensaje "feat(DEVKIT-9302): no debería pasar" 2>&1 >/dev/null)
  check "task-submit (rama vacía): sale con 1" 1 "$?"
  check "task-submit (rama vacía): remite a dk task-start" 1 \
    "$(printf '%s' "$ts_err" | grep -c 'dk task-start DEVKIT-9302')"
  check "task-submit (rama vacía): dice que la card sigue En progreso" 1 \
    "$(printf '%s' "$ts_err" | grep -c 'sigue En progreso')"
  check "task-submit (rama vacía): no toca la card" 1 \
    "$([ -e "$ts_dir/set-llamadas" ] && echo 0 || echo 1)"
  check "task-submit (rama vacía): no llama a gh" "$gh_lineas_previas" \
    "$(wc -l <"$ts_dir/llamadas-gh")"
  check "task-submit (rama vacía): no corre verify.sh" 1 \
    "$([ -e "$ts_dir/llamadas-verify" ] && echo 0 || echo 1)"
  git -C "$ts_dir/ws" switch -q feat/DEVKIT-9301-probar-task-submit

  # Sin .devkit/pr-body.md (H7): falla antes de comitear y subir, no después.
  rm -f "$ts_dir/ws/.devkit/pr-body.md"
  echo "cambio que no debería subirse" >>"$ts_dir/ws/archivo.txt"
  cabeza_previa=$(git -C "$ts_dir/ws" rev-parse HEAD)
  ts_err=$(env "${ts_env[@]}" bash "$HERE/task-submit.sh" --mensaje "feat(DEVKIT-9301): no debería pasar" 2>&1 >/dev/null)
  check "task-submit (sin pr-body.md): sale con 1" 1 "$?"
  check "task-submit (sin pr-body.md): lo dice en el error" 1 \
    "$(printf '%s' "$ts_err" | grep -c 'falta .*pr-body.md')"
  check "task-submit (sin pr-body.md): no comitea" "$cabeza_previa" \
    "$(git -C "$ts_dir/ws" rev-parse HEAD)"

  # Con CI de pull request (DEVKIT-506): borrador, espera y, solo en verde,
  # PR listo. El workflow llega en la propia entrega.
  mkdir -p "$ts_dir/ws/.github/workflows"
  printf 'on: pull_request\n' >"$ts_dir/ws/.github/workflows/ci.yml"
  local ts_ci_env=("${ts_env[@]}" DEVKIT_CI_INTERVALO=1 DEVKIT_CI_TIMEOUT=5 DEVKIT_CI_GRACIA=5)
  local ts_enlace="https://github.com/o/r/actions/runs/111/job/5"
  local ts_bloqueo='"comments":[{"body":"<!-- devkit-block sha=a1 -->","createdAt":"T01"}]'
  # ts_ci <caso> <bucket del check>: una entrega nueva, con su salida completa
  # en ts_out y su código en ts_rc.
  ts_ci() {
    rm -f "$ts_dir/set-llamadas" "$ts_dir/comentar-llamadas" "$ts_dir/run/poke" \
      "$ts_dir/pr-comentarios"
    : >"$ts_dir/llamadas-gh"
    : >"$ts_dir/orden"
    printf '[{"name":"pruebas","bucket":"%s","link":"%s"}]' "$2" "$ts_enlace" >"$ts_dir/checks"
    [ -z "${ts_checks_vacios:-}" ] || echo '[]' >"$ts_dir/checks"
    cp "$ts_dir/pr-body-verify.md" "$ts_dir/ws/.devkit/pr-body.md"
    echo "$1" >>"$ts_dir/ws/archivo.txt"
    ts_out=$(env "${ts_ci_env[@]}" bash "$HERE/task-submit.sh" --mensaje "feat(DEVKIT-9301): $1" 2>&1)
    ts_rc=$?
  }

  rm -f "$ts_dir/pr-existe"
  ts_ci "CI en verde" pass
  check "task-submit (CI verde): sale con 0" 0 "$ts_rc"
  check "task-submit (CI verde): crea el PR en borrador" 1 \
    "$(grep -c '^pr create --draft ' "$ts_dir/llamadas-gh")"
  check "task-submit (CI verde): espera, marca listo y solo entonces entrega" \
    "pr view,pr create,pr view,pr checks,pr edit,pr ready,pr merge,notion set,notion comentar" \
    "$(paste -sd, "$ts_dir/orden")"
  check "task-submit (CI verde): deja PR y Estado=Revisión automática en la card" \
    'card-1 PR=https://github.com/o/r/pull/42 Estado=Revisión automática' \
    "$(cat "$ts_dir/set-llamadas")"
  check "task-submit (CI verde): toca el poke y borra pr-body.md" "1 0" \
    "$([ -e "$ts_dir/run/poke" ] && echo 1 || echo 0) $([ -e "$ts_dir/ws/.devkit/pr-body.md" ] && echo 1 || echo 0)"

  # La duración de la entrega con CI (DEVKIT-509): un verify.sh y un `gh pr
  # checks` lentos prueban que cada número mide su tramo.
  printf 'sleep 1\n' >"$ts_dir/ws/.devkit/verify.sh"
  local ts_ci_base=("${ts_ci_env[@]}")
  ts_ci_env+=(FAKE_CHECKS_DEMORA=3)
  rm -f "$ts_dir/pr-existe" "$ts_dir/cuerpo-edit"
  ts_ci "duración con CI" pass
  ts_ci_env=("${ts_ci_base[@]}")
  rm -f "$ts_dir/ws/.devkit/verify.sh"
  local ts_con_ci='^Entrega: verificación local [1-9][0-9]* s, espera de CI ([3-9]|[1-9][0-9]+) s$'
  check "task-submit (duración con CI): el cuerpo cierra con los dos tramos" 1 \
    "$(tail -n 1 "$ts_dir/cuerpo-edit" | grep -cE "$ts_con_ci")"
  check "task-submit (duración con CI): el comentario de la card la trae" 1 \
    "$(grep -cE "$ts_con_ci" "$ts_dir/comentar-llamadas")"
  check "task-submit (duración con CI): \"Cambios requeridos\" no la incluye" "Ninguno." \
    "$(awk '/^## Cambios requeridos/{c=1;next} /^## /{c=0} c && NF' "$ts_dir/cuerpo-edit")"

  # PR que ya estaba listo (y bloqueado), con CI en rojo.
  printf '{"url":"https://github.com/o/r/pull/42","number":42,"isDraft":false,%s}' "$ts_bloqueo" >"$ts_dir/pr-existe"
  ts_ci "CI en rojo" fail
  check "task-submit (CI rojo): sale con 2" 2 "$ts_rc"
  check "task-submit (CI rojo): devuelve el PR a borrador antes de esperar" \
    "pr view,pr ready,pr edit,pr view,pr checks" "$(paste -sd, "$ts_dir/orden")"
  check "task-submit (CI rojo): el único ready es --undo" "pr ready 42 --undo" \
    "$(grep '^pr ready' "$ts_dir/llamadas-gh")"
  check "task-submit (CI rojo): muestra la salida de la espera" 2 \
    "$(printf '%s' "$ts_out" | grep -cE "^pruebas: fail $ts_enlace|gh run view 111 --log-failed")"
  check "task-submit (CI rojo): no toca la card ni el poke" "0 0 0" \
    "$([ -e "$ts_dir/set-llamadas" ] && echo 1 || echo 0) $([ -e "$ts_dir/comentar-llamadas" ] && echo 1 || echo 0) $([ -e "$ts_dir/run/poke" ] && echo 1 || echo 0)"
  check "task-submit (CI rojo): conserva .devkit/pr-body.md" 1 \
    "$([ -e "$ts_dir/ws/.devkit/pr-body.md" ] && echo 1 || echo 0)"

  # Reentrega sobre ese borrador, ya en verde: no repite --undo y levanta el
  # bloqueo después de marcarlo listo.
  printf '{"url":"https://github.com/o/r/pull/42","number":42,"isDraft":true,%s}' "$ts_bloqueo" >"$ts_dir/pr-existe"
  ts_ci "CI de nuevo en verde" pass
  check "task-submit (borrador existente): sale con 0" 0 "$ts_rc"
  check "task-submit (borrador existente): sin --undo, y devkit-resume después de ready" \
    "pr view,pr edit,pr view,pr checks,pr edit,pr ready,pr comment,pr merge,notion set,notion comentar" \
    "$(paste -sd, "$ts_dir/orden")"

  # Rojo y, tras corregir, verde sobre el mismo PR (DEVKIT-507): nace en
  # borrador, sigue así en rojo y la reentrega no crea otro.
  rm -f "$ts_dir/pr-existe"
  ts_ci "rojo en un PR nuevo" fail
  check "task-submit (rojo en PR nuevo): sale con 2" 2 "$ts_rc"
  check "task-submit (rojo en PR nuevo): el PR queda en borrador" true \
    "$(jq -r .isDraft "$ts_dir/pr-existe")"
  check "task-submit (rojo en PR nuevo): card intacta" "0 0" \
    "$([ -e "$ts_dir/set-llamadas" ] && echo 1 || echo 0) $([ -e "$ts_dir/comentar-llamadas" ] && echo 1 || echo 0)"
  # ts_ci vacía llamadas-gh en cada entrega: se guardan las de la primera.
  cp "$ts_dir/llamadas-gh" "$ts_dir/llamadas-gh-rojo"
  ts_ci "corrección tras el rojo" pass
  check "task-submit (verde tras rojo): sale con 0" 0 "$ts_rc"
  check "task-submit (verde tras rojo): una sola llamada a gh pr create en las dos entregas" 1 \
    "$(cat "$ts_dir/llamadas-gh-rojo" "$ts_dir/llamadas-gh" | grep -c '^pr create')"
  check "task-submit (verde tras rojo): comitea la corrección y la sube" \
    "feat(DEVKIT-9301): corrección tras el rojo $(git -C "$ts_dir/ws" rev-parse HEAD)" \
    "$(git -C "$ts_dir/ws" log -1 --format=%s) $(git -C "$ts_dir/ws" ls-remote origin feat/DEVKIT-9301-probar-task-submit | cut -f1)"
  check "task-submit (verde tras rojo): el PR queda listo y la card en Revisión automática" \
    'false card-1 PR=https://github.com/o/r/pull/42 Estado=Revisión automática' \
    "$(jq -r .isDraft "$ts_dir/pr-existe") $(cat "$ts_dir/set-llamadas")"

  # CI sin respuesta dentro del tope (DEVKIT-508): la card pasa a Bloqueada y
  # el PR queda en borrador; ni el rojo ni el verde la bloquean.
  # ts_bloqueos: llamadas de task-block.sh vistas en la card y en el PR.
  ts_bloqueos() {
    echo "$(cat "$ts_dir/set-llamadas" 2>/dev/null | grep -c 'Estado=Bloqueada') $(cat "$ts_dir/pr-comentarios" 2>/dev/null | grep -c 'devkit-block')"
  }
  # ts_bloqueada <caso> <texto del motivo>
  ts_bloqueada() {
    check "task-submit ($1): sale con 1" 1 "$ts_rc"
    check "task-submit ($1): deja la card Bloqueada, sin PR ni Revisión automática" \
      "card-1 Estado=Bloqueada" "$(cat "$ts_dir/set-llamadas")"
    check "task-submit ($1): el motivo nombra el PR, la causa y cómo retomar" 3 \
      "$(grep -oE "Qué intenté: .*https://github.com/o/r/pull/42 quedó en borrador|$2|Qué necesito: .*dk task-start DEVKIT-9301" "$ts_dir/comentar-llamadas" | wc -l | tr -d ' ')"
    check "task-submit ($1): el PR sigue en borrador y con el marcador" "true 1" \
      "$(jq -r .isDraft "$ts_dir/pr-existe") $(grep -c 'devkit-block' "$ts_dir/pr-comentarios")"
    check "task-submit ($1): dice que no reintente" 1 \
      "$(printf '%s' "$ts_out" | grep -c 'card bloqueada, no reintentes')"
    check "task-submit ($1): conserva .devkit/pr-body.md y no toca el poke" "1 0" \
      "$([ -e "$ts_dir/ws/.devkit/pr-body.md" ] && echo 1 || echo 0) $([ -e "$ts_dir/run/poke" ] && echo 1 || echo 0)"
  }

  rm -f "$ts_dir/pr-existe"
  ts_ci "rojo sin bloqueo" fail
  check "task-submit (CI rojo): no llama a task-block.sh" "2 0 0" "$ts_rc $(ts_bloqueos)"
  ts_ci "verde sin bloqueo" pass
  check "task-submit (CI verde): no llama a task-block.sh" "0 0 0" "$ts_rc $(ts_bloqueos)"

  local ts_ci_previo=("${ts_ci_env[@]}")
  rm -f "$ts_dir/pr-existe"
  ts_ci_env+=(DEVKIT_CI_TIMEOUT=2)
  ts_ci "tope con pendientes" pending
  ts_bloqueada "tope con pendientes" 'seguían pendientes los checks: pruebas'
  check "task-submit (tope con pendientes): dice qué tope usó" 1 \
    "$(printf '%s' "$ts_out" | grep -c 'con un tope de 2 s')"

  # Sin ningún check: `skipping` no sirve, hace falta la lista vacía.
  rm -f "$ts_dir/pr-existe"
  ts_ci_env=("${ts_ci_previo[@]}" DEVKIT_CI_GRACIA=2)
  ts_checks_vacios=1
  ts_ci "tope sin checks" pass
  ts_checks_vacios=""
  ts_bloqueada "tope sin checks" 'CI no corrió .*no tiene ningún check tras 2s'
  check "task-submit (tope sin checks): el motivo dice dónde mirar" 1 \
    "$(grep -c 'un conflicto con main .*Actions caído o el workflow deshabilitado' "$ts_dir/comentar-llamadas")"

  # El tope nunca supera lo que queda de la llamada: 64 s menos el margen de 60.
  rm -f "$ts_dir/pr-existe"
  ts_ci_env=("${ts_ci_previo[@]}" DEVKIT_CI_TIMEOUT=1200 DEVKIT_SUBMIT_PRESUPUESTO=64)
  ts_ci "tope acotado por la llamada" pending
  check "task-submit (tope acotado): usa lo que queda, no DEVKIT_CI_TIMEOUT" 1 \
    "$(printf '%s' "$ts_out" | grep -cE 'con un tope de [1-4] s')"
  ts_bloqueada "tope acotado" 'seguían pendientes los checks: pruebas'

  # El corte externo mata la espera antes de que imprima nada: el motivo no
  # puede afirmar que CI no corrió.
  rm -f "$ts_dir/pr-existe"
  ts_ci_env=("${ts_ci_previo[@]}" DEVKIT_CI_TIMEOUT=2 DEVKIT_SUBMIT_CORTE=1 FAKE_CHECKS_COLGADO=1)
  ts_ci "corte externo" pass
  ts_bloqueada "corte externo" 'se cortó sin respuesta de GitHub y no se sabe el estado de los checks'
  check "task-submit (corte externo): no afirma que CI no corrió" 0 \
    "$(grep -c 'CI no corrió' "$ts_dir/comentar-llamadas")"

  rm -f "$ts_dir/pr-existe"
  ts_ci_env=("${ts_ci_previo[@]}" DEVKIT_SUBMIT_PRESUPUESTO=60)
  ts_ci "sin tiempo para esperar" pass
  ts_bloqueada "sin tiempo" 'no quedó tiempo para esperar a CI'
  check "task-submit (sin tiempo): no consulta los checks" 0 \
    "$(grep -c '^pr checks' "$ts_dir/llamadas-gh")"

  # El presupuesto sale del mismo número que el corte de la herramienta Bash.
  check "task-submit: el presupuesto por defecto es BASH_MAX_TIMEOUT_MS" \
    "$(jq -r '.env.BASH_MAX_TIMEOUT_MS | tonumber / 1000' "$HERE/../agents/settings.json")" \
    "$(sed -n 's/.*DEVKIT_SUBMIT_PRESUPUESTO:-\([0-9]*\)}.*/\1/p' "$HERE/task-submit.sh")"
  unset -f ts_ci ts_bloqueos ts_bloqueada
  rm -rf "$ts_dir"

  # --- hook-post-edit.sh (DEVKIT-91) -----------------------------------------
  local hpe_dir
  hpe_dir=$(mktemp -d)
  # ruff ya no viene en la imagen (DEVKIT-447): un doble de ruff hace de la
  # herramienta que el proyecto instalaría; sin ella, un .py no dice nada.
  printf '#!/bin/sh\n[ "$1" = check ] && echo "F821 Undefined name undefined_name"\nexit 0\n' >"$hpe_dir/ruff-doble"
  chmod +x "$hpe_dir/ruff-doble"
  printf 'def f():\n    return undefined_name\n' >"$hpe_dir/malo.py"
  check "hook-post-edit: .py con aviso que ruff no puede arreglar solo" 1 \
    "$(jq -nc --arg f "$hpe_dir/malo.py" '{tool_input:{file_path:$f}}' \
       | DEVKIT_RUFF_BIN="$hpe_dir/ruff-doble" bash "$HERE/hook-post-edit.sh" | grep -c 'F821')"
  check "hook-post-edit: sin ruff instalado, un .py no dice nada" "" \
    "$(jq -nc --arg f "$hpe_dir/malo.py" '{tool_input:{file_path:$f}}' \
       | DEVKIT_RUFF_BIN="$hpe_dir/no-existe" bash "$HERE/hook-post-edit.sh")"
  printf '#!/usr/bin/env bash\necho hola\n' >"$hpe_dir/bueno.sh"
  check "hook-post-edit: .sh válido no dice nada" "" \
    "$(jq -nc --arg f "$hpe_dir/bueno.sh" '{tool_input:{file_path:$f}}' | bash "$HERE/hook-post-edit.sh")"
  printf 'if [ true ]; then echo hola\n' >"$hpe_dir/malo.sh"
  check "hook-post-edit: .sh con error de sintaxis lo devuelve" 1 \
    "$(jq -nc --arg f "$hpe_dir/malo.sh" '{tool_input:{file_path:$f}}' \
       | bash "$HERE/hook-post-edit.sh" | grep -c 'syntax error')"
  printf 'hola\n' >"$hpe_dir/nota.md"
  check "hook-post-edit: cualquier otra extensión, nada" "" \
    "$(jq -nc --arg f "$hpe_dir/nota.md" '{tool_input:{file_path:$f}}' | bash "$HERE/hook-post-edit.sh")"
  check "hook-post-edit: nunca sale distinto de 0 (informa, no bloquea)" 0 \
    "$(jq -nc --arg f "$hpe_dir/malo.sh" '{tool_input:{file_path:$f}}' | bash "$HERE/hook-post-edit.sh" >/dev/null; echo $?)"
  rm -rf "$hpe_dir"

  # --- hook-stop.sh (DEVKIT-91) -----------------------------------------------
  local hs_dir
  hs_dir=$(mktemp -d)
  git init -q --bare "$hs_dir/origin.git"
  git init -q "$hs_dir/ws"
  git -C "$hs_dir/ws" config user.email test@example.com
  git -C "$hs_dir/ws" config user.name test
  git -C "$hs_dir/ws" remote add origin "$hs_dir/origin.git"
  git -C "$hs_dir/ws" commit -q --allow-empty -m init --no-gpg-sign
  git -C "$hs_dir/ws" branch -q -m main
  git -C "$hs_dir/ws" push -q -u origin main
  git -C "$hs_dir/ws" switch -q -c feat/DEVKIT-9302-probar-hook-stop
  mkdir -p "$hs_dir/run"
  # Doble de gh: los PR mergeados de la rama salen de mergeados.json. Lo usa
  # todo caso con la rama ausente en origin, para no llegar al gh real.
  printf '[]' >"$hs_dir/mergeados.json"
  cat >"$hs_dir/gh" <<FIN
#!/usr/bin/env bash
[ "\$*" = "pr list --head feat/DEVKIT-9302-probar-hook-stop --state merged --json headRefOid" ] || exit 1
cat "$hs_dir/mergeados.json"
FIN
  chmod +x "$hs_dir/gh"

  check "hook-stop: fuera de task-start/task-fix, no hace nada" "" \
    "$(echo '{}' | DEVKIT_SKILL=pr-review DEVKIT_WS="$hs_dir/ws" DEVKIT_RUN_DIR="$hs_dir/run" bash "$HERE/hook-stop.sh")"
  # DEVKIT-644: sesión lanzada para DEVKIT-9301 con el workspace en la rama de
  # la 9302. En cada estado que haría bloquear, la salida va vacía: ninguna
  # orden sobre la rama ajena, aunque nombrara la card correcta.
  hs_ajena() {  # hs_ajena <skill> <estado>
    check "hook-stop: rama de otra card ($2, $1), no ordena nada" "" \
      "$(echo '{}' | DEVKIT_CLAVE=DEVKIT-9301 DEVKIT_SKILL="$1" DEVKIT_GH_BIN="$hs_dir/gh" DEVKIT_WS="$hs_dir/ws" \
         DEVKIT_RUN_DIR="$(mktemp -d -p "$hs_dir")" DEVKIT_NOTION_BIN="$hs_dir/notion-en-progreso" bash "$HERE/hook-stop.sh")"
  }
  hs_ajena task-start "rama sin subir"
  hs_ajena task-fix "rama sin subir"
  check "hook-stop: Clave del lanzamiento igual a la de la rama, bloquea" 'block' \
    "$(echo '{}' | DEVKIT_CLAVE=DEVKIT-9302 DEVKIT_SKILL=task-fix DEVKIT_STOP_ID=644 DEVKIT_GH_BIN="$hs_dir/gh" DEVKIT_WS="$hs_dir/ws" DEVKIT_RUN_DIR="$hs_dir/run" bash "$HERE/hook-stop.sh" | jq -r .decision)"
  # DEVKIT_STOP_ID fija el mismo id de contador en las tres llamadas: cada una
  # corre en su propio subshell de pipeline (un $PPID distinto), y el conteo
  # de "misma sesión" que se prueba aquí depende de compartirlo.
  check "hook-stop: rama sin push, bloquea con la instrucción concreta" true \
    "$(echo '{}' | DEVKIT_SKILL=task-start DEVKIT_STOP_ID=9302 DEVKIT_GH_BIN="$hs_dir/gh" DEVKIT_WS="$hs_dir/ws" DEVKIT_RUN_DIR="$hs_dir/run" bash "$HERE/hook-stop.sh" \
       | jq -r '.decision == "block" and (.reason | contains("task-submit.sh")) and (.reason | contains("timeout: 2100000"))')"
  check "hook-stop: segundo bloqueo seguido, todavía bloquea" 'block' \
    "$(echo '{}' | DEVKIT_SKILL=task-start DEVKIT_STOP_ID=9302 DEVKIT_GH_BIN="$hs_dir/gh" DEVKIT_WS="$hs_dir/ws" DEVKIT_RUN_DIR="$hs_dir/run" bash "$HERE/hook-stop.sh" | jq -r .decision)"
  check "hook-stop: tercer intento, ya no bloquea (tope de dos por sesión)" "" \
    "$(echo '{}' | DEVKIT_SKILL=task-start DEVKIT_STOP_ID=9302 DEVKIT_GH_BIN="$hs_dir/gh" DEVKIT_WS="$hs_dir/ws" DEVKIT_RUN_DIR="$hs_dir/run" bash "$HERE/hook-stop.sh")"

  # DEVKIT-483: rama ausente en origin porque ya se mergeó y GitHub la borró.
  local hs_merged
  git -C "$hs_dir/ws" commit -q --allow-empty -m "trabajo de la card" --no-gpg-sign
  hs_merged=$(git -C "$hs_dir/ws" rev-parse HEAD)
  printf '[{"headRefOid":"%s"}]' "$hs_merged" >"$hs_dir/mergeados.json"
  check "hook-stop: rama ausente en origin y PR mergeado con head igual al HEAD, no bloquea" "" \
    "$(echo '{}' | DEVKIT_SKILL=task-fix DEVKIT_STOP_ID=483a DEVKIT_GH_BIN="$hs_dir/gh" DEVKIT_WS="$hs_dir/ws" DEVKIT_RUN_DIR="$hs_dir/run" bash "$HERE/hook-stop.sh")"
  printf '[]' >"$hs_dir/mergeados.json"
  check "hook-stop: rama ausente en origin y sin PR mergeado, bloquea" 'block' \
    "$(echo '{}' | DEVKIT_SKILL=task-fix DEVKIT_STOP_ID=483b DEVKIT_GH_BIN="$hs_dir/gh" DEVKIT_WS="$hs_dir/ws" DEVKIT_RUN_DIR="$hs_dir/run" bash "$HERE/hook-stop.sh" | jq -r .decision)"
  printf '[{"headRefOid":"%s"}]' "$hs_merged" >"$hs_dir/mergeados.json"
  git -C "$hs_dir/ws" commit -q --allow-empty -m "commit posterior al merge" --no-gpg-sign
  check "hook-stop: commits locales posteriores al head mergeado, bloquea" 'block' \
    "$(echo '{}' | DEVKIT_SKILL=task-fix DEVKIT_STOP_ID=483c DEVKIT_GH_BIN="$hs_dir/gh" DEVKIT_WS="$hs_dir/ws" DEVKIT_RUN_DIR="$hs_dir/run" bash "$HERE/hook-stop.sh" | jq -r .decision)"
  printf '[]' >"$hs_dir/mergeados.json"

  git -C "$hs_dir/ws" push -q -u origin feat/DEVKIT-9302-probar-hook-stop
  cat >"$hs_dir/notion-en-progreso" <<'FIN'
#!/usr/bin/env bash
[ "$1" = card ] && printf '{"id":"card-1","estado":"En progreso","pr":""}'
FIN
  chmod +x "$hs_dir/notion-en-progreso"
  mkdir -p "$hs_dir/run2"
  check "hook-stop: rama subida pero card En progreso sin PR, bloquea" 'block' \
    "$(echo '{}' | DEVKIT_SKILL=task-fix DEVKIT_WS="$hs_dir/ws" DEVKIT_RUN_DIR="$hs_dir/run2" \
       DEVKIT_NOTION_BIN="$hs_dir/notion-en-progreso" bash "$HERE/hook-stop.sh" | jq -r .decision)"
  hs_ajena task-fix "card En progreso sin PR"

  cat >"$hs_dir/notion-con-pr" <<'FIN'
#!/usr/bin/env bash
[ "$1" = card ] && printf '{"id":"card-1","estado":"En progreso","pr":"https://github.com/o/r/pull/1"}'
FIN
  chmod +x "$hs_dir/notion-con-pr"
  mkdir -p "$hs_dir/run3"
  check "hook-stop: rama subida y card con PR, no bloquea" "" \
    "$(echo '{}' | DEVKIT_SKILL=task-fix DEVKIT_WS="$hs_dir/ws" DEVKIT_RUN_DIR="$hs_dir/run3" \
       DEVKIT_NOTION_BIN="$hs_dir/notion-con-pr" bash "$HERE/hook-stop.sh")"

  echo "cambio sin commitear" >>"$hs_dir/ws/algo.txt"
  mkdir -p "$hs_dir/run4"
  check "hook-stop: en task-fix, la instrucción es comitear y pushear (no task-submit.sh)" true \
    "$(echo '{}' | DEVKIT_SKILL=task-fix DEVKIT_WS="$hs_dir/ws" DEVKIT_RUN_DIR="$hs_dir/run4" bash "$HERE/hook-stop.sh" \
       | jq -r '(.reason | contains("git push origin")) and ((.reason | contains("task-submit.sh")) | not)')"
  hs_ajena task-fix "cambios sin commitear"
  rm -f "$hs_dir/ws/algo.txt"

  git -C "$hs_dir/ws" commit -q --allow-empty -m "commit local sin subir" --no-gpg-sign
  mkdir -p "$hs_dir/run5"
  check "hook-stop: commit local sin subir a origin, bloquea nombrando el motivo" true \
    "$(echo '{}' | DEVKIT_SKILL=task-fix DEVKIT_WS="$hs_dir/ws" DEVKIT_RUN_DIR="$hs_dir/run5" bash "$HERE/hook-stop.sh" \
       | jq -r '.decision == "block" and (.reason | contains("commits sin subir"))')"
  hs_ajena task-fix "commit sin subir"

  # H8: session_id del JSON arma la clave del contador en vez de $PPID, que
  # cambia en cada llamada porque cada una corre en su propio subshell de
  # pipeline (mismo problema que si el hook corriera vía `sh -c` sin `exec`).
  # Sin DEVKIT_STOP_ID de por medio, solo compartir "sess-abc" debe bastar
  # para que el tope de dos por sesión se cumpla.
  mkdir -p "$hs_dir/run6"
  check "hook-stop: session_id arma el contador (primera llamada, \$PPID distinto)" 1 \
    "$(echo '{"session_id":"sess-abc"}' | DEVKIT_SKILL=task-fix DEVKIT_WS="$hs_dir/ws" DEVKIT_RUN_DIR="$hs_dir/run6" bash "$HERE/hook-stop.sh" >/dev/null
       cat "$hs_dir/run6/stop-sess-abc" 2>/dev/null)"
  check "hook-stop: segunda llamada en otro \$PPID, mismo session_id, sigue el contador" 2 \
    "$(echo '{"session_id":"sess-abc"}' | DEVKIT_SKILL=task-fix DEVKIT_WS="$hs_dir/ws" DEVKIT_RUN_DIR="$hs_dir/run6" bash "$HERE/hook-stop.sh" >/dev/null
       cat "$hs_dir/run6/stop-sess-abc" 2>/dev/null)"
  check "hook-stop: tercera llamada con el mismo session_id, tope alcanzado, ya no bloquea" "" \
    "$(echo '{"session_id":"sess-abc"}' | DEVKIT_SKILL=task-fix DEVKIT_WS="$hs_dir/ws" DEVKIT_RUN_DIR="$hs_dir/run6" bash "$HERE/hook-stop.sh")"

  # H8: `stop_hook_active` en true evita reiniciar la cuenta desde cero
  # cuando el contador de esta clave todavía no existe.
  mkdir -p "$hs_dir/run7"
  check "hook-stop: stop_hook_active=true sin contador previo, cuenta como segundo bloqueo" 2 \
    "$(echo '{"session_id":"sess-def","stop_hook_active":true}' | DEVKIT_SKILL=task-fix DEVKIT_WS="$hs_dir/ws" DEVKIT_RUN_DIR="$hs_dir/run7" bash "$HERE/hook-stop.sh" >/dev/null
       cat "$hs_dir/run7/stop-sess-def" 2>/dev/null)"
  check "hook-stop: con stop_hook_active=true, la siguiente llamada ya no bloquea (tope de dos)" "" \
    "$(echo '{"session_id":"sess-def"}' | DEVKIT_SKILL=task-fix DEVKIT_WS="$hs_dir/ws" DEVKIT_RUN_DIR="$hs_dir/run7" bash "$HERE/hook-stop.sh")"
  rm -rf "$hs_dir"

  # DEVKIT-268: `--declarar` delega en declarar.sh, que prueba con git real
  # sobre un origin local y un doble de gh la suma sin duplicar, la clave
  # nueva, el título y la rama con -0, `--auto --squash`, los valores
  # inválidos, el PR -0 previo y que el workspace no cambia. Aquí solo se
  # comprueba que esa autoprueba pasa entera y que el despacho llega a ella.
  local decl_salida decl_rc
  decl_salida=$(bash "$HERE/declarar.sh" --test 2>&1); decl_rc=$?
  check "declarar.sh --test: sale 0" 0 "$decl_rc"
  check "declarar.sh --test: ningún caso FAIL" 0 "$(printf '%s\n' "$decl_salida" | grep -c '^FAIL')"
  check "declarar.sh --test: corrió los casos" 1 "$([ "$(printf '%s\n' "$decl_salida" | grep -c '^ok')" -ge 30 ] && echo 1 || echo 0)"
  bash "$HERE/devkit-run.sh" --declarar repos foo >/dev/null 2>&1
  check "--declarar despacha a declarar.sh (clave desconocida: 64)" 64 "$?"

  # DEVKIT-638: primero la función que decide, con un directorio sucio y otro
  # vacío (en subshell: su FAIL es el resultado esperado y no marca la suite).
  mkdir -p "$tmp/sucio" "$tmp/limpio"
  echo "una línea" >"$tmp/sucio/watch.log"
  local sucio
  sucio=$(fail=0; check_aislamiento "$tmp/sucio"; echo "fail=$fail")
  check "aislamiento: con un watch.log, falla y nombra el archivo" 1 \
    "$(printf '%s\n' "$sucio" | grep -c '^FAIL .*aislamiento.* obtenido watch\.log$')"
  check "aislamiento: con un watch.log, marca la suite en falla" "fail=1" "${sucio##*$'\n'}"
  check "aislamiento: sobre un directorio vacío pasa" "fail=0" \
    "$(fail=0; check_aislamiento "$tmp/limpio" >/dev/null; echo "fail=$fail")"

  # Y al final, lo que quedó en el centinela. `nota ` llega al log de CI.
  local restos
  restos=$(restos_de "$centinela")
  printf 'nota aislamiento: %s\n' "${restos:-el centinela quedó vacío}"
  check_aislamiento "$centinela"

  rm -rf "$ps_dir"
  return $fail
}

case "${1:-}" in
  --rol)
    model_effort_of "${2:-}"
    exit 0
    ;;
  --sync)
    # Un `watch.sh` anterior a DEVKIT-55, todavía vivo tras el merge hasta el
    # próximo `devkit recreate`, sigue pidiendo "/task-close <Clave> <URL>" y
    # "/task-block <Clave> <motivo>" como skills. Esas skills ya no existen:
    # se atienden con los scripts bash, para que el cambio de versión no deje
    # cards sin cerrar ni un `claude -p` improvisando un paso que no conoce.
    case "${2:-}" in
      /task-close\ *|/task-block\ *)
        read -r sync_skill sync_clave sync_resto <<<"${2#/}"
        if [ "$sync_skill" = task-block ]; then
          "$TASK_BLOCK_BIN" "$sync_clave" "$sync_resto"
        else
          # shellcheck disable=SC2086  # la URL del PR es una sola palabra
          "$TASK_CLOSE_BIN" "$sync_clave" $sync_resto
        fi
        exit $?
        ;;
    esac
    read -r modelo esfuerzo _ _ < <(model_effort_of "${2:-}" "${DEVKIT_RONDA:-}")
    [ -z "${DEVKIT_MODELO_FORZADO:-}" ] || modelo=$DEVKIT_MODELO_FORZADO
    modelo_valido "${modelo:-}" "${2:-}" || exit 65
    run_claude "${2:-}" "$modelo" "$esfuerzo"
    exit $?
    ;;
  --resumen)
    resumen "${2:-}" "${3:-}" "${4:-}" "${5:-}" "${6:-}"
    exit 0
    ;;
  --guardar-transcripcion)
    # --guardar-transcripcion <logf> <destino>: lo llama watch.sh tras su
    # propio `--sync` (DEVKIT-102, H2), que redirige la salida de `claude -p`
    # a un log que solo watch.sh conoce; `--worker` (más abajo) llama a
    # `guardar_transcripcion` directo, porque ya tiene `$logf` a mano.
    guardar_transcripcion "${2:-}" "${3:-}"
    exit 0
    ;;
  --worker)
    # --worker <prompt> <log> <modelo> <esfuerzo> <presupuesto> [manual] [ronda]: ya
    # corre dentro de un proceso desacoplado (nohup); toma el mismo candado
    # que `run_skill` antes de tocar /workspace, ejecuta y al terminar deja
    # el resumen en watch.log, igual que el bucle. `manual` (cualquier valor
    # no vacío) marca que `--modelo`/`--esfuerzo` anularon el rol resuelto.
    # Las alarmas de skill lenta, error y pregunta abierta son las mismas de
    # `run_skill` en watch.sh (DEVKIT-46/DEVKIT-50): un lanzamiento manual o
    # desde task-close/epic-plan no corre por el bucle, así que las repite
    # aquí en vez de perderlas. El tope duro de tiempo (DEVKIT-185) también:
    # a los SKILL_KILL segundos, `watch_long_running` mata el árbol igual que
    # en el bucle, y este `--worker` comenta en la card y reintenta una vez;
    # al segundo corte la bloquea (DEVKIT-380).
    cd "$WS" 2>/dev/null || exit 1
    mkdir -p "$RUN_DIR"
    prompt=${2:-} logf=${3:-} modelo=${4:-} esfuerzo=${5:-} presupuesto=${6:-} manual=${7:-} ronda=${8:--}
    # El intento tras el tope de tiempo es de este worker, no de sus hijos:
    # exportado, las autopruebas que corra la skill se creerían en el segundo
    # intento y darían fallas falsas (DEVKIT-380).
    intento_tope=${DEVKIT_TOPE_INTENTO:-1}
    unset DEVKIT_TOPE_INTENTO
    modelo_valido "$modelo" "$prompt" || exit 65
    exec 9>"$LOCK"
    if ! flock -n 9; then
      printf '%s devkit-run "%s" espera: otra skill ocupa el workspace\n' "$(date +%FT%T%:z)" "$prompt" >> "$WATCH_LOG"
      flock 9
    fi
    # Guarda de modo (DEVKIT-137, H7 de la revisión sobre el PR #103): el
    # `--worker` puede haber nacido (con `setsid`) antes de que el modo pasara
    # a alto, y quedarse esperando el candado con otra skill corriendo. Sin
    # esta comprobación, al fin tomar el candado seguía adelante y corría
    # `claude -p` en pleno alto; `vigilar_alto_once` lo mataba segundos
    # después y bloqueaba su card -un lanzamiento y un bloqueo que alto debía
    # evitar, no limpiar después-. Misma forma que el corte de task-begin.sh
    # de más abajo, para que `confirmar_arranque` lo lea como un cierre
    # limpio.
    if [ "$(modo_actual)" = alto ]; then
      linea_fin=$(printf '%s devkit-run "%s" %s [%s]: %s' "$(date +%FT%T%:z)" "$(prompt_en_linea "$prompt")" terminado \
        "$(basename "$logf" .log)" "no lanzó: modo alto")
      printf '%s\n' "$linea_fin" >> "$WATCH_LOG"
      costos_log "$linea_fin"
      printf 'modo alto\n' > "$logf" 2>/dev/null
      flock -u 9
      exec 9>&-
      exit 76
    fi
    # task-begin.sh (DEVKIT-90, H1+H2 del informe sobre el PR #64): corre acá,
    # ya con el candado tomado, para que `--otros-agentes` no confunda a un
    # task-start que solo esperaba este mismo candado con un conflicto real.
    # `prompt` sigue corto en el resto de esta función -logs, alarmas,
    # `task_start_sin_entregar`, `forzar_task_block`-; solo `prompt_pleno`,
    # con el volcado de la card bajo `## Card`, llega a `run_claude`.
    prompt_pleno="$prompt"
    estado_previo=""
    if [ "$(printf '%s' "$prompt" | sed -nE 's#^/([a-zA-Z-]+).*#\1#p')" = task-start ]; then
      clave=$(printf '%s' "$prompt" | grep -oE '[A-Z][A-Z0-9]+-[0-9]+' | head -1)
      begin_err=$(mktemp)
      previo_file=$(mktemp)
      card_md=$(DEVKIT_ESTADO_PREVIO_FILE="$previo_file" "$TASK_BEGIN_BIN" "$clave" 2>"$begin_err")
      begin_rc=$?
      estado_previo=$(cat "$previo_file" 2>/dev/null)
      rm -f "$previo_file"
      begin_motivo=$(tail -1 "$begin_err" 2>/dev/null)
      rm -f "$begin_err"
      if [ "$begin_rc" -ne 0 ]; then
        task_begin_fallo "$prompt" "$clave" "$begin_motivo"
        # Misma forma que el cierre normal de más abajo ("terminado [<id>]:"),
        # para que `confirmar_arranque` en el lanzador -que ya imprimió
        # "lanzado" y espera este worker- lo lea como un cierre limpio y no
        # como un worker que murió sin terminar (una ALARMA de más sobre un
        # "no lanza" que task_begin_fallo ya registró).
        linea_fin=$(printf '%s devkit-run "%s" %s [%s]: %s' "$(date +%FT%T%:z)" "$(prompt_en_linea "$prompt")" terminado \
          "$(basename "$logf" .log)" "no lanzó: ${begin_motivo:-task-begin.sh no dejó lista la card}")
        printf '%s\n' "$linea_fin" >> "$WATCH_LOG"
        costos_log "$linea_fin"
        # H8 del informe sobre el PR #64 (esta card): sin este archivo, el
        # `while [ -e "$RUN_DIR/$skill-$n.log" ]` del lanzador no ve ocupado
        # este número y el siguiente task-start real lo reutiliza, con lo que
        # `--costos` empareja su cierre con esta "lanzando" huérfana y duplica
        # el costo.
        printf '%s\n' "${begin_motivo:-task-begin.sh no dejó lista la card}" > "$logf" 2>/dev/null
        flock -u 9
        exec 9>&-
        exit 71
      fi
      prompt_pleno="$prompt

## Card
$card_md"
    fi
    # El candado queda tomado durante todo el `claude -p`: task-block.sh lo
    # sabe por DEVKIT_LOCK_HELD y guarda el wip sin volver a pedirlo.
    DEVKIT_LOCK_HELD=1 run_claude "$prompt_pleno" "$modelo" "$esfuerzo" >"$logf" 2>&1 &
    skill_pid=$!
    # EN_CURSO (DEVKIT-137, H2): mismo formato de tres campos que escribe
    # `run_skill` en watch.sh, para que `vigilar_alto_once` mate este
    # `--worker` en modo alto igual que mata lo que lanza el bucle.
    clave_en_curso=$(printf '%s' "$prompt" | grep -oE '[A-Z][A-Z0-9]+-[0-9]+' | head -1)
    printf '%s\t%s\t%s\n' "$(basename "$logf" .log)" "${clave_en_curso:--}" "$skill_pid" > "$EN_CURSO" 2>/dev/null
    # DEVKIT-185: archivo de marca del tope duro de tiempo, junto al resto de
    # $RUN_DIR. `watch_long_running` lo escribe justo antes de matar el árbol,
    # así que ya existe cuando `wait` de abajo vuelve a soltar el control acá
    # -sin ninguna carrera con el momento en que el proceso muere-.
    matada_file="$RUN_DIR/$(basename "$logf" .log).matada"
    rm -f "$matada_file"
    watch_long_running "$prompt" "$skill_pid" "$matada_file" &
    watcher_pid=$!
    wait "$skill_pid"
    rc=$?
    rm -f "$EN_CURSO"
    # DEVKIT-185: si el corte fue el tope de tiempo, matarlo también es una
    # carrera que puede cortarle a `watch_long_running` su propia ALARMA a
    # medias (mismo trato que `run_skill` en watch.sh); alcanza con esperarlo.
    if [ -f "$matada_file" ]; then
      wait "$watcher_pid" 2>/dev/null
    else
      kill "$watcher_pid" 2>/dev/null; wait "$watcher_pid" 2>/dev/null
    fi
    flock -u 9
    exec 9>&-
    matada_min=""
    if [ -f "$matada_file" ]; then
      matada_min=$(( $(cat "$matada_file" 2>/dev/null || echo 0) / 60 ))
      rm -f "$matada_file"
    fi
    # rc=3 (DEVKIT-93, "nada que revisar") corta antes de cualquier `claude
    # -p` real: no hay session_id que buscar. Cubre task-start, task-close,
    # epic-plan y `devkit-run <skill> <Clave>` manual (DEVKIT-102, H2): antes
    # solo watch.sh dejaba transcripción.
    [ "$rc" -eq 3 ] || guardar_transcripcion "$logf" "$RUN_DIR/$(basename "$logf" .log)-transcript.jsonl"
    sesion_caducada=""
    if [ "$rc" -ne 3 ] && [ -z "$matada_min" ]; then
      if atender_sesion_caducada "$prompt" "$logf" "$estado_previo"; then
        sesion_caducada=1
        [ "$rc" -ne 0 ] || rc=1
      elif [ "$rc" -eq 0 ]; then
        sesion_recuperada
      fi
    fi
    estado=terminado
    if [ "$rc" -eq 3 ]; then
      # DEVKIT-93: review-prep.sh dijo que no había nada que revisar; el
      # log trae su motivo en texto plano, no JSON. Con el prefijo "no
      # lanzó: ", `confirmar_arranque` lo reconoce igual que el corte de
      # task-begin.sh y no lo trata como un worker muerto.
      resumen_txt="no lanzó: $(tr '\n' ' ' < "$logf" 2>/dev/null | sed -E 's/[[:space:]]+$//')"
    elif [ -n "$matada_min" ]; then
      # DEVKIT-185: el log del `claude -p` matado a medias puede venir vacío o
      # a medio escribir; `resumen` no tiene nada confiable que parsear, así
      # que el resumen es el propio corte, con la misma cuña "tope de tiempo"
      # que `estado_filas` busca para la columna DETALLE.
      estado="falló (rc=$rc)"
      resumen_txt="tope de tiempo, matada a los $matada_min min; ver $logf"
    else
      [ $rc -eq 0 ] || estado="falló (rc=$rc)"
      resumen_txt="$(resumen "$logf" "$modelo" "$esfuerzo" "$presupuesto" "$ronda")"
      [ -z "$sesion_caducada" ] || resumen_txt="$SESION_AVISO; $resumen_txt"
    fi
    [ -z "$manual" ] || resumen_txt="$resumen_txt (anulación manual)"
    # `[<id>]` une el resumen con su línea "lanzando" para `--estado`: dos
    # lanzamientos del mismo prompt solo se distinguen por el log.
    linea_fin=$(printf '%s devkit-run "%s" %s [%s]: %s' "$(date +%FT%T%:z)" "$(prompt_en_linea "$prompt")" "$estado" \
      "$(basename "$logf" .log)" "$resumen_txt")
    printf '%s\n' "$linea_fin" >> "$WATCH_LOG"
    costos_log "$linea_fin"
    turnos_reales=$(tail -1 "$logf" 2>/dev/null | jq -r '.num_turns // empty' 2>/dev/null)
    if [ -n "$presupuesto" ] && [ "$presupuesto" != - ] && [ -n "$turnos_reales" ] \
       && [ "$turnos_reales" -gt "$presupuesto" ] 2>/dev/null; then
      # DEVKIT-105: presupuesto excedido nunca bloquea la card, es una meta
      # de optimización, no un límite (ver el comentario sobre
      # `avisar_presupuesto_excedido`, arriba).
      avisar_presupuesto_excedido "$prompt" "$logf" "$presupuesto" "$turnos_reales"
    fi
    if [ $rc -eq 0 ]; then
      resultado=$(tail -1 "$logf" 2>/dev/null | jq -r '.result // ""' 2>/dev/null)
      if pregunta_abierta "$resultado"; then
        forzar_task_block "$prompt" "$logf" \
          "terminó con una pregunta abierta en vez de un estado observable (barrera mecánica de DEVKIT-50 sobre DEVKIT-44)" \
          "ALARMA: terminó con una pregunta abierta en vez de un estado observable"
      elif notion_denegado "$logf"; then
        # La sonda de arriba vio Notion conectado, pero la CLI negó una
        # herramienta de Notion (DEVKIT-65): mismo remedio que la pregunta
        # abierta, la card queda sin resolver y necesita al humano. H11: con
        # su propio motivo, para que el humano no busque una pregunta que no
        # existe.
        forzar_task_block "$prompt" "$logf" \
          "terminó sin acceso a Notion pese a que \`claude mcp list\` la vio conectada (DEVKIT-65)" \
          "ALARMA: terminó sin acceso a Notion (permission_denials)"
      elif result_sin_notion "$logf"; then
        # H13 de pr-review: el texto solo avisa; el humano mira el resultado.
        printf '%s devkit-run "%s" ALARMA: el resultado describe falta de acceso a Notion (ver resultado)\n' \
          "$(date +%FT%T%:z)" "$prompt" >> "$WATCH_LOG"
      fi
      # Respaldo de DEVKIT-77: ninguna barrera de arriba se disparó, pero eso
      # no prueba que `task-start` haya entregado. DEVKIT-63 dejó una rama
      # vacía, sin comentar el plan y sin PR, con la card `En progreso` y sin
      # bloquear -un corte silencioso que el humano descubrió por `--estado`
      # mostrando "terminó". Solo aplica a `task-start`: `task-fix`,
      # `task-submit` y `task-document` actúan sobre una card que ya tiene PR
      # o no le cambian el Estado.
      clave=$(printf '%s' "$prompt" | grep -oE '[A-Z][A-Z0-9]+-[0-9]+' | head -1)
      if task_start_sin_entregar "$prompt" "$clave"; then
        printf '%s devkit-run "%s" ALARMA: terminó sin entregar ni bloquear (%s): card sigue En progreso, sin PR ni bloqueo\n' \
          "$(date +%FT%T%:z)" "$prompt" "$clave" >> "$WATCH_LOG"
      fi
    elif [ "$rc" -eq 3 ]; then
      : # DEVKIT-93: nada que revisar; no es un error, sin ALARMA.
    elif [ -n "$sesion_caducada" ]; then
      : # DEVKIT-388: `atender_sesion_caducada` ya dejó la ALARMA y la card.
    elif [ -n "$matada_min" ]; then
      # DEVKIT-185: `watch_long_running` ya dejó su propia ALARMA en el
      # momento del corte, y `linea_fin` de arriba ya trae "tope de tiempo"
      # en $resumen_txt -sin repetir una segunda ALARMA de error-. Acá solo
      # decide el destino de la card: un reintento y, si también muere,
      # Bloqueada (DEVKIT-380).
      avisar_skill_matada "$prompt" "$logf" "$matada_min" "$clave_en_curso" "$intento_tope"
      if [ "$intento_tope" -lt 2 ] && [ "$(modo_actual)" != alto ]; then
        relanzar_worker "$prompt" "$modelo" "$esfuerzo" "$presupuesto" "$manual" "$ronda"
      fi
    elif [ "$(modo_actual)" = alto ]; then
      : # H7 de pr-review en el PR #135: `vigilar_alto_once` (watch.sh) mata
        # este `--worker` por su propio EN_CURSO y ya bloquea la card con
        # "alto del humano", en un proceso aparte. Sin esta guarda, el `wait`
        # de arriba vuelve con el rc de ese SIGTERM/SIGKILL apenas muere el
        # pid y corre en carrera con ese bloqueo: si gana este `forzar_task_
        # block`, pisa el motivo real ("alto del humano") con uno genérico
        # ("terminó con error (rc=143)..."), y `task-block.sh` -idempotente-
        # descarta el segundo bloqueo. Mismo trato que `run_skill` en
        # watch.sh:924.
    elif [ "$rc" -ne 67 ]; then
      # rc=67 (sin Notion conectada) ya dejó su propia alarma en
      # `alarma_sin_notion`, dentro de `run_claude`; repetirla aquí es una
      # segunda alarma por el mismo evento (H5 de pr-review, DEVKIT-65).
      #
      # H4 de pr-review en el PR #135: hasta acá, este corte solo dejaba la
      # ALARMA en watch.log, sin tocar la card -un `task-start` lanzado por
      # el bucle vía `cola.sh`, o un `pr-review`/`task-fix` a mano, podía
      # morir así y quedar flotando (En progreso o Revisión automática) sin
      # PR ni bloqueo, mudo salvo por el log-. Mismo remedio que
      # `--skill-crash` sobre el camino `--sync` (DEVKIT-247): forzar el
      # bloqueo con `forzar_task_block`, que ya deja su propia ALARMA con el
      # Estado real de la card antes de bloquear, así que no hace falta
      # duplicarla aparte.
      #
      # H8 de pr-review en el PR #135: el motivo usa `ultima_linea_log`, no
      # `$resumen_txt` -mismo texto que arma `--skill-crash`-, para no perder
      # el detalle real de un log que ni siquiera llegó a JSON (el caso de
      # origen, "Argument list too long"); `resumen()` cae a `cut -c1-160` en
      # ese caso (H6, corte por bytes). La ALARMA agrega "; ver $logf", que
      # el aviso de más arriba traía antes de reusar `forzar_task_block`.
      forzar_task_block "$prompt" "$logf" \
        "terminó con error (rc=$rc); última línea del log: $(ultima_linea_log "$logf")" \
        "ALARMA: terminó con error (rc=$rc): $(ultima_linea_log "$logf"); ver $logf" \
        "$clave_en_curso"
    fi
    # Poke (DEVKIT-108): `--worker` es el camino de cualquier lanzamiento
    # humano (task-start.sh, task-close.sh, epic-plan y un `devkit-run
    # <skill> <Clave>` manual), aparte de `--sync`, que es solo del bucle. Sin
    # esto, un pr-review o task-fix que corre el humano a mano dejaba a
    # watch.sh esperando el resto de INTERVAL antes de notar que ya terminó.
    # Sin poke con la sesión caducada: despertar al bucle enseguida lo haría
    # relanzar la misma skill en ráfaga si su sonda pasara (DEVKIT-388).
    [ -n "$sesion_caducada" ] || touch "$RUN_DIR/poke" 2>/dev/null || true
    exit $rc
    ;;
  --otros-agentes)
    otros_agentes
    exit $?
    ;;
  --fallo-sesion)
    # --fallo-sesion <prompt> <logf>: lo usa `run_skill` de watch.sh
    # (DEVKIT-388). Sale con 0 si el corte fue la credencial vencida.
    atender_sesion_caducada "${2:-}" "${3:-}"
    exit $?
    ;;
  --sonda-sesion)
    sonda_sesion
    exit $?
    ;;
  --pregunta-abierta)
    # DEVKIT-77 H1: `watch.sh` lanza pr-review/task-fix/task-document con
    # `--sync`, un camino que no pasaba por `pregunta_abierta` (solo lo hacía
    # `--worker`) y se había quedado con el `grep` viejo de DEVKIT-50.
    # Subcomando puro, igual que `--resumen`/`--rol`, para que las dos
    # llamadas usen la misma regla.
    pregunta_abierta "${2:-}"
    exit $?
    ;;
  --presupuesto-corte)
    # --presupuesto-corte <prompt> <logf> <presupuesto> <turnos> [clave]:
    # DEVKIT-94, H1 del informe sobre el PR #68. `watch.sh` lanza pr-review,
    # task-fix y task-document con `--sync`, un camino aparte de `--worker`,
    # así que este subcomando le da el mismo aviso; se queda con el nombre
    # histórico aunque, desde DEVKIT-105, ya no corta nada -avisa, mismo
    # `avisar_presupuesto_excedido` que usa `--worker`, para no duplicar la
    # regla. `clave` viaja aparte porque `/pr-review <N>` no la trae en el
    # prompt.
    if [ -n "${4:-}" ] && [ "${4:-}" != - ] && [ -n "${5:-}" ] \
       && [ "${5:-}" -gt "${4:-}" ] 2>/dev/null; then
      avisar_presupuesto_excedido "${2:-}" "${3:-}" "${4:-}" "${5:-}" "${6:-}"
    fi
    exit 0
    ;;
  --skill-matada)
    # --skill-matada <prompt> <logf> <minutos> [clave] [intento]: DEVKIT-185. `watch.sh`
    # lanza pr-review, task-fix y task-document con `--sync`, un camino aparte
    # de `--worker`; este subcomando le da el mismo aviso a la card tras el
    # tope duro de tiempo, mismo `avisar_skill_matada` que usa `--worker`, para
    # no duplicar el trato con Notion. `clave` viaja aparte porque
    # `/pr-review <N>` no la trae en el prompt.
    avisar_skill_matada "${2:-}" "${3:-}" "${4:-}" "${5:-}" "${6:-1}"
    exit 0
    ;;
  --skill-crash)
    # --skill-crash <prompt> <logf> <rc> [clave]: DEVKIT-247. `run_skill` en
    # watch.sh ya descartó cuota, error transitorio de la API y tope de
    # tiempo -cada uno con su propio relanzamiento o aviso-; lo que queda es
    # un corte real y mudo (el caso de origen: `env`/`claude` muriendo con
    # "Argument list too long" antes de escribir una sola línea de JSON). Sin
    # este aviso la card quedaba flotando en Revisión automática esperando un
    # veredicto que pr-review/task-fix nunca alcanzaron a publicar. Reusa
    # `forzar_task_block` -mismo mecanismo que la pregunta abierta o la falta
    # de acceso a Notion en `--worker`- para bloquear con el motivo: qué
    # skill falló (lo resuelve `forzar_task_block` del propio prompt) y la
    # última línea real del log, no solo el código de salida. `ultima_linea_log`
    # -la misma que usa el DETALLE de `--estado`/`--tablero`- la recorta y le
    # quita tabs/saltos de línea: un `result` de verdad con un texto largo no
    # debe convertirse en un argumento kilométrico para `task-block.sh`.
    #
    # H3 de pr-review en el PR #135: el rc distinto de cero no siempre
    # significa que la skill se quedó muda a mitad de camino -un pr-review
    # que ya publicó su veredicto (card fuera de Revisión automática/En
    # progreso) puede terminar igual con `is_error`-. El motivo no afirma
    # "sin publicar veredicto": `forzar_task_block` ya agrega el Estado real
    # de la card antes del bloqueo, que basta para saber si alcanzó a
    # publicar algo.
    forzar_task_block "${2:-}" "${3:-}" \
      "terminó con error (rc=${4:-?}); última línea del log: $(ultima_linea_log "${3:-}")" \
      "ALARMA: terminó con error (rc=${4:-?})" \
      "${5:-}"
    exit 0
    ;;
  --estado)
    # --todo (DEVKIT-97) desactiva el recorte de la tabla al alto de la
    # terminal, en cualquier posición junto a --seguir/--foto.
    case " ${2:-} ${3:-} " in *" --todo "*) export DEVKIT_ESTADO_TODO=1 ;; esac
    asegurar_espera_cache
    # DEVKIT-256: en una tty, `--estado` a secas (o con --seguir, que sigue
    # aceptado como sinónimo sin aviso) entra en seguimiento por defecto;
    # `--foto` fuerza la foto única de siempre. Sin tty (pipe, `$(...)`,
    # redirección) `[ -t 1 ]` es falso y esta rama ni se evalúa: siempre foto,
    # con o sin bandera -ninguna llamada dentro de un `$(...)` puede quedarse
    # esperando un Ctrl-C que nunca llega.
    if [ -t 1 ]; then
      case " ${2:-} ${3:-} " in *" --foto "*) : ;; *) seguir_estado ;; esac
    fi
    # COLUMNS/LINES de verdad, tomados con tty real (DEVKIT-97 H1): mismo
    # motivo que en seguir_estado, para que un `--estado` interactivo (sin
    # `--seguir`) también recorte al tamaño real en vez del respaldo ancho.
    if [ -t 1 ]; then export COLUMNS=$(tput cols 2>/dev/null) LINES=$(tput lines 2>/dev/null); fi
    # Una sola foto (DEVKIT-106): girador y punto fijos (fijo=1), color solo
    # con tty real -acá `[ -t 1 ]` sí ve la tty de verdad, a diferencia de
    # dentro de un `$(...)` (ver seguir_estado/senal_bucle).
    estado_color=''; [ -t 1 ] && estado_color=1
    # Misma cabecera que --seguir, con el punto fijo (DEVKIT-106 H4): sin
    # esto, la foto única no mostraba el punto que pide la card, solo la
    # tabla. <estado_filas_una> se reutiliza en `mostrar_estado` (DEVKIT-106
    # H5) para no leer watch.log/ps dos veces en esta misma foto.
    estado_ahora_una=${DEVKIT_AHORA:-$(date +%s)}
    estado_filas_una=$(estado_filas "$WATCH_LOG" "$estado_ahora_una")
    estado_bucle_una=$(senal_bucle "$WATCH_LOG" "$estado_ahora_una" "$estado_color")
    estado_utf_una=0; utf8_disponible && estado_utf_una=1
    printf 'dk --estado  %s %s  %s\n%s\n\n' "$(date +%T)" \
      "$(punto_estado "$estado_filas_una" "$estado_bucle_una" 0 1 "$estado_utf_una" "$estado_color")" \
      "$(texto_modo "$estado_color")" \
      "$estado_bucle_una"
    mostrar_estado 1 0 1 "$estado_color" "$estado_filas_una" "$estado_bucle_una"
    exit 0
    ;;
  --tablero)
    # DEVKIT-256: mismo cambio de default que --estado -ver su comentario-,
    # con --seguir como sinónimo aceptado y --foto para la foto única.
    if [ -t 1 ]; then
      case " ${2:-} " in *" --foto "*) : ;; *) seguir_tablero ;; esac
    fi
    tablero_color=''; [ -t 1 ] && tablero_color=1
    # Misma cabecera de punto+modo que la foto única de `--estado` (DEVKIT-136):
    # sin esto, una foto de `--tablero` (`--foto`, o sin tty) no tenía cabecera
    # propia y el modo no tenía dónde mostrarse.
    tablero_ahora_una=${DEVKIT_AHORA:-$(date +%s)}
    tablero_filas_una=$(estado_filas "$WATCH_LOG" "$tablero_ahora_una")
    tablero_bucle_una=$(senal_bucle "$WATCH_LOG" "$tablero_ahora_una" "$tablero_color")
    tablero_utf_una=0; utf8_disponible && tablero_utf_una=1
    printf 'dk --tablero  %s %s  %s\n%s\n\n' "$(date +%T)" \
      "$(punto_estado "$tablero_filas_una" "$tablero_bucle_una" 0 1 "$tablero_utf_una" "$tablero_color")" \
      "$(texto_modo "$tablero_color")" \
      "$tablero_bucle_una"
    mostrar_tablero 0 1 "$tablero_color"
    exit $?
    ;;
  --cola)
    # DEVKIT-119: la misma cola que decide "la siguiente card", en formato de
    # lista para que el humano la vea sin abrir Notion.
    "$COLA_BIN" --lista
    exit $?
    ;;
  --restaurar-claude)
    # DEVKIT-479: recuperación deliberada; el script pide confirmación.
    exec "$HERE/claude-respaldo.sh" restaurar --forzar
    ;;
  --declarar)
    # DEVKIT-268: un script aparte, este archivo ya pasa de 11 000 líneas.
    shift
    exec "${DEVKIT_DECLARAR_BIN:-$HERE/declarar.sh}" "$@"
    ;;
  --agentes)
    # Para el segmento `agentes:<a>` del prompt: `agentes_en_curso_rapido`,
    # no `estado_filas` (ver el comentario junto a su definición). Tampoco
    # toca la red: solo lee watch.log y `ps`.
    agentes_en_curso_rapido "$WATCH_LOG" "${DEVKIT_AHORA:-$(date +%s)}"
    exit 0
    ;;
  --agentes-vivos)
    agentes_vivos
    exit 0
    ;;
  --ocioso)
    ocioso
    exit $?
    ;;
  --siguiente-modelo)
    siguiente_modelo "${2:-}"
    exit $?
    ;;
  --costos)
    # CLAVE_DE_PR_CACHE vive solo esta corrida (H3 de pr-review en
    # DEVKIT-89): sin ella, `clave_de_pr` llama a `gh pr view` una vez por
    # línea de pr-review/task-close, aunque compartan PR. `poblar_cache_pr`
    # la llena con una sola llamada a `gh pr list` antes de leer el log
    # (segunda vuelta de H3): así ni PRs distintos vuelven a tocar la red.
    CLAVE_DE_PR_CACHE=$(mktemp)
    poblar_cache_pr "$CLAVE_DE_PR_CACHE"
    mostrar_costos "${2:-}"
    rc=$?
    rm -f "$CLAVE_DE_PR_CACHE"
    exit $rc
    ;;
  --costos-totales)
    # Para task-close.sh (DEVKIT-89): "turnos costo minutos revisiones" de la
    # card, sin tabla, misma función que la fila TOTAL de `--costos <Clave>`.
    [ -n "${2:-}" ] || exit 64
    CLAVE_DE_PR_CACHE=$(mktemp)
    poblar_cache_pr "$CLAVE_DE_PR_CACHE"
    costos_totales_card "$2"
    rc=$?
    rm -f "$CLAVE_DE_PR_CACHE"
    exit $rc
    ;;
  --test)
    # DEVKIT-638: la suite corre en otro proceso, con un directorio de ejecución
    # propio y vacío (el centinela). Tiene que ser otro proceso: las rutas
    # derivadas de RUN_DIR ya se resolvieron aquí contra el heredado.
    if [ "${DEVKIT_TEST_CENTINELA:-}" != "$RUN_DIR" ]; then
      centinela=$(mktemp -d) || exit 1
      trap 'rm -rf "$centinela"' EXIT
      # Una ruta suelta heredada se saltaría el centinela.
      unset DEVKIT_MODO_FILE DEVKIT_WATCH_LOG DEVKIT_FRONTERA_CACHE_DIR DEVKIT_LOCK \
        DEVKIT_EN_CURSO_FILE DEVKIT_SESION_FILE DEVKIT_READY_FILE DEVKIT_ALARMAS_VISTAS \
        DEVKIT_CUOTA_CACHE DEVKIT_CUOTA_LOCK DEVKIT_BLOQUEOS_CACHE DEVKIT_BLOQUEOS_LOCK \
        DEVKIT_EPICAS_CACHE DEVKIT_EPICAS_LOCK DEVKIT_REPO_NAME_WITH_OWNER_CACHE \
        DEVKIT_ESPERA_CACHE DEVKIT_ESPERA_LOCK DEVKIT_DRAFT_CACHE DEVKIT_DRAFT_LOCK \
        DEVKIT_CONFLICT_CACHE DEVKIT_CONFLICT_LOCK DEVKIT_COLA_LOCK
      DEVKIT_RUN_DIR="$centinela" DEVKIT_TEST_CENTINELA="$centinela" \
        bash "${BASH_SOURCE[0]}" --test
      exit $?
    fi
    unset DEVKIT_TEST_CENTINELA
    # La suite que corre una sesión hereda la Clave de su lanzamiento, y las
    # pruebas de hook-stop.sh la leerían como propia (DEVKIT-644).
    unset DEVKIT_CLAVE
    run_tests
    exit $?
    ;;
  --pausa)
    escribir_modo pausa "modo: pausa — los lanzamientos manuales (dk <skill> <Clave>) siguen permitidos; el bucle dejará de tomar cards nuevas de la cola cuando la obedezca."
    exit 0
    ;;
  --alto)
    escribir_modo alto "modo: alto — dk <skill> <Clave> lanzado a mano se rechaza; el bucle se detendrá del todo cuando la obedezca."
    exit 0
    ;;
  --reanudar)
    escribir_modo trabajo "modo: trabajo — el bucle toma cards de la cola y los lanzamientos manuales corren normal."
    exit 0
    ;;
esac

# Anulación manual del rol para este lanzamiento (no toca roles.toml): un
# humano sube o baja modelo/esfuerzo puntualmente, por ejemplo para forzar el
# modelo fuerte en una card que se ve difícil. Van antes de <skill> <Clave>
# porque son opcionales y `shift 2` de más abajo asume esa posición fija.

# Sin esto, --modelo o --esfuerzo como último argumento cuelgan el proceso:
# `shift 2` falla por falta de argumentos, el error se traga y el bucle no
# avanza (DEVKIT-50, hallazgo H3 de pr-review).
falta_valor() {  # falta_valor <valor>
  case "${1-}" in
    ''|-*) return 0 ;;
    *) return 1 ;;
  esac
}

uso() {
  echo "uso: dk [--modelo <alias>] [--esfuerzo <low|medium|high|xhigh|max>] [--forzar] [--seguir] <skill> <Clave> [texto extra...]" >&2
  echo "       --seguir aquí lanza y se queda mostrando el avance de ESTE lanzamiento hasta que termine." >&2
  echo "     dk --estado [--foto] [--todo] | --tablero [--foto] | --cola | --agentes-vivos | --ocioso | --costos [<Clave>] | --restaurar-claude | --test" >&2
  echo "       En una tty ambos siguen por defecto (--estado cada 3 s, --tablero cada 30 s) hasta Ctrl-C; --foto imprime una sola vez. --seguir aquí no lanza nada: es sinónimo del seguimiento por defecto." >&2
  echo "     dk --pausa | --alto | --reanudar" >&2
}

modelo_manual="" esfuerzo_manual="" forzar="" seguir_tras_lanzar=""
while true; do
  case "${1:-}" in
    --modelo)
      if falta_valor "${2:-}"; then uso; exit 64; fi
      modelo_manual="$2"; shift 2 ;;
    --esfuerzo)
      if falta_valor "${2:-}"; then uso; exit 64; fi
      esfuerzo_manual="$2"; shift 2 ;;
    --forzar)
      forzar=1; shift ;;
    --seguir)
      seguir_tras_lanzar=1; shift ;;
    *) break ;;
  esac
done

skill="${1:-}"
clave="${2:-}"
if [ -z "$skill" ] || [ -z "$clave" ]; then
  uso
  exit 64
fi
shift 2 2>/dev/null

# task-close y task-block dejaron de ser skills en DEVKIT-55: son bash contra
# la API de Notion, corren en primer plano en segundos y no resuelven modelo.
# `devkit-run task-close <Clave> [URL]` y `devkit-run task-block <Clave>
# <motivo>` siguen valiendo, para no cambiar la costumbre del humano.
case "$skill" in
  task-close|task-block)
    if [ "$skill" = task-block ]; then exec "$TASK_BLOCK_BIN" "$clave" "$@"; fi
    exec "$TASK_CLOSE_BIN" "$clave" "$@"
    ;;
esac

prompt="/$skill $clave"
[ $# -eq 0 ] || prompt="$prompt $*"

# DEVKIT-136: el interruptor de tres posiciones. En alto se rechaza un
# lanzamiento manual de un humano; en pausa sigue permitido, porque pausa
# frena al bucle cuando lo obedezca, no a quien decide lanzar algo a
# propósito. El bucle (DEVKIT_ORIGEN=bucle, en cada pasada de lanzar_cola y
# al encadenar) y task-close.sh (DEVKIT_ORIGEN=task-close, al lanzar
# task-document o la siguiente card) no se rechazan aquí: rechazarlos daba
# una ALARMA falsa en watch.log en cada pasada y perdía sin reintento la
# entrada de Documentación consolidada de una Épica (H1/H2 de la revisión de
# DEVKIT-136). Que watch.sh de verdad obedezca el modo -deteniéndose en vez
# de reintentar en alto- es DEVKIT-137.
if [ "$(modo_actual)" = alto ] && [ "$(origen_lanzamiento)" = humano ]; then
  echo "dk: modo alto, no se lanza \"$prompt\" a mano; usa \`dk --pausa\` o \`dk --reanudar\` para levantarlo." >&2
  exit 66
fi

# DEVKIT-79: ¿ya hay un worker o un `claude -p` de este mismo prompt vivo o
# esperando el candado? El relanzamiento manual sobre un falso "no arrancó"
# (ver el comentario junto a PS_BIN) puso dos agentes a trabajar la misma
# card sin que nadie lo supiera hasta revisar `ps` a mano. `--forzar` salta
# esta comprobación, por ejemplo tras matar a mano el proceso viejo.
if [ -z "$forzar" ]; then
  if dup_pid=$("$PS_BIN" -eo pid=,args= -ww 2>/dev/null | lanzamiento_duplicado "$prompt"); then
    dup_log=$(grep -F ": \"$(prompt_en_linea "$prompt")\" log=" "$WATCH_LOG" 2>/dev/null \
      | tail -1 | grep -oE 'log=.*$' | sed 's/^log=//')
    echo "dk: ya hay un lanzamiento de \"$prompt\" en curso (pid $dup_pid, log ${dup_log:-desconocido}); síguelo con \`dk --estado\` (o usa --forzar para lanzarlo igual)." >&2
    exit 68
  fi
fi

# Antes de resolver el modelo: la sonda de frontera también necesita el
# token que el arranque todavía no terminó de cargar.
esperar_arranque "$prompt" || exit 69
# Después del arranque, que es quien escribe el secreto, y antes de la sonda de
# modelo, que es un `claude -p` con este mismo entorno (DEVKIT-576). Con 71
# watch.sh lo trata como un corte sin gasto.
cortar_sin_credencial "$prompt" && exit 71
avisar_atras_de_origin "$prompt"
mkdir -p "$RUN_DIR"

# task-begin.sh (DEVKIT-90): los pasos mecánicos de task-start (workspace,
# rama, Notion) corren dentro de `--worker`, ya con el candado tomado (H1 del
# informe sobre el PR #64 de esta misma card). Antes corrían aquí, en el
# lanzador, sin candado: `devkit-run --otros-agentes` (que task-begin.sh
# consulta) veía el `claude -p` de cualquier skill viva -aunque solo fuera
# otro task-start esperando este mismo candado- y bloqueaba una card `Lista`
# válida. Con el candado ya tomado, un `claude -p` ajeno es un conflicto de
# verdad. El lanzador ya no sabe si task-begin.sh va a dejar la card lista;
# si falla, el worker lo registra en watch.log (H2) sin haber llegado a
# `claude -p`.
n=1
while [ -e "$RUN_DIR/$skill-$n.log" ]; do n=$((n + 1)); done
logf="$RUN_DIR/$skill-$n.log"
read -r modelo esfuerzo presupuesto ronda < <(model_effort_of "$prompt")
manual=""
if [ -n "$modelo_manual" ]; then modelo="$modelo_manual"; manual=1; fi
if [ -n "$esfuerzo_manual" ]; then esfuerzo="$esfuerzo_manual"; manual=1; fi
modelo_valido "${modelo:-}" "$prompt" || exit 65
# Con anulación manual no hay presupuesto de roles.toml que comparar con el
# turno real: el rol resuelto ya no aplica.
[ -z "$manual" ] || presupuesto="-"

# Sin DEVKIT_LANZADOR: la pone `watch.sh` solo a lo que lanza su bucle, y un
# `claude -p` lanzado por el bucle que a su vez llama a devkit-run no debe
# heredarla. Un task-fix lanzado así es manual y marca `manual=1` (DEVKIT-56).
#
# La línea "lanzando" va antes del `nohup`: desde ella el lanzamiento cuenta
# para `--estado`, aunque su `claude -p` todavía no exista (DEVKIT-57).
linea_inicio=$(linea_lanzando "$(basename "$logf" .log)" "$(origen_lanzamiento)" "$prompt" "$logf" "$modelo" "$esfuerzo" "$ronda")
printf '%s\n' "$linea_inicio" >> "$WATCH_LOG" 2>/dev/null
costos_log "$linea_inicio"
"$SETSID_BIN" nohup env -u DEVKIT_LANZADOR -u DEVKIT_ORIGEN -u DEVKIT_MODELO_FORZADO -u DEVKIT_RONDA -u DEVKIT_TOPE_INTENTO \
  "$HERE/devkit-run.sh" --worker "$prompt" "$logf" "$modelo" "$esfuerzo" "$presupuesto" "$manual" "$ronda" \
  >/dev/null 2>&1 &
worker=$!
disown
echo "lanzado: $prompt"
echo "modelo=$modelo esfuerzo=$esfuerzo ronda=$ronda log=$logf pid=$worker"
confirmar_arranque "$worker" "$prompt" "$logf"
rc_confirmar=$?
# 2 = task-begin.sh cortó antes de claude -p: el motivo ya salió por stderr
# (H8 del informe sobre el PR #64) y el lanzador sale con el mismo código
# que usó el worker, en vez del 70 genérico de "no arrancó".
[ "$rc_confirmar" -ne 2 ] || exit 71
[ "$rc_confirmar" -eq 0 ] || exit 70
if [ -n "$seguir_tras_lanzar" ]; then
  seguir_lanzamiento "$(basename "$logf" .log)" "$worker"
  exit $?
fi
