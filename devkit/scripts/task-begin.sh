#!/usr/bin/env bash
# Pasos mecánicos de `task-start` en bash (DEVKIT-90): workspace limpio, card
# por Notion, rama y Estado. Antes eran los pasos 1 a 7 de la skill
# (10 a 15 turnos de agente por card, cada uno una llamada a bash o a Notion
# que un script hace en segundos y sin tokens, Épica DEVKIT-86, Contexto 2).
#
# Uso:
#   task-begin.sh <Clave>
#
# Localiza la card con `notion.sh` (por `ID` y `Proyecto`, nunca por la
# fórmula `Clave`: el MCP no la devuelve, ver AGENTS.md) y decide por su
# `Estado`, en ese orden -Notion antes que git, DEVKIT-76: así un
# relanzamiento sobre una card que ya no es tomable responde en este mismo
# turno pase lo que pase en `git status`-:
#   Backlog / Por refinar                      -> sale con 1, sin tocar git
#                                                  ni Notion
#   Hecha / Lista para merge / Revisión automática
#                                               -> sale con 1, sin tocar git
#                                                  ni Notion
#   Bloqueada                                  -> sale con 1, sin tocar git
#                                                  ni Notion
#   Lista, o En progreso sin Rama               -> comprueba workspace limpio
#                                                  y `devkit-run --otros-agentes`;
#                                                  actualiza `main`, crea la
#                                                  rama (`feat/`, `fix/`,
#                                                  `chore/` según `Tipo`, la
#                                                  Clave en mayúsculas y un
#                                                  slug del título), la sube y
#                                                  deja la card `En progreso`
#                                                  con `Agente=claude` y
#                                                  `Rama`
#   En progreso con Rama (reanudación)          -> comprueba workspace limpio
#                                                  y `devkit-run --otros-agentes`;
#                                                  cambia a esa rama
#
# "Workspace limpio" tiene una excepción (DEVKIT-380): con cambios sin commit
# sobre la rama de esta misma card -una ejecución cortada por el tope de
# tiempo, por ejemplo- y sin otro agente vivo, los adopta en un commit
# `wip(<Clave>): ...` y sigue. Rechaza si el workspace está en otra rama o si
# quedan conflictos sin resolver.
#
# Motivos por stderr (una línea por mensaje; el último es el motivo que
# devkit-run.sh registra y, si corresponde, pasa a task-block.sh). Sale con 0
# solo si dejó la card lista para trabajar: imprime en stdout, en Markdown
# plano, las propiedades de la card, su contenido (Objetivo, Criterios de
# aceptación, Notas) y todos sus comentarios en orden -los comentarios que
# amplían el alcance cuentan, DEVKIT-41-, para que quien la reciba en el
# prompt no necesite consultar Notion.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WS="${DEVKIT_WS:-/workspace}"
NOTION="${DEVKIT_NOTION_BIN:-$HERE/notion.sh}"
DEVKIT_RUN="${DEVKIT_RUN_BIN:-$HERE/devkit-run.sh}"
SLUGIFY="${DEVKIT_SLUGIFY_BIN:-$HERE/slugify.sh}"

err() { printf 'task-begin: %s\n' "$*" >&2; }

clave="${1:-}"
if [ -z "$clave" ]; then
  echo "uso: task-begin.sh <Clave>" >&2
  exit 64
fi

card=$("$NOTION" card "$clave") || { err "no pude leer $clave en Notion"; exit 1; }
id=$(jq -r .id <<<"$card")
estado=$(jq -r '.estado // ""' <<<"$card")
titulo=$(jq -r '.titulo // ""' <<<"$card")
tipo=$(jq -r '.tipo // ""' <<<"$card")
prioridad=$(jq -r '.prioridad // ""' <<<"$card")
rama_actual=$(jq -r '.rama // ""' <<<"$card")
pr=$(jq -r '.pr // ""' <<<"$card")

case "$estado" in
  Backlog)
    err "$clave está en Backlog; el humano debe moverla a Lista."
    exit 1
    ;;
  "Por refinar")
    err "$clave está Por refinar; el humano debe moverla a Lista o Backlog."
    exit 1
    ;;
  Hecha|"Lista para merge"|"Revisión automática")
    err "$clave ya está en $estado (PR ${pr:-sin PR}); no hay nada que hacer."
    exit 1
    ;;
  Bloqueada)
    err "$clave está bloqueada; el humano debe moverla a En progreso antes de relanzar."
    exit 1
    ;;
  Lista)
    reanudacion=0
    ;;
  "En progreso")
    if [ -n "$rama_actual" ]; then reanudacion=1; else reanudacion=0; fi
    ;;
  *)
    err "$clave tiene un Estado que no reconozco: ${estado:-vacío}."
    exit 1
    ;;
