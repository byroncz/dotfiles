#!/usr/bin/env bash
# La siguiente card del proyecto, por la estrategia fija de la cola
# (DEVKIT-119). Generaliza task-next.sh (DEVKIT-56), que solo mira las
# hermanas de una card dentro de su propia Épica: cola.sh mira el proyecto
# entero, para que el bucle y el humano vean el mismo orden sin abrir Notion.
#
# Uso:
#   cola.sh          la Clave de la siguiente card, o nada
#   cola.sh --lista  las primeras diez en ese orden (Clave, grupo y título), las
#                    Épicas en Lista por planificar -con lo que les falta de
#                    gracia-, y las cards en Lista que no corren, con el motivo
#   cola.sh --espera cuántas cards en Lista son ejecutables, retenidas y
#                    excluidas, y la card sin mergear que detiene la cola (o
#                    `-`), separadas por tabulador (lo usa `--estado`)
#   cola.sh --pendiente
#                    qué trabajo hay, sin mover ninguna card (lo usa
#                    `devkit-run --ocioso`, DEVKIT-459). Una línea por card:
#                    `vuelo<TAB>Clave<TAB>Estado` por cada una En progreso o en
#                    Revisión automática, salvo las Épicas (DEVKIT-511); sin
#                    ninguna, `cola<TAB>Clave<TAB>Estado` de la Épica
#                    planificable, esté o no en gracia (DEVKIT-520), o de la
#                    siguiente card; sin nada, `nada`. Sale con 1 si no pudo
#                    consultar Notion
#   cola.sh --planificar
#                    qué Épica necesita planificación (DEVKIT-516), sin mover
#                    ninguna card. Mira las Épicas en `Lista` sin hijas, por
#                    `Prioridad` y `Creado`: `planificar<TAB>Clave` de la
#                    primera con Criterios de aceptación definidos, y
#                    `sin-criterios<TAB>Clave` por cada una sin ellos. No
#                    imprime las de `Agente` = `humano` ni las que esperan una
#                    dependencia. Una Épica editada hace menos de
#                    `DEVKIT_COLA_GRACIA` segundos (300; 0 no espera) no sale
#                    como `planificar` (DEVKIT-520). Nada si hay una Tarea en
#                    curso, un `task-start` vivo o un `epic-plan` vivo. Sale con
#                    1 si no pudo consultar Notion
#   cola.sh --test   autoprueba con fixtures, sin red
#
# Orden fijo, hasta cuatro grupos (DEVKIT-128: Backlog se drena siempre que
# Lista esté agotada, sin bandera; Por refinar es la única compuerta,
# AGENTS.md):
#   1. Hijas de Épicas en `Lista` o `En progreso` (DEVKIT-109: task-begin.sh
#      pasa la Épica a En progreso con su primera hija): las Épicas por
#      `Prioridad` y `Creado`, y dentro de cada una sus hijas por `Orden` y
#      `Prioridad`.
#   2. Tareas sueltas (sin Padre) en `Lista`, por `Prioridad`, `Orden` y
#      `Creado`.
#   3. Hijas de Épicas en `Backlog`, mismo orden que el grupo 1 pero sobre
#      ese Estado.
#   4. Tareas sueltas en `Backlog`, mismo orden que el grupo 2.
# Una card con algo en `Depende de` que no está `Hecha`, o `Agente` =
# `humano`, no entra en ninguno de los cuatro grupos. `--lista` igual la
# muestra si está en `Lista` (DEVKIT-467): toda card en Lista cae en
# exactamente uno de cuatro casos -ejecutable, "Por planificar", "Retenidas por
# dependencia" o "Excluidas de la cola", con el dato que le falta-. "Por
# planificar" es solo para una Épica sin hijas que pasa `clasificar_epica`
# (DEVKIT-518). Los grupos 3 y 4 no
# necesitan excluir `Por refinar` aparte: ese Estado nunca es `Backlog`, así
# que el filtro por Estado ya lo deja fuera. Además, a diferencia de los
# grupos 1 y 2 -que solo leen `Lista`, donde esa definición ya se dio por
# buena al moverla ahí-, los grupos 3 y 4 exigen Criterios de aceptación
# definidos (H2 de pr-review, DEVKIT-122): una card de Backlog sin eso no se
# ofrece ni arranca.
#
# Los grupos 3 y 4 tratan `Backlog` como reserva aprobada por el humano
# (AGENTS.md): a diferencia de los grupos 1 y 2, que solo leen, tomar una
# card de ahí es una acción -la pasa a `Lista` con el comentario "tomada por
# la cola" antes de devolver su Clave, porque de lo contrario `task-begin.sh`
# la rechazaría (una card en `Backlog` no se puede arrancar). Si es hija de
# una Épica en `Backlog`, además mueve la propia Épica a `Lista` -si no,
# `task-begin.sh` no la pasa a `En progreso` y sus hermanas arrastradas
# quedan huérfanas de los cuatro grupos (H1 de pr-review, DEVKIT-122)- y le
# aplica la regla de arrastre de `watch.sh` (DEVKIT-121, "hija 3"): el resto
# de las hijas elegibles de esa Épica pasan a `Lista` también, con un
# comentario aparte en la Épica.
# `--lista` sigue siendo una foto pura: muestra los cuatro grupos pero nunca
# muta nada, la mutación solo ocurre al elegir "la" siguiente card.
#
# Dependencias (DEVKIT-468). Cada página se lee una sola vez por pasada: la
# caché es un directorio temporal que nace y muere con la invocación, porque un
# Estado viejo haría tomar una card cuya dependencia aún no cerró. Si una
# dependencia no se puede leer pero Notion responde, se retiene solo esa card
# ("no pude verificar la dependencia") y la cola sigue; si Notion no responde,
# la pasada corta. `--lista` además nombra los ciclos de `Depende de`: no los
# rompe, es un dato que corrige el humano.
#
# En el modo sin argumento, una pasada que sale con 0 no escribe nada en
# stderr: `watch.sh` y `task-close.sh` lo llaman con `2>&1` y toman toda la
# salida como la Clave.
#
# `cola.sh` (sin argumento) no imprime nada si hay una Tarea `En progreso` o
# `Revisión automática` en el proyecto, o un `task-start` vivo para una card en
# `Lista` (misma detección de `ps` que task-next.sh): una sola card en
# desarrollo a la vez. Tampoco con un `epic-plan` vivo sobre una Épica en
# `Lista` (DEVKIT-517): sus hijas aún no existen, y elegir ahora sacaría de
# Backlog una card que va después de ellas. Una card en `Lista para merge` no
# corta (DEVKIT-474):
# solo retiene a las que la declaran en `Depende de`, porque no está `Hecha`.
# Varias ramas pueden quedar abiertas sobre el mismo `main`; un choque que se
# conozca de antemano se evita declarando la dependencia. Una Épica En progreso
# no cuenta: solo lo está porque task-begin.sh se lo aplicó junto con su primera
# hija (DEVKIT-109), y es esa hija -una Tarea- la que refleja si hay trabajo en
# curso. `--lista` no aplica este corte: es una foto de la cola completa, útil
# para ver qué sigue aunque algo esté corriendo ahora mismo (mismo trato que
# --tablero frente a --estado).
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WS="${DEVKIT_WS:-/workspace}"
NOTION="${DEVKIT_NOTION_BIN:-$HERE/notion.sh}"
PS_BIN="${DEVKIT_PS_BIN:-ps}"
GRACIA="${DEVKIT_COLA_GRACIA:-300}"
case "$GRACIA" in *[!0-9]*) GRACIA=300 ;; esac

err() { printf 'cola.sh: %s\n' "$*" >&2; }

project_code() {
  [ -f "$WS/.devkit/devkit.toml" ] || return 0
  sed -n 's/^project[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' "$WS/.devkit/devkit.toml" | head -1
}

PRIO_DEF='def prio: {"alta": 0, "media": 1, "baja": 2}[. // ""] // 3;'

# "a, b, c": mismo helper que `join_coma` de watch.sh (DEVKIT-121), duplicado
# porque cola.sh no se abastece de watch.sh y el helper es de tres líneas.
join_coma() {  # join_coma <elemento>...
  local out="" x
  for x in "$@"; do
    if [ -z "$out" ]; then out="$x"; else out="$out, $x"; fi
  done
  printf '%s' "$out"
}

# Criterios de aceptación definidos (misma regla que `arrastrar_hijas` de
# watch.sh y `task-close.sh`): vacíos o "pendientes de definir" no cuentan.
# La usan los grupos 3 y 4 para no ofrecer una card de Backlog que un humano
# todavía no terminó de definir (H2 de pr-review, DEVKIT-122): a diferencia
# de los grupos 1 y 2, que solo leen `Lista` -donde esa definición ya se dio
# por buena al moverla ahí-, Backlog es la reserva donde puede seguir sin
# terminar.
# Si Notion falla, la card no se ofrece y queda la marca `criterios-fallidos`:
# `--pendiente` la necesita para no confundir ese fallo con una cola vacía. Ese
# fallo devuelve 2 y no 1: `clasificar_epica` no puede leerlo como "sin
# Criterios".
criterios_definidos() {  # criterios_definidos <page_id>
  local id=$1 criterios
  if ! criterios=$("$NOTION" criterios "$id" 2>&1); then
    [ -z "$CACHE" ] || : >"$CACHE/criterios-fallidos"
    return 2
  fi
  [ -n "$criterios" ] && ! printf '%s' "$criterios" | grep -qiE 'pendientes? de definir'
}

# Salir con 0 no basta: una respuesta vacía o cortada se recorrería sin filas y
# daría la cola por vacía (H1 de pr-review, DEVKIT-459).
es_tipo() {  # es_tipo <array|object> <texto>
  jq -es --arg t "$1" 'length == 1 and (.[0] | type) == $t' >/dev/null 2>&1 <<<"$2"
}

# Caché de la pasada (DEVKIT-468). En disco y no en un arreglo porque
# `armar_cola` y compañía corren dentro de `$(...)`, y un subshell no devuelve
# variables. Guarda <id>.json (leída), <id>.ilegible (no se pudo), `raices`,
# las cards cuyas dependencias se miraron (de ahí parte la busca de ciclos),
# `retenidas`, las candidatas que `dependencias_hechas` dejó fuera de la cola, y
# `por-arrastrar`, las hijas en Backlog de las Épicas del grupo 1.
CACHE=""
iniciar_cache() {
  CACHE=$(mktemp -d) || { err "no pude crear la caché temporal"; exit 1; }
  trap 'rm -rf "$CACHE"' EXIT
}

# Página de la que depende una card. 0 = JSON en stdout; 1 = esa página no se
# puede leer, pero Notion responde; 2 = Notion no responde. Para separar 1 de 2
# se relee la card que la pide: acaba de salir de una consulta, así que si
# tampoco se puede leer, el problema es el servicio y no la página.
leer_pagina() {  # leer_pagina <page_id> <page_id de quien la pide>
  local id=$1 pide=$2 salida
  if [ -f "$CACHE/$id.json" ]; then cat "$CACHE/$id.json"; return 0; fi
  [ ! -f "$CACHE/$id.ilegible" ] || return 1
  if salida=$("$NOTION" pagina "$id" 2>"$CACHE/error") && es_tipo object "$salida"; then
    printf '%s\n' "$salida" | tee "$CACHE/$id.json"
    return 0
  fi
  if "$NOTION" pagina "$pide" >/dev/null 2>&1; then
    : >"$CACHE/$id.ilegible"
    return 1
  fi
  err "no pude leer Notion (pagina $id): $(cat "$CACHE/error")"
  return 2
}

# Ningún `Depende de` de la card sigue sin `Hecha` (mismo criterio que
# task-next.sh). 0 = hechas, 1 = retenida (dependencia sin cerrar o ilegible),
# 2 = Notion no responde (DEVKIT-119, H1 de pr-review): un servicio caído no
# puede confundirse con una dependencia pendiente, o `cola.sh` sugiere otra
# card en vez de cortar.
dependencias_hechas() {  # dependencias_hechas <card JSON>
  local item=$1 id dep pagina rc
  printf '%s\n' "$item" >>"$CACHE/raices"
  id=$(jq -r '.id' <<<"$item")
  while IFS= read -r dep; do
    [ -n "$dep" ] || continue
    pagina=$(leer_pagina "$dep" "$id"); rc=$?
    [ "$rc" -eq 0 ] || return "$rc"
    if [ "$(jq -r '.estado // empty' <<<"$pagina")" != "Hecha" ]; then
      printf '%s\n' "$item" >>"$CACHE/retenidas"
      return 1
    fi
  done < <(jq -r '.depende[]? // empty' <<<"$item")
  return 0
}

# Todo lo que retiene a la card: "depende de DEVKIT-40 (En progreso),
# DEVKIT-41 (Lista)" y, si alguna no se pudo leer, "no pude verificar la
# dependencia <id>". A diferencia de `dependencias_hechas`, que corta en la
# primera porque solo decide si la card entra, esta las recorre todas: es lo que
# el humano necesita ver (DEVKIT-467). Devuelve 2 si Notion no responde.
dependencias_pendientes() {  # dependencias_pendientes <card JSON>
  local item=$1 id dep pagina rc linea pendientes=() ilegibles=() motivos=()
  id=$(jq -r '.id' <<<"$item")
  while IFS= read -r dep; do
    [ -n "$dep" ] || continue
    pagina=$(leer_pagina "$dep" "$id"); rc=$?
    case $rc in
      1) ilegibles+=("$dep"); continue ;;
      2) return 2 ;;
    esac
    linea=$(jq -r --arg id "$dep" 'select(.estado != "Hecha")
      | "\(.clave // $id) (\(.estado // "sin Estado"))"' <<<"$pagina")
    [ -z "$linea" ] || pendientes+=("$linea")
  done < <(jq -r '.depende[]? // empty' <<<"$item")
  [ "${#pendientes[@]}" -eq 0 ] || motivos+=("depende de $(join_coma "${pendientes[@]}")")
  [ "${#ilegibles[@]}" -eq 0 ] || motivos+=("no pude verificar la dependencia $(join_coma "${ilegibles[@]}")")
  [ "${#motivos[@]}" -gt 0 ] || return 0
  printf '%s' "${motivos[0]}"
  [ "${#motivos[@]}" -eq 1 ] || printf '; %s' "${motivos[@]:1}"
}

