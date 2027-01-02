#!/usr/bin/env bash
# Prueba de host/devkit.sh sin Docker y sin tocar el Mac: un doble de `docker`
# responde por el contenedor y la prueba comprueba qué queda en el contexto de
# build. Cubre lo que arregla DEVKIT-30: en modo dev el contexto se rearma desde
# el workspace antes de construir, fuera de modo dev no se toca, y cuando el
# contenedor no responde se avisa y se sigue con la copia que hay. También
# cubre `devkit awake` con un doble de caffeinate (DEVKIT-66).
# Sale con 1 si algún caso falla.
# Uso: bash devkit-test.sh
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
DEVKIT="$HERE/devkit.sh"
fail=0

DOCKER_REAL=$(command -v docker || true)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
export DEVKIT_TEST_LOG="$TMP/docker.log"; : > "$DEVKIT_TEST_LOG"
# DEVKIT-258: el doble de curl arma el tarball de `update` con devkit/host/devkit.sh
# igual a $DEVKIT, para que el escenario por defecto (bin/devkit al día) no dispare
# el refresco. No se exporta $DEVKIT tal cual (podría chocar con algo del entorno
# real); un nombre propio evita esa ambigüedad.
export DEVKIT_TEST_HOST_SCRIPT="$DEVKIT"

# --- Doble de curl -----------------------------------------------------------
# `devkit update` descarga la etiqueta destino con `curl -fsSL ... | tar -xz`:
# el doble arma al vuelo un tarball mínimo con un `devkit/` y lo imprime a
# stdout. Cualquier otra URL sale en 0 sin cuerpo.
mkdir -p "$TMP/bin"
cat >"$TMP/bin/curl" <<'FIN'
#!/bin/sh
echo "curl $*" >> "$DEVKIT_TEST_LOG"
for a; do url="$a"; done
case "$url" in
  https://github.com/*/archive/refs/tags/*.tar.gz)
    work="$(mktemp -d)"
    mkdir -p "$work/repo/devkit/host"
    # DEVKIT-258: devkit/host/devkit.sh de la etiqueta destino, igual al devkit.sh
    # bajo prueba salvo que un caso agregue una marca (DEVKIT_TEST_TARBALL_HOST_MARCA)
    # para simular una release que sí lo cambió.
    cp "$DEVKIT_TEST_HOST_SCRIPT" "$work/repo/devkit/host/devkit.sh"
    [ -n "${DEVKIT_TEST_TARBALL_HOST_MARCA:-}" ] && printf '%s\n' "$DEVKIT_TEST_TARBALL_HOST_MARCA" >> "$work/repo/devkit/host/devkit.sh"
    # H8, DEVKIT-258: compose.yaml de la etiqueta destino, solo si el caso lo
    # declara (DEVKIT_TEST_TARBALL_COMPOSE), para comparar contra el template
    # recién bajado y no contra el viejo.
    [ -n "${DEVKIT_TEST_TARBALL_COMPOSE:-}" ] && printf '%s\n' "$DEVKIT_TEST_TARBALL_COMPOSE" > "$work/repo/devkit/compose.yaml"
    tar -C "$work" -czf - repo
    rm -rf "$work" ;;
esac
FIN
chmod +x "$TMP/bin/curl"

# --- Doble de docker --------------------------------------------------------
# Registra cada llamada en $DEVKIT_TEST_LOG y responde lo mínimo que devkit.sh
# necesita. `DEVKIT_TEST_WS` es el /workspace del contenedor y
# `DEVKIT_TEST_DOWN=1` simula un contenedor que todavía no existe.
mkdir -p "$TMP/bin"
cat >"$TMP/bin/docker" <<'FIN'
#!/bin/sh
echo "docker $*" >> "$DEVKIT_TEST_LOG"
case "${1:-}" in
  compose)
    # DEVKIT-258 (H1): simula un `compose up` que falla a mitad de `update`,
    # para comprobar que el refresco de bin/devkit no se salta con `set -eu`.
    [ "${DEVKIT_TEST_COMPOSE_FAIL:-0}" = 1 ] && exit 1
    # DEVKIT-478: solo con DEVKIT_TEST_REPO, `compose up` modela el volumen.
    # DEVKIT_TEST_WS es el /workspace del contenedor: sin volumen en
    # compose.yaml ($3 es --project-directory) un recrear lo vacía; y si queda
    # sin .git corre el bloque de clonado del entrypoint.sh real.
    if [ -n "${DEVKIT_TEST_REPO:-}" ] && [ "${4:-}" = up ]; then
      case "$*" in
        *--force-recreate*)
          grep -q -- '- workspace:/workspace' "$3/compose.yaml" \
            || find "$DEVKIT_TEST_WS" -mindepth 1 -delete ;;
      esac
      WS="$DEVKIT_TEST_WS" DEVKIT_REPO="$DEVKIT_TEST_REPO" bash -c '
        log() { :; }; warn() { echo "$*" >&2; }
        eval "$(sed -n "/^# --- 4. Workspace/,/^cd \"\$WS\"/p" "$1")"' bash "$DEVKIT_TEST_ENTRYPOINT"
    fi
    exit 0 ;;
  volume)
    # DEVKIT-478: borrar el volumen es vaciar el /workspace del contenedor.
    if [ "${2:-}" = rm ]; then
      [ "${DEVKIT_TEST_VOLUME_RM_FAIL:-0}" = 1 ] && exit 1
      [ -n "${DEVKIT_TEST_REPO:-}" ] && find "$DEVKIT_TEST_WS" -mindepth 1 -delete
    fi
    exit 0 ;;
  inspect)
    # DEVKIT-159: wait_ready pide dos formatos distintos: Running (true/false,
    # como ya usaba `devkit awake`) y, solo cuando el contenedor no corre,
    # Status (el texto del estado real, DEVKIT_TEST_DOWN_STATUS por defecto
    # "Exited") para el mensaje.
    case "$3" in
      *State.Status*) echo "${DEVKIT_TEST_DOWN_STATUS:-Exited}"; exit 0 ;;
      # DEVKIT-159 (H3): wait_ready pide el arranque del contenedor actual para
      # no leer logs de un arranque anterior con --since.
      *State.StartedAt*) echo "${DEVKIT_TEST_STARTED_AT:-2024-01-01T00:00:00.000000000Z}"; exit 0 ;;
      # DEVKIT-478: el volumen montado en /workspace. DEVKIT_TEST_MOUNT=""
      # simula un contenedor creado antes del volumen.
      *Mounts*)
        [ "${DEVKIT_TEST_DOWN:-0}" = 1 ] && exit 1
        printf '%s\n' "${DEVKIT_TEST_MOUNT-workspace-p}"; exit 0 ;;
      *)
        [ "${DEVKIT_TEST_DOWN:-0}" = 1 ] && ! grep -q 'up -d' "$DEVKIT_TEST_LOG" && { echo false; exit 0; }
        echo true; exit 0 ;;
    esac ;;
  logs)
    # DEVKIT-159: wait_ready muestra la última línea [devkit] mientras espera.
    printf '%s\n' "${DEVKIT_TEST_LOGS_CONTENT:-[devkit] arrancando}"
    exit 0 ;;
  wait) echo 0; exit 0 ;;
  cp)
    [ "${DEVKIT_TEST_DOWN:-0}" = 1 ] && exit 1
    case "$2" in
      *:/workspace/devkit/.) cp -R "$DEVKIT_TEST_WS/devkit/." "$3" || exit 1 ;;
      # DEVKIT-258 (H2): `update` en modo dev copia solo host/devkit.sh del
      # workspace vivo, sin rearmar todo el contexto de build.
      *:/workspace/devkit/host/devkit.sh) cp "$DEVKIT_TEST_WS/devkit/host/devkit.sh" "$3" || exit 1 ;;
      *) exit 1 ;;
    esac
    exit 0 ;;
  exec)
    shift
    while [ $# -gt 0 ]; do case "$1" in -*) shift ;; *) break ;; esac; done
    shift   # nombre del contenedor
    # Un contenedor "caído" empieza a responder en cuanto compose lo levanta:
    # así el caso de la copia vieja no cuelga el `exec` final, igual que en
    # un recreate de verdad.
    if [ "${DEVKIT_TEST_DOWN:-0}" = 1 ] && ! grep -q 'up -d' "$DEVKIT_TEST_LOG"; then
      exit 1
    fi
    case "$*" in
      "test -d /workspace/devkit") [ -d "$DEVKIT_TEST_WS/devkit" ]; exit $? ;;
      "cat /workspace/.devkit/devkit.toml") cat "$DEVKIT_TEST_WS/.devkit/devkit.toml" 2>/dev/null; exit $? ;;
      # DEVKIT-138: `devkit-run.sh --agentes-vivos` vía sh -c, no el alias
      # devkit-run (ver el comentario de agentes_vivos en devkit.sh).
      *devkit-run.sh*--agentes-vivos*)
        # DEVKIT-478: DEVKIT_TEST_AGENTE_TARDE=1 hace aparecer un agente desde
        # la segunda consulta (mientras el humano leía la confirmación).
        if [ "${DEVKIT_TEST_AGENTE_TARDE:-0}" = 1 ] && [ "$(grep -c -- '--agentes-vivos' "$DEVKIT_TEST_LOG")" -ge 2 ]; then
          printf '4242\tDEVKIT-46\ttask-fix\n'; exit 0
        fi
        printf '%s\n' "${DEVKIT_TEST_AGENTES_VIVOS:-sin agentes vivos}"; exit 0 ;;
      # DEVKIT-478: corre el guion real, con su jq, contra un notion.sh falso
      # que imprime DEVKIT_TEST_ACTIVAS. $3 es el guion y $5 el código.
      *notion.sh*activas*)
        [ "${DEVKIT_TEST_NOTION_FAIL:-0}" = 1 ] && exit 1
        falso="$(dirname "$DEVKIT_TEST_LOG")/notion-falso"
        printf '%s\n' '#!/bin/sh' 'printf "%s\n" "${DEVKIT_TEST_ACTIVAS:-[]}"' > "$falso"
        chmod +x "$falso"
        guion="$(printf '%s\n' "$3" | sed -e '/run\/devkit\/env/d' -e "s#/opt/devkit/scripts/notion.sh#$falso#")"
        sh -c "$guion" sh "$5"; exit $? ;;
      # DEVKIT-478: el listado de pérdidas corre de verdad sobre el workspace.
      # $3 es el guion (`sh -c <guion> sh /workspace`).
      *"git stash list"*)
        sh -c "$3" sh "$DEVKIT_TEST_WS"; exit $? ;;
      "test -d /workspace/.git") [ -d "$DEVKIT_TEST_WS/.git" ]; exit $? ;;
      # DEVKIT-182: `devkit proxy` lee .devkit/devkit.toml de una rama en
      # origin sin clonarla de nuevo. El doble de "origin" es un directorio de
      # archivos <rama>.toml ($DEVKIT_TEST_ORIGIN_DIR); sin archivo para esa
      # rama, `fetch` falla como con una rama que no existe de verdad.
      # El fetch corre vía `sh -c '...' sh <rama>` para cargar /run/devkit/env
      # antes (H1): tras los shift de arriba, $4=sh y $5=<rama>.
      *"/run/devkit/env"*"fetch -q origin"*)
        ref="$5"
        [ -f "$DEVKIT_TEST_ORIGIN_DIR/$ref.toml" ] || exit 1
        exit 0 ;;
      "git -C /workspace show origin/"*":.devkit/devkit.toml")
        rest="${*#git -C /workspace show origin/}"
        ref="${rest%:.devkit/devkit.toml}"
        [ -f "$DEVKIT_TEST_ORIGIN_DIR/$ref.toml" ] || exit 1
        cat "$DEVKIT_TEST_ORIGIN_DIR/$ref.toml"; exit 0 ;;
      # DEVKIT-183: mostrar_fuente_toml pide el commit corto de origin/<rama>
      # antes de recrear. Mismo doble de "origin" que el show de arriba: sin
      # archivo para esa rama, falla igual que un rev-parse contra una rama
      # que no llegó a origin.
      "git -C /workspace rev-parse --short origin/"*)
        ref="${*#git -C /workspace rev-parse --short origin/}"
        [ -f "$DEVKIT_TEST_ORIGIN_DIR/$ref.toml" ] || exit 1
        printf 'abc1234'; exit 0 ;;
      # H6, DEVKIT-258: en modo dev, refresh_host_devkit solo refresca
      # bin/devkit si la rama viva del workspace es main. "main" por
      # defecto, para no tener que declararla en cada escenario dev que no
      # ejercita esta guarda.
      "git -C /workspace rev-parse --abbrev-ref HEAD")
        printf '%s' "${DEVKIT_TEST_WS_BRANCH:-main}"; exit 0 ;;
      # DEVKIT-159: wait_ready sondea el marcador de arranque. Sin ningún
      # DEVKIT_TEST_READY_* aparece listo de inmediato (el comportamiento de
      # siempre); DEVKIT_TEST_READY_NEVER=1 simula un contenedor que nunca
      # termina de arrancar (para el caso "límite alcanzado");
      # DEVKIT_TEST_READY_AFTER=<n> simula que el marcador aparece recién en
      # el intento <n>, con un contador en un archivo porque cada llamada es
      # un proceso nuevo del doble.
      "test -f /run/devkit/ready")
        [ "${DEVKIT_TEST_READY_NEVER:-0}" = 1 ] && exit 1
        if [ -n "${DEVKIT_TEST_READY_AFTER:-}" ]; then
          contador="$(dirname "$DEVKIT_TEST_LOG")/ready-counter"
          n=$(( $(cat "$contador" 2>/dev/null || echo 0) + 1 ))
          echo "$n" > "$contador"
          [ "$n" -ge "$DEVKIT_TEST_READY_AFTER" ] && exit 0
          exit 1
        fi
        exit 0 ;;
      *) exit 0 ;;   # zsh, ...
    esac ;;