esac

# El Estado con el que llegó la card: devkit-run la devuelve ahí si el agente
# no llega a correr por una sesión caducada (DEVKIT-388).
[ -z "${DEVKIT_ESTADO_PREVIO_FILE:-}" ] || printf '%s' "$estado" >"$DEVKIT_ESTADO_PREVIO_FILE"

# --- Workspace libre: solo hasta aquí importa, Lista o En progreso ----------
# Lista los archivos sucios en el propio mensaje (DEVKIT-99): sin esto, el
# humano tenía que entrar al contenedor y correr `git status` a mano para
# saber qué borrar o commitear antes de relanzar.
sucio=$(git -C "$WS" status --porcelain --untracked-files=all 2>/dev/null)
rama_adoptada=""
if [ -n "$sucio" ]; then
  rama_ws=$(git -C "$WS" rev-parse --abbrev-ref HEAD 2>/dev/null)
  if [ "$reanudacion" = 1 ]; then
    [ "$rama_ws" != "${rama_actual##*/tree/}" ] || rama_adoptada=$rama_ws
  elif [[ $rama_ws =~ ^(feat|fix|chore)/"$clave"(-|$) ]]; then
    rama_adoptada=$rama_ws
  fi
  if [ -z "$rama_adoptada" ]; then
    err "el workspace tiene cambios sin commit; no puedo iniciar $clave sin mezclar trabajo de otra card: $(printf '%s' "$sucio" | tr '\n' ' ')"
    exit 1
  fi
  if [ -n "$(git -C "$WS" ls-files --unmerged 2>/dev/null)" ]; then
    err "$rama_adoptada tiene conflictos sin resolver; no los comiteo por ti."
    exit 1
  fi
fi
# Esta comprobación ya corrió antes de que el agente arrancara: si necesita
# repetirla más adelante en la sesión, su propio `claude -p` puede aparecer
# en el resultado de `--otros-agentes` como `propio: <pid> ...` (DEVKIT-54,
# DEVKIT-63, DEVKIT-77). El agente nunca debe correr su propio `ps`/`pgrep`
# para desconfiar de este resultado, ni interpretar ese `propio:` como un
# agente ajeno.
if ! otros=$("$DEVKIT_RUN" --otros-agentes 2>&1); then
  err "otro agente ocupa el workspace: $(printf '%s' "$otros" | tr '\n' ' ')"
  exit 1
fi

# Adopción, ya sin otro agente que pueda estar escribiendo esos archivos.
nota_wip=""
if [ -n "$rama_adoptada" ]; then
  if ! { git -C "$WS" add -A \
      && git -C "$WS" commit -q -m "wip($clave): adoptar cambios sin commit de una ejecución cortada"; }; then
    err "no pude comitear los cambios sin commit de $rama_adoptada."
    exit 1
  fi
  nota_wip="había cambios sin commit de una ejecución anterior; quedaron en el commit wip de $rama_adoptada, revísalos antes de seguir"
  git -C "$WS" push -q origin "$rama_adoptada" 2>/dev/null \
    || nota_wip="$nota_wip (sin subir: falló el envío a origin)"
fi

# URL de origin en forma https://github.com/<owner>/<repo> (sin .git), para
# componer la Rama que guarda Notion, igual que hace un humano al copiarla
# desde GitHub.
url_remoto() {
  local url
  url=$(git -C "$WS" remote get-url origin 2>/dev/null) || return 1
  case "$url" in
    git@github.com:*) url="https://github.com/${url#git@github.com:}" ;;
  esac
  printf '%s' "${url%.git}"
}