# Una línea por ciclo de `Depende de`, con sus Claves (DEVKIT-468). Parte de las
# cards miradas en esta pasada y sigue las dependencias que no están `Hecha`
# -una Hecha no frena a nadie, así que no cierra ciclo-, aunque no estén en
# Lista ni en Backlog. Devuelve 2 si Notion no responde.
ciclos_de_dependencias() {
  local item id dep pagina rc i=0 nodos=()
  local -A visto=()
  [ -f "$CACHE/raices" ] || return 0
  while IFS= read -r item; do
    id=$(jq -r '.id' <<<"$item")
    [ -z "${visto[$id]:-}" ] || continue
    visto[$id]=1
    nodos+=("$(jq -c '{id, clave, dep: (.depende // [])}' <<<"$item")")
  done <"$CACHE/raices"
  while [ "$i" -lt "${#nodos[@]}" ]; do
    id=$(jq -r '.id' <<<"${nodos[i]}")
    while IFS= read -r dep; do
      [ -n "$dep" ] && [ -z "${visto[$dep]:-}" ] || continue
      visto[$dep]=1
      pagina=$(leer_pagina "$dep" "$id"); rc=$?
      [ "$rc" -ne 2 ] || return 2
      [ "$rc" -eq 0 ] || continue
      [ "$(jq -r '.estado // empty' <<<"$pagina")" != "Hecha" ] || continue
      nodos+=("$(jq -c --arg id "$dep" '{id: $id, clave, dep: (.depende // [])}' <<<"$pagina")")
    done < <(jq -r '.dep[]' <<<"${nodos[i]}")
    i=$((i + 1))
  done
  [ "${#nodos[@]}" -gt 0 ] || return 0
  # Una card está en un ciclo si se alcanza a sí misma; su ciclo son las que
  # alcanza y la alcanzan de vuelta.
  printf '%s\n' "${nodos[@]}" | jq -s -r '
    (map({key: .id, value: .}) | from_entries) as $g
    | def alcanza($n):
        {vistos: {}, cola: $g[$n].dep}
        | until(.cola == [];
            .cola[0] as $x | .cola |= .[1:]
            | if .vistos[$x] then . else .vistos[$x] = true | .cola += ($g[$x].dep // []) end)
        | .vistos;
      def numero: split("-") | last | tonumber? // 0;
      ($g | with_entries(.key as $k | .value = alcanza($k))) as $r
    | [ $g | keys[] as $n | select($r[$n][$n])
        | [ $r[$n] | keys[] | select($r[.][$n]) ] ]
    | unique
    | map(map($g[.].clave // .) | sort_by(numero))
    | sort_by(.[0] | numero)[]
    | join(", ")'
}

# Por qué los filtros de la cola dejan fuera a una card en Lista, o vacío si
# los pasa. Espeja los de los grupos 1 y 2 de `armar_cola`: Nivel Tarea,
# Agente distinto de humano y, si tiene Padre, que sea una Épica en Lista o En
# progreso (<abiertas>, sus ids). Una Épica nunca se ejecuta: corren sus hijas.
# `--lista` solo deja este motivo a la Épica que ya las tiene.
motivos_exclusion() {  # motivos_exclusion <card JSON> <abiertas JSON>
  local item=$1 abiertas=$2 nivel padre pagina rc motivo motivos=()
  nivel=$(jq -r '.nivel // empty' <<<"$item")
  case "$nivel" in
    Tarea) ;;
    '') motivos+=("Nivel vacío") ;;
    Épica) motivos+=("Nivel = Épica: la cola ejecuta sus hijas, no la Épica") ;;
    *) motivos+=("Nivel = $nivel, no Tarea") ;;
  esac
  [ "$(jq -r '.agente // empty' <<<"$item")" != humano ] || motivos+=("Agente = humano")
  padre=$(jq -r --argjson a "$abiertas" \
    'if any(.padre[]?; . as $p | $a | index($p)) then empty else .padre[0] // empty end' <<<"$item")
  if [ -n "$padre" ] && [ "$nivel" != Épica ]; then
    pagina=$(leer_pagina "$padre" "$(jq -r '.id' <<<"$item")"); rc=$?
    case $rc in
      0) motivo=$(jq -r --arg id "$padre" '"Padre \(.clave // $id) "
           + if .nivel != "Épica" then "no es una Épica"
             elif .estado == "Lista" or .estado == "En progreso" then "es una Épica de otro proyecto"
             else "es una Épica en \(.estado // "sin Estado"), no en Lista ni En progreso" end' <<<"$pagina") ;;
      1) motivo="no pude verificar el Padre $padre" ;;
      *) return 2 ;;
    esac
    motivos+=("$motivo")
  fi
  [ "${#motivos[@]}" -gt 0 ] || return 0
  printf '%s' "${motivos[0]}"
  [ "${#motivos[@]}" -eq 1 ] || printf '; %s' "${motivos[@]:1}"
}

# Todas las cards en Lista del proyecto, cada una con `clase` (ejecutable,
# retenida o excluida) y `detalle`. Un filtro sin cumplir gana sobre una
# dependencia pendiente: esa card no corre aunque la dependencia se cierre.
# Con `con-epicas`, cada Épica pasa además por `clasificar_epica` (DEVKIT-518) y
# puede salir `por-planificar` o `retenida`. Sin ese argumento -`--espera`- queda
# `excluida`: no suma en ninguna cuenta ni hace nombrar la card que espera merge.
clasificar_lista() {  # clasificar_lista <código> [con-epicas]
  local codigo=$1 con_epicas=${2:-} en_lista abiertas item clase detalle epica resta items=()
  if ! en_lista=$("$NOTION" en-lista "$codigo" 2>&1); then
    err "no pude leer Notion (en-lista): $en_lista"
    return 1
  fi
  if ! abiertas=$("$NOTION" epicas-abiertas "$codigo" 2>&1); then
    err "no pude leer Notion (epicas-abiertas): $abiertas"
    return 1
  fi
  abiertas=$(jq -c 'map(.id)' <<<"$abiertas")
  while IFS= read -r item; do
    [ -n "$item" ] || continue
    printf '%s\n' "$item" >>"$CACHE/raices"
    clase=excluida
    detalle=$(motivos_exclusion "$item" "$abiertas") || return 1
    if [ -z "$detalle" ]; then
      detalle=$(dependencias_pendientes "$item") || return 1
      if [ -n "$detalle" ]; then clase=retenida; else clase=ejecutable; fi
    fi
    if [ -n "$con_epicas" ] && [ "$(jq -r '.nivel // empty' <<<"$item")" = Épica ]; then
      epica=$(clasificar_epica "$item") || return 1
      case "$epica" in
        con-hijas) ;;
        humano) detalle="Agente = humano" ;;
        retenida) clase=retenida; detalle=$(dependencias_pendientes "$item") || return 1 ;;
        sin-criterios) detalle="sin Criterios de aceptación: el bucle no la planifica" ;;
        planificable)
          clase=por-planificar
          detalle=$(jq -r '.titulo // "" | .[:60]' <<<"$item")
          resta=$(gracia_restante "$item")
          [ "$resta" -eq 0 ] || detalle="$detalle (gracia: faltan $(((resta + 59) / 60)) min)" ;;
      esac
    fi
    items+=("$(jq -c --arg c "$clase" --arg d "$detalle" '. + {clase: $c, detalle: $d}' <<<"$item")")
  done < <(jq -c 'sort_by(.numero)[]' <<<"$en_lista")
  if [ "${#items[@]}" -eq 0 ]; then
    echo '[]'
  else
    printf '%s\n' "${items[@]}" | jq -s -c '.'
  fi
}