esac
exit 0
FIN
chmod +x "$TMP/bin/docker"
export PATH="$TMP/bin:$PATH"

# --- Escenario y ejecución --------------------------------------------------
# escenario <versión de .env>: deja ~/.devkit y el workspace del contenedor en
# su estado inicial. El contexto de build del Mac lleva MARCA-VIEJA y un archivo
# que el workspace ya no tiene; el workspace lleva MARCA-NUEVA.
escenario() {
  rm -rf "$TMP/root" "$TMP/ws" "$TMP/origin"
  rm -f "$TMP/ready-counter"
  mkdir -p "$TMP/root/bin" "$TMP/root/p/template/marca" "$TMP/root/p/template/host" \
           "$TMP/ws/devkit/marca" "$TMP/ws/devkit/host" "$TMP/origin"
  echo MARCA-VIEJA > "$TMP/root/p/template/marca/archivo.txt"
  echo sobra       > "$TMP/root/p/template/obsoleto.txt"
  echo MARCA-NUEVA > "$TMP/ws/devkit/marca/archivo.txt"
  printf 'name: devkit-p\n' > "$TMP/ws/devkit/compose.yaml"
  cp "$TMP/ws/devkit/compose.yaml" "$TMP/root/p/template/compose.yaml"
  cp "$TMP/ws/devkit/compose.yaml" "$TMP/root/p/compose.yaml"
  cp "$DEVKIT" "$TMP/ws/devkit/host/devkit.sh"
  cp "$DEVKIT" "$TMP/root/p/template/host/devkit.sh"
  cp "$DEVKIT" "$TMP/root/bin/devkit"
  mkdir -p "$TMP/ws/.devkit"
  printf '[devkit]\ntemplate = "%s"\nproject  = "TEST"\n' "$1" > "$TMP/ws/.devkit/devkit.toml"
  printf 'DEVKIT_PROJECT=p\nDEVKIT_VERSION=%s\n' "$1" > "$TMP/root/p/.env"
  # DEVKIT-270: recreate/rebuild/update leen apt y domains de
  # origin/<rama>, no del checkout vivo: por defecto origin/main lleva lo mismo
  # que el workspace, y el caso que quiera otra cosa escribe su propio archivo.
  cp "$TMP/ws/.devkit/devkit.toml" "$TMP/origin/main.toml"
}

# corre <comando> [caído] [extra]: ejecuta `devkit <comando> p
# [extra]` contra el doble, respondiendo "si" a la confirmación (o
# $DEVKIT_TEST_RESPUESTA). `extra` (DEVKIT-138) es para "--force". Deja la
# salida en $OUT.
OUT="$TMP/salida"
corre() {
  : > "$DEVKIT_TEST_LOG"
  printf '%s\n' "${DEVKIT_TEST_RESPUESTA:-si}" | env DEVKIT_HOME="$TMP/root" DEVKIT_TEST_WS="$TMP/ws" \
    DEVKIT_TEST_LOG="$DEVKIT_TEST_LOG" DEVKIT_TEST_DOWN="${2:-0}" \
    DEVKIT_TEST_ORIGIN_DIR="$TMP/origin" \
    sh "$DEVKIT" "$1" p ${3:-} >"$OUT" 2>&1
  ESTADO=$?
}

# --- Comprobaciones ---------------------------------------------------------
check() {  # check <nombre> <esperado> <obtenido>
  if [ "$2" = "$3" ]; then
    printf 'ok   %-58s %s\n' "$1" "$3"
  else
    printf 'FAIL %-58s esperado %s, obtenido %s\n' "$1" "$2" "${3:-<vacío>}"
    fail=1
  fi
}
check_salida() {  # check_salida <nombre> <patrón>
  if grep -qE "$2" "$OUT"; then
    printf 'ok   %-58s %s\n' "$1" "$(grep -oE "$2" "$OUT" | head -1)"
  else
    printf 'FAIL %-58s no aparece /%s/ en la salida\n' "$1" "$2"
    fail=1
  fi
}
check_docker() {  # check_docker <nombre> <si|no> <patrón>
  local got=no
  grep -qE "$3" "$DEVKIT_TEST_LOG" && got=si
  check "$1" "$2" "$got"
}
marca() { cat "$TMP/root/p/template/marca/archivo.txt" 2>/dev/null; }

# --- Zona horaria del Mac (DEVKIT-64) ----------------------------------------
# detectar_tz lee DEVKIT_LOCALTIME_FILE en vez de /etc/localtime real (que en
# esta máquina no es un Mac): un symlink a `.../zoneinfo/<Zona>` como el que
# arma macOS, y su ausencia, que es lo que ve un Linux sin ese enlace.
env_tz() { sed -n 's/^DEVKIT_TZ=//p' "$TMP/root/p/.env" | tail -1; }

escenario dev
ln -sfn /var/db/timezone/zoneinfo/America/Bogota "$TMP/localtime-mac"
DEVKIT_LOCALTIME_FILE="$TMP/localtime-mac" corre up
check        "up detecta la zona del Mac" America/Bogota "$(env_tz)"
check        "up detecta la zona del Mac: no avisa" no \
             "$(grep -q 'no se pudo detectar la zona' "$OUT" && echo si || echo no)"

escenario dev
DEVKIT_LOCALTIME_FILE="$TMP/no-existe" corre up
check        "sin zona detectable: usa UTC" UTC "$(env_tz)"
check_salida "sin zona detectable: avisa en la consola del Mac" "no se pudo detectar la zona horaria"

escenario dev
ln -sfn /var/db/timezone/zoneinfo/America/Bogota "$TMP/localtime-mac"
DEVKIT_LOCALTIME_FILE="$TMP/localtime-mac" corre recreate
check        "recreate también escribe DEVKIT_TZ" America/Bogota "$(env_tz)"

escenario dev
ln -sfn /var/db/timezone/zoneinfo/America/Bogota "$TMP/localtime-mac"
DEVKIT_LOCALTIME_FILE="$TMP/localtime-mac" corre rebuild
check        "rebuild también escribe DEVKIT_TZ" America/Bogota "$(env_tz)"

escenario dev
printf '[devkit]\ntemplate = "0.2.0"\nproject  = "TEST"\n' > "$TMP/ws/.devkit/devkit.toml"
cp "$TMP/ws/.devkit/devkit.toml" "$TMP/origin/main.toml"
ln -sfn /var/db/timezone/zoneinfo/America/Bogota "$TMP/localtime-mac"
DEVKIT_LOCALTIME_FILE="$TMP/localtime-mac" corre update
check        "update también escribe DEVKIT_TZ" America/Bogota "$(env_tz)"
check        "update también escribe DEVKIT_TZ: termina bien" 0 "$ESTADO"

# --- Modo dev, contenedor arriba --------------------------------------------
escenario dev; corre recreate
check        "recreate en dev trae el contexto del workspace" MARCA-NUEVA "$(marca)"
check        "recreate en dev deja de arrastrar lo que se borró" no \
             "$([ -e "$TMP/root/p/template/obsoleto.txt" ] && echo si || echo no)"
check_salida "recreate en dev lo dice" "contexto de build actualizado desde el workspace"
check_docker "recreate en dev copia desde el contenedor" si 'docker cp devkit-p:/workspace/devkit/\.'
check        "recreate en dev termina bien" 0 "$ESTADO"

escenario dev; corre rebuild
check        "rebuild en dev trae el contexto del workspace" MARCA-NUEVA "$(marca)"
check_docker "rebuild en dev construye desde cero" si 'build --no-cache'

escenario dev; corre up
check        "up en dev trae el contexto del workspace" MARCA-NUEVA "$(marca)"

# --- Modo dev, contenedor que no responde -----------------------------------
escenario dev; corre recreate 1
check        "sin contenedor se conserva la copia que hay" MARCA-VIEJA "$(marca)"
check_salida "sin contenedor se avisa" "el contenedor no responde"
check_docker "sin contenedor no se intenta la copia" no 'docker cp'
check_docker "sin contenedor se construye igual" si 'up -d'
check        "sin contenedor no falla" 0 "$ESTADO"

escenario dev; corre up 1
check        "primer up sin contenedor conserva la copia" MARCA-VIEJA "$(marca)"
check_salida "primer up sin contenedor avisa" "el contenedor no responde"
check        "primer up sin contenedor no falla" 0 "$ESTADO"

# --- Guarda de agentes vivos (DEVKIT-138) ------------------------------------
# `devkit-run --agentes-vivos`, consultado antes de destruir nada, decide si
# recreate/rebuild se niegan: con algún agente vivo abortan con el listado y
# la sugerencia de pausar el bucle, sin tocar el contexto de build ni
# reconstruir; --force salta la guarda; sin contenedor que responda (los dos
# escenarios de arriba, con DEVKIT_TEST_DOWN=1) la guarda ni se consulta.
#
# DEVKIT-138 H4: sin DEVKIT_TEST_AGENTES_VIVOS, el doble de `docker exec`
# responde "sin agentes vivos" por defecto -esa respuesta, no la falta de
# contenedor, es lo que hacía pasar los dos escenarios de arriba, aunque la
# guarda sí se hubiera consultado. Este caso fija DEVKIT_TEST_AGENTES_VIVOS
# con un agente vivo y confirma que recreate sigue igual: el contenedor caído
# hace que `docker exec` falle antes de llegar a esa respuesta, así que la
# guarda de verdad no se consulta.
escenario dev
export DEVKIT_TEST_AGENTES_VIVOS="$(printf '4242\tDEVKIT-46\ttask-fix')"
corre recreate 1
unset DEVKIT_TEST_AGENTES_VIVOS
check        "sin contenedor con agente vivo: la guarda ni se consulta" 0 "$ESTADO"
check_docker "sin contenedor con agente vivo: recreate igual reconstruye" si 'up -d --build --force-recreate'

escenario dev
export DEVKIT_TEST_AGENTES_VIVOS="$(printf '4242\tDEVKIT-46\ttask-fix')"
corre recreate
unset DEVKIT_TEST_AGENTES_VIVOS
check        "agente vivo: recreate se niega" 1 "$ESTADO"
check_salida "agente vivo: lista el agente en el aviso" "DEVKIT-46.*task-fix"
check_salida "agente vivo: sugiere pausar el bucle" "devkit-run --pausa"
check_docker "agente vivo: recreate no reconstruye" no 'up -d --build --force-recreate'
check        "agente vivo: no toca el contexto de build" MARCA-VIEJA "$(marca)"

escenario dev
export DEVKIT_TEST_AGENTES_VIVOS="$(printf '4242\tDEVKIT-46\ttask-fix')"
corre rebuild
unset DEVKIT_TEST_AGENTES_VIVOS
check        "agente vivo: rebuild también se niega" 1 "$ESTADO"
check_docker "agente vivo: rebuild no reconstruye" no 'build --no-cache'

escenario dev; corre recreate
check        "sin agentes vivos: recreate sigue" 0 "$ESTADO"
check_docker "sin agentes vivos: recreate reconstruye" si 'up -d --build --force-recreate'

escenario dev
export DEVKIT_TEST_AGENTES_VIVOS="$(printf '4242\tDEVKIT-46\ttask-fix')"
corre recreate 0 --force
unset DEVKIT_TEST_AGENTES_VIVOS
check        "--force: recreate sigue con un agente vivo" 0 "$ESTADO"
check_docker "--force: recreate igual reconstruye" si 'up -d --build --force-recreate'

# --- Fuente de .devkit/devkit.toml antes de recrear/actualizar (DEVKIT-183) -
# mostrar_fuente_toml dice de qué origin/<rama> sale el .devkit/devkit.toml
# tras recrear (no el checkout vivo: /workspace no es un volumen y se pierde,
# DEVKIT-183) y la lista de domains/apt que sync_toml_env va a escribir en
# .env desde el checkout vivo. Si el checkout vivo difiere de origin/main,
# además avisa con el diff. El doble de "origin" es el mismo
# $TMP/origin/<rama>.toml que usa `devkit proxy`.
escenario dev
printf '[devkit]\ntemplate = "dev"\nproject  = "TEST"\ndomains  = ["a.com"]\n' > "$TMP/ws/.devkit/devkit.toml"
printf '[devkit]\ntemplate = "dev"\nproject  = "TEST"\ndomains  = ["a.com"]\n' > "$TMP/origin/main.toml"
corre recreate
check_salida "toml limpio: dice de dónde sale tras recrear" "se clona de nuevo desde origin/main @abc1234"
check        "toml limpio: no avisa de diferencias" no \
             "$(grep -q 'difiere de origin/main' "$OUT" && echo si || echo no)"
check        "toml limpio: recreate termina bien" 0 "$ESTADO"
check_docker "toml limpio: recreate igual reconstruye" si 'up -d --build --force-recreate'

escenario dev
printf '[devkit]\ntemplate = "dev"\nproject  = "TEST"\ndomains  = ["c.com"]\n' > "$TMP/ws/.devkit/devkit.toml"
printf '[devkit]\ntemplate = "dev"\nproject  = "TEST"\ndomains  = ["a.com"]\n' > "$TMP/origin/main.toml"
corre recreate
check_salida "toml sucio: avisa que difiere de origin/main" "difiere de origin/main"
check_salida "toml sucio: muestra el diff del campo domains" 'domains: checkout vivo "c\.com" -> origin/main "a\.com"'
check_salida "toml sucio: recuerda el camino correcto" "devkit proxy p --ref <rama>"
check        "toml sucio: igual recrea si se confirma" 0 "$ESTADO"
check_docker "toml sucio: igual reconstruye" si 'up -d --build --force-recreate'