rama_vacia=""
if [ "$reanudacion" = 1 ]; then
  rama=$(printf '%s' "$rama_actual" | sed -E 's#^.*/tree/##')
  if [ -z "$rama" ]; then
    err "la card está En progreso pero su Rama no tiene un nombre reconocible: $rama_actual"
    exit 1
  fi
  git -C "$WS" fetch -q origin "$rama" 2>/dev/null
  if git -C "$WS" show-ref --verify --quiet "refs/heads/$rama"; then
    git -C "$WS" switch -q "$rama" || { err "no pude cambiar a la rama $rama (reanudación)."; exit 1; }
    # La rama local puede haber quedado atrás de origin (otra sesión, u otro
    # intento de esta misma card): sin este pull, la reanudación seguía
    # trabajando sobre un punto de partida viejo (H6 de pr-review en
    # DEVKIT-90). Si diverge de verdad (raro: implicaría un push --force
    # sobre la rama de la card), no es fatal, ya queda sobre una rama válida.
    git -C "$WS" pull -q --ff-only 2>/dev/null || true
  elif git -C "$WS" show-ref --verify --quiet "refs/remotes/origin/$rama"; then
    git -C "$WS" switch -q -c "$rama" --track "origin/$rama" \
      || { err "no pude cambiar a la rama $rama (reanudación)."; exit 1; }
  else
    err "no encuentro la rama $rama (ni local ni en origin) para reanudar $clave."
    exit 1
  fi

  # DEVKIT-218: la rama pudo crearse y quedar sin un solo commit propio -la
  # card se bloqueó antes de escribir nada- mientras main siguió avanzando
  # con otros merges. Reanudar así de largo dejaba al agente implementando
  # sobre una base vieja: el PR salía con conflictos o ignoraba lo ya
  # mergeado (ITSC-213). Sin commits propios sobre origin/main no hay
  # historia de nadie que reescribir, así que la rama se mueve a origin/main
  # con --force-with-lease: la única excepción aceptada a "nunca force push"
  # de AGENTS.md, y solo por eso.
  if git -C "$WS" fetch -q origin main "$rama" 2>/dev/null \
      && [ -z "$(git -C "$WS" status --porcelain --untracked-files=all 2>/dev/null)" ] \
      && [ "$(git -C "$WS" rev-list --count origin/main.."$rama" 2>/dev/null)" = "0" ] \
      && { ! git -C "$WS" show-ref --verify --quiet "refs/remotes/origin/$rama" \
             || [ "$(git -C "$WS" rev-list --count origin/main..origin/"$rama" 2>/dev/null)" = "0" ]; } \
      && [ "$(git -C "$WS" rev-parse "$rama")" != "$(git -C "$WS" rev-parse origin/main)" ]; then
    sha_main=$(git -C "$WS" rev-parse --short origin/main)
    # Lease explícito sobre el sha de origin/$rama recién traído: sin esto,
    # un origin/$rama con commits que la rama local no vio (upstream sin
    # configurar, fallo de red en el pull --ff-only de arriba) se pierde con
    # el force push, aunque la condición de arriba ya lo descarta (H1,
    # DEVKIT-218 revisión).
    lease="$rama"
    if git -C "$WS" show-ref --verify --quiet "refs/remotes/origin/$rama"; then
      lease="$rama:$(git -C "$WS" rev-parse origin/"$rama")"
    fi
    if git -C "$WS" reset -q --hard origin/main \
        && git -C "$WS" push -q "--force-with-lease=$lease" origin "$rama"; then
      rama_vacia="rama vacía, movida a origin/main $sha_main"
    else
      err "la rama $rama está vacía respecto a origin/main, pero no pude moverla (reset --hard/push --force-with-lease)."
      exit 1
    fi
  fi