# Todas las cards elegibles, en el orden fijo de la card: grupo 1 (hijas de
# Épicas en Lista o En progreso) seguido del grupo 2 (sueltas en Lista), cada
# objeto con un campo "grupo" agregado para --lista.
armar_cola() {  # armar_cola <activas JSON>
  local activas=$1 items=()

  local epicas_cards=() clave c
  while IFS= read -r clave; do
    [ -n "$clave" ] || continue
    if ! c=$("$NOTION" card "$clave" 2>&1) || ! es_tipo object "$c"; then
      err "no pude leer Notion (card $clave): $c"
      return 1
    fi
    epicas_cards+=("$c")
  done < <(jq -r '.[] | select(.nivel == "Épica" and (.estado == "Lista" or .estado == "En progreso")) | .clave' <<<"$activas")

  local epicas_ordenadas='[]'
  if [ "${#epicas_cards[@]}" -gt 0 ]; then
    epicas_ordenadas=$(printf '%s\n' "${epicas_cards[@]}" | jq -s "$PRIO_DEF"'
      sort_by([(.prioridad | prio), (.creado // "")])')
  fi

  local epica_id epica_clave hijas elegibles item rc
  while IFS=$'\t' read -r epica_id epica_clave; do
    [ -n "$epica_id" ] || continue
    if ! hijas=$("$NOTION" hijas "$epica_id" 2>&1) || ! es_tipo array "$hijas"; then
      err "no pude leer Notion (hijas $epica_id): $hijas"
      return 1
    fi
    elegibles=$(jq -c "$PRIO_DEF"'
      map(select(.nivel == "Tarea" and .estado == "Lista" and .agente != "humano"))
      | sort_by([(.orden // 1e9), (.prioridad | prio)])' <<<"$hijas")
    jq -c '.[] | select(.nivel == "Tarea" and .estado == "Backlog" and .agente != "humano")' \
      <<<"$hijas" >>"$CACHE/por-arrastrar"
    while IFS= read -r item; do
      [ -n "$item" ] || continue
      dependencias_hechas "$item"; rc=$?
      case $rc in
        0) items+=("$(jq -c --arg g "$epica_clave" '. + {grupo: $g}' <<<"$item")") ;;
        2) return 1 ;;
      esac
    done < <(jq -c '.[]' <<<"$elegibles")
  done < <(jq -r '.[] | [.id, .clave] | @tsv' <<<"$epicas_ordenadas")

  local sueltas elegibles2
  if ! sueltas=$("$NOTION" sueltas "$(project_code)" 2>&1) || ! es_tipo array "$sueltas"; then
    err "no pude leer Notion (sueltas): $sueltas"
    return 1
  fi
  elegibles2=$(jq -c "$PRIO_DEF"'
    map(select(.agente != "humano"))
    | sort_by([(.prioridad | prio), (.orden // 1e9), (.creado // "")])' <<<"$sueltas")
  while IFS= read -r item; do
    [ -n "$item" ] || continue
    dependencias_hechas "$item"; rc=$?
    case $rc in
      0) items+=("$(jq -c '. + {grupo: "(sin Épica)"}' <<<"$item")") ;;
      2) return 1 ;;
    esac
  done < <(jq -c '.[]' <<<"$elegibles2")

  local codigo3

  # Grupo 3: hijas de Épicas en Backlog. `activas` (DEVKIT-82) solo trae
  # los cinco Estados del tablero y Backlog no es uno de ellos, así que
  # este grupo no puede salir de "$activas" como el grupo 1: pide su
  # propia lista a `notion.sh epicas-backlog`.
  local epicas_backlog epicas_backlog_ordenadas='[]'
  codigo3=$(project_code)
  if ! epicas_backlog=$("$NOTION" epicas-backlog "$codigo3" 2>&1) || ! es_tipo array "$epicas_backlog"; then
    err "no pude leer Notion (epicas-backlog): $epicas_backlog"
    return 1
  fi
  if [ "$(jq 'length' <<<"$epicas_backlog")" -gt 0 ]; then
    epicas_backlog_ordenadas=$(jq -c "$PRIO_DEF"'
      sort_by([(.prioridad | prio), (.creado // "")])' <<<"$epicas_backlog")
  fi

  while IFS=$'\t' read -r epica_id epica_clave; do
    [ -n "$epica_id" ] || continue
    if ! hijas=$("$NOTION" hijas "$epica_id" 2>&1) || ! es_tipo array "$hijas"; then
      err "no pude leer Notion (hijas $epica_id): $hijas"
      return 1
    fi
    elegibles=$(jq -c "$PRIO_DEF"'
      map(select(.nivel == "Tarea" and .estado == "Backlog" and .agente != "humano"))
      | sort_by([(.orden // 1e9), (.prioridad | prio)])' <<<"$hijas")
    while IFS= read -r item; do
      [ -n "$item" ] || continue
      criterios_definidos "$(jq -r '.id' <<<"$item")" || continue
      dependencias_hechas "$item"; rc=$?
      case $rc in
        0) items+=("$(jq -c --arg g "$epica_clave" --arg eid "$epica_id" \
             '. + {grupo: $g, origen: "backlog", epica_id: $eid}' <<<"$item")") ;;
        2) return 1 ;;
      esac
    done < <(jq -c '.[]' <<<"$elegibles")
  done < <(jq -r '.[] | [.id, .clave] | @tsv' <<<"$epicas_backlog_ordenadas")

  # Grupo 4: tareas sueltas en Backlog, mismo trato que el grupo 2.
  local sueltas_backlog elegibles3
  if ! sueltas_backlog=$("$NOTION" sueltas-backlog "$codigo3" 2>&1) || ! es_tipo array "$sueltas_backlog"; then
    err "no pude leer Notion (sueltas-backlog): $sueltas_backlog"
    return 1
  fi
  elegibles3=$(jq -c "$PRIO_DEF"'
    map(select(.agente != "humano"))
    | sort_by([(.prioridad | prio), (.orden // 1e9), (.creado // "")])' <<<"$sueltas_backlog")
  while IFS= read -r item; do
    [ -n "$item" ] || continue
    criterios_definidos "$(jq -r '.id' <<<"$item")" || continue
    dependencias_hechas "$item"; rc=$?
    case $rc in
      0) items+=("$(jq -c '. + {grupo: "(sin Épica)", origen: "backlog"}' <<<"$item")") ;;
      2) return 1 ;;
    esac
  done < <(jq -c '.[]' <<<"$elegibles3")

  if [ "${#items[@]}" -eq 0 ]; then
    echo '[]'
  else
    printf '%s\n' "${items[@]}" | jq -s -c '.'
  fi
}

# Una skill viva sobre una card en Lista: lanzada, pero esperando skill.lock o
# sin haber cambiado aún el Estado. Misma comprobación que task-next.sh, pero
# sobre todas las claves en Lista del proyecto, no solo las hermanas de una
# Épica.
skill_viva() {  # skill_viva <skill> <activas JSON>
  local skill=$1 activas=$2 procesos clave
  procesos=$("$PS_BIN" -eo args= 2>/dev/null)
  while IFS= read -r clave; do
    [ -n "$clave" ] || continue
    grep -qE -- "(--sync|--worker|claude -p) /$skill $clave( |$)" <<<"$procesos" && return 0
  done < <(jq -r '.[] | select(.estado == "Lista") | .clave' <<<"$activas")
  return 1
}

# Un trabajo a la vez: una Tarea En progreso o en Revisión automática, o un
# task-start vivo.
trabajo_en_curso() {  # trabajo_en_curso <activas JSON>
  local en_curso
  en_curso=$(jq -r '[.[] | select(.nivel == "Tarea" and (.estado == "En progreso" or .estado == "Revisión automática"))] | length' <<<"$1")
  [ "$en_curso" -eq 0 ] || return 0
  skill_viva task-start "$1"
}

# Qué le pasa a una Épica respecto de planificarla (DEVKIT-516). Imprime una
# palabra: `con-hijas` (ya está planificada, cualquiera sea el Estado de ellas),
# `humano`, `retenida` (dependencia sin `Hecha` o ilegible), `sin-criterios` o
# `planificable`. Devuelve 1 si Notion no responde: un fallo al leer las hijas
# no es "cero hijas", o se volvería a planificar una Épica ya planificada.
clasificar_epica() {  # clasificar_epica <card JSON>
  local item=$1 id hijas rc
  id=$(jq -r '.id' <<<"$item")
  if ! hijas=$("$NOTION" hijas "$id" 2>&1) || ! es_tipo array "$hijas"; then
    err "no pude leer Notion (hijas $id): $hijas"
    return 1
  fi
  if [ "$(jq 'length' <<<"$hijas")" -gt 0 ]; then echo con-hijas; return 0; fi
  if [ "$(jq -r '.agente // empty' <<<"$item")" = humano ]; then echo humano; return 0; fi
  dependencias_hechas "$item"; rc=$?
  case $rc in
    1) echo retenida; return 0 ;;
    2) return 1 ;;
  esac
  criterios_definidos "$id"; rc=$?
  case $rc in
    0) echo planificable ;;
    1) echo sin-criterios ;;
    *) err "no pude leer Notion (criterios $id)"; return 1 ;;
  esac
}

# Las Épicas en `Lista`, una por línea, en el orden en que se planifican:
# `Prioridad` y `Creado`. Devuelve 1 si no pudo consultar Notion.
epicas_en_lista() {  # epicas_en_lista <código>
  local epicas
  if ! epicas=$("$NOTION" epicas-abiertas "$1" 2>&1) || ! es_tipo array "$epicas"; then
    err "no pude leer Notion (epicas-abiertas): $epicas"
    return 1
  fi
  jq -c "$PRIO_DEF"'
    map(select(.estado == "Lista")) | sort_by([(.prioridad | prio), (.creado // "")])[]' <<<"$epicas"
}

# Segundos que le faltan a una Épica para cumplir la gracia, contados desde su
# última edición (DEVKIT-520); 0 si ya la cumplió. Es la ventana para
# arrepentirse de moverla a `Lista`: Notion no guarda cuándo cambió el Estado,
# así que cualquier edición reinicia la espera. Sin `editado` legible no hay
# espera: sin saber cuándo vence, la Épica no se planificaría nunca y
# `--pendiente` no dejaría apagar la VM.
gracia_restante() {  # gracia_restante <card JSON>
  jq -r --argjson g "$((10#$GRACIA))" --argjson ahora "${DEVKIT_AHORA:-$(date +%s)}" '
    (try (.editado | sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601) catch null) as $e
    | if $e == null then 0 else [0, ([$g, $e + $g - $ahora] | min)] | max end' <<<"$1"
}

# Al elegir como siguiente una card del grupo 3 o 4 (Backlog, DEVKIT-122), la
# pasa a Lista con el comentario "tomada por la cola" -sin eso, task-begin.sh
# la rechaza, una card en Backlog no arranca- y devuelve 1 si Notion no deja
# escribir, para que modo_siguiente corte en vez de sugerir una card que
# nunca cambió de Estado.
# Si es hija de una Épica en Backlog (trae `epica_id`), además mueve la
# propia Épica a Lista antes de devolver la Clave (H1 de pr-review,
# DEVKIT-122): sin eso, `task-begin.sh:213` no la pasa a En progreso -sigue
# en Backlog- y en la siguiente pasada las hermanas que sí llegaron a Lista
# no entran en ninguno de los cuatro grupos (su Épica ni está en Lista/En
# progreso para el grupo 1, ni siguen en Backlog para el grupo 3), y
# `task-close.sh` tampoco puede cerrar la Épica. Un fallo al mover la Épica
# aborta igual que un fallo al mover la card elegida: dejar la card en Lista
# con su Épica en Backlog es el mismo estado a medias.
# Le aplica también la regla de arrastre de `watch.sh` (DEVKIT-121, "hija
# 3"): el resto de las hijas elegibles de esa Épica -ya están en `cola`,
# `armar_cola` las agrupa por Épica- pasan a Lista también, con la misma
# regla de Criterios de aceptación pendientes de definir que usa
# `arrastrar_hijas`, y un solo comentario en la Épica.
tomar_de_backlog() {  # tomar_de_backlog <elegido JSON> <cola JSON>
  local elegido=$1 cola=$2 id clave epica_id hermanos hitem hid hclave
  local movidas=() pendientes=() comentario
  id=$(jq -r '.id' <<<"$elegido")
  clave=$(jq -r '.clave' <<<"$elegido")
  if ! "$NOTION" set "$id" Estado=Lista >/dev/null 2>&1; then
    err "no pude mover $clave (Backlog) a Lista"
    return 1
  fi
  "$NOTION" comentar "$id" "tomada por la cola" >/dev/null 2>&1

  epica_id=$(jq -r '.epica_id // empty' <<<"$elegido")
  [ -n "$epica_id" ] || return 0

  if ! "$NOTION" set "$epica_id" Estado=Lista >/dev/null 2>&1; then
    err "no pude mover la Épica de $clave (Backlog) a Lista"
    return 1
  fi

  hermanos=$(jq -c --arg eid "$epica_id" --arg propia "$clave" \
    '[.[] | select(.epica_id == $eid and .clave != $propia)]' <<<"$cola")
  while IFS= read -r hitem; do
    [ -n "$hitem" ] || continue
    hid=$(jq -r '.id' <<<"$hitem")
    hclave=$(jq -r '.clave' <<<"$hitem")
    if criterios_definidos "$hid"; then
      if "$NOTION" set "$hid" Estado=Lista >/dev/null 2>&1; then
        movidas+=("$hclave")
      else
        err "no pude mover $hclave (hija de la misma Épica) a Lista"
      fi
    else
      pendientes+=("$hclave")
    fi
  done < <(jq -c '.[]' <<<"$hermanos")

  comentario="Épica movida de Backlog a Lista: la tomó $clave."
  [ "${#movidas[@]}" -eq 0 ] || comentario="$comentario Arrastradas de Backlog a Lista: $(join_coma "${movidas[@]}")."
  [ "${#pendientes[@]}" -eq 0 ] || comentario="$comentario Con Criterios de aceptación pendientes de definir, sin mover: $(join_coma "${pendientes[@]}")."
  "$NOTION" comentar "$epica_id" "$comentario" >/dev/null 2>&1
  return 0
}

modo_siguiente() {
  local codigo activas cola elegido clave origen
  iniciar_cache
  codigo=$(project_code)
  [ -n "$codigo" ] || { err "no encuentro \"project\" en $WS/.devkit/devkit.toml"; exit 1; }
  activas=$("$NOTION" activas "$codigo" 2>&1) || { err "no pude leer Notion: $activas"; exit 1; }
  trabajo_en_curso "$activas" && exit 0
  skill_viva epic-plan "$activas" && exit 0
  cola=$(armar_cola "$activas") || exit 1
  elegido=$(jq -c '.[0] // empty' <<<"$cola")
  [ -n "$elegido" ] || exit 0
  clave=$(jq -r '.clave' <<<"$elegido")
  origen=$(jq -r '.origen // empty' <<<"$elegido")
  [ "$origen" != "backlog" ] || tomar_de_backlog "$elegido" "$cola" || exit 1
  printf '%s\n' "$clave"
}

# La pregunta de `devkit-run --ocioso` (DEVKIT-459): ¿queda trabajo? A
# diferencia de `modo_siguiente` no muta nada -una card de Backlog se informa,
# no se toma- y cuenta como trabajo toda card En progreso o en Revisión
# automática que no sea Épica: ahí puede haber una card varada, con su agente
# muerto. Una Épica sigue En progreso hasta que cierra su última hija, aunque
# nadie trabaje (DEVKIT-511); su trabajo real es una hija, que cuenta sola. Una
# card sin Nivel sí cuenta: ante la duda no se apaga. Con la cola vacía todavía
# cuentan las hijas en Backlog de una Épica en Lista o En progreso: ningún
# grupo las toma, pero `arrastrar_hijas` de watch.sh las pasa a Lista en su
# siguiente pasada. Un fallo de lectura que dejó una card fuera de la cola
# nunca responde `nada`. Una Épica planificable va antes que la cola, como en el
# bucle, y cuenta aunque siga en gracia (DEVKIT-520): si la VM se apagara
# mientras espera, nadie la planificaría hasta el siguiente encendido.
modo_pendiente() {
  local codigo activas vuelo cola ilegibles item rc epicas clase
  iniciar_cache
  codigo=$(project_code)
  [ -n "$codigo" ] || { err "no encuentro \"project\" en $WS/.devkit/devkit.toml"; exit 1; }
  activas=$("$NOTION" activas "$codigo" 2>&1) || { err "no pude leer Notion: $activas"; exit 1; }
  vuelo=$(jq -er 'if type != "array" then error("no es una lista") else
      [.[] | select((.estado == "En progreso" or .estado == "Revisión automática") and .nivel != "Épica")
       | "vuelo\t\(.clave)\t\(.estado)"] | join("\n") end' <<<"$activas" 2>/dev/null) ||
    { err "respuesta de Notion ilegible (activas): $activas"; exit 1; }
  if [ -n "$vuelo" ]; then printf '%s\n' "$vuelo"; return 0; fi
  epicas=$(epicas_en_lista "$codigo") || exit 1
  while IFS= read -r item; do
    [ -n "$item" ] || continue
    clase=$(clasificar_epica "$item") || exit 1
    [ "$clase" = planificable ] || continue
    jq -r '"cola\t\(.clave)\t\(.estado)"' <<<"$item"
    return 0
  done <<<"$epicas"
  cola=$(armar_cola "$activas") || exit 1
  if [ "$cola" != '[]' ]; then
    jq -r '.[0] | "cola\t\(.clave)\t\(.estado)"' <<<"$cola"
    return 0
  fi
  if [ -f "$CACHE/por-arrastrar" ]; then
    while IFS= read -r item; do
      criterios_definidos "$(jq -r '.id' <<<"$item")" || continue
      dependencias_hechas "$item"; rc=$?
      case $rc in
        0) jq -r '"cola\t\(.clave)\t\(.estado)"' <<<"$item"; return 0 ;;
        2) exit 1 ;;
      esac
    done <"$CACHE/por-arrastrar"
  fi
  ilegibles=$(cd "$CACHE" && ls -- *.ilegible criterios-fallidos 2>/dev/null)
  [ -z "$ilegibles" ] ||
    { err "no pude leer de Notion una dependencia o los Criterios de una card"; exit 1; }
  echo nada
}

# La pregunta del bucle para lanzar `epic-plan` (DEVKIT-516). Solo lee. Las
# líneas salen juntas al final: si Notion falla a mitad, no queda un
# `planificar` impreso junto a un código de error.
modo_planificar() {
  local codigo activas epicas item clase clave elegida="" lineas=()
  iniciar_cache
  codigo=$(project_code)
  [ -n "$codigo" ] || { err "no encuentro \"project\" en $WS/.devkit/devkit.toml"; exit 1; }
  if ! activas=$("$NOTION" activas "$codigo" 2>&1) || ! es_tipo array "$activas"; then
    err "no pude leer Notion (activas): $activas"
    exit 1
  fi
  trabajo_en_curso "$activas" && exit 0
  skill_viva epic-plan "$activas" && exit 0
  epicas=$(epicas_en_lista "$codigo") || exit 1
  while IFS= read -r item; do
    [ -n "$item" ] || continue
    clase=$(clasificar_epica "$item") || exit 1
    clave=$(jq -r '.clave' <<<"$item")
    case "$clase" in
      planificable)
        [ -z "$elegida" ] || continue
        [ "$(gracia_restante "$item")" -eq 0 ] || continue
        elegida=$clave
        lineas+=("planificar"$'\t'"$clave") ;;
      sin-criterios) lineas+=("sin-criterios"$'\t'"$clave") ;;
    esac
  done <<<"$epicas"
  [ "${#lineas[@]}" -eq 0 ] || printf '%s\n' "${lineas[@]}"
}

modo_lista() {
  local codigo activas cola clasificadas resto ciclos
  iniciar_cache
  codigo=$(project_code)
  [ -n "$codigo" ] || { err "no encuentro \"project\" en $WS/.devkit/devkit.toml"; exit 1; }
  activas=$("$NOTION" activas "$codigo" 2>&1) || { err "no pude leer Notion: $activas"; exit 1; }
  cola=$(armar_cola "$activas") || exit 1
  clasificadas=$(clasificar_lista "$codigo" con-epicas) || exit 1
  ciclos=$(ciclos_de_dependencias) || exit 1
  # Diez filas, pero nunca se recorta una card en Lista: quedaría sin
  # aparecer en ningún grupo (DEVKIT-467). Las de Lista van antes que las de
  # Backlog, así que basta con estirar el tope.
  jq -r '([.[] | select(.origen != "backlog")] | length) as $n
    | .[:([10, $n] | max)][] | "\(.clave)\t\(.grupo)\t\(.titulo // "")"' <<<"$cola" |
    while IFS=$'\t' read -r clave grupo titulo; do
      # %-14s de printf rellena por bytes, no por caracteres: un grupo con
      # acento (p.ej. "(sin Épica)") queda un espacio corto (DEVKIT-119, H3
      # de pr-review). ${#grupo} sí cuenta caracteres en un locale UTF-8.
      local relleno=$((14 - ${#grupo}))
      [ "$relleno" -ge 1 ] || relleno=1
      printf '%-12s %s%*s%s\n' "$clave" "$grupo" "$relleno" "" "$(printf '%s' "$titulo" | cut -c1-60)"
    done
  # Lo que está en Lista y no en la cola. Una "ejecutable" que no está en la
  # cola cambió entre las dos consultas: se muestra igual, nunca se pierde.
  resto=$(jq -c --argjson cola "$cola" '($cola | map(.clave)) as $en_cola
    | map(select(.clave as $c | $en_cola | index($c) | not)
          | if .clase == "ejecutable"
            then .clase = "excluida" | .detalle = "no entró a la cola en esta consulta; vuelve a correr dk --cola"
            else . end)' <<<"$clasificadas")
  seccion_lista "$resto" por-planificar "Por planificar:"
  seccion_lista "$resto" retenida "Retenidas por dependencia:"
  seccion_lista "$resto" excluida "Excluidas de la cola:"
  [ -z "$ciclos" ] || printf '\nCiclos de dependencias (corrige "Depende de" en Notion):\n%s\n' "$ciclos"
}

# Una sección de --lista, o nada si no tiene cards.
seccion_lista() {  # seccion_lista <JSON> <clase> <encabezado>
  local filas clave detalle
  filas=$(jq -r --arg c "$2" '.[] | select(.clase == $c) | "\(.clave)\t\(.detalle)"' <<<"$1")
  [ -n "$filas" ] || return 0
  printf '\n%s\n' "$3"
  while IFS=$'\t' read -r clave detalle; do
    printf '%-12s %s\n' "$clave" "$detalle"
  done <<<"$filas"
}

# La Clave de la card en `Lista para merge` cuyo merge destraba a alguna
# candidata de la cola: todo lo que a esa candidata le falta está esperando el
# merge. Vacío si ninguna. Lee las candidatas que dejó `armar_cola` en la
# caché; devuelve 2 si Notion no responde.
merge_que_frena() {
  local item id dep pagina rc clave otra
  [ -f "$CACHE/retenidas" ] || return 0
  while IFS= read -r item; do
    id=$(jq -r '.id' <<<"$item")
    clave=""
    otra=""
    while IFS= read -r dep; do
      [ -n "$dep" ] || continue
      pagina=$(leer_pagina "$dep" "$id"); rc=$?
      [ "$rc" -ne 2 ] || return 2
      [ "$rc" -eq 0 ] || { otra=si; continue; }
      case "$(jq -r '.estado // empty' <<<"$pagina")" in
        Hecha) ;;
        "Lista para merge") [ -n "$clave" ] || clave=$(jq -r --arg id "$dep" '.clave // $id' <<<"$pagina") ;;
        *) otra=si ;;
      esac
    done < <(jq -r '.depende[]? // empty' <<<"$item")
    if [ -z "$otra" ] && [ -n "$clave" ]; then
      printf '%s' "$clave"
      return 0
    fi
  done <"$CACHE/retenidas"
}

# "<ejecutables>\t<retenidas>\t<excluidas>\t<Clave o ->" para la fila "(en
# espera)" de `--estado` (DEVKIT-467). Los tres números cuentan las cards en
# Lista; las Épicas no cuentan como excluidas: una Épica en Lista no es una
# card a la que le falte un dato. La Clave es la card sin mergear que detiene la
# cola (DEVKIT-474): solo sale si no hay nada que tomar, ni en Lista ni en
# Backlog. La cola -con sus consultas de Backlog- se arma únicamente cuando no
# hay ejecutables y alguna card espera el merge.
modo_espera() {
  local codigo clasificadas cuentas activas cola frena=""
  iniciar_cache
  codigo=$(project_code)
  [ -n "$codigo" ] || { err "no encuentro \"project\" en $WS/.devkit/devkit.toml"; exit 1; }
  clasificadas=$(clasificar_lista "$codigo") || exit 1
  cuentas=$(jq -r 'def n($c): map(select(.clase == $c)) | length;
    "\(n("ejecutable"))\t\(n("retenida"))\t\(map(select(.nivel != "Épica")) | n("excluida"))"' <<<"$clasificadas")
  if [ "${cuentas%%$'\t'*}" -eq 0 ]; then
    activas=$("$NOTION" activas "$codigo" 2>&1) || { err "no pude leer Notion: $activas"; exit 1; }
    if jq -e 'any(.[]; .nivel == "Tarea" and .estado == "Lista para merge")' <<<"$activas" >/dev/null; then
      cola=$(armar_cola "$activas") || exit 1
      if [ "$cola" = '[]' ]; then
        frena=$(merge_que_frena) || exit 1
      fi
    fi
  fi
  printf '%s\t%s\n' "$cuentas" "${frena:--}"
}

run_tests() {
  local fail=0 tmp
  unset DEVKIT_COLA_GRACIA DEVKIT_AHORA
  check() {
    if [ "$2" = "$3" ]; then
      printf 'ok   %-58s %s\n' "$1" "$(printf '%s' "$3" | head -1 | cut -c1-60)"
    else
      printf 'FAIL %-58s esperado %s, obtenido %s\n' "$1" "$2" "${3:-<vacío>}"
      fail=1
    fi
  }
  tmp=$(mktemp -d)
  trap 'rm -rf "$tmp"' RETURN

  local ws="$tmp/ws"
  mkdir -p "$ws/.devkit"
  printf 'project = "DEVKIT"\n' >"$ws/.devkit/devkit.toml"

  # Fixture principal: una Épica en Lista (DEVKIT-50) con dos hijas -una
  # Lista de prioridad baja (DEVKIT-51) y otra bloqueada por una dependencia
  # sin cerrar (DEVKIT-52, depende de DEVKIT-40, no Hecha)-, y dos sueltas en
  # Lista: DEVKIT-90 (prioridad alta) y DEVKIT-91 (prioridad media, sin
  # bloqueos). También una card con Agente=humano (DEVKIT-92) que no debe
  # aparecer nunca.
  local notion_fake="$tmp/notion-fake"
  cat >"$notion_fake" <<'FIN'
#!/usr/bin/env bash
case "$1 $2" in
  "activas DEVKIT")
    cat "$FAKE_DIR/activas.json" ;;
  "card DEVKIT-50")
    echo '{"id":"epica-50","clave":"DEVKIT-50","prioridad":"alta","creado":"2026-01-01T00:00:00.000Z"}' ;;
  "hijas epica-50")
    echo '[
      {"id":"card-51","clave":"DEVKIT-51","nivel":"Tarea","estado":"Lista","prioridad":"baja","orden":1,"agente":"claude","depende":[],"titulo":"hija libre"},
      {"id":"card-52","clave":"DEVKIT-52","nivel":"Tarea","estado":"Lista","prioridad":"alta","orden":2,"agente":"claude","depende":["card-40"],"titulo":"hija con dependencia"}
    ]' ;;
  "sueltas DEVKIT")
    echo '[
      {"id":"card-90","clave":"DEVKIT-90","estado":"Lista","prioridad":"alta","orden":1,"agente":"claude","depende":[],"titulo":"suelta prioritaria"},
      {"id":"card-91","clave":"DEVKIT-91","estado":"Lista","prioridad":"media","orden":1,"agente":"claude","depende":[],"titulo":"suelta media"},
      {"id":"card-92","clave":"DEVKIT-92","estado":"Lista","prioridad":"alta","orden":1,"agente":"humano","depende":[],"titulo":"solo humano"}
    ]' ;;
  "pagina card-40")
    echo '{"clave":"DEVKIT-40","estado":"En progreso"}' ;;
  "epicas-backlog DEVKIT")
    echo '[]' ;;
  "sueltas-backlog DEVKIT")
    echo '[]' ;;
  "en-lista DEVKIT")
    echo '[
      {"id":"epica-50","numero":50,"clave":"DEVKIT-50","nivel":"Épica","agente":"claude","padre":[],"depende":[]},
      {"id":"card-51","numero":51,"clave":"DEVKIT-51","nivel":"Tarea","agente":"claude","padre":["epica-50"],"depende":[]},
      {"id":"card-52","numero":52,"clave":"DEVKIT-52","nivel":"Tarea","agente":"claude","padre":["epica-50"],"depende":["card-40"]},
      {"id":"card-90","numero":90,"clave":"DEVKIT-90","nivel":"Tarea","agente":"claude","padre":[],"depende":[]},
      {"id":"card-91","numero":91,"clave":"DEVKIT-91","nivel":"Tarea","agente":"claude","padre":[],"depende":[]},
      {"id":"card-92","numero":92,"clave":"DEVKIT-92","nivel":"Tarea","agente":"humano","padre":[],"depende":[]}
    ]' ;;
  "epicas-abiertas DEVKIT")
    echo '[{"id":"epica-50"}]' ;;
  "sueltas DEVKIT"|"epicas-backlog DEVKIT"|"sueltas-backlog DEVKIT"|"hijas "*) echo '[]' ;;
esac
FIN
  chmod +x "$notion_fake"

  cat >"$tmp/activas.json" <<'FIN'
[{"clave":"DEVKIT-50","estado":"Lista","nivel":"Épica"},
 {"clave":"DEVKIT-51","estado":"Lista","nivel":"Tarea"},
 {"clave":"DEVKIT-52","estado":"Lista","nivel":"Tarea"},
 {"clave":"DEVKIT-90","estado":"Lista","nivel":"Tarea"},
 {"clave":"DEVKIT-91","estado":"Lista","nivel":"Tarea"},
 {"clave":"DEVKIT-92","estado":"Lista","nivel":"Tarea"}]
FIN

  local ps_libre="$tmp/ps-libre"
  cat >"$ps_libre" <<'FIN'
#!/usr/bin/env bash
echo "claude -p /task-close DEVKIT-1"
FIN
  chmod +x "$ps_libre"

  local entorno=(FAKE_DIR="$tmp" DEVKIT_NOTION_BIN="$notion_fake" DEVKIT_WS="$ws" DEVKIT_PS_BIN="$ps_libre")

  got=$(env "${entorno[@]}" bash "$HERE/cola.sh")
  check "hija de Épica en Lista antes que suelta de mayor prioridad" "DEVKIT-51" "$got"

  # Depende de sin cerrar (DEVKIT-52 depende de card-40, "En progreso", no
  # Hecha) se salta de la cola, pero --lista la muestra con su motivo
  # (DEVKIT-467). Las elegibles son el primer bloque, hasta la línea en blanco.
  got=$(env "${entorno[@]}" bash "$HERE/cola.sh" --lista)
  check "--lista: Depende de sin cerrar sale en Retenidas, con Clave y Estado" \
    "Retenidas por dependencia:
DEVKIT-52    depende de DEVKIT-40 (En progreso)" \
    "$(sed -n '/^Retenidas/,/^$/p' <<<"$got" | sed '/^$/d')"
  check "--lista: Agente=humano y la Épica salen en Excluidas, con el motivo" \
    "Excluidas de la cola:
DEVKIT-50    Nivel = Épica: la cola ejecuta sus hijas, no la Épica
DEVKIT-92    Agente = humano" \
    "$(sed -n '/^Excluidas/,$p' <<<"$got")"
  check "--lista: orden completo, hijas de la Épica y luego las sueltas por Prioridad" \
    "DEVKIT-51
DEVKIT-90
DEVKIT-91" \
    "$(sed '/^$/,$d' <<<"$got" | cut -d' ' -f1)"
  check "--espera: ejecutables, retenidas y excluidas (sin contar la Épica)" \
    "$(printf '3\t1\t1\t-')" "$(env "${entorno[@]}" bash "$HERE/cola.sh" --espera)"
  check "--lista: el grupo de una hija es la Clave de su Épica" si \
    "$(grep 'DEVKIT-51' <<<"$got" | grep -q 'DEVKIT-50' && echo si || echo no)"
  check "--lista: el grupo de una suelta es (sin Épica)" si \
    "$(grep 'DEVKIT-90' <<<"$got" | grep -q '(sin Épica)' && echo si || echo no)"

  # DEVKIT-119, H1 de pr-review: si Notion falla al leer las hijas de la
  # Épica (rate limit, timeout), cola.sh no puede degradarse a "no hay
  # hijas" y sugerir otra card con exit 0: debe cortar sin nada en stdout y
  # con exit distinto de 0, para que quien lo llame note el fallo.
  local notion_falla_hijas="$tmp/notion-falla-hijas"
  cat >"$notion_falla_hijas" <<FIN
#!/usr/bin/env bash
case "\$1 \$2" in
  "activas DEVKIT")
    cat "$tmp/activas.json" ;;
  "card DEVKIT-50")
    echo '{"id":"epica-50","clave":"DEVKIT-50","prioridad":"alta","creado":"2026-01-01T00:00:00.000Z"}' ;;
  "hijas epica-50")
    echo "rate limit" >&2
    exit 1 ;;
  "sueltas DEVKIT"|"epicas-backlog DEVKIT"|"sueltas-backlog DEVKIT"|"hijas "*) echo '[]' ;;