# H3, DEVKIT-183: rebuild pasa por confirm_recreate igual que recreate, pero
# hasta ahora ningún caso lo ejercitaba con el toml sucio.
escenario dev
printf '[devkit]\ntemplate = "dev"\nproject  = "TEST"\ndomains  = ["c.com"]\n' > "$TMP/ws/.devkit/devkit.toml"
printf '[devkit]\ntemplate = "dev"\nproject  = "TEST"\ndomains  = ["a.com"]\n' > "$TMP/origin/main.toml"
corre rebuild
check_salida "rebuild con toml sucio avisa que difiere de origin/main" "difiere de origin/main"
check_docker "rebuild con toml sucio igual reconstruye desde cero" si 'build --no-cache'

# --- recreate/rebuild/update leen origin/<rama>, no el checkout vivo (DEVKIT-270) -
# Un PR -0 (dk --declarar) no hace pull en /workspace: con una card en curso el
# checkout vivo es la rama de la card, con otra lista que la de main. apt y
# domains van a .env desde origin/<rama> (la fuente que se
# reclona), no del checkout vivo.
env_de() { sed -n "s/^$1=//p" "$TMP/root/p/.env" | tail -1; }
toml_card='[devkit]\ntemplate = "dev"\nproject  = "TEST"\napt = ["jq"]\ndomains = ["card.com"]\n'
toml_main='[devkit]\ntemplate = "dev"\nproject  = "TEST"\napt = ["curl"]\ndomains = ["a.com"]\n'
escenario dev
printf "$toml_card" > "$TMP/ws/.devkit/devkit.toml"
printf "$toml_main" > "$TMP/origin/main.toml"
corre recreate
check        "recreate con checkout vivo en rama de card: termina bien" 0 "$ESTADO"
check        "recreate: apt sale de origin/main, no del checkout vivo" curl "$(env_de DEVKIT_EXTRA_APT)"
check        "recreate: domains salen de origin/main" a.com "$(env_de DEVKIT_ALLOW_DOMAINS)"
check_salida "recreate: dice de dónde salen domains" 'domains que se van a escribir en \.env \(de origin/main\): a\.com'
check_salida "recreate: avisa que apt difiere" 'apt: checkout vivo "jq" -> origin/main "curl"'

escenario dev
printf "$toml_card" > "$TMP/ws/.devkit/devkit.toml"
printf "$toml_main" > "$TMP/origin/main.toml"
corre rebuild
check        "rebuild con checkout vivo en rama de card: domains de origin/main" a.com "$(env_de DEVKIT_ALLOW_DOMAINS)"
check        "rebuild: apt de origin/main" curl "$(env_de DEVKIT_EXTRA_APT)"

escenario 0.1.0
printf "$toml_card" | sed 's/"dev"/"0.2.0"/' > "$TMP/ws/.devkit/devkit.toml"
printf "$toml_main" | sed 's/"dev"/"0.2.0"/' > "$TMP/origin/main.toml"
corre update
check        "update con checkout vivo en rama de card: apt de origin/main" curl "$(env_de DEVKIT_EXTRA_APT)"
check        "update: domains de origin/main" a.com "$(env_de DEVKIT_ALLOW_DOMAINS)"

# Si origin/<rama> no se lee, recreate se detiene antes de recrear y no toca
# .env: seguir con la lista del checkout vivo es el error que corrige esta card.
escenario dev
printf "$toml_card" > "$TMP/ws/.devkit/devkit.toml"
rm -f "$TMP/origin/main.toml"
printf 'DEVKIT_ALLOW_DOMAINS=previo.com\n' >> "$TMP/root/p/.env"
corre recreate
check        "origin/<rama> ilegible: recreate se detiene" 1 "$ESTADO"
check_salida "origin/<rama> ilegible: lo explica" "no se pudo leer \.devkit/devkit\.toml de origin/main"
check        "origin/<rama> ilegible: no toca .env" previo.com "$(env_de DEVKIT_ALLOW_DOMAINS)"
check_docker "origin/<rama> ilegible: no recrea" no 'force-recreate'
check        "origin/<rama> ilegible: no pide confirmar una destrucción" no \
             "$(grep -q 'Escribe "si"' "$OUT" && echo si || echo no)"

# update lee origin antes de tocar nada: con origin/<rama> ilegible sale con 1
# sin bajar el tarball ni cambiar DEVKIT_VERSION, para que el siguiente
# `update` no crea que ya está al día con la imagen vieja (H1, revisión del
# PR 157).
escenario 0.1.0
printf '[devkit]\ntemplate = "0.2.0"\nproject  = "TEST"\n' > "$TMP/ws/.devkit/devkit.toml"
rm -f "$TMP/origin/main.toml"
corre update
check        "update con origin/<rama> ilegible: se detiene" 1 "$ESTADO"
check_salida "update con origin/<rama> ilegible: lo explica" "no se pudo leer \.devkit/devkit\.toml de origin/main"
check        "update con origin/<rama> ilegible: DEVKIT_VERSION intacta" 0.1.0 "$(env_de DEVKIT_VERSION)"
check        "update con origin/<rama> ilegible: no baja el template" no \
             "$(grep -q 'actualizando template' "$OUT" && echo si || echo no)"

# DEVKIT-271: la versión destino de update también sale de origin/<rama>. Con el
# checkout vivo en una rama de card que aún declara la versión vieja y un PR de
# template-update ya mergeado en origin/main, update actualiza a la nueva y no
# responde "ya en <vieja>".
escenario 0.1.0
printf '[devkit]\ntemplate = "0.1.0"\nproject  = "TEST"\n' > "$TMP/ws/.devkit/devkit.toml"
printf '[devkit]\ntemplate = "0.2.0"\nproject  = "TEST"\n' > "$TMP/origin/main.toml"
corre update
check        "update con checkout vivo en template viejo y origin/main en el nuevo: termina bien" 0 "$ESTADO"
check_salida "update toma la versión destino de origin/main" "actualizando template 0\.1\.0 -> 0\.2\.0"
check        "update toma la versión destino de origin/main: DEVKIT_VERSION" 0.2.0 "$(env_de DEVKIT_VERSION)"
check        "update toma la versión destino de origin/main: no dice 'ya en'" no \
             "$(grep -q '^ya en ' "$OUT" && echo si || echo no)"

# Al revés: el checkout vivo ya declara la nueva (card que sube template) pero
# origin/main aún la vieja: no hay nada que actualizar.
escenario 0.1.0
printf '[devkit]\ntemplate = "0.2.0"\nproject  = "TEST"\n' > "$TMP/ws/.devkit/devkit.toml"
printf '[devkit]\ntemplate = "0.1.0"\nproject  = "TEST"\n' > "$TMP/origin/main.toml"
corre update
check_salida "update con checkout vivo adelantado a origin/main: ya está al día" "ya en 0\.1\.0"
check        "update con checkout vivo adelantado a origin/main: DEVKIT_VERSION intacta" 0.1.0 "$(env_de DEVKIT_VERSION)"

# Con la rama fijada al instanciar (DEVKIT_REPO_REF), lee esa rama y no main.
escenario dev
printf 'DEVKIT_REPO_REF=rama-x\n' > "$TMP/root/p/devkit.env"
printf "$toml_card" > "$TMP/ws/.devkit/devkit.toml"
printf "$toml_main" > "$TMP/origin/main.toml"
printf '[devkit]\ntemplate = "dev"\nproject  = "TEST"\ndomains = ["x.com"]\n' > "$TMP/origin/rama-x.toml"
corre recreate
check        "DEVKIT_REPO_REF: domains de origin/<esa rama>" x.com "$(env_de DEVKIT_ALLOW_DOMAINS)"

# H1, DEVKIT-183: up no llama a sync_toml_env (no escribe domains/apt en
# .env), así que muestra la lista que ya hay en .env -la que compose usa de
# verdad-, no la del checkout vivo. Se ve igual con el contenedor caído,
# porque se lee del Mac sin pasar por Docker.
escenario dev
printf 'DEVKIT_ALLOW_DOMAINS=b.com\nDEVKIT_EXTRA_APT=jq\n' >> "$TMP/root/p/.env"
corre up
check_salida "up muestra los domains efectivos de .env" 'domains que va a usar compose \(de \.env\): b\.com'
check_salida "up muestra el apt efectivo de .env" 'apt que va a usar compose \(de \.env\): jq'

escenario dev
printf 'DEVKIT_ALLOW_DOMAINS=b.com\nDEVKIT_EXTRA_APT=jq\n' >> "$TMP/root/p/.env"
corre up 1
check_salida "up sin contenedor igual muestra los domains efectivos" 'domains que va a usar compose \(de \.env\): b\.com'
check        "up sin contenedor no falla" 0 "$ESTADO"

escenario 0.1.0
printf '[devkit]\ntemplate = "0.2.0"\nproject  = "TEST"\ndomains  = ["c.com"]\n' > "$TMP/ws/.devkit/devkit.toml"
printf '[devkit]\ntemplate = "0.2.0"\nproject  = "TEST"\ndomains  = ["a.com"]\n' > "$TMP/origin/main.toml"
corre update
check_salida "update con toml sucio avisa antes de actualizar" "difiere de origin/main"
check_salida "update con toml sucio sigue tras confirmar" "actualizando template"
check        "update con toml sucio termina bien" 0 "$ESTADO"

escenario 0.1.0
printf '[devkit]\ntemplate = "0.2.0"\nproject  = "TEST"\ndomains  = ["a.com"]\n' > "$TMP/ws/.devkit/devkit.toml"
printf '[devkit]\ntemplate = "0.2.0"\nproject  = "TEST"\ndomains  = ["a.com"]\n' > "$TMP/origin/main.toml"
corre update
check        "update con toml limpio no avisa" no \
             "$(grep -q 'difiere de origin/main' "$OUT" && echo si || echo no)"
check_salida "update con toml limpio sigue de largo" "actualizando template"

# H2, DEVKIT-183: si el proyecto ya está en la versión destino (o en modo
# dev), update sale sin recrear nada; el aviso y la confirmación no deben
# pedirse antes de llegar a esa salida.
escenario dev
printf '[devkit]\ntemplate = "dev"\nproject  = "TEST"\ndomains  = ["c.com"]\n' > "$TMP/ws/.devkit/devkit.toml"
printf '[devkit]\ntemplate = "dev"\nproject  = "TEST"\ndomains  = ["a.com"]\n' > "$TMP/origin/main.toml"
corre update
check_salida "update en dev con toml sucio manda a recreate sin pedir confirmar" "usa 'devkit recreate p'"
check        "update en dev con toml sucio no avisa del diff" no \
             "$(grep -q 'difiere de origin/main' "$OUT" && echo si || echo no)"

# --- devkit proxy (DEVKIT-182) ------------------------------------------------
# Aplica al proxy los domains de una rama sin esperar el merge. El doble de
# "origin" es $TMP/origin/<rama>.toml (ver el doble de `docker exec` arriba).
env_domains() { sed -n 's/^DEVKIT_ALLOW_DOMAINS=//p' "$TMP/root/p/.env" | tail -1; }

escenario dev
printf '[devkit]\ntemplate = "dev"\nproject  = "TEST"\ndomains  = ["c.com"]\n' > "$TMP/ws/.devkit/devkit.toml"
printf '[devkit]\ntemplate = "dev"\nproject  = "TEST"\ndomains  = ["a.com"]\n' > "$TMP/origin/main.toml"
corre proxy
check        "proxy sin --ref: termina bien" 0 "$ESTADO"
check        "proxy sin --ref: une el checkout actual con main" "a.com c.com" "$(env_domains)"
check_docker "proxy sin --ref: recrea el proxy" si 'up -d --force-recreate proxy'
check_docker "proxy sin --ref: no reconstruye nada" no 'build'
check_docker "proxy sin --ref: no recrea todo el stack (solo proxy)" no 'up -d --build --force-recreate$'
check_salida "proxy sin --ref: imprime la lista resultante" 'dominios aplicados al proxy: a\.com c\.com'

escenario dev
printf '[devkit]\ntemplate = "dev"\nproject  = "TEST"\ndomains  = ["c.com"]\n' > "$TMP/ws/.devkit/devkit.toml"
printf '[devkit]\ntemplate = "dev"\nproject  = "TEST"\ndomains  = ["a.com"]\n' > "$TMP/origin/main.toml"
printf '[devkit]\ntemplate = "dev"\nproject  = "TEST"\ndomains  = ["b.com"]\n' > "$TMP/origin/rama-x.toml"
corre proxy 0 "--ref rama-x"
check        "proxy --ref: termina bien" 0 "$ESTADO"
check        "proxy --ref: une los domains de la rama con main, sin el checkout actual" \
             "a.com b.com" "$(env_domains)"
check_docker "proxy --ref: carga /run/devkit/env antes de fetch (H1)" si '/run/devkit/env'

escenario dev
printf '[devkit]\ntemplate = "dev"\nproject  = "TEST"\ndomains  = ["a.com"]\n' > "$TMP/origin/main.toml"
mkdir -p "$TMP/origin/feat"
printf '[devkit]\ntemplate = "dev"\nproject  = "TEST"\ndomains  = ["d.com"]\n' > "$TMP/origin/feat/X-1-algo.toml"
corre proxy 0 "--ref feat/X-1-algo"
check        "proxy --ref con slash: termina bien" 0 "$ESTADO"
check        "proxy --ref con slash: une los domains de la rama con main" \
             "a.com d.com" "$(env_domains)"