else
  if ! git -C "$WS" fetch -q origin 2>/dev/null; then
    err "no pude actualizar main (git fetch)."
    exit 1
  fi
  if ! git -C "$WS" switch -q main 2>/dev/null; then
    err "no pude cambiar a main."
    exit 1
  fi
  if ! git -C "$WS" pull -q --ff-only 2>/dev/null; then
    err "no pude actualizar main (git pull --ff-only)."
    exit 1
  fi
  case "$tipo" in
    feature) prefijo=feat ;;
    bug) prefijo=fix ;;
    chore) prefijo=chore ;;
    *) prefijo=feat ;;
  esac
  slug=$("$SLUGIFY" "$titulo")
  # La rama adoptada manda: el título pudo cambiar desde que se creó.
  rama=${rama_adoptada:-$prefijo/$clave-$slug}
  # Si la rama ya existe (local o en origin), no es un choque de nombres: es
  # un relanzamiento tras un intento anterior que la creó y subió pero no
  # llegó a actualizar Notion (el `set` de más abajo falló a mitad de
  # camino). Antes, `switch -c` fallaba con "¿ya existe?" y la card quedaba
  # trabada -Lista o En progreso sin Rama- hasta que el humano borrara la
  # rama a mano (H6 de pr-review en DEVKIT-90). Ahora la reutiliza.
  if git -C "$WS" show-ref --verify --quiet "refs/heads/$rama"; then
    git -C "$WS" switch -q "$rama" || { err "no pude cambiar a la rama $rama, que ya existía."; exit 1; }
    # Una rama sin commits propios (card devuelta a Lista, DEVKIT-388) avanza
    # hasta main sin reescribir nada; con commits propios, esto no hace nada.
    git -C "$WS" merge -q --ff-only origin/main >/dev/null 2>&1 || true
  elif git -C "$WS" fetch -q origin "$rama" 2>/dev/null \
      && git -C "$WS" show-ref --verify --quiet "refs/remotes/origin/$rama"; then
    git -C "$WS" switch -q -c "$rama" --track "origin/$rama" \
      || { err "no pude cambiar a la rama $rama, que ya existía en origin."; exit 1; }
  elif ! git -C "$WS" switch -q -c "$rama" 2>/dev/null; then
    err "no pude crear la rama $rama."
    exit 1
  fi
  if ! git -C "$WS" push -q -u origin "$rama" 2>/dev/null; then
    err "la rama $rama existe, pero no pude subirla (git push)."
    exit 1
  fi
  base_remoto=$(url_remoto) || base_remoto=""
  rama_url="${base_remoto:+$base_remoto/tree/}$rama"
  if ! "$NOTION" set "$id" Estado="En progreso" Agente=claude Rama="$rama_url" >/dev/null; then
    err "la rama $rama quedó creada y subida, pero no pude actualizar la card en Notion (Estado/Agente/Rama)."
    exit 1
  fi
  rama_actual="$rama_url"

  # --- Épica: de Lista a En progreso con su primera hija (DEVKIT-109) -------
  # task-close.sh exige que la Épica esté En progreso para cerrarla (regla de
  # DEVKIT-44), pero nada la sacaba de Lista: DEVKIT-86 y DEVKIT-103
  # quedaron con todas sus hijas Hecha y el humano tuvo que cerrarlas a
  # mano. No toca la Épica si ya está En progreso, Hecha o en cualquier otro
  # estado; y no es fatal para esta card si falla.
  padre_id=$(jq -r '.padre[0] // ""' <<<"$card")
  if [ -n "$padre_id" ]; then
    # Este bloque no es fatal para la card: si falla, el aviso por stderr se
    # pierde solo (devkit-run.sh lo lee solo cuando el script sale con
    # código distinto de 0). Un comentario en la card hija -que a esta
    # altura ya existe y es lo que el humano mira- deja el rastro donde sí
    # se ve (H2 de pr-review sobre el PR #80).
    if epica=$("$NOTION" pagina "$padre_id" 2>/dev/null); then
      if [ "$(jq -r '.estado // ""' <<<"$epica")" = "Lista" ]; then
        if "$NOTION" set "$padre_id" Estado="En progreso" >/dev/null; then
          "$NOTION" comentar "$padre_id" "Arrancó su primera hija ($clave); pasa a En progreso." >/dev/null 2>&1
        else
          err "la Épica padre de $clave estaba en Lista, pero no pude pasarla a En progreso."
          "$NOTION" comentar "$id" "No pude pasar la Épica padre ($padre_id) de Lista a En progreso; revisar a mano." >/dev/null 2>&1
        fi
      fi
    else
      err "la Épica padre de $clave no respondió; no pude comprobar su Estado."
      "$NOTION" comentar "$id" "No pude leer la Épica padre ($padre_id) para comprobar si pasa a En progreso; revisar a mano." >/dev/null 2>&1
    fi
  fi
fi

# --- Card lista: el volcado que evita que el agente consulte Notion --------
# La card ya quedó En progreso, con la rama creada y subida (o, en una
# reanudación, ya en uso): un fallo de Notion aquí no debe salir con 0 y
# dejar al agente sin Objetivo ni Criterios, o creyendo que "(sin
# comentarios)" significa que no hay ninguno cuando en realidad Notion no
# respondió -el mismo fallo silencioso de DEVKIT-41. El relanzamiento entra
# por la reanudación, así que no se pierde nada.
if ! contenido=$("$NOTION" contenido "$id" 2>/dev/null); then
  err "la card $clave quedó En progreso, pero no pude leer su contenido en Notion (Objetivo/Criterios); relanza para reintentar."
  exit 1
fi
if ! comentarios=$("$NOTION" comentarios "$id" 2>/dev/null); then
  err "la card $clave quedó En progreso, pero no pude leer sus comentarios en Notion; relanza para reintentar."
  exit 1
fi

cat <<EOF
- Clave: $clave
- Título: $titulo
- Tipo: ${tipo:-sin Tipo}
- Prioridad: ${prioridad:-sin Prioridad}
- Estado: En progreso
- Rama: $rama_actual
- PR: ${pr:-sin PR}${rama_vacia:+
- Nota: $rama_vacia}${nota_wip:+
- Nota: $nota_wip}

$contenido

## Comentarios
${comentarios:-(sin comentarios)}
EOF