esac
FIN
  chmod +x "$notion_falla_hijas"
  got=$(env DEVKIT_NOTION_BIN="$notion_falla_hijas" DEVKIT_WS="$ws" DEVKIT_PS_BIN="$ps_libre" bash "$HERE/cola.sh")
  rc_falla_hijas=$?
  check "Notion falla al leer hijas: sin salida, no sugiere otra card" "" "$got"
  check "Notion falla al leer hijas: exit distinto de 0" si \
    "$([ "$rc_falla_hijas" -ne 0 ] && echo si || echo no)"

  # Nada con una card en curso: DEVKIT-93 En progreso en el proyecto basta
  # para que cola.sh (sin argumento) no sugiera nada, aunque la cola de
  # arriba siga teniendo candidatos libres.
  local activas_en_curso="$tmp/activas-en-curso.json"
  cat >"$activas_en_curso" <<'FIN'
[{"clave":"DEVKIT-93","estado":"En progreso","nivel":"Tarea"},
 {"clave":"DEVKIT-90","estado":"Lista","nivel":"Tarea"}]
FIN
  local notion_en_curso="$tmp/notion-en-curso"
  cat >"$notion_en_curso" <<FIN
#!/usr/bin/env bash
[ "\$1 \$2" = "activas DEVKIT" ] && cat "$activas_en_curso"
FIN
  chmod +x "$notion_en_curso"
  got=$(env DEVKIT_NOTION_BIN="$notion_en_curso" DEVKIT_WS="$ws" DEVKIT_PS_BIN="$ps_libre" bash "$HERE/cola.sh")
  check "nada con una card En progreso en el proyecto" "" "$got"

  # DEVKIT-474: una card en Lista para merge no corta la entrega a las que no
  # dependen de ella.
  local espera="$tmp/espera-merge"
  mkdir -p "$espera"
  jq -c '. + [{"clave":"DEVKIT-93","estado":"Lista para merge","nivel":"Tarea"}]' \
    "$tmp/activas.json" >"$espera/activas.json"
  got=$(env "${entorno[@]}" FAKE_DIR="$espera" bash "$HERE/cola.sh")
  check "con una card en Lista para merge entrega la que no depende de ella" "DEVKIT-51" "$got"

  # Un task-start vivo para una card en Lista corta igual, sin necesidad de
  # que nada esté todavía En progreso (misma detección que task-next.sh).
  local ps_ocupado="$tmp/ps-ocupado"
  cat >"$ps_ocupado" <<'FIN'