escenario dev
printf '[devkit]\ntemplate = "dev"\nproject  = "TEST"\ndomains  = ["a.com"]\n' > "$TMP/origin/main.toml"
printf 'DEVKIT_ALLOW_DOMAINS=previo.com\n' >> "$TMP/root/p/.env"
corre proxy 0 "--ref no-existe"
check        "proxy --ref inexistente: se detiene" 1 "$ESTADO"
check_salida "proxy --ref inexistente: lo explica" "no existe la rama 'no-existe' en origin"
check        "proxy --ref inexistente: no toca .env" "previo.com" "$(env_domains)"
check_docker "proxy --ref inexistente: no recrea el proxy" no 'force-recreate proxy'

escenario dev
corre proxy 1
check        "proxy con el contenedor apagado: se detiene" 1 "$ESTADO"
check_salida "proxy con el contenedor apagado: lo explica" "devkit-p no responde"
check_docker "proxy con el contenedor apagado: no recrea el proxy" no 'force-recreate proxy'

escenario dev
printf '[devkit]\ntemplate = "dev"\nproject  = "TEST"\n' > "$TMP/ws/.devkit/devkit.toml"
printf '[devkit]\ntemplate = "dev"\nproject  = "TEST"\n' > "$TMP/origin/main.toml"
corre proxy
check        "proxy sin domains declarados: no falla" 0 "$ESTADO"
check        "proxy sin domains declarados: deja la lista vacía" "" "$(env_domains)"

# --- Fuera de modo dev ------------------------------------------------------
escenario 0.1.0; corre recreate
check        "con versión etiquetada el contexto no cambia" MARCA-VIEJA "$(marca)"
check_docker "con versión etiquetada no se copia nada" no 'docker cp'
check_docker "con versión etiquetada se construye igual" si 'up -d'

escenario 0.1.0; corre rebuild
check        "rebuild etiquetado no cambia el contexto" MARCA-VIEJA "$(marca)"
check_docker "rebuild etiquetado no copia nada" no 'docker cp'

# --- update en modo dev -----------------------------------------------------
escenario dev; corre update
check_salida "update en dev manda a recreate" "usa 'devkit recreate p'"
check        "update en dev no toca el contexto" MARCA-VIEJA "$(marca)"
check_docker "update en dev no construye" no 'compose'

# DEVKIT-258 (H2): antes de esta card, `update` en modo dev solo mandaba a
# `recreate` y nunca tocaba bin/devkit: el aviso "'devkit update p' lo
# refresca" no tenía remedio real en este modo. Ahora sí, leído directo del
# workspace vivo del contenedor -no de $dir/template, que en dev solo se
# rearma en up/recreate/rebuild- sin tocar el contexto de build.
escenario dev; echo '# workspace nuevo' >> "$TMP/ws/devkit/host/devkit.sh"; corre update
check_salida "update en dev refresca bin/devkit" "devkit: comando devkit actualizado a dev"
check        "update en dev deja bin/devkit igual al workspace vivo" si \
             "$(cmp -s "$TMP/ws/devkit/host/devkit.sh" "$TMP/root/bin/devkit" && echo si || echo no)"
check        "update en dev con refresco sigue sin tocar el contexto de build" MARCA-VIEJA "$(marca)"
check_docker "update en dev con refresco no construye" no 'compose'
check        "update en dev con refresco termina bien" 0 "$ESTADO"

# DEVKIT-258 (H1): con etiqueta y ya en la versión destino, `update` salía
# con "ya en $target" sin tocar bin/devkit nunca: un proyecto que no corriera
# un update a una versión distinta se quedaba para siempre con el binario
# con el que se instaló. Ahora, aunque no haya nada que bajar, igual
# refresca bin/devkit contra el template ya instalado.
escenario 0.1.0; echo '# línea de más' >> "$TMP/root/bin/devkit"; corre update
check_salida "update ya en la versión destino: refresca bin/devkit" "devkit: comando devkit actualizado a 0\.1\.0"
check        "update ya en la versión destino: deja bin/devkit igual al template instalado" si \
             "$(cmp -s "$TMP/root/p/template/host/devkit.sh" "$TMP/root/bin/devkit" && echo si || echo no)"
check_salida "update ya en la versión destino: sigue diciendo que ya estaba en esa versión" "ya en 0\.1\.0"
check_docker "update ya en la versión destino no construye" no 'compose'
check        "update ya en la versión destino: termina bien" 0 "$ESTADO"

# --- update con un compose.yaml de antes de DEVKIT-463 ------------------------
# El compose.yaml del Mac solo lo escribe new-project.sh: uno viejo todavía
# declara el ARG EXTENSIONS, y `update` debe seguir igual.
escenario 0.1.0
printf '[devkit]\ntemplate = "0.2.0"\nproject  = "TEST"\n' > "$TMP/ws/.devkit/devkit.toml"
cp "$TMP/ws/.devkit/devkit.toml" "$TMP/origin/main.toml"
printf 'name: devkit-p\n    args:\n      EXTENSIONS: x\n' > "$TMP/root/p/compose.yaml"
corre update
check_salida "update con compose.yaml viejo sigue" "actualizando template"
check        "update con compose.yaml viejo: termina bien" 0 "$ESTADO"

# --- Avisos de los archivos del Mac -----------------------------------------
escenario dev; echo 'name: otro' > "$TMP/root/p/compose.yaml"; corre recreate
check_salida "compose.yaml del Mac desincronizado" "compose.yaml difiere del template"
check_salida "compose.yaml desincronizado en dev: el remedio es --ref" "reinstala con new-project\.sh p --ref <rama>"

# H8, DEVKIT-258: desde esta card el aviso también corre con etiqueta; ahí
# reinstalar con --ref pasaría el proyecto a modo dev.
escenario 0.1.0; echo 'name: otro' > "$TMP/root/p/compose.yaml"; corre up
check_salida "compose.yaml desincronizado con etiqueta: el remedio es --version" "reinstala con new-project\.sh p --version 0\.1\.0"
check        "compose.yaml desincronizado con etiqueta: no manda a --ref" no \
             "$(grep -q 'new-project.sh p --ref' "$OUT" && echo si || echo no)"

# H8, DEVKIT-258: en update, compose.yaml se compara contra el template de la
# etiqueta destino, no contra el que había antes de bajarla.
escenario 0.1.0
printf '[devkit]\ntemplate = "0.2.0"\nproject  = "TEST"\n' > "$TMP/ws/.devkit/devkit.toml"
cp "$TMP/ws/.devkit/devkit.toml" "$TMP/origin/main.toml"
cp "$TMP/root/p/compose.yaml" "$TMP/root/p/template/compose.yaml"
export DEVKIT_TEST_TARBALL_COMPOSE="name: devkit-p-0.2.0"
corre update
unset DEVKIT_TEST_TARBALL_COMPOSE
check_salida "update: avisa de un compose.yaml que cambió en la etiqueta destino" \
             "compose.yaml difiere del template; reinstala con new-project\.sh p --version 0\.2\.0"

escenario dev; echo '# línea de más' >> "$TMP/root/bin/devkit"; corre recreate
check_salida "comando devkit desincronizado" "el comando devkit difiere del template"

escenario dev; corre recreate
check        "con todo al día no se avisa de nada" no \
             "$(grep -q 'difiere del template' "$OUT" && echo si || echo no)"

# DEVKIT-258: antes de esta card, `up` nunca llamaba a warn_host_stale (solo
# corría dentro de sync_dev_template, en modo dev) y en un proyecto con
# etiqueta nadie se enteraba de un bin/devkit viejo hasta reinstalar a mano.
# Ahora corre también ahí, y en cualquier modo, con el remedio real.
escenario dev; echo '# línea de más' >> "$TMP/root/bin/devkit"; corre up
check_salida "comando devkit desincronizado: up también avisa" "el comando devkit difiere del template"
check_salida "comando devkit desincronizado: el remedio es 'devkit update', no reinstalar" \
             "el comando devkit difiere del template; 'devkit update p' lo refresca"

escenario 0.1.0; echo '# línea de más' >> "$TMP/root/bin/devkit"; corre up
check_salida "comando devkit desincronizado con etiqueta: up también avisa" "el comando devkit difiere del template"

# --- devkit update refresca bin/devkit (DEVKIT-258) --------------------------
# Antes, `update` bajaba el template pero nunca tocaba bin/devkit: el host
# quedaba en la versión del primer `new-project.sh` para siempre. Ahora, si
# el host/devkit.sh de la etiqueta que acaba de bajar difiere del bin/devkit
# instalado, lo copia a bin/devkit.new y lo renombra encima al terminar.
escenario 0.1.0
printf '[devkit]\ntemplate = "0.2.0"\nproject  = "TEST"\n' > "$TMP/ws/.devkit/devkit.toml"
cp "$TMP/ws/.devkit/devkit.toml" "$TMP/origin/main.toml"
export DEVKIT_TEST_TARBALL_HOST_MARCA="# marca-de-la-release-0.2.0"
corre update
unset DEVKIT_TEST_TARBALL_HOST_MARCA
check        "bin/devkit viejo: update lo deja igual al host/devkit.sh que acaba de bajar" si \
             "$(cmp -s "$TMP/root/p/template/host/devkit.sh" "$TMP/root/bin/devkit" && echo si || echo no)"
check        "bin/devkit viejo: le llega la marca de la release nueva" si \
             "$(grep -q 'marca-de-la-release-0.2.0' "$TMP/root/bin/devkit" && echo si || echo no)"
check_salida "bin/devkit viejo: avisa a qué versión quedó" "devkit: comando devkit actualizado a 0\.2\.0"
check        "bin/devkit viejo: no deja bin/devkit.new suelto" no \
             "$([ -e "$TMP/root/bin/devkit.new" ] && echo si || echo no)"
check        "bin/devkit viejo: queda ejecutable" si \
             "$([ -x "$TMP/root/bin/devkit" ] && echo si || echo no)"
check        "bin/devkit viejo: update termina bien" 0 "$ESTADO"

# Si bin/devkit ya viene desincronizado de antes (una release anterior a esta
# card, que nunca lo refrescó), update ya no repite a mitad de su propia
# ejecución el aviso "'devkit update p' lo refresca" (H5, DEVKIT-258: ese
# aviso, corriendo ya dentro de update, solo confundía) y de todas formas
# deja bin/devkit al día al terminar.
escenario 0.1.0
echo '# quedó de una release vieja, antes de DEVKIT-258' >> "$TMP/root/bin/devkit"
printf '[devkit]\ntemplate = "0.2.0"\nproject  = "TEST"\n' > "$TMP/ws/.devkit/devkit.toml"
cp "$TMP/ws/.devkit/devkit.toml" "$TMP/origin/main.toml"
corre update
check        "bin/devkit ya venía viejo: update no repite el aviso confuso a mitad de camino" no \
             "$(grep -q "el comando devkit difiere del template; 'devkit update p' lo refresca" "$OUT" && echo si || echo no)"
check        "bin/devkit ya venía viejo: igual queda al día tras actualizar" si \
             "$(cmp -s "$TMP/root/p/template/host/devkit.sh" "$TMP/root/bin/devkit" && echo si || echo no)"
check_salida "bin/devkit ya venía viejo: confirma el refresco" "devkit: comando devkit actualizado a 0\.2\.0"

# bin/devkit ya al día: update no dice nada de "actualizado" ni lo toca.
escenario 0.1.0
printf '[devkit]\ntemplate = "0.2.0"\nproject  = "TEST"\n' > "$TMP/ws/.devkit/devkit.toml"
cp "$TMP/ws/.devkit/devkit.toml" "$TMP/origin/main.toml"
corre update
check        "bin/devkit ya al día: update no dice que lo actualizó" no \
             "$(grep -q 'comando devkit actualizado' "$OUT" && echo si || echo no)"
check        "bin/devkit ya al día: update termina bien" 0 "$ESTADO"

# DEVKIT-258 (H1): si `compose up` falla a mitad de update, con `set -eu` el
# script corta ahí mismo. El refresco de bin/devkit no debe saltarse: el
# trap EXIT que arma refresh_host_devkit ya quedó registrado antes de
# invocar compose.
escenario 0.1.0
printf '[devkit]\ntemplate = "0.2.0"\nproject  = "TEST"\n' > "$TMP/ws/.devkit/devkit.toml"
cp "$TMP/ws/.devkit/devkit.toml" "$TMP/origin/main.toml"
export DEVKIT_TEST_TARBALL_HOST_MARCA="# marca-de-la-release-0.2.0"
export DEVKIT_TEST_COMPOSE_FAIL=1
corre update
unset DEVKIT_TEST_TARBALL_HOST_MARCA DEVKIT_TEST_COMPOSE_FAIL
check        "compose falla: update igual refresca bin/devkit" si \
             "$(cmp -s "$TMP/root/p/template/host/devkit.sh" "$TMP/root/bin/devkit" && echo si || echo no)"
check_salida "compose falla: igual avisa a qué versión quedó" "devkit: comando devkit actualizado a 0\.2\.0"
check        "compose falla: update termina con error" 1 "$ESTADO"

# --- bin/devkit es un solo comando para todos los proyectos (H6, DEVKIT-258) -
# Antes, refresh_host_devkit y warn_host_stale solo miraban si el archivo
# difería del template de un proyecto, sin saber qué versión quedó instalada
# de verdad: con dos proyectos en versiones distintas en el mismo Mac, el más
# viejo bajaba de versión el comando global y el más nuevo lo subía de
# vuelta, sin fin. $TMP/root/bin/devkit.version simula lo que otro proyecto
# ya dejó instalado.
escenario 0.1.0
echo '# línea de más' >> "$TMP/root/bin/devkit"
printf '1.2.0\n' > "$TMP/root/bin/devkit.version"
corre update
check        "otro proyecto ya dejó bin/devkit en 1.2.0: update del más viejo no lo toca" no \
             "$(grep -q 'comando devkit actualizado' "$OUT" && echo si || echo no)"