#!/usr/bin/env bash
echo "claude -p /task-start DEVKIT-51"
FIN
  chmod +x "$ps_ocupado"
  got=$(env "${entorno[@]}" DEVKIT_PS_BIN="$ps_ocupado" bash "$HERE/cola.sh")
  check "nada con un task-start vivo para una card en Lista" "" "$got"

  # --lista sí muestra la cola aunque haya algo en curso: es una foto, no la
  # decisión de arranque (mismo trato que --tablero frente a --estado).
  got=$(env "${entorno[@]}" DEVKIT_PS_BIN="$ps_ocupado" bash "$HERE/cola.sh" --lista)
  check "--lista no aplica el corte de \"algo en curso\"" si \
    "$(grep -q 'DEVKIT-51' <<<"$got" && echo si || echo no)"

  # DEVKIT-126: una Épica En progreso (task-begin.sh la deja así junto con su
  # primera hija, DEVKIT-109) no debe perder sus hijas restantes.
  local activas_epica_progreso="$tmp/activas-epica-progreso.json"
  cat >"$activas_epica_progreso" <<'FIN'
[{"clave":"DEVKIT-118","estado":"En progreso","nivel":"Épica"},
 {"clave":"DEVKIT-121","estado":"Lista","nivel":"Tarea"}]
FIN
  local notion_epica_progreso="$tmp/notion-epica-progreso"
  cat >"$notion_epica_progreso" <<FIN
#!/usr/bin/env bash
case "\$1 \$2" in
  "activas DEVKIT")
    cat "$activas_epica_progreso" ;;
  "card DEVKIT-118")
    echo '{"id":"epica-118","clave":"DEVKIT-118","prioridad":"alta","creado":"2026-01-01T00:00:00.000Z"}' ;;
  "hijas epica-118")
    echo '[{"id":"card-121","clave":"DEVKIT-121","nivel":"Tarea","estado":"Lista","prioridad":"media","orden":1,"agente":"claude","depende":[],"titulo":"hija de Épica en progreso"}]' ;;
  "epicas-backlog DEVKIT")
    echo '[]' ;;
  "sueltas-backlog DEVKIT")
    echo '[]' ;;
  "sueltas DEVKIT"|"epicas-backlog DEVKIT"|"sueltas-backlog DEVKIT"|"hijas "*) echo '[]' ;;
esac
FIN
  chmod +x "$notion_epica_progreso"
  got=$(env DEVKIT_NOTION_BIN="$notion_epica_progreso" DEVKIT_WS="$ws" DEVKIT_PS_BIN="$ps_libre" bash "$HERE/cola.sh")
  check "Épica En progreso con una hija libre en Lista: la sugiere" "DEVKIT-121" "$got"

  # Y una Épica En progreso sin ninguna Tarea en curso -aunque ella misma
  # esté En progreso- no bloquea la cola: aquí no tiene hijas elegibles, pero
  # sigue ofreciendo la siguiente card libre (una suelta).
  local activas_epica_sin_hijas="$tmp/activas-epica-sin-hijas.json"
  cat >"$activas_epica_sin_hijas" <<'FIN'
[{"clave":"DEVKIT-118","estado":"En progreso","nivel":"Épica"},
 {"clave":"DEVKIT-90","estado":"Lista","nivel":"Tarea"}]
FIN
  local notion_epica_sin_hijas="$tmp/notion-epica-sin-hijas"
  cat >"$notion_epica_sin_hijas" <<FIN
#!/usr/bin/env bash
case "\$1 \$2" in
  "activas DEVKIT")
    cat "$activas_epica_sin_hijas" ;;
  "card DEVKIT-118")
    echo '{"id":"epica-118","clave":"DEVKIT-118","prioridad":"alta","creado":"2026-01-01T00:00:00.000Z"}' ;;
  "hijas epica-118")
    echo '[]' ;;
  "sueltas DEVKIT")
    echo '[{"id":"card-90","clave":"DEVKIT-90","estado":"Lista","prioridad":"alta","orden":1,"agente":"claude","depende":[],"titulo":"suelta prioritaria"}]' ;;
  "epicas-backlog DEVKIT")
    echo '[]' ;;
  "sueltas-backlog DEVKIT")
    echo '[]' ;;
  "sueltas DEVKIT"|"epicas-backlog DEVKIT"|"sueltas-backlog DEVKIT"|"hijas "*) echo '[]' ;;
esac
FIN
  chmod +x "$notion_epica_sin_hijas"
  got=$(env DEVKIT_NOTION_BIN="$notion_epica_sin_hijas" DEVKIT_WS="$ws" DEVKIT_PS_BIN="$ps_libre" bash "$HERE/cola.sh")
  check "Épica En progreso sin ninguna Tarea en curso no bloquea la cola" "DEVKIT-90" "$got"

  # Grupos 3 y 4 (DEVKIT-128: Backlog se drena siempre que Lista esté
  # agotada, sin bandera): Lista vacía, Backlog con una Épica -DEVKIT-300,
  # con dos hijas elegibles con Criterios definidos (DEVKIT-301 orden 1,
  # DEVKIT-302 orden 2) y una con Criterios de aceptación pendientes de
  # definir (DEVKIT-305, que por eso nunca entra a la cola, H2 de
  # pr-review), más una hija Por refinar (DEVKIT-303) que nunca debe
  # aparecer- y una suelta (DEVKIT-310). Toma primero la hija de la Épica, la
  # pasa a Lista con "tomada por la cola" y, por ser hija de una Épica en
  # Backlog, le aplica la hija 3 (DEVKIT-121): arrastra a Lista el resto de
  # hijas elegibles de esa Épica.
  local llamadas_backlog="$tmp/llamadas-backlog"
  local notion_backlog="$tmp/notion-backlog"
  cat >"$notion_backlog" <<FIN
#!/usr/bin/env bash
echo "\$*" >>"$llamadas_backlog"
case "\$1 \$2" in
  "activas DEVKIT")
    echo "\${FAKE_ACTIVAS:-[]}" ;;
  "epicas-backlog DEVKIT")
    echo '[{"id":"epica-300","clave":"DEVKIT-300","prioridad":"alta","creado":"2026-01-01T00:00:00.000Z"}]' ;;
  "hijas epica-300")
    echo '[
      {"id":"card-301","clave":"DEVKIT-301","nivel":"Tarea","estado":"Backlog","prioridad":"media","orden":1,"agente":"claude","depende":[],"titulo":"hija backlog 1"},
      {"id":"card-302","clave":"DEVKIT-302","nivel":"Tarea","estado":"Backlog","prioridad":"alta","orden":2,"agente":"claude","depende":[],"titulo":"hija backlog 2"},
      {"id":"card-305","clave":"DEVKIT-305","nivel":"Tarea","estado":"Backlog","prioridad":"baja","orden":3,"agente":"claude","depende":[],"titulo":"hija sin criterios"},
      {"id":"card-303","clave":"DEVKIT-303","nivel":"Tarea","estado":"Por refinar","prioridad":"alta","orden":1,"agente":"claude","depende":[],"titulo":"por refinar"}
    ]' ;;
  "sueltas-backlog DEVKIT")
    echo '[{"id":"card-310","clave":"DEVKIT-310","estado":"Backlog","prioridad":"alta","orden":1,"agente":"claude","depende":[],"titulo":"suelta backlog"}]' ;;
  "criterios card-301")
    echo "criterio definido" ;;
  "criterios card-302")
    echo "criterio definido" ;;
  "criterios card-305")
    echo "pendientes de definir" ;;
  "criterios card-310")
    echo "criterio definido" ;;
  "set epica-300")
    echo ok ;;
  "set card-301")
    echo ok ;;
  "set card-302")
    echo ok ;;
  "comentar card-301")
    echo ok ;;
  "comentar epica-300")
    echo ok ;;
  "en-lista DEVKIT"|"epicas-abiertas DEVKIT")
    echo '[]' ;;
  "sueltas DEVKIT"|"epicas-backlog DEVKIT"|"sueltas-backlog DEVKIT"|"hijas "*) echo '[]' ;;
esac
FIN
  chmod +x "$notion_backlog"

  # DEVKIT-517: mientras se planifica una Épica, Backlog no se toca.
  local ps_planificando="$tmp/ps-planificando"
  printf '#!/usr/bin/env bash\necho "claude -p /epic-plan DEVKIT-400 --model x"\n' >"$ps_planificando"
  chmod +x "$ps_planificando"
  : >"$llamadas_backlog"
  got=$(env FAKE_ACTIVAS='[{"clave":"DEVKIT-400","estado":"Lista","nivel":"Épica"}]' \
    DEVKIT_NOTION_BIN="$notion_backlog" DEVKIT_WS="$ws" DEVKIT_PS_BIN="$ps_planificando" bash "$HERE/cola.sh")
  check "Backlog: con un epic-plan vivo no ofrece ninguna card" "" "$got"
  check "Backlog: con un epic-plan vivo no escribe en Notion" 0 \
    "$(grep -cE '^(set|comentar) ' "$llamadas_backlog")"
  : >"$llamadas_backlog"

  got=$(env DEVKIT_NOTION_BIN="$notion_backlog" DEVKIT_WS="$ws" DEVKIT_PS_BIN="$ps_libre" bash "$HERE/cola.sh")
  check "Backlog: Lista vacía, toma primero la hija de la Épica en Backlog" "DEVKIT-301" "$got"
  check "Backlog: mueve la card elegida a Lista" 1 \
    "$(grep -c '^set card-301 Estado=Lista$' "$llamadas_backlog")"
  check "Backlog: comenta \"tomada por la cola\" en la card elegida" 1 \
    "$(grep -c '^comentar card-301 tomada por la cola$' "$llamadas_backlog")"
  check "Backlog: mueve también la Épica de Backlog a Lista" 1 \
    "$(grep -c '^set epica-300 Estado=Lista$' "$llamadas_backlog")"
  check "Backlog: hija 3 arrastra a Lista la otra hija con Criterios definidos" 1 \
    "$(grep -c '^set card-302 Estado=Lista$' "$llamadas_backlog")"
  check "Backlog: nunca toca la hija con Criterios pendientes de definir (filtrada antes)" 0 \
    "$(grep -c '^set card-305' "$llamadas_backlog")"
  check "Backlog: comenta en la Épica que se movió y qué hijas arrastró" 1 \
    "$(grep -cF 'comentar epica-300 Épica movida de Backlog a Lista: la tomó DEVKIT-301. Arrastradas de Backlog a Lista: DEVKIT-302.' "$llamadas_backlog")"

  got=$(env DEVKIT_NOTION_BIN="$notion_backlog" DEVKIT_WS="$ws" DEVKIT_PS_BIN="$ps_libre" bash "$HERE/cola.sh" --lista)
  check "Backlog: --lista nunca muestra una card Por refinar" no \
    "$(grep -q 'DEVKIT-303' <<<"$got" && echo si || echo no)"
  check "Backlog: --lista nunca muestra una card con Criterios pendientes de definir" no \
    "$(grep -q 'DEVKIT-305' <<<"$got" && echo si || echo no)"
  check "Backlog: --lista muestra las hijas elegibles de la Épica y luego la suelta, en ese orden" \
    "DEVKIT-301
DEVKIT-302
DEVKIT-310" \
    "$(cut -d' ' -f1 <<<"$got" | tr -s ' ')"

  # Una clave "cola.backlog" que quede en un devkit.toml viejo (DEVKIT-128)
  # se ignora sin error: cola.sh ya no la lee, y sigue drenando Backlog igual
  # que con el $ws sin esa clave.
  local ws_clave_vieja="$tmp/ws-clave-vieja"
  mkdir -p "$ws_clave_vieja/.devkit"
  printf '[devkit]\nproject = "DEVKIT"\ncola.backlog = false\n' >"$ws_clave_vieja/.devkit/devkit.toml"
  got=$(env DEVKIT_NOTION_BIN="$notion_backlog" DEVKIT_WS="$ws_clave_vieja" DEVKIT_PS_BIN="$ps_libre" bash "$HERE/cola.sh")
  check "cola.backlog en un devkit.toml viejo se ignora sin error, Backlog se drena igual" "DEVKIT-301" "$got"

  # DEVKIT-474: esperando un merge ajeno, la cola sigue drenando Backlog.
  local notion_espera="$tmp/notion-espera"
  cat >"$notion_espera" <<FIN
#!/usr/bin/env bash
case "\$1 \$2" in
  "activas DEVKIT") echo '[{"clave":"DEVKIT-93","estado":"Lista para merge","nivel":"Tarea"}]' ;;
  *) exec "$notion_backlog" "\$@" ;;
esac
FIN
  chmod +x "$notion_espera"
  local env_espera=(DEVKIT_NOTION_BIN="$notion_espera" DEVKIT_WS="$ws" DEVKIT_PS_BIN="$ps_libre")
  got=$(env "${env_espera[@]}" bash "$HERE/cola.sh")
  check "Backlog: con una card en Lista para merge entrega la de Backlog" "DEVKIT-301" "$got"
  check "--espera: con trabajo libre en Backlog no nombra ninguna card" \
    "$(printf '0\t0\t0\t-')" "$(env "${env_espera[@]}" bash "$HERE/cola.sh" --espera)"

  # DEVKIT-474: DEVKIT-41 declara en Depende de a DEVKIT-40, en Lista para
  # merge. La cola no la entrega, --lista la retiene y --espera nombra la card
  # que frena. Con FAKE_LIBRE, DEVKIT-42 (sin dependencia) sí corre; con
  # FAKE_OTRA, a DEVKIT-41 le falta además otra card y aprobar no la libera.
  local notion_depende="$tmp/notion-depende"
  cat >"$notion_depende" <<'FIN'
#!/usr/bin/env bash
dep='["card-40"]'
[ -z "${FAKE_OTRA:-}" ] || dep='["card-40","card-43"]'
filas=$(jq -nc --argjson dep "$dep" --arg libre "${FAKE_LIBRE:-}" '
  [{id: "card-41", numero: 41, clave: "DEVKIT-41", nivel: "Tarea", estado: "Lista",
    prioridad: "alta", orden: 1, agente: "claude", padre: [], depende: $dep}]
  + if $libre == "" then [] else
    [{id: "card-42", numero: 42, clave: "DEVKIT-42", nivel: "Tarea", estado: "Lista",
      prioridad: "baja", orden: 2, agente: "claude", padre: [], depende: []}] end')
case "$1 $2" in
  "activas DEVKIT")
    echo '[{"clave":"DEVKIT-40","estado":"Lista para merge","nivel":"Tarea"}]' ;;
  "sueltas DEVKIT"|"en-lista DEVKIT")
    if [ -n "${FAKE_BACKLOG:-}" ]; then echo '[]'; else echo "$filas"; fi ;;
  "sueltas-backlog DEVKIT")
    if [ -z "${FAKE_BACKLOG:-}" ]; then echo '[]'; else jq -c 'map(.estado = "Backlog")' <<<"$filas"; fi ;;
  "criterios "*) echo "criterio definido" ;;
  "pagina card-40") echo '{"clave":"DEVKIT-40","estado":"Lista para merge"}' ;;
  "pagina card-43") echo '{"clave":"DEVKIT-43","estado":"Bloqueada"}' ;;
  *) echo '[]' ;;
esac
FIN
  chmod +x "$notion_depende"
  local env_dep=(DEVKIT_NOTION_BIN="$notion_depende" DEVKIT_WS="$ws" DEVKIT_PS_BIN="$ps_libre")
  got=$(env "${env_dep[@]}" bash "$HERE/cola.sh")
  check "depende de una card en Lista para merge: la cola no la entrega" "" "$got"
  got=$(env "${env_dep[@]}" bash "$HERE/cola.sh" --lista)
  check "depende de una card en Lista para merge: --lista la retiene" \
    "DEVKIT-41    depende de DEVKIT-40 (Lista para merge)" "$(grep '^DEVKIT-41' <<<"$got")"
  check "--espera: nombra la card sin mergear que detiene la cola" \
    "$(printf '0\t1\t0\tDEVKIT-40')" "$(env "${env_dep[@]}" bash "$HERE/cola.sh" --espera)"
  check "--espera: con otra card libre no nombra ninguna" \
    "$(printf '1\t1\t0\t-')" "$(env "${env_dep[@]}" FAKE_LIBRE=1 bash "$HERE/cola.sh" --espera)"
  check "--espera: si además falta otra dependencia, aprobar no la libera" \
    "$(printf '0\t1\t0\t-')" "$(env "${env_dep[@]}" FAKE_OTRA=1 bash "$HERE/cola.sh" --espera)"
  check "--espera: lo único en Backlog depende de la card sin mergear" \
    "$(printf '0\t0\t0\tDEVKIT-40')" "$(env "${env_dep[@]}" FAKE_BACKLOG=1 bash "$HERE/cola.sh" --espera)"

  # H1 de pr-review (DEVKIT-122), segunda pasada: la Épica ya está en Lista
  # -como quedaría tras la pasada de arriba- y trae una hija en Lista
  # (arrastrada). Sin el fix, la Épica se quedaba en Backlog y esta hija no
  # entraba en ningún grupo; con la Épica en Lista, el grupo 1 normal la ve.
  local activas_segunda_pasada="$tmp/activas-segunda-pasada.json"
  cat >"$activas_segunda_pasada" <<'FIN'
[{"clave":"DEVKIT-300","estado":"Lista","nivel":"Épica"},
 {"clave":"DEVKIT-302","estado":"Lista","nivel":"Tarea"}]
FIN
  local notion_segunda_pasada="$tmp/notion-segunda-pasada"
  cat >"$notion_segunda_pasada" <<FIN
#!/usr/bin/env bash
case "\$1 \$2" in
  "activas DEVKIT")
    cat "$activas_segunda_pasada" ;;
  "card DEVKIT-300")
    echo '{"id":"epica-300","clave":"DEVKIT-300","prioridad":"alta","creado":"2026-01-01T00:00:00.000Z"}' ;;
  "hijas epica-300")
    echo '[{"id":"card-302","clave":"DEVKIT-302","nivel":"Tarea","estado":"Lista","prioridad":"alta","orden":2,"agente":"claude","depende":[],"titulo":"hija backlog 2"}]' ;;
  "epicas-backlog DEVKIT")
    echo '[]' ;;
  "sueltas-backlog DEVKIT")
    echo '[]' ;;
  "sueltas DEVKIT"|"epicas-backlog DEVKIT"|"sueltas-backlog DEVKIT"|"hijas "*) echo '[]' ;;
esac
FIN
  chmod +x "$notion_segunda_pasada"
  got=$(env DEVKIT_NOTION_BIN="$notion_segunda_pasada" DEVKIT_WS="$ws" DEVKIT_PS_BIN="$ps_libre" bash "$HERE/cola.sh")
  check "segunda pasada: Épica ya en Lista con su hija arrastrada, la cola la sugiere" "DEVKIT-302" "$got"

  # H2 de pr-review (DEVKIT-122): una hija en Orden 1 con Criterios de
  # aceptación pendientes de definir no bloquea el grupo 3 ni se ofrece -se
  # salta, igual que se saltaría del grupo 1 o 2 si estuviera en Lista-; la
  # cola elige la siguiente candidata elegible, DEVKIT-322 en Orden 2.
  local notion_orden_pendiente="$tmp/notion-orden-pendiente"
  cat >"$notion_orden_pendiente" <<FIN
#!/usr/bin/env bash
case "\$1 \$2" in
  "activas DEVKIT")
    echo '[]' ;;
  "epicas-backlog DEVKIT")
    echo '[{"id":"epica-320","clave":"DEVKIT-320","prioridad":"alta","creado":"2026-01-01T00:00:00.000Z"}]' ;;
  "hijas epica-320")
    echo '[
      {"id":"card-321","clave":"DEVKIT-321","nivel":"Tarea","estado":"Backlog","prioridad":"alta","orden":1,"agente":"claude","depende":[],"titulo":"orden 1 con criterios pendientes"},
      {"id":"card-322","clave":"DEVKIT-322","nivel":"Tarea","estado":"Backlog","prioridad":"alta","orden":2,"agente":"claude","depende":[],"titulo":"orden 2 con criterios definidos"}
    ]' ;;
  "sueltas-backlog DEVKIT")
    echo '[]' ;;
  "criterios card-321")
    echo "pendientes de definir" ;;
  "criterios card-322")
    echo "criterio definido" ;;
  "set epica-320")
    echo ok ;;
  "set card-322")
    echo ok ;;
  "comentar card-322")
    echo ok ;;
  "comentar epica-320")
    echo ok ;;
  "sueltas DEVKIT"|"epicas-backlog DEVKIT"|"sueltas-backlog DEVKIT"|"hijas "*) echo '[]' ;;
esac
FIN
  chmod +x "$notion_orden_pendiente"
  got=$(env DEVKIT_NOTION_BIN="$notion_orden_pendiente" DEVKIT_WS="$ws" DEVKIT_PS_BIN="$ps_libre" bash "$HERE/cola.sh")
  check "Backlog: hija en Orden 1 con Criterios pendientes se salta, elige la de Orden 2" "DEVKIT-322" "$got"

  # H3 de pr-review (DEVKIT-122): tomar una suelta del grupo 4 (sin Épica,
  # grupo 3 vacío) también la mueve a Lista y la comenta, sin tocar ninguna
  # Épica.
  local llamadas_grupo4="$tmp/llamadas-grupo4"
  local notion_grupo4="$tmp/notion-grupo4"
  cat >"$notion_grupo4" <<FIN
#!/usr/bin/env bash
echo "\$*" >>"$llamadas_grupo4"
case "\$1 \$2" in
  "activas DEVKIT")
    echo '[]' ;;
  "epicas-backlog DEVKIT")
    echo '[]' ;;
  "sueltas-backlog DEVKIT")
    echo '[{"id":"card-310","clave":"DEVKIT-310","estado":"Backlog","prioridad":"alta","orden":1,"agente":"claude","depende":[],"titulo":"suelta backlog"}]' ;;
  "criterios card-310")
    echo "criterio definido" ;;
  "set card-310")
    echo ok ;;
  "comentar card-310")
    echo ok ;;
  "sueltas DEVKIT"|"epicas-backlog DEVKIT"|"sueltas-backlog DEVKIT"|"hijas "*) echo '[]' ;;