check        "otro proyecto ya dejó bin/devkit en 1.2.0: bin/devkit sigue con su marca" si \
             "$(grep -q 'línea de más' "$TMP/root/bin/devkit" && echo si || echo no)"
check        "otro proyecto ya dejó bin/devkit en 1.2.0: update del más viejo termina bien" 0 "$ESTADO"

escenario 0.1.0
echo '# línea de más' >> "$TMP/root/bin/devkit"
printf '1.2.0\n' > "$TMP/root/bin/devkit.version"
corre up
check        "otro proyecto ya dejó bin/devkit en 1.2.0: up del más viejo no pide bajarlo" no \
             "$(grep -q 'el comando devkit difiere del template' "$OUT" && echo si || echo no)"

escenario 0.1.0
echo '# línea de más' >> "$TMP/root/bin/devkit"
printf 'dev\n' > "$TMP/root/bin/devkit.version"
corre update
check        "bin/devkit instalado por un proyecto en dev: update con etiqueta no lo baja" no \
             "$(grep -q 'comando devkit actualizado' "$OUT" && echo si || echo no)"
# H10, DEVKIT-258: pero no calla: dice quién mantiene el comando.
check_salida "bin/devkit instalado por un proyecto en dev: update con etiqueta lo avisa" \
             "lo instaló un proyecto en modo dev y p \(0\.1\.0\) no lo reemplaza"

escenario 0.1.0
echo '# línea de más' >> "$TMP/root/bin/devkit"
printf 'dev\n' > "$TMP/root/bin/devkit.version"
corre up
check_salida "bin/devkit instalado por un proyecto en dev: up con etiqueta lo avisa" \
             "corre 'devkit update <proyecto-dev>' con ese workspace en main"
check        "bin/devkit instalado por un proyecto en dev: up no manda a 'devkit update p'" no \
             "$(grep -q "'devkit update p' lo refresca" "$OUT" && echo si || echo no)"

# Con una etiqueta instalada (no dev) que gana, el aviso de dev no aparece.
escenario 0.1.0
echo '# línea de más' >> "$TMP/root/bin/devkit"
printf '1.2.0\n' > "$TMP/root/bin/devkit.version"
corre up
check        "bin/devkit en una etiqueta más nueva: no habla de modo dev" no \
             "$(grep -q 'lo instaló un proyecto en modo dev' "$OUT" && echo si || echo no)"

# H9, DEVKIT-258: el camino positivo con devkit.version presente. Instalada
# 0.1.0 y update a 0.2.0 por el camino de descarga: refresca, y el trap deja
# devkit.version en la versión destino.
escenario 0.1.0
printf '0.1.0\n' > "$TMP/root/bin/devkit.version"
printf '[devkit]\ntemplate = "0.2.0"\nproject  = "TEST"\n' > "$TMP/ws/.devkit/devkit.toml"
cp "$TMP/ws/.devkit/devkit.toml" "$TMP/origin/main.toml"
export DEVKIT_TEST_TARBALL_HOST_MARCA="# marca-de-la-release-0.2.0"
corre update
unset DEVKIT_TEST_TARBALL_HOST_MARCA
check        "instalada 0.1.0, update a 0.2.0: refresca bin/devkit" si \
             "$(grep -q 'marca-de-la-release-0.2.0' "$TMP/root/bin/devkit" && echo si || echo no)"
check        "instalada 0.1.0, update a 0.2.0: devkit.version queda en 0.2.0" 0.2.0 \
             "$(cat "$TMP/root/bin/devkit.version" 2>/dev/null)"

# H9, DEVKIT-258: el camino de descarga tampoco baja un comando más nuevo.
# Instalada 1.2.0 y update a 0.2.0, con una etiqueta que sí trae otro
# host/devkit.sh: bin/devkit y devkit.version no cambian.
escenario 0.1.0
printf '1.2.0\n' > "$TMP/root/bin/devkit.version"
printf '[devkit]\ntemplate = "0.2.0"\nproject  = "TEST"\n' > "$TMP/ws/.devkit/devkit.toml"
cp "$TMP/ws/.devkit/devkit.toml" "$TMP/origin/main.toml"
export DEVKIT_TEST_TARBALL_HOST_MARCA="# marca-de-la-release-0.2.0"
corre update
unset DEVKIT_TEST_TARBALL_HOST_MARCA
check        "instalada 1.2.0, update a 0.2.0 por descarga: no lo actualiza" no \
             "$(grep -q 'comando devkit actualizado' "$OUT" && echo si || echo no)"
check        "instalada 1.2.0, update a 0.2.0 por descarga: bin/devkit no cambia" si \
             "$(cmp -s "$DEVKIT" "$TMP/root/bin/devkit" && echo si || echo no)"
check        "instalada 1.2.0, update a 0.2.0 por descarga: devkit.version sigue en 1.2.0" 1.2.0 \
             "$(cat "$TMP/root/bin/devkit.version" 2>/dev/null)"
check        "instalada 1.2.0, update a 0.2.0 por descarga: termina bien" 0 "$ESTADO"

# En dev, el refresco solo sigue al workspace vivo si su rama es main: una
# rama de card sin mergear no debe instalarse como el comando global.
escenario dev
echo '# workspace nuevo' >> "$TMP/ws/devkit/host/devkit.sh"
export DEVKIT_TEST_WS_BRANCH="fix/DEVKIT-999-algo"
corre update
unset DEVKIT_TEST_WS_BRANCH
check        "dev en una rama de card: update no instala su devkit.sh como comando global" no \
             "$(grep -q 'comando devkit actualizado' "$OUT" && echo si || echo no)"
check        "dev en una rama de card: bin/devkit no cambia" si \
             "$(cmp -s "$DEVKIT" "$TMP/root/bin/devkit" && echo si || echo no)"
check        "dev en una rama de card: update termina bien" 0 "$ESTADO"

# dev en main sigue ganando aunque otro proyecto ya haya dejado una versión
# con etiqueta más nueva instalada: dev sigue el main de este repo.
escenario dev
echo '# workspace nuevo' >> "$TMP/ws/devkit/host/devkit.sh"
printf '9.9.9\n' > "$TMP/root/bin/devkit.version"
corre update
check_salida "dev en main gana aunque haya una etiqueta más nueva instalada" "devkit: comando devkit actualizado a dev"

# --- case dentro de $( ) sin "(" de apertura (DEVKIT-265) --------------------
# El bash 3.2 de macOS (/bin/sh del Mac) cuenta paréntesis al leer $( ... ) y
# el ")" de un patrón sin "(" cierra la sustitución antes de tiempo. Dash, con
# el que corre esta suite, no falla, así que sin esta comprobación el error solo
# aparecería en el Mac. Imprime "archivo:línea: línea" por cada patrón sin "(".
# El detector reconoce el patrón por su posición, no por su forma (H1 de la
# revisión): es el primer texto tras `case ... in` y tras cada `;;` o `;&`, sea
# una palabra, un texto con comillas o espacios, o `a | b`, y esté en la línea
# del `case` o en una posterior. Lleva la profundidad de `$(` y `(` de una
# línea a otra: una sustitución que abre a mitad de línea o con un comentario
# al final también cuenta, y el `case` puede ir en la misma línea.
cat > "$TMP/case_sin_par.awk" <<'AWK'
BEGIN { depth = 0; st = 0; ncase = 0; hd = "" }
FNR == 1 { depth = 0; st = 0; ncase = 0; hd = "" }
# Cuerpo de un heredoc: es texto, no código.
hd != "" { l = $0; sub(/^\t+/, "", l); if (l == hd) hd = ""; next }
{
  linea = $0; n = length(linea); q = ""; i = 1
  while (i <= n) {
    c = substr(linea, i, 1); d = substr(linea, i + 1, 1)
    ant = (i == 1) ? " " : substr(linea, i - 1, 1)
    resto = substr(linea, i)
    if (c == "\\") { i += 2; continue }
    if (q == "\047") { if (c == "\047") q = ""; i++; continue }
    if (q == "\"") {
      if (c == "\"") q = ""
      else if (c == "$" && d == "(") { depth++; qs[depth] = q; q = ""; i++ }
      i++; continue
    }
    # st 2: se espera un patrón (tras `in` o tras `;;`).
    if (st == 2) {
      if (c ~ /[[:space:]]/) { i++; continue }
      if (c == "#") break
      if (resto ~ /^esac([[:space:];)&|]|$)/) { ncase--; st = 0; i += 4; continue }
      if (c == "(") { st = 3; pdepth = depth; i++; continue }
      if (cdepth[ncase] > 0) print FILENAME ":" FNR ": " linea
      st = 3; pdepth = depth
    }
    if (c == "\"" || c == "\047") { q = c; i++; continue }
    if (c == "$" && d == "(") { depth++; qs[depth] = ""; i += 2; continue }
    if (c == "(") { depth++; qs[depth] = ""; i++; continue }
    if (c == ")") {
      if (st == 3 && depth == pdepth) { st = 0; i++; continue }
      if (depth > 0) { q = qs[depth]; depth-- }
      i++; continue
    }
    if (st == 3) { i++; continue }
    if (c == "#" && ant ~ /[[:space:]]/) break
    if (c == ";" && (d == ";" || d == "&") && ncase > 0) {
      st = 2; i += 2
      if (substr(linea, i, 1) == "&") i++
      continue
    }
    if (ant ~ /[[:space:];(&|{]/) {
      if (st == 0 && resto ~ /^case([[:space:]]|$)/) { ncase++; cdepth[ncase] = depth; st = 1; i += 4; continue }
      if (st == 0 && ncase > 0 && resto ~ /^esac([[:space:];)&|]|$)/) { ncase--; i += 4; continue }
      if (st == 1 && resto ~ /^in([[:space:]]|$)/) { st = 2; i += 2; continue }
    }
    i++
  }
  if (match(linea, /<<-?[[:space:]]*["\047]?[A-Za-z_][A-Za-z_0-9]*/)) {
    h = substr(linea, RSTART, RLENGTH); sub(/^<<-?[[:space:]]*["\047]?/, "", h); hd = h
  }
}
AWK
case_sin_parentesis() {  # case_sin_parentesis <archivo>...
  awk -f "$TMP/case_sin_par.awk" "$@"
}
cat > "$TMP/case_malo.sh" <<'FIXTURE'
x="$(
  printf '%s\n' a | while IFS= read -r i; do
    case "$i" in
      *@*) echo con ;;
      (*)  echo sin ;;
    esac
  done
)"
FIXTURE
# Formas que el detector anterior no veía (H1): cada patrón sin "(" cuenta una.
cat > "$TMP/case_malo_forma.sh" <<'FIXTURE'
x="$(
  printf '%s\n' a | while IFS= read -r i; do
    case "$i" in
      *" $(echo x) "*) echo a ;;
      "a b") echo b ;;
      a | b) echo c ;;
      (*) echo d ;;
    esac
  done
)"
y="$(case "$1" in -*) shift ;; *) break ;; esac)"
z="$(printf a | while read -r i; do
  case "$i" in
    a) echo ;;
  esac
done
)"
w="$(  # comentario
  case "$1" in
    a) echo ;;
  esac
)"
FIXTURE
cat > "$TMP/case_bueno.sh" <<'FIXTURE'
x="$(
  printf '%s\n' a | while IFS= read -r i; do
    case "$i" in
      (*@*) echo con ;;
      (*)   echo sin ;;
    esac
  done
)"
y="$(case "$1" in (-*) shift ;; (*) break ;; esac)"
z="$(  # comentario
  case "$1" in
    ("a b") echo ;;
    (a | b) echo ;;
    (*" $(echo x) "*) echo ;;
  esac
)"
case "$x" in
  *) echo fuera de $( ) no importa ;;