esac
FIN
  chmod +x "$notion_grupo4"
  got=$(env DEVKIT_NOTION_BIN="$notion_grupo4" DEVKIT_WS="$ws" DEVKIT_PS_BIN="$ps_libre" bash "$HERE/cola.sh")
  check "Backlog: grupo 3 vacío, toma la suelta del grupo 4" "DEVKIT-310" "$got"
  check "Backlog: grupo 4 mueve la suelta elegida a Lista" 1 \
    "$(grep -c '^set card-310 Estado=Lista$' "$llamadas_grupo4")"
  check "Backlog: grupo 4 comenta \"tomada por la cola\" en la suelta" 1 \
    "$(grep -c '^comentar card-310 tomada por la cola$' "$llamadas_grupo4")"
  check "Backlog: grupo 4 no comenta en ninguna Épica" 0 \
    "$(grep -c '^comentar epica-' "$llamadas_grupo4")"

  # DEVKIT-467: toda card en Lista cae en un grupo. Ninguna es ejecutable:
  # DEVKIT-60 espera dos dependencias (una tercera ya está Hecha), DEVKIT-61 no
  # tiene Nivel y es de humano, DEVKIT-62 cuelga de una Épica en Backlog y
  # DEVKIT-63 cuelga de una Tarea.
  local notion_retenidas="$tmp/notion-retenidas"
  cat >"$notion_retenidas" <<'FIN'
#!/usr/bin/env bash
case "$1 $2" in
  "activas DEVKIT"|"epicas-backlog DEVKIT"|"sueltas-backlog DEVKIT"|"epicas-abiertas DEVKIT")
    echo '[]' ;;
  "sueltas DEVKIT")
    echo '[{"id":"card-60","clave":"DEVKIT-60","estado":"Lista","prioridad":"alta","orden":1,"agente":"claude","depende":["card-40","card-41","card-42"],"titulo":"retenida"}]' ;;
  "en-lista DEVKIT")
    echo '[
      {"id":"card-60","numero":60,"clave":"DEVKIT-60","nivel":"Tarea","agente":"claude","padre":[],"depende":["card-40","card-41","card-42"]},
      {"id":"card-61","numero":61,"clave":"DEVKIT-61","nivel":null,"agente":"humano","padre":[],"depende":[]},
      {"id":"card-62","numero":62,"clave":"DEVKIT-62","nivel":"Tarea","agente":"claude","padre":["epica-70"],"depende":[]},
      {"id":"card-63","numero":63,"clave":"DEVKIT-63","nivel":"Tarea","agente":"claude","padre":["card-40"],"depende":[]}
    ]' ;;
  "pagina card-40") echo '{"clave":"DEVKIT-40","nivel":"Tarea","estado":"En progreso"}' ;;
  "pagina card-41") echo '{"clave":"DEVKIT-41","nivel":"Tarea","estado":"Lista"}' ;;
  "pagina card-42") echo '{"clave":"DEVKIT-42","nivel":"Tarea","estado":"Hecha"}' ;;
  "pagina epica-70") echo '{"clave":"DEVKIT-70","nivel":"Épica","estado":"Backlog"}' ;;
  "sueltas DEVKIT"|"epicas-backlog DEVKIT"|"sueltas-backlog DEVKIT"|"hijas "*) echo '[]' ;;
esac
FIN
  chmod +x "$notion_retenidas"
  local env_ret=(DEVKIT_NOTION_BIN="$notion_retenidas" DEVKIT_WS="$ws" DEVKIT_PS_BIN="$ps_libre")
  got=$(env "${env_ret[@]}" bash "$HERE/cola.sh")
  check "una card retenida no la entrega la cola" "" "$got"
  got=$(env "${env_ret[@]}" bash "$HERE/cola.sh" --lista)
  check "--lista: dos dependencias pendientes, muestra ambas y no la Hecha" \
    "DEVKIT-60    depende de DEVKIT-40 (En progreso), DEVKIT-41 (Lista)" \
    "$(grep '^DEVKIT-60' <<<"$got")"
  check "--lista: Nivel vacío y Agente humano, muestra los dos datos" \
    "DEVKIT-61    Nivel vacío; Agente = humano" "$(grep '^DEVKIT-61' <<<"$got")"
  check "--lista: Padre que es una Épica en Backlog" \
    "DEVKIT-62    Padre DEVKIT-70 es una Épica en Backlog, no en Lista ni En progreso" \
    "$(grep '^DEVKIT-62' <<<"$got")"
  check "--lista: Padre que no es una Épica" \
    "DEVKIT-63    Padre DEVKIT-40 no es una Épica" "$(grep '^DEVKIT-63' <<<"$got")"
  check "--lista: las cuatro cards en Lista aparecen una sola vez" 4 \
    "$(grep -cE '^DEVKIT-6[0-3] ' <<<"$got")"
  check "--espera: sin ejecutables, una retenida y tres excluidas" \
    "$(printf '0\t1\t3\t-')" "$(env "${env_ret[@]}" bash "$HERE/cola.sh" --espera)"

  # Más de diez cards en Lista: ninguna se recorta de --lista.
  local notion_muchas="$tmp/notion-muchas"
  cat >"$notion_muchas" <<'FIN'
#!/usr/bin/env bash
filas=$(jq -nc '[range(101; 113) | {id: "card-\(.)", numero: ., clave: "DEVKIT-\(.)", nivel: "Tarea",
  estado: "Lista", agente: "claude", orden: ., padre: [], depende: []}]')
case "$1 $2" in
  "sueltas DEVKIT"|"en-lista DEVKIT") echo "$filas" ;;
  *) echo '[]' ;;
esac
FIN
  chmod +x "$notion_muchas"
  got=$(env DEVKIT_NOTION_BIN="$notion_muchas" DEVKIT_WS="$ws" DEVKIT_PS_BIN="$ps_libre" bash "$HERE/cola.sh" --lista)
  check "--lista: doce cards ejecutables en Lista, salen las doce" 12 "$(grep -c '^DEVKIT-1' <<<"$got")"

  # DEVKIT-468: una dependencia ilegible retiene solo su card. La página
  # "rota" falla siempre; las demás -incluida la card que la pide, que es la
  # sonda- responden. Con FAKE_CAIDO, ninguna responde.
  local notion_rota="$tmp/notion-rota"
  cat >"$notion_rota" <<'FIN'
#!/usr/bin/env bash
filas='[
  {"id":"card-10","numero":10,"clave":"DEVKIT-10","nivel":"Tarea","estado":"Lista","prioridad":"alta","orden":1,"agente":"claude","padre":[],"depende":["rota"]},
  {"id":"card-11","numero":11,"clave":"DEVKIT-11","nivel":"Tarea","estado":"Lista","prioridad":"baja","orden":2,"agente":"claude","padre":[],"depende":[]}
]'
case "$1 $2" in
  "sueltas DEVKIT"|"en-lista DEVKIT") echo "$filas" ;;
  "pagina rota") echo "HTTP 404" >&2; exit 1 ;;
  "pagina "*)
    [ -z "${FAKE_CAIDO:-}" ] || { echo "HTTP 000" >&2; exit 1; }
    echo '{"clave":"DEVKIT-10","estado":"Lista","depende":["rota"]}' ;;
  *) echo '[]' ;;
esac
FIN
  chmod +x "$notion_rota"
  local env_rota=(DEVKIT_NOTION_BIN="$notion_rota" DEVKIT_WS="$ws" DEVKIT_PS_BIN="$ps_libre")
  got=$(env "${env_rota[@]}" bash "$HERE/cola.sh" 2>&1)
  check "dependencia ilegible: la cola sigue, sin nada en stderr" "DEVKIT-11" "$got"
  got=$(env "${env_rota[@]}" bash "$HERE/cola.sh" --lista)
  check "dependencia ilegible: --lista retiene solo esa card, con el motivo" \
    "DEVKIT-10    no pude verificar la dependencia rota" "$(grep '^DEVKIT-10' <<<"$got")"
  got=$(env "${env_rota[@]}" FAKE_CAIDO=1 bash "$HERE/cola.sh" 2>/dev/null)
  local rc_caido=$?
  check "Notion sin responder: no sugiere ninguna card" "" "$got"
  check "Notion sin responder: exit distinto de 0" si "$([ "$rc_caido" -ne 0 ] && echo si || echo no)"

  # DEVKIT-468: ciclos. 20 y 21 se dependen; 22 cierra el suyo a través de 23,
  # que no está en Lista; 24 depende de sí misma; 25 depende de 26, Hecha, que
  # apunta de vuelta: eso no es ciclo.
  local notion_ciclos="$tmp/notion-ciclos"
  cat >"$notion_ciclos" <<'FIN'
#!/usr/bin/env bash
card() {  # card <n> <estado> <n de su dependencia>
  printf '{"id":"card-%s","numero":%s,"clave":"DEVKIT-%s","nivel":"Tarea","estado":"%s","agente":"claude","orden":%s,"padre":[],"depende":["card-%s"]}' \
    "$1" "$1" "$1" "$2" "$1" "$3"
}
filas="[$(card 20 Lista 21),$(card 21 Lista 20),$(card 22 Lista 23),$(card 24 Lista 24),$(card 25 Lista 26)]"
case "$1 $2" in
  "sueltas DEVKIT"|"en-lista DEVKIT") echo "$filas" ;;
  "pagina card-20") card 20 Lista 21 ;;
  "pagina card-21") card 21 Lista 20 ;;
  "pagina card-22") card 22 Lista 23 ;;
  "pagina card-23") card 23 Backlog 22 ;;
  "pagina card-24") card 24 Lista 24 ;;
  "pagina card-26") card 26 Hecha 25 ;;
  *) echo '[]' ;;
esac
FIN
  chmod +x "$notion_ciclos"
  got=$(env DEVKIT_NOTION_BIN="$notion_ciclos" DEVKIT_WS="$ws" DEVKIT_PS_BIN="$ps_libre" bash "$HERE/cola.sh" --lista)
  check "--lista: nombra cada ciclo con sus Claves, y solo los ciclos" \
    "DEVKIT-20, DEVKIT-21
DEVKIT-22, DEVKIT-23
DEVKIT-24" \
    "$(sed -n '/^Ciclos/,$p' <<<"$got" | sed 1d)"

  # DEVKIT-468: tres cards dependen de la misma; se lee una vez por pasada, y
  # la pasada siguiente la vuelve a leer.
  local llamadas_cache="$tmp/llamadas-cache"
  local notion_cache="$tmp/notion-cache"
  cat >"$notion_cache" <<'FIN'
#!/usr/bin/env bash
echo "$*" >>"$FAKE_LLAMADAS"
filas=$(jq -nc '[range(31; 34) | {id: "card-\(.)", numero: ., clave: "DEVKIT-\(.)", nivel: "Tarea",
  estado: "Lista", agente: "claude", orden: ., padre: [], depende: ["card-30"]}]')
case "$1 $2" in
  "sueltas DEVKIT"|"en-lista DEVKIT") echo "$filas" ;;
  "pagina card-30") echo '{"clave":"DEVKIT-30","estado":"En progreso","depende":[]}' ;;
  *) echo '[]' ;;
esac
FIN
  chmod +x "$notion_cache"
  local env_cache=(FAKE_LLAMADAS="$llamadas_cache" DEVKIT_NOTION_BIN="$notion_cache" DEVKIT_WS="$ws" DEVKIT_PS_BIN="$ps_libre")
  got=$(env "${env_cache[@]}" bash "$HERE/cola.sh" --lista)
  check "dependencia compartida: las tres quedan retenidas" 3 \
    "$(grep -c 'depende de DEVKIT-30 (En progreso)$' <<<"$got")"
  check "dependencia compartida: --lista la lee una sola vez" 1 \
    "$(grep -c '^pagina card-30$' "$llamadas_cache")"
  env "${env_cache[@]}" bash "$HERE/cola.sh" >/dev/null
  check "dependencia compartida: la pasada siguiente la vuelve a leer" 2 \
    "$(grep -c '^pagina card-30$' "$llamadas_cache")"

  # DEVKIT-516: --planificar. FAKE_EPICAS son las filas de epicas-abiertas; el
  # id de cada Épica decide qué responde el doble. FAKE_FALLA hace fallar esa
  # operación de notion.sh.
  local llamadas_plan="$tmp/llamadas-plan"
  local notion_plan="$tmp/notion-plan"
  cat >"$notion_plan" <<'FIN'
#!/usr/bin/env bash
echo "$*" >>"$FAKE_LLAMADAS"
[ "$1" != "${FAKE_FALLA:-}" ] || { echo "HTTP 000" >&2; exit 1; }
case "$1 $2" in
  "activas DEVKIT") echo "${FAKE_ACTIVAS:-[]}" ;;
  "epicas-abiertas DEVKIT") echo "${FAKE_EPICAS:-[]}" ;;
  "en-lista DEVKIT") echo "${FAKE_EN_LISTA:-[]}" ;;
  "hijas con-hijas") echo '[{"id":"h1","estado":"Hecha"},{"id":"h2","estado":"Bloqueada"}]' ;;
  "criterios sin-criterios"*) echo "Pendientes de definir" ;;
  "criterios vacia") ;;
  "criterios "*) echo "criterio definido" ;;
  "pagina abierta") echo '{"clave":"DEVKIT-40","estado":"En progreso"}' ;;
  "pagina hecha") echo '{"clave":"DEVKIT-41","estado":"Hecha"}' ;;
  *) echo '[]' ;;
esac
FIN
  chmod +x "$notion_plan"
  epica() {  # epica <id> <número> [estado] [prioridad] [día] [agente] [depende]
    jq -nc --arg id "$1" --arg n "$2" --arg e "${3:-Lista}" --arg p "${4:-media}" \
      --arg d "${5:-01}" --arg a "${6:-claude}" --arg dep "${7:-}" \
      '{id: $id, clave: "DEVKIT-\($n)", nivel: "Épica", estado: $e, prioridad: $p,
        creado: "2026-01-\($d)T00:00:00.000Z", agente: $a,
        depende: (if $dep == "" then [] else [$dep] end)}'
  }
  local ps_plan="$ps_libre"
  planificar() {  # planificar <épica JSON>...
    env FAKE_LLAMADAS="$llamadas_plan" FAKE_EPICAS="$(printf '%s\n' "$@" | jq -s -c .)" \
      DEVKIT_NOTION_BIN="$notion_plan" DEVKIT_WS="$ws" DEVKIT_PS_BIN="$ps_plan" \
      bash "$HERE/cola.sh" --planificar 2>/dev/null
  }
  local libre
  libre=$(epica libre 400)

  # Los cuatro casos de la Épica.
  check "--planificar: Épica en Lista sin hijas y con Criterios" \
    "$(printf 'planificar\tDEVKIT-400')" "$(planificar "$libre")"
  check "--planificar: una Épica con hijas, en cualquier Estado, no sale" "" \
    "$(planificar "$(epica con-hijas 401)")"
  check "--planificar: sin Criterios (pendientes de definir)" \
    "$(printf 'sin-criterios\tDEVKIT-402')" "$(planificar "$(epica sin-criterios 402)")"
  check "--planificar: una Épica en Backlog no sale" "" \
    "$(planificar "$(epica libre 404 Backlog)")"

  check "--planificar: sin Criterios (sección vacía)" \
    "$(printf 'sin-criterios\tDEVKIT-403')" "$(planificar "$(epica vacia 403)")"
  check "--planificar: una Épica En progreso no sale" "" \
    "$(planificar "$(epica libre 405 "En progreso")")"
  check "--planificar: Agente = humano no sale" "" \
    "$(planificar "$(epica libre 406 Lista media 01 humano)")"
  check "--planificar: con una dependencia sin Hecha no sale" "" \
    "$(planificar "$(epica libre 407 Lista media 01 claude abierta)")"
  check "--planificar: con la dependencia Hecha sí sale" \
    "$(printf 'planificar\tDEVKIT-408')" "$(planificar "$(epica libre 408 Lista media 01 claude hecha)")"
  check "--planificar: varias, sale la de mayor Prioridad" \
    "$(printf 'planificar\tDEVKIT-411')" \
    "$(planificar "$(epica a 410 Lista media 01)" "$(epica b 411 Lista alta 03)")"
  check "--planificar: a igual Prioridad, la más antigua" \
    "$(printf 'planificar\tDEVKIT-413')" \
    "$(planificar "$(epica a 412 Lista media 02)" "$(epica b 413 Lista media 01)")"
  check "--planificar: avisa cada Épica sin Criterios y planifica una sola" \
    "$(printf 'sin-criterios\tDEVKIT-420\nplanificar\tDEVKIT-421\nsin-criterios\tDEVKIT-423')" \
    "$(planificar "$(epica sin-criterios 420 Lista alta)" "$(epica a 421 Lista media 01)" \
      "$(epica b 422 Lista media 02)" "$(epica sin-criterios-2 423 Lista baja)")"

  local estado
  for estado in "En progreso" "Revisión automática"; do
    check "--planificar: nada con una Tarea en $estado" "" \
      "$(FAKE_ACTIVAS="[{\"clave\":\"DEVKIT-93\",\"estado\":\"$estado\",\"nivel\":\"Tarea\"}]" planificar "$libre")"
  done
  check "--planificar: una Épica En progreso no cuenta como trabajo en curso" \
    "$(printf 'planificar\tDEVKIT-400')" \
    "$(FAKE_ACTIVAS='[{"clave":"DEVKIT-93","estado":"En progreso","nivel":"Épica"}]' planificar "$libre")"
  ps_plan="$ps_ocupado"
  check "--planificar: nada con un task-start vivo" "" \
    "$(FAKE_ACTIVAS='[{"clave":"DEVKIT-51","estado":"Lista","nivel":"Tarea"}]' planificar "$libre")"
  ps_plan="$tmp/ps-epica"
  printf '#!/usr/bin/env bash\necho "claude -p /epic-plan DEVKIT-400 --model x"\n' >"$ps_plan"
  chmod +x "$ps_plan"
  check "--planificar: nada con un epic-plan vivo sobre una Épica en Lista" "" \
    "$(FAKE_ACTIVAS='[{"clave":"DEVKIT-400","estado":"Lista","nivel":"Épica"}]' planificar "$libre")"
  ps_plan="$ps_libre"

  # Con una Épica sin Criterios delante: el fallo tampoco deja su línea suelta.
  local op rc_plan
  for op in activas epicas-abiertas hijas criterios pagina; do
    got=$(FAKE_FALLA="$op" planificar "$(epica sin-criterios 430 Lista alta)" \
      "$(epica libre 431 Lista media 01 claude hecha)")
    rc_plan=$?
    check "--planificar: Notion falla en $op: sin salida y exit 1" "1:" "$rc_plan:$got"
  done

  : >"$llamadas_plan"
  planificar "$libre" "$(epica sin-criterios 402)" >/dev/null
  check "--planificar: solo lee, no escribe en Notion" 0 \
    "$(grep -cE '^(set|comentar) ' "$llamadas_plan")"

  # DEVKIT-518: --lista y --espera con Épicas en Lista. Mismo doble que
  # --planificar: FAKE_EN_LISTA son las filas de en-lista.
  en_lista() {  # en_lista <modo> <card JSON>...
    local modo=$1
    shift
    env FAKE_LLAMADAS="$llamadas_plan" FAKE_EN_LISTA="$(printf '%s\n' "$@" | jq -s -c .)" \
      DEVKIT_NOTION_BIN="$notion_plan" DEVKIT_WS="$ws" DEVKIT_PS_BIN="$ps_libre" \
      bash "$HERE/cola.sh" "$modo"
  }
  # Una card de --lista con el encabezado de la sección en la que sale.
  fila() {  # fila <salida> <Clave>
    awk -v c="$2" '/:$/ { s = $0 } $1 == c { sub(/ +/, " "); print s " " $0 }' <<<"$1"
  }
  local epicas_lista=(
    "$(epica libre 440 | jq -c '. + {numero: 440, titulo: "épica nueva"}')"
    "$(epica sin-criterios 441 | jq -c '. + {numero: 441}')"
    "$(epica libre 442 Lista media 01 claude abierta | jq -c '. + {numero: 442}')"
    "$(epica libre 443 Lista media 01 humano | jq -c '. + {numero: 443}')"
    "$(epica con-hijas 444 | jq -c '. + {numero: 444}')"
    "$(epica libre 445 Lista media 01 claude hecha | jq -c '. + {numero: 445}')"
  )
  got=$(en_lista --lista "${epicas_lista[@]}")
  check "--lista: Épica planificable sale en Por planificar" \
    "Por planificar: DEVKIT-440 épica nueva" "$(fila "$got" DEVKIT-440)"
  check "--lista: la planificable no sale en otra sección" 1 \
    "$(grep -c '^DEVKIT-440 ' <<<"$got")"
  check "--lista: Épica sin Criterios sale en Excluidas" \
    "Excluidas de la cola: DEVKIT-441 sin Criterios de aceptación: el bucle no la planifica" \
    "$(fila "$got" DEVKIT-441)"
  check "--lista: Épica con dependencia abierta sale en Retenidas" \
    "Retenidas por dependencia: DEVKIT-442 depende de DEVKIT-40 (En progreso)" \
    "$(fila "$got" DEVKIT-442)"
  check "--lista: Épica con Agente = humano sale en Excluidas" \
    "Excluidas de la cola: DEVKIT-443 Agente = humano" "$(fila "$got" DEVKIT-443)"
  check "--lista: Épica con hijas conserva el motivo" \
    "Excluidas de la cola: DEVKIT-444 Nivel = Épica: la cola ejecuta sus hijas, no la Épica" \
    "$(fila "$got" DEVKIT-444)"
  check "--lista: Épica con la dependencia Hecha, Por planificar" 1 \
    "$(fila "$got" DEVKIT-445 | grep -c '^Por planificar: ')"
  check "--espera: ninguna Épica suma en las tres cuentas" \
    "$(printf '0\t0\t0\t-')" "$(en_lista --espera "${epicas_lista[@]}")"
  got=$(FAKE_FALLA=hijas en_lista --lista "${epicas_lista[@]}" 2>/dev/null)
  rc_plan=$?
  check "--lista: Notion falla en hijas: sin salida y exit 1" "1:" "$rc_plan:$got"

  # DEVKIT-520: periodo de gracia, con el reloj fijo en 2026-01-02T00:00:00Z.
  # Las Épicas de arriba no traen `editado`: sin ese dato no hay espera.
  local ahora=1767312000 reciente vieja
  editada() {  # editada <HH:MM del 2026-01-01> <args de epica>...
    local hora=$1
    shift
    epica "$@" | jq -c --arg t "2026-01-01T$hora:00.000Z" '. + {editado: $t}'
  }
  reciente=$(editada 23:57 libre 450)
  vieja=$(editada 23:53 libre 451)
  check "gracia: editada hace 3 min, --planificar no la ofrece" "" \
    "$(DEVKIT_AHORA=$ahora planificar "$reciente")"
  check "gracia: editada hace 7 min, --planificar la ofrece" \
    "$(printf 'planificar\tDEVKIT-451')" "$(DEVKIT_AHORA=$ahora planificar "$vieja")"
  check "gracia: con DEVKIT_COLA_GRACIA=0 no espera" \
    "$(printf 'planificar\tDEVKIT-450')" \
    "$(DEVKIT_AHORA=$ahora DEVKIT_COLA_GRACIA=0 planificar "$reciente")"
  check "gracia: DEVKIT_COLA_GRACIA cambia el plazo" "" \
    "$(DEVKIT_AHORA=$ahora DEVKIT_COLA_GRACIA=1200 planificar "$vieja")"
  check "gracia: DEVKIT_COLA_GRACIA no numérico, no ofrece la de hace 3 min" "" \
    "$(DEVKIT_AHORA=$ahora DEVKIT_COLA_GRACIA=10m planificar "$reciente")"
  check "gracia: DEVKIT_COLA_GRACIA no numérico, ofrece la de hace 7 min" \
    "$(printf 'planificar\tDEVKIT-451')" \
    "$(DEVKIT_AHORA=$ahora DEVKIT_COLA_GRACIA=10m planificar "$vieja")"
  check "gracia: una Épica en gracia no retiene a la que ya la cumplió" \
    "$(printf 'planificar\tDEVKIT-453')" \
    "$(DEVKIT_AHORA=$ahora planificar "$(editada 23:57 a 452 Lista alta)" "$(editada 23:53 b 453 Lista baja)")"
  check "gracia: sin editado no hay espera" \
    "$(printf 'planificar\tDEVKIT-400')" "$(DEVKIT_AHORA=$ahora planificar "$libre")"

  got=$(DEVKIT_AHORA=$ahora en_lista --lista \
    "$(jq -c '. + {numero: 450, titulo: "épica en gracia"}' <<<"$reciente")" \
    "$(jq -c '. + {numero: 451, titulo: "épica cumplida"}' <<<"$vieja")")
  check "gracia: --lista dice cuánto falta" \
    "Por planificar: DEVKIT-450 épica en gracia (gracia: faltan 2 min)" "$(fila "$got" DEVKIT-450)"
  check "gracia: --lista no dice nada de la que ya la cumplió" \
    "Por planificar: DEVKIT-451 épica cumplida" "$(fila "$got" DEVKIT-451)"

  pendiente() {  # pendiente <épica JSON>...
    env FAKE_LLAMADAS="$llamadas_plan" FAKE_EPICAS="$(printf '%s\n' "$@" | jq -s -c .)" \
      DEVKIT_NOTION_BIN="$notion_plan" DEVKIT_WS="$ws" DEVKIT_PS_BIN="$ps_libre" \
      bash "$HERE/cola.sh" --pendiente 2>/dev/null
  }
  check "--pendiente: una Épica en gracia es trabajo" \
    "$(printf 'cola\tDEVKIT-450\tLista')" "$(DEVKIT_AHORA=$ahora pendiente "$reciente")"
  check "--pendiente: una Épica que ya cumplió la gracia, también" \
    "$(printf 'cola\tDEVKIT-451\tLista')" "$(DEVKIT_AHORA=$ahora pendiente "$vieja")"
  check "--pendiente: Épicas que no se van a planificar, nada" nada \
    "$(pendiente "$(epica sin-criterios 460)" "$(epica libre 461 Lista media 01 claude abierta)" \
      "$(epica libre 462 Lista media 01 humano)" "$(epica con-hijas 463)" "$(epica libre 464 "En progreso")")"
  check "--pendiente: la card en vuelo va antes que la Épica" \
    "$(printf 'vuelo\tDEVKIT-93\tEn progreso')" \
    "$(FAKE_ACTIVAS='[{"clave":"DEVKIT-93","estado":"En progreso","nivel":"Tarea"}]' pendiente "$libre")"
  for op in epicas-abiertas hijas criterios pagina; do
    got=$(FAKE_FALLA="$op" pendiente "$(epica libre 465 Lista media 01 claude hecha)")
    rc_plan=$?
    check "--pendiente: Notion falla en $op: sin salida y exit 1" "1:" "$rc_plan:$got"
  done

  return $fail
}

case "${1:-}" in
  --lista) modo_lista ;;
  --espera) modo_espera ;;
  --pendiente) modo_pendiente ;;
  --planificar) modo_planificar ;;
  --test) run_tests ;;
  '') modo_siguiente ;;
  *)
    err "uso: cola.sh [--lista|--espera|--pendiente|--planificar|--test]"
    exit 64
    ;;
esac