esac
w="$(date)" ; case "$w" in a) echo ${#w} ;; *) echo $# ;; esac
FIXTURE
check "case sin \"(\" dentro de \$( ): el detector lo encuentra" 1 \
      "$(case_sin_parentesis "$TMP/case_malo.sh" | wc -l | tr -d ' ')"
check "case sin \"(\" con espacios, comillas, misma línea o \$( sin cerrar: el detector los encuentra" 7 \
      "$(case_sin_parentesis "$TMP/case_malo_forma.sh" | wc -l | tr -d ' ')"
check "case con \"(\" dentro de \$( ) o fuera de él: el detector calla" 0 \
      "$(case_sin_parentesis "$TMP/case_bueno.sh" | wc -l | tr -d ' ')"
sin_par="$(case_sin_parentesis "$HERE/devkit.sh" "$HERE/../../new-project.sh")"
check "devkit.sh y new-project.sh: ningún case en \$( ) sin \"(\" (bash 3.2)" "" "$sin_par"
[ -z "$sin_par" ] || printf '%s\n' "$sin_par" | sed 's/^/     /'

# --- /workspace en un volumen y reset-workspace (DEVKIT-478) -----------------
# El doble de docker modela el volumen (ver los casos `compose` y `volume`): un
# recrear conserva el /workspace solo si compose.yaml lo declara, y un
# workspace sin .git lo clona el bloque real de entrypoint.sh desde un repo
# local. El compose.yaml que se usa es el del template.
COMPOSE_REAL="$HERE/../compose.yaml"
check "compose.yaml monta el volumen en /workspace" 1 "$(grep -c '^      - workspace:/workspace$' "$COMPOSE_REAL")"
check "compose.yaml nombra el volumen por proyecto" 'name: workspace-${DEVKIT_PROJECT}' \
  "$(sed -n '/^volumes:/,/^secrets:/p' "$COMPOSE_REAL" | grep -A1 '^  workspace:' | sed -n 's/^    //p')"

export DEVKIT_TEST_ENTRYPOINT="$HERE/../entrypoint.sh"
ORIGEN_WS="$TMP/origen-ws.git"
git_t() { git -c user.name=t -c user.email=t@t "$@"; }
git init -q -b main "$TMP/semilla"
mkdir -p "$TMP/semilla/.devkit"
printf '[devkit]\ntemplate = "0.1.0"\nproject  = "TEST"\n' > "$TMP/semilla/.devkit/devkit.toml"
echo de-origin > "$TMP/semilla/README.md"
echo '*.local' > "$TMP/semilla/.gitignore"
git_t -C "$TMP/semilla" add -A
git_t -C "$TMP/semilla" commit -qm inicial
git clone -q --bare "$TMP/semilla" "$ORIGEN_WS"
export DEVKIT_TEST_REPO="$ORIGEN_WS"

# escenario_volumen: el workspace es un clon de origin con trabajo que solo
# vive ahí: un commit local, un stash, un archivo sin commit y un *.local.
escenario_volumen() {
  escenario 0.1.0
  rm -rf "$TMP/ws"
  git clone -q "$ORIGEN_WS" "$TMP/ws"
  cp "$COMPOSE_REAL" "$TMP/root/p/compose.yaml"
  cp "$COMPOSE_REAL" "$TMP/root/p/template/compose.yaml"
  cp "$TMP/ws/.devkit/devkit.toml" "$TMP/origin/main.toml"
  echo local > "$TMP/ws/local.txt"
  git_t -C "$TMP/ws" add local.txt
  git_t -C "$TMP/ws" commit -qm "commit solo local"
  echo guardado >> "$TMP/ws/README.md"
  git_t -C "$TMP/ws" stash -q
  echo sin-commit > "$TMP/ws/sucio.txt"
  echo secreto > "$TMP/ws/notas.local"
}
existe() { [ -e "$TMP/ws/$1" ] && echo si || echo no; }

escenario_volumen; corre recreate
check        "volumen: recreate termina bien" 0 "$ESTADO"
check_docker "volumen: recreate recrea de verdad" si 'up -d --build --force-recreate'
check        "volumen: lo sin commitear sobrevive a recreate" sin-commit "$(cat "$TMP/ws/sucio.txt" 2>/dev/null)"
check        "volumen: el commit local sobrevive a recreate" si "$(existe local.txt)"
check_salida "volumen: recreate dice que /workspace se conserva" "al recrear, /workspace se conserva"
check_salida "volumen: la confirmación lo dice también" "/workspace se conserva; lo escrito fuera"

escenario_volumen
grep -v -- '- workspace:/workspace' "$COMPOSE_REAL" > "$TMP/root/p/compose.yaml"
cp "$TMP/root/p/compose.yaml" "$TMP/root/p/template/compose.yaml"
DEVKIT_TEST_MOUNT="" corre recreate
check        "control sin volumen: recreate sí pierde lo sin commitear" no "$(existe sucio.txt)"
check        "control sin volumen: y vuelve a clonar" de-origin "$(cat "$TMP/ws/README.md" 2>/dev/null)"
check_salida "control sin volumen: la confirmación lo advierte" "Lo no committeado de /workspace, sandbox\.local incluido, se pierde"

# El primer arranque con el volumen: el contenedor vivo todavía no lo monta.
escenario_volumen
DEVKIT_TEST_MOUNT="" corre recreate
check_salida "primer volumen: recreate avisa que hoy sí se pierde" "primer arranque de p con /workspace en un volumen"
escenario_volumen
DEVKIT_TEST_MOUNT="" DEVKIT_TEST_RESPUESTA=no corre up
check        "primer volumen: up pide confirmación y se cancela" 1 "$ESTADO"
check_docker "primer volumen: up cancelado no levanta nada" no 'up -d'
escenario_volumen; corre up
check        "con volumen ya montado: up no pregunta" no \
             "$(grep -q 'Escribe "si"' "$OUT" && echo si || echo no)"
escenario_volumen; corre down
check_salida "con volumen: down dice que /workspace se conserva" "/workspace se conserva"

escenario_volumen
DEVKIT_TEST_AGENTES_VIVOS="$(printf '4242\tDEVKIT-46\ttask-fix')" corre reset-workspace
check        "reset: con un agente vivo se detiene" 1 "$ESTADO"
check_salida "reset: lista el agente vivo" "DEVKIT-46.*task-fix"
check_docker "reset: con agente vivo no borra el volumen" no 'volume rm'
check_docker "reset: con agente vivo no quita el contenedor" no ' rm -s -f dev'
check        "reset: con agente vivo el workspace sigue" si "$(existe sucio.txt)"
DEVKIT_TEST_AGENTES_VIVOS="$(printf '4242\tDEVKIT-46\ttask-fix')" corre reset-workspace 0 --force
check        "reset: --force no salta un agente vivo" 1 "$ESTADO"
check_docker "reset: --force con agente vivo no borra el volumen" no 'volume rm'

EPICA='{"clave":"TEST-1","estado":"En progreso","nivel":"Épica"}'
TAREA='{"clave":"TEST-7","estado":"En progreso","nivel":"Tarea"}'
escenario_volumen
DEVKIT_TEST_ACTIVAS="[$EPICA,$TAREA]" corre reset-workspace 0 --force
check        "reset: card En progreso lo detiene, también con --force" 1 "$ESTADO"
check_salida "reset: nombra la card en curso" "TEST-7"
check        "reset: no nombra la Épica como card en curso" no \
             "$(grep -q 'TEST-1' "$OUT" && echo si || echo no)"
check_docker "reset: con card en curso no borra el volumen" no 'volume rm'

escenario_volumen; DEVKIT_TEST_ACTIVAS="[$EPICA]" corre reset-workspace
check        "reset: una Épica sin Tareas en curso no lo detiene" 0 "$ESTADO"
check_docker "reset: con solo la Épica borra el volumen" si 'volume rm'

escenario_volumen; DEVKIT_TEST_RESPUESTA=no corre reset-workspace
check        "reset: sin confirmar no hace nada" 1 "$ESTADO"
check_docker "reset: sin confirmar no borra el volumen" no 'volume rm'
check        "reset: sin confirmar el workspace sigue" si "$(existe sucio.txt)"

escenario_volumen; DEVKIT_TEST_AGENTE_TARDE=1 corre reset-workspace
check        "reset: un agente que aparece tras confirmar lo detiene" 1 "$ESTADO"
check_docker "reset: agente tardío, no borra el volumen" no 'volume rm'

escenario_volumen; corre reset-workspace
check        "reset: termina bien" 0 "$ESTADO"
check_salida "reset: lista los cambios sin commit" '\?\? sucio\.txt'
check_salida "reset: lista los commits locales" "commit solo local"
check_salida "reset: lista los stashes" "WIP on main"
check_salida "reset: lista los ignorados" "notas\.local"
check_salida "reset: dice que sandbox.local no tiene respaldo" "sandbox\.local: SIN respaldo"
check_docker "reset: borra el volumen del proyecto" si '^docker volume rm workspace-p$'
check        "reset: vacía lo sin commitear" no "$(existe sucio.txt)"
check        "reset: vacía el commit local" no "$(existe local.txt)"
check        "reset: vuelve a clonar desde origin" de-origin "$(cat "$TMP/ws/README.md" 2>/dev/null)"
check_salida "reset: lo confirma" "vaciado y clonado de nuevo desde origin/main"

escenario_volumen
mkdir -p "$TMP/ws/sandbox.local"
echo x > "$TMP/ws/sandbox.local/datos.csv"
DEVKIT_TEST_RESPUESTA=no corre reset-workspace
check_salida "sandbox: reset lo da por perdido entero" "sandbox\.local: SIN respaldo, se pierde entero"
check_salida "sandbox: reset lista lo que hay" "sandbox\.local/datos\.csv"

escenario_volumen; DEVKIT_TEST_VOLUME_RM_FAIL=1 corre reset-workspace
check        "reset: si el volumen no se puede borrar, falla" 1 "$ESTADO"
check_docker "reset: y levanta de nuevo el contenedor" si 'compose .* up -d'
check        "reset: y el workspace sigue" si "$(existe sucio.txt)"

escenario_volumen; DEVKIT_TEST_NOTION_FAIL=1 corre reset-workspace
check        "reset: sin poder consultar las cards se detiene" 1 "$ESTADO"
check_docker "reset: sin consulta de cards no borra" no 'volume rm'
escenario_volumen; DEVKIT_TEST_NOTION_FAIL=1 corre reset-workspace 0 --force
check        "reset: --force salta lo que no se puede comprobar" 0 "$ESTADO"
check        "reset: --force vacía el workspace" no "$(existe sucio.txt)"

escenario_volumen; corre reset-workspace 1
check        "reset: contenedor apagado, se detiene" 1 "$ESTADO"
check_docker "reset: contenedor apagado, no borra" no 'volume rm'
escenario_volumen; corre reset-workspace 1 --force
check        "reset: contenedor apagado con --force sigue" 0 "$ESTADO"
check_salida "reset: apagado, dice que no puede listar" "no se puede listar"
check        "reset: apagado, vacía y clona" no "$(existe sucio.txt)"

escenario dev; corre reset-workspace
check        "reset: compose.yaml sin volumen, se niega" 1 "$ESTADO"
check_salida "reset: compose.yaml sin volumen, lo explica" "no declara el volumen"
check_docker "reset: compose.yaml sin volumen, no toca nada" no 'volume rm|compose '
# El aviso de versión del arranque, con el bloque real de entrypoint.sh.
aviso_version() {  # aviso_version <template del checkout> <versión de la imagen>
  mkdir -p "$TMP/aviso/.devkit"
  printf '[devkit]\ntemplate = "%s"\n' "$1" > "$TMP/aviso/.devkit/devkit.toml"
  WS="$TMP/aviso" DEVKIT_VERSION="$2" DEVKIT_PROJECT=p bash -c '
    warn() { echo "$*"; }
    eval "$(sed -n "/^# --- 5. Versión/,/^# --- 6. Sandbox/p" "$1")"' bash "$DEVKIT_TEST_ENTRYPOINT" >"$OUT" 2>&1
}
aviso_version 0.9.0 0.10.0
check_salida "arranque: checkout atrasado, pide git pull" "haz .git pull. en"
check        "arranque: checkout atrasado, no manda a devkit update" no \
             "$(grep -q 'devkit update' "$OUT" && echo si || echo no)"
aviso_version 0.10.0 0.9.0
check_salida "arranque: imagen atrasada, pide devkit update" "ejecuta .devkit update p."
unset DEVKIT_TEST_REPO DEVKIT_TEST_ENTRYPOINT

# --- devkit code (retirado, DEVKIT-463) ---------------------------------------
escenario dev; corre code
check        "code: ya no es un comando, sale con 1" 1 "$ESTADO"
check_salida "code: muestra la ayuda" "devkit shell <proyecto>"
check        "code: la ayuda no lo lista" no \
             "$(grep -q 'devkit code' "$OUT" && echo si || echo no)"
check        "code: no llama a docker" no \
             "$([ -s "$DEVKIT_TEST_LOG" ] && echo si || echo no)"

# --- wait_ready (DEVKIT-159) --------------------------------------------------
# `devkit shell` espera el arranque hasta 10 min mostrando el
# avance, en vez de rendirse a los 120 s con puntos que no dicen nada; y
# cortan antes del límite si el contenedor no está corriendo, en vez de
# esperar a uno muerto.

# El marcador tarda en aparecer (arranque en frío): sigue esperando, muestra
# la última línea [devkit] del log mientras tanto, y continúa en cuanto
# aparece.
escenario dev
export DEVKIT_TEST_WAIT_SLEEP=0 DEVKIT_TEST_READY_AFTER=3 COLUMNS=200 \
  DEVKIT_TEST_LOGS_CONTENT='[devkit] corriendo .devkit/setup.sh del proyecto'
corre shell
unset DEVKIT_TEST_WAIT_SLEEP DEVKIT_TEST_READY_AFTER COLUMNS DEVKIT_TEST_LOGS_CONTENT
check        "wait_ready: espera y sigue en cuanto aparece el marcador" 0 "$ESTADO"
check_salida "wait_ready: muestra la última línea [devkit] del log mientras espera" \
             "corriendo \.devkit/setup\.sh del proyecto"
check_docker "wait_ready: tras esperar, shell igual entra" si 'exec -it devkit-p zsh'
check_docker "wait_ready: consulta docker logs del arranque actual mientras espera" si \
             '^docker logs --since [^[:space:]]+ devkit-p$'

# La línea de avance se recorta al ancho de la terminal: con un prefijo de
# ~47 columnas y una línea real de entrypoint.sh de más de 200 caracteres, no
# debe pasar de 80 columnas ni saltar de fila (H1, DEVKIT-159).
escenario dev
export DEVKIT_TEST_WAIT_SLEEP=0 DEVKIT_TEST_READY_AFTER=3 COLUMNS=80 \
  DEVKIT_TEST_LOGS_CONTENT="[devkit] $(printf 'x%.0s' $(seq 1 200))"
corre shell
unset DEVKIT_TEST_WAIT_SLEEP DEVKIT_TEST_READY_AFTER COLUMNS DEVKIT_TEST_LOGS_CONTENT
esc="$(printf '\033')"
mas_larga="$(grep -o $'\r[^\r]*' "$OUT" | tr -d '\r' | sed "s/${esc}\\[K\$//" | awk '{ print length }' | sort -rn | head -1)"
check "wait_ready: recorta la línea de avance al ancho de la terminal" 79 "${mas_larga:-0}"

# El servicio `dev` corre con tty: true, así que docker logs devuelve cada
# línea terminada en \r\n. Si no se limpia ese \r, printf '\r%s\033[K' vuelve
# a la columna 0 con él y \033[K borra la fila entera: el avance queda en
# blanco durante toda la espera (H4, DEVKIT-159).
escenario dev
export DEVKIT_TEST_WAIT_SLEEP=0 DEVKIT_TEST_READY_AFTER=3 COLUMNS=200 \
  DEVKIT_TEST_LOGS_CONTENT="$(printf '\033[1;34m[devkit]\033[0m clonando repo\r')"
corre shell
unset DEVKIT_TEST_WAIT_SLEEP DEVKIT_TEST_READY_AFTER COLUMNS DEVKIT_TEST_LOGS_CONTENT
check_salida "wait_ready: quita el \\r final bajo tty antes de imprimir el avance" \
             $'clonando repo\033\\[K'

# El contenedor no está corriendo: corta de inmediato con el estado real, sin
# esperar el límite.
escenario dev
export DEVKIT_TEST_DOWN_STATUS=Exited
corre shell 1
unset DEVKIT_TEST_DOWN_STATUS
check        "wait_ready: contenedor no corriendo corta antes del límite" 1 "$ESTADO"
check_salida "wait_ready: nombra el estado y manda a levantarlo" \
             "el contenedor devkit-p no está corriendo \(estado Exited\); levántalo con 'devkit up p'"
check_docker "wait_ready: contenedor no corriendo no abre un shell" no 'exec -it devkit-p zsh'

# El marcador nunca aparece: corta al llegar al límite, no antes ni después.
escenario dev
export DEVKIT_TEST_WAIT_MAX=2 DEVKIT_TEST_WAIT_SLEEP=0 DEVKIT_TEST_READY_NEVER=1
corre shell
unset DEVKIT_TEST_WAIT_MAX DEVKIT_TEST_WAIT_SLEEP DEVKIT_TEST_READY_NEVER
check        "wait_ready: si el marcador nunca aparece corta en el límite" 1 "$ESTADO"
check_salida "wait_ready: al llegar al límite manda a los logs" \
             "el arranque no terminó en 2 s; mira 'devkit logs p'"
check_docker "wait_ready: al llegar al límite sigue viendo el contenedor corriendo" si \
             '^docker inspect -f \{\{\.State\.Running\}\} devkit-p$'

# --- devkit awake ------------------------------------------------------------
# caffeinate_doble <presente|ausente>: el doble registra la llamada y ejecuta lo
# que envuelve, como el de verdad; así se ve que `docker wait` corre dentro de
# la aserción y no antes ni después (DEVKIT-66).
caffeinate_doble() {
  if [ "$1" = "ausente" ]; then
    rm -f "$TMP/bin/caffeinate"
  else
    cat >"$TMP/bin/caffeinate" <<'FIN'
#!/bin/sh
echo "caffeinate $*" >> "$DEVKIT_TEST_LOG"
[ "$1" = -i ] && shift
exec "$@"
FIN
    chmod +x "$TMP/bin/caffeinate"
  fi
}

caffeinate_doble presente
escenario dev; corre awake
check        "awake con contenedor vivo termina bien" 0 "$ESTADO"
check_docker "awake envuelve docker wait en caffeinate -i" si '^caffeinate -i docker wait devkit-p$'
check_docker "awake espera al contenedor" si '^docker wait devkit-p$'
check_salida "awake dice cómo soltarlo" "Ctrl-C para soltar"

escenario dev; corre awake 1
check        "awake sin contenedor falla" 1 "$ESTADO"
check_salida "awake sin contenedor lo explica" "no está corriendo"
check_docker "awake sin contenedor no llama a caffeinate" no '^caffeinate'

caffeinate_doble ausente
escenario dev; corre awake
check        "awake sin caffeinate falla" 1 "$ESTADO"
check_salida "awake sin caffeinate lo explica" "solo funciona en macOS"
check_docker "awake sin caffeinate no espera al contenedor" no 'docker wait'

corre nada
check_salida "la ayuda lista awake" "devkit awake <proyecto>"

# --- Proyecto recién instanciado trae .devkit/verify.sh (DEVKIT-447) ----------
# El arranque (entrypoint.sh) crea .devkit/devkit.toml en un repo nuevo y, en
# el mismo paso, llama a verify-seed.sh con la plantilla del template. Aquí se
# ejecuta ese mismo script sobre un repo vacío y se comprueba que lo que deja
# sirve: es ejecutable, está comentado, corre con verify-run.sh (lo que usa
# task-submit.sh) y detiene un .sh de sintaxis rota. La entrega completa con
# task-submit.sh la cubre `devkit-run.sh --test`.
SEED="$HERE/../scripts/verify-seed.sh"
VERIFY_RUN="$HERE/../scripts/verify-run.sh"
nuevo="$TMP/proyecto-nuevo"
mkdir -p "$nuevo"
git -C "$nuevo" init -q
check "proyecto nuevo: nace sin .devkit/verify.sh" no "$([ -e "$nuevo/.devkit/verify.sh" ] && echo si || echo no)"
bash "$SEED" "$nuevo" "$HERE/.." >/dev/null 2>&1
check "proyecto nuevo: verify-seed termina bien" 0 "$?"
check "proyecto nuevo: trae .devkit/verify.sh" si "$([ -f "$nuevo/.devkit/verify.sh" ] && echo si || echo no)"
check "proyecto nuevo: .devkit/verify.sh es ejecutable" si "$([ -x "$nuevo/.devkit/verify.sh" ] && echo si || echo no)"
check "proyecto nuevo: verify.sh es bash válido" 0 "$(bash -n "$nuevo/.devkit/verify.sh" >/dev/null 2>&1; echo $?)"
check "proyecto nuevo: verify.sh corre bash -n sobre los .sh" 1 "$(grep -c '^  if ! salida=$(bash -n "$f" 2>&1); then' "$nuevo/.devkit/verify.sh")"
check "proyecto nuevo: verify.sh avisa que es del proyecto" si \
  "$(grep -q 'Este archivo es TUYO' "$nuevo/.devkit/verify.sh" && echo si || echo no)"
check "proyecto nuevo: verify.sh deja los linters y pruebas comentados" 0 \
  "$(grep -cE '^[[:space:]]*(uv run|ruff|pytest|npm|dbt) ' "$nuevo/.devkit/verify.sh")"
salida=$(DEVKIT_WS="$nuevo" bash "$VERIFY_RUN" 2>&1); rc=$?
check "proyecto nuevo: verify-run lo corre y pasa" 0 "$rc"
check "proyecto nuevo: verify-run lo dice" 1 "$(printf '%s' "$salida" | grep -c 'verify.sh pasó')"
printf '#!/usr/bin/env bash\nif then\n' > "$nuevo/roto.sh"
salida=$(DEVKIT_WS="$nuevo" bash "$VERIFY_RUN" 2>&1); rc=$?
check "proyecto nuevo: un .sh roto detiene la verificación" 1 "$rc"
check "proyecto nuevo: nombra el .sh roto" 1 "$(printf '%s' "$salida" | grep -c 'bash -n falló en roto.sh')"
rm -f "$nuevo/roto.sh"
printf '#!/usr/bin/env bash\n# del proyecto\nexit 0\n' > "$nuevo/.devkit/verify.sh"
bash "$SEED" "$nuevo" "$HERE/.." >/dev/null 2>&1
check "proyecto con verify.sh propio: verify-seed no lo pisa" "# del proyecto" "$(sed -n 2p "$nuevo/.devkit/verify.sh")"
check "entrypoint.sh deja el verify.sh por defecto al crear devkit.toml" 1 \
  "$(grep -c 'verify-seed.sh' "$HERE/../entrypoint.sh")"
check "task-submit.sh corre .devkit/verify.sh con verify-run.sh" 1 \
  "$(grep -c '^VERIFY_RUN="\$HERE/verify-run.sh"' "$HERE/../scripts/task-submit.sh")"
check "el núcleo ya no lee la clave python" 0 \
  "$(cat "$HERE/../entrypoint.sh" "$HERE/devkit.sh" | grep -cE "toml_(field|list) python|toml_python|UV_PYTHON")"

# --- .devkit/setup.sh: el arranque del proyecto (DEVKIT-451) --------------------
# entrypoint.sh llama a setup-run.sh en cada arranque, tras clonar el workspace y
# antes de los bucles. Aquí se ejecuta setup-run.sh directamente sobre un
# workspace temporal. El entrypoint traduce cualquier salida distinta de cero a
# un aviso y sigue: que el script salga 0, 1 o 124 es lo que se prueba, no el
# contenedor entero.
SETUP_SEED="$HERE/../scripts/setup-seed.sh"
SETUP_RUN="$HERE/../scripts/setup-run.sh"
sw="$TMP/proyecto-setup"
mkdir -p "$sw/.devkit"
export DEVKIT_SETUP_KILL_AFTER=1
# Sin la imagen no hay usuario `devsetup`: un doble de devkit-setpriv corre el
# comando como quien prueba (DEVKIT-452). El cambio de usuario real se prueba
# más abajo, dentro de un contenedor. El doble anota el entorno que recibe y no
# corre el `kill -1` del final: mataría los procesos de quien prueba.
cat > "$TMP/devkit-setpriv" <<'EOF'
#!/bin/sh
env >>"${0%/*}/entorno-setpriv"
u=${1#--reuid=}
shift 2
[ "$*" = "id -u" ] && { echo "$u"; exit 0; }
case "$*" in *"kill -KILL -1"*) exit 0 ;; esac
exec "$@"
EOF
chmod +x "$TMP/devkit-setpriv"
export DEVKIT_SETUP_HELPER="$TMP/devkit-setpriv" DEVKIT_SETUP_USER=nobody \
  DEVKIT_SETUP_SECRETS="$TMP/no-hay-secreto"

# Sin script: no imprime nada y sale 0 (el arranque sigue sin ruido).
salida=$(DEVKIT_WS="$sw" bash "$SETUP_RUN" 2>&1); rc=$?
check "setup: sin script sale 0" 0 "$rc"
check "setup: sin script no imprime nada" "" "$salida"

# Script que pasa: corre desde la raíz del workspace, sin stdin, y lo dice.
cat > "$sw/.devkit/setup.sh" <<'EOF'
#!/usr/bin/env bash
pwd > .devkit/setup.pwd
if read -r -t 1 _; then echo hay-stdin > .devkit/setup.stdin; else echo sin-stdin > .devkit/setup.stdin; fi
echo instalado
EOF
salida=$(echo ruido | DEVKIT_WS="$sw" bash "$SETUP_RUN" 2>&1); rc=$?
check "setup: script que pasa sale 0" 0 "$rc"
check "setup: script que pasa lo dice" 1 "$(printf '%s' "$salida" | grep -c 'setup.sh pasó')"
check "setup: corre desde la raíz del workspace" "$(cd "$sw" && pwd -P)" "$(cat "$sw/.devkit/setup.pwd" 2>/dev/null)"
check "setup: corre sin stdin" "sin-stdin" "$(cat "$sw/.devkit/setup.stdin" 2>/dev/null)"

# Idempotente por contrato: dos corridas seguidas del mismo script, mismo resultado.
DEVKIT_WS="$sw" bash "$SETUP_RUN" >/dev/null 2>&1
check "setup: repetirlo sigue pasando" 0 "$?"

# Script que falla: sale 1 y muestra el final de su salida, sin decir TIMEOUT.
printf '#!/usr/bin/env bash\necho "pip roto" >&2\nexit 3\n' > "$sw/.devkit/setup.sh"
salida=$(DEVKIT_WS="$sw" bash "$SETUP_RUN" 2>&1); rc=$?
check "setup: script que falla sale 1" 1 "$rc"
check "setup: script que falla dice la salida del script" 1 "$(printf '%s' "$salida" | grep -c 'salida 3')"
check "setup: script que falla muestra su salida" 1 "$(printf '%s' "$salida" | grep -c 'pip roto')"
check "setup: script que falla no dice TIMEOUT" 0 "$(printf '%s' "$salida" | grep -c 'TIMEOUT')"

# Script que se cuelga: lo corta el timeout (124), incluidos los hijos del grupo,
# y avisa sin retener el arranque.
printf '#!/usr/bin/env bash\necho "empiezo"\nsleep 300 &\nsleep 300\n' > "$sw/.devkit/setup.sh"
inicio=$SECONDS
salida=$(DEVKIT_SETUP_TIMEOUT=2 DEVKIT_WS="$sw" bash "$SETUP_RUN" 2>&1); rc=$?
dur=$((SECONDS - inicio))
check "setup: script colgado sale 124" 124 "$rc"
check "setup: script colgado dice TIMEOUT" 1 "$(printf '%s' "$salida" | grep -c 'setup-run: TIMEOUT')"
check "setup: script colgado muestra lo que alcanzó a escribir" 1 "$(printf '%s' "$salida" | grep -c 'empiezo')"
check "setup: script colgado termina rápido (no espera al sleep)" si "$([ "$dur" -lt 20 ] && echo si || echo no)"
# Un script que ignora SIGTERM lo remata SIGKILL tras la gracia.
printf '#!/usr/bin/env bash\ntrap "" TERM\nwhile :; do sleep 1; done\n' > "$sw/.devkit/setup.sh"
inicio=$SECONDS
DEVKIT_SETUP_TIMEOUT=2 DEVKIT_WS="$sw" bash "$SETUP_RUN" >/dev/null 2>&1; rc=$?
dur=$((SECONDS - inicio))
check "setup: script que ignora SIGTERM también se detiene (124)" 124 "$rc"
check "setup: script que ignora SIGTERM termina rápido" si "$([ "$dur" -lt 20 ] && echo si || echo no)"
# Una variable inválida se rechaza, nunca equivale a "sin límite".
DEVKIT_SETUP_TIMEOUT=0 DEVKIT_WS="$sw" bash "$SETUP_RUN" >/dev/null 2>&1
check "setup: DEVKIT_SETUP_TIMEOUT=0 se rechaza" 1 "$?"
unset DEVKIT_SETUP_KILL_AFTER

# DEVKIT-452: sin cómo aislarlo, setup.sh no corre.
printf '#!/usr/bin/env bash\ntouch corrio\n' > "$sw/.devkit/setup.sh"
salida=$(DEVKIT_SETUP_HELPER="$TMP/no-existe" DEVKIT_WS="$sw" bash "$SETUP_RUN" 2>&1); rc=$?
check "setup: sin el ayudante sale 1" 1 "$rc"
check "setup: sin el ayudante pide rebuild" 1 "$(printf '%s' "$salida" | grep -c 'devkit rebuild')"
echo x > "$TMP/secreto-legible"
DEVKIT_SETUP_SECRETS="$TMP/secreto-legible" DEVKIT_WS="$sw" bash "$SETUP_RUN" >/dev/null 2>&1
check "setup: con un secreto legible sale 1" 1 "$?"
check "setup: sin aislamiento, setup.sh no llega a correr" no "$([ -e "$sw/corrio" ] && echo si || echo no)"

# H1 (PR 167): tope + gracia por defecto de setup.sh, holgadamente bajo la
# espera de wait_ready; si no, un setup.sh colgado deja a `devkit shell` fuera.
set_tope=$(sed -n 's/^limite=\${DEVKIT_SETUP_TIMEOUT:-\([0-9]*\)}.*/\1/p' "$SETUP_RUN")
set_gracia=$(sed -n 's/^gracia=\${DEVKIT_SETUP_KILL_AFTER:-\([0-9]*\)}.*/\1/p' "$SETUP_RUN")
espera_max=$(sed -n 's/^[[:space:]]*max="\${DEVKIT_TEST_WAIT_MAX:-\([0-9]*\)}".*/\1/p' "$HERE/devkit.sh")
check "setup: tope + gracia dejan al menos 120 s al resto del arranque" si \
  "$([ -n "$set_tope" ] && [ -n "$set_gracia" ] && [ -n "$espera_max" ] && [ $((set_tope + set_gracia + 120)) -le "$espera_max" ] && echo si || echo no)"

# H2 (PR 167): setup.sh no ve los tokens del contenedor, pero sí lo mínimo.
: > "$TMP/entorno-setpriv"
printf '#!/usr/bin/env bash\nprintf "%%s|%%s|%%s|%%s\\n" "${BWS_ACCESS_TOKEN:-}" "${CLAUDE_CODE_OAUTH_TOKEN:-}" "${GH_TOKEN:-}" "${HTTPS_PROXY:-}" > .devkit/setup.env\n[ -n "${HOME:-}" ] && [ -n "${PATH:-}" ]\n' > "$sw/.devkit/setup.sh"
BWS_ACCESS_TOKEN=secreto1 CLAUDE_CODE_OAUTH_TOKEN=secreto2 GH_TOKEN=secreto3 HTTPS_PROXY=http://proxy:8888 \
  DEVKIT_WS="$sw" bash "$SETUP_RUN" >/dev/null 2>&1
check "setup: sale 0 con el entorno mínimo (HOME y PATH presentes)" 0 "$?"
check "setup: no ve BWS_ACCESS_TOKEN, CLAUDE_CODE_OAUTH_TOKEN ni GH_TOKEN, pero sí el proxy" "|||http://proxy:8888" "$(cat "$sw/.devkit/setup.env" 2>/dev/null)"
# DEVKIT-452: nada de lo que corre como `devsetup` lleva los tokens.
check "setup: ninguna llamada a devkit-setpriv lleva los tokens" 0 "$(grep -c '=secreto[123]$' "$TMP/entorno-setpriv")"

# DEVKIT-452: las rutas protegidas que setup.sh crea no quedan; lo demás sí.
printf '#!/usr/bin/env bash\nmkdir -p .vscode && echo x > .vscode/tasks.json\necho x > .mcp.json\necho x > CLAUDE.local.md\necho x > propio\n' > "$sw/.devkit/setup.sh"
salida=$(DEVKIT_WS="$sw" bash "$SETUP_RUN" 2>&1); rc=$?
check "setup: crear rutas protegidas no hace fallar el arranque" 0 "$rc"
check "setup: borra las rutas protegidas que creó" 0 "$(ls -d "$sw/.vscode" "$sw/.mcp.json" "$sw/CLAUDE.local.md" 2>/dev/null | grep -c .)"
check "setup: avisa qué rutas borró" 3 "$(printf '%s' "$salida" | grep -c 'lo borré')"
check "setup: lo demás que creó se queda" si "$([ -f "$sw/propio" ] && echo si || echo no)"
echo previo > "$sw/.mcp.json"
DEVKIT_WS="$sw" bash "$SETUP_RUN" >/dev/null 2>&1
check "setup: una ruta protegida que ya existía no se borra" si "$([ -f "$sw/.mcp.json" ] && echo si || echo no)"
rm -f "$sw/.mcp.json"

# La plantilla de un proyecto nuevo.
nuevo2="$TMP/proyecto-nuevo-setup"
mkdir -p "$nuevo2"
bash "$SETUP_SEED" "$nuevo2" "$HERE/.." >/dev/null 2>&1
check "proyecto nuevo: setup-seed termina bien" 0 "$?"
check "proyecto nuevo: trae .devkit/setup.sh ejecutable" si "$([ -x "$nuevo2/.devkit/setup.sh" ] && echo si || echo no)"
check "proyecto nuevo: setup.sh es bash válido" 0 "$(bash -n "$nuevo2/.devkit/setup.sh" >/dev/null 2>&1; echo $?)"
check "proyecto nuevo: setup.sh avisa que es del proyecto" si \
  "$(grep -q 'Este archivo es TUYO' "$nuevo2/.devkit/setup.sh" && echo si || echo no)"
check "proyecto nuevo: setup.sh declara el contrato de idempotencia" si \
  "$(grep -q 'IDEMPOTENTE' "$nuevo2/.devkit/setup.sh" && echo si || echo no)"
check "proyecto nuevo: setup.sh deja las instalaciones comentadas" 0 \
  "$(grep -cE '^[[:space:]]*(uv|curl|npm|pip) ' "$nuevo2/.devkit/setup.sh")"
salida=$(DEVKIT_WS="$nuevo2" bash "$SETUP_RUN" 2>&1); rc=$?
check "proyecto nuevo: setup-run corre la plantilla y pasa" 0 "$rc"
printf '#!/usr/bin/env bash\n# del proyecto\nexit 0\n' > "$nuevo2/.devkit/setup.sh"
bash "$SETUP_SEED" "$nuevo2" "$HERE/.." >/dev/null 2>&1
check "proyecto con setup.sh propio: setup-seed no lo pisa" "# del proyecto" "$(sed -n 2p "$nuevo2/.devkit/setup.sh")"
check "entrypoint.sh deja el setup.sh comentado al crear devkit.toml" 1 \
  "$(grep -c 'setup-seed.sh' "$HERE/../entrypoint.sh")"

# El orden en el arranque: después de clonar el workspace (cd "$WS") y antes de
# los bucles (watch.sh); y un fallo no corta (va tras `||` con warn).
ep="$HERE/../entrypoint.sh"
l_clon=$(grep -n '^cd "\$WS"$' "$ep" | head -1 | cut -d: -f1)
l_setup=$(grep -n 'bash "\$SCRIPTS_DIR/setup-run.sh"' "$ep" | head -1 | cut -d: -f1)
l_bucles=$(grep -n 'nohup bash "\$SCRIPTS_DIR/watch.sh"' "$ep" | head -1 | cut -d: -f1)
check "entrypoint.sh corre setup-run.sh" si "$([ -n "$l_setup" ] && echo si || echo no)"
check "entrypoint.sh: setup-run.sh va después de clonar el workspace" si \
  "$([ -n "$l_setup" ] && [ -n "$l_clon" ] && [ "$l_setup" -gt "$l_clon" ] && echo si || echo no)"
check "entrypoint.sh: setup-run.sh va antes de los bucles" si \
  "$([ -n "$l_setup" ] && [ -n "$l_bucles" ] && [ "$l_setup" -lt "$l_bucles" ] && echo si || echo no)"
check "entrypoint.sh: un fallo de setup-run.sh avisa y no corta" 1 \
  "$(sed -n "$((l_setup)),$((l_setup + 1))p" "$ep" | grep -c '|| warn')"

# DEVKIT-452: el aislamiento, en un contenedor construido desde este template.
# Necesita Docker y red: corre en CI, o a mano con DEVKIT_TEST_IMAGEN=1.
if [ "${GITHUB_ACTIONS:-}" = true ] || [ "${DEVKIT_TEST_IMAGEN:-}" = 1 ]; then
  img=devkit-aislamiento-test
  vol="devkit-aislamiento-$$"
  if "$DOCKER_REAL" build -q -t "$img" "$HERE/.." >"$TMP/build.log" 2>&1; then
    # El token va como en un host Linux: del uid 1000 y con modo 600.
    "$DOCKER_REAL" run --rm --user 0 -v "$vol:/s" --entrypoint sh "$img" \
      -c 'echo x >/s/bws_token && chown 1000 /s/bws_token && chmod 600 /s/bws_token'
    res=$("$DOCKER_REAL" run --rm -i --init -v "$vol:/run/secrets:ro" \
      --tmpfs /run/devkit:mode=700,uid=1000,gid=1000 --entrypoint bash "$img" -s \
      <"$HERE/aislamiento-contenedor.sh" 2>&1)
    "$DOCKER_REAL" volume rm "$vol" >/dev/null 2>&1
    dato() { printf '%s\n' "$res" | sed -n "s/^$1=//p"; }
    check "aislado: setup-run pasa" 0 "$(dato rc)"
    check "aislado: corre como devsetup" devsetup "$(dato usuario)"
    check "aislado: no lee /run/devkit/github_token" denegado "$(dato token_github)"
    check "aislado: no lee /run/devkit/rclone.conf" denegado "$(dato rclone)"
    check "aislado: no lee /run/secrets/bws_token" denegado "$(dato bws)"
    check "aislado: tiene procesos padre de otro usuario" si "$(dato hay_padres)"
    check "aislado: no lee el environ de ningún padre" 0 "$(dato environ_legibles)"
    check "aislado: ningún environ legible trae los tokens" 0 "$(dato marca_visible)"
    check "aislado: crea archivos en el workspace" si "$(dato nuevo)"
    check "aislado: escribe en lo que dev ya tenía" si "$(dato previo)"
    check "aislado: reescribe un archivo de la raíz" si "$(dato bloqueo)"
    check "aislado: no lee un archivo 600 del workspace" denegado "$(dato privado)"
    check "aislado: git lee el repo" si "$(dato git_lee)"
    check "aislado: no escribe ni mueve .git" no "$(dato git_escribe)"
    check "aislado: no toca CLAUDE.md ni .claude" no "$(dato control)"
    check "aislado: setup.sh llega a crear las rutas protegidas" si "$(dato crea_protegidas)"
    check "aislado: las rutas protegidas que creó no quedan" 0 "$(dato protegidas_quedan)"
    check "aislado: en modo dev no escribe en devkit/" no "$(dato devkit)"
    check "aislado: sale por el proxy" por-proxy "$(dato proxy)"
    check "aislado: puede reabrir /dev/stderr" si "$(dato reabre_salida)"
    check "aislado: setup.sh dejó un hijo en segundo plano" si "$(dato hijo_lanzado)"
    check "aislado: el hijo en segundo plano ya no existe" no "$(dato hijo_vivo)"
    check "aislado: dev usa lo que instaló" instalada "$(dato dev_usa_herramienta)"
    check "aislado: dev reescribe lo que creó" si "$(dato dev_reescribe)"
    check "aislado: dev borra lo que creó" si "$(dato dev_borra)"
    check "aislado: con un secreto legible falla" 1 "$(dato cerrado_rc)"
    check "aislado: con un secreto legible no corre" no "$(dato cerrado_corrio)"
    check "aislado: el timeout corta al otro usuario" 124 "$(dato colgado_rc)"
    # La salida del contenedor, solo si algo no cuadró.
    [ "$fail" = 0 ] || printf '%s\n' "$res" | sed 's/^/FAIL   contenedor: /'
    echo "nota aislamiento de setup.sh: probado en un contenedor real"
  else
    check "aislado: la imagen construye" si no
    tail -n 30 "$TMP/build.log"
  fi
else
  echo "nota aislamiento de setup.sh: sin probar en contenedor (solo en CI o con DEVKIT_TEST_IMAGEN=1)"
fi

# dk --declarar no acepta el script ni una clave que apunte a él.
DECLARAR="$HERE/../scripts/declarar.sh"
check "declarar.sh rechaza la clave setup" 1 "$(grep -c 'setup|setup.sh|\*/setup.sh)' "$DECLARAR")"
exit $fail
