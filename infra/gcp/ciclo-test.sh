#!/usr/bin/env bash
# El encendido y el apagado de la VM, de punta a punta (DEVKIT-536): con los
# seis casos de DEVKIT-515 el vigilante enciende y `--ocioso` no deja apagar;
# sin trabajo, ninguno de los dos mueve la VM. Si se contradijeran, la VM
# prendería y apagaría en círculo, o dormiría con trabajo pendiente.
#
# Corre los vigilante.sh, watch.sh, cola.sh y devkit-run.sh reales. Solo Notion,
# `gh`, `gcloud` y `ps` son dobles: sin VM, red ni Docker.
# Uso: bash infra/gcp/ciclo-test.sh
set -u
aqui="$(cd "$(dirname "$0")" && pwd)"
ocioso_bin="$aqui/../../devkit/scripts/devkit-run.sh"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin" "$tmp/ws/.devkit" "$tmp/ws/.git"
printf 'project = "DEVKIT"\n' >"$tmp/ws/.devkit/devkit.toml"
echo secreto >"$tmp/token"

# Cada caso es un directorio ($CASO) con una respuesta por archivo; el nombre es
# la operación. Sin archivo, Notion responde una lista vacía.
cat >"$tmp/bin/notion" <<'FIN'
#!/usr/bin/env bash
echo "$*" >>"$CASO/notion-llamadas"
if [ -f "$CASO/$1" ]; then cat "$CASO/$1"; elif [ "$1" != criterios ]; then echo '[]'; fi
FIN
cat >"$tmp/bin/gh" <<'FIN'
#!/usr/bin/env bash
case "$1 $2" in
  "api user") echo bot ;;
  "pr list")
    case "$*" in
      *"--state merged"*) lista=mergeados ;;
      *"--state open"*) lista=abiertos ;;
      *) exit 64 ;;
    esac
    { cat "$CASO/$lista" 2>/dev/null || echo '[]'; } | jq -r "${@: -1}" ;;
  "pr view") cat "$CASO/pr-view" ;;
  *) exit 64 ;;
esac
FIN
# La VM está TERMINATED hasta el primer `start` y RUNNING después.
cat >"$tmp/bin/gcloud" <<'FIN'
#!/usr/bin/env bash
case "$1 $2 $3" in
  "compute instances describe") cat "$CASO/vm" 2>/dev/null || echo TERMINATED ;;
  "compute instances start") echo start >>"$CASO/starts"; echo RUNNING >"$CASO/vm" ;;
  *) exit 64 ;;
esac
FIN
# Ningún agente vivo: la VM recién encendida todavía no lanzó nada.
printf '#!/usr/bin/env bash\necho "1 sleep infinity"\n' >"$tmp/bin/ps"
chmod +x "$tmp/bin/"*

# Entorno limpio: ninguna variable del que invoca cambia el resultado.
limpio() {
  env -i PATH="$tmp/bin:$PATH" HOME="$tmp" LANG=C.UTF-8 CASO="$CASO" GH_TOKEN=x \
    DEVKIT_WS="$tmp/ws" DEVKIT_NOTION_BIN="$tmp/bin/notion" DEVKIT_PS_BIN="$tmp/bin/ps" "$@"
}
vigilante() {
  limpio DEVKIT_NOTION_TOKEN_FILE="$tmp/token" DEVKIT_WATCH_BOT=bot \
    bash "$aqui/vigilante.sh" 2>&1
}
# Como en el contenedor: el login sale de `gh api user`.
ocioso() {
  limpio DEVKIT_RUN_DIR="$CASO" DEVKIT_WATCH_LOG=/dev/null bash "$ocioso_bin" --ocioso 2>&1
}

pon() { printf '%s\n' "$2" >"$CASO/$1"; }  # pon <operación> <respuesta>
card() {  # card <n> <estado> [nivel] [propiedades JSON de más]
  printf '{"id":"card-%s","clave":"DEVKIT-%s","estado":"%s","nivel":"%s","agente":"claude","depende":[]%s}' \
    "$1" "$1" "$2" "${3:-Tarea}" "${4:+,$4}"
}
# PRs: el head vigente es `abc1`.
pr_abierto() {  # pr_abierto <número> <Clave> <marcadores de más, en JSON> [review]
  pon abiertos "[{\"number\":$1,\"title\":\"$2 x\",\"url\":\"u\",\"isDraft\":false}]"
  pon pr-view "{\"headRefOid\":\"abc1\",\"mergeable\":\"MERGEABLE\",\"reviews\":[{\"author\":{\"login\":\"bot\"},\"state\":\"COMMENTED\",\"submittedAt\":\"2026-01-01T01:00:00Z\",\"body\":\"<!-- devkit-review sha=abc1 verdict=${4:-OK} -->\"}],\"comments\":[$3]}"
}
comentario() {  # comentario <login> <hora> <texto>
  printf '{"author":{"login":"%s"},"createdAt":"2026-01-01T%s:00Z","body":"%s"}' "$1" "$2" "$3"
}
documentado="$(comentario bot 02:00 '<!-- devkit-doc sha=abc1 -->')"

# --- Los casos con trabajo: los seis de DEVKIT-515 --------------------------
# El caso real del 27 de diciembre de 2026: auto-merge con la VM apagada.
pr_mergeado() {
  pon activas "[$(card 500 'Lista para merge')]"
  pon mergeados "[{\"number\":207,\"title\":\"DEVKIT-500 x\",\"url\":\"u\",\"mergedAt\":\"$(date -u +%FT%TZ)\"}]"
  pon pr-view '{"comments":[]}'
}
tarea_en_lista() {
  pon activas "[$(card 90 Lista)]"
  pon sueltas "[$(card 90 Lista)]"
}
comentario_humano() {
  pon activas "[$(card 501 'Lista para merge')]"
  pr_abierto 208 DEVKIT-501 "$documentado,$(comentario humano 03:00 'cambia esto')"
}
# Se bloqueó con un PR abierto y el humano la devolvió a Lista: el PR sigue
# marcado como bloqueado, así que el trabajo lo dice Notion.
desbloqueada() {
  tarea_en_lista
  pr_abierto 209 DEVKIT-90 "$(comentario bot 02:00 '<!-- devkit-block sha=abc1 -->')" CAMBIOS
}
hija_en_backlog() {
  local epica; epica="$(card 60 Lista Épica)"
  pon activas "[$epica]"
  pon epicas-abiertas "[$epica]"
  pon card "$epica"
  pon hijas "[$(card 91 Backlog)]"
  pon criterios "- un criterio"
}
spot_expulsada() { pon activas "[$(card 70 'En progreso')]"; }

# --- Sin trabajo ------------------------------------------------------------
tablero_vacio() { :; }
esperando_al_humano() {
  pon activas "[$(card 501 'Lista para merge'),$(card 502 'Lista para merge')]"
  pr_abierto 208 DEVKIT-501 "$documentado"
}

# --- Épica en Lista sin hijas -----------------------------------------------
# Recién editada: el bucle espera la gracia, pero la VM no se apaga.
epica_sin_hijas() {  # epica_sin_hijas <criterios> [propiedades JSON de más]
  local epica
  epica="$(card 60 Lista Épica "\"editado\":\"$(date -u +%FT%TZ)\"")"
  [ -z "${2:-}" ] || epica="${epica%\}},$2}"  # la clave repetida gana en jq
  pon activas "[$epica]"
  pon epicas-abiertas "[$epica]"
  pon card "$epica"
  pon hijas '[]'
  pon criterios "$1"
}
planificable() { epica_sin_hijas "- un criterio"; }
sin_criterios() { epica_sin_hijas ""; }
del_humano() { epica_sin_hijas "- un criterio" '"agente":"humano"'; }
retenida() {
  epica_sin_hijas "- un criterio" '"depende":["card-40"]'
  pon pagina "$(card 40 'Por refinar')"
}

fallos=0
ok() { echo "ok    $1"; }
falla() { echo "FALLA $1"; sed 's/^/      /' "$CASO/salida"; fallos=1; }

# caso <nombre> <preparar> <starts> <rc de --ocioso> <dice el vigilante> <dice --ocioso>
# Tres pasadas seguidas de los dos, sobre la misma VM.
caso() {
  local pasada salida rc starts=0 bien=1
  CASO="$tmp/$2"
  mkdir -p "$CASO"
  "$2"
  : >"$CASO/salida"
  for pasada in 1 2 3; do
    salida="$(vigilante)"; rc=$?
    echo "pasada $pasada, vigilante (rc=$rc): $salida" >>"$CASO/salida"
    [ "$rc" = 0 ] || bien=0
    # Con trabajo, la primera enciende y las demás la encuentran encendida; sin
    # trabajo, las tres preguntan y ninguna enciende.
    if [ "$3" = 0 ] || [ "$pasada" = 1 ]; then
      [[ "$salida" == *"$5"* ]] || bien=0
    else
      [[ "$salida" == *"está en RUNNING"* ]] || bien=0
    fi
    salida="$(ocioso)"; rc=$?
    echo "pasada $pasada, --ocioso (rc=$rc): $salida" >>"$CASO/salida"
    [ "$rc" = "$4" ] && [ "$salida" = "$6" ] || bien=0
  done
  [ ! -f "$CASO/starts" ] || starts=$(grep -c . "$CASO/starts")
  [ "$starts" = "$3" ] || bien=0
  # Preguntar no mueve ni comenta ninguna card.
  ! grep -qE '^(set|comentar) ' "$CASO/notion-llamadas" || bien=0
  if [ "$bien" = 1 ]; then ok "$1"; else falla "$1 (starts=$starts)"; fi
}

nada="ocioso: sin agentes vivos, sin cards en vuelo y cola vacía"
sin="no hay trabajo pendiente"

caso "PR mergeado sin cerrar" pr_mergeado 1 1 \
  "hay trabajo: pr DEVKIT-500 cerrar #207" "hay trabajo: PR #207 de DEVKIT-500 por cerrar"
caso "Tarea en Lista" tarea_en_lista 1 1 \
  "hay trabajo: cola DEVKIT-90 Lista" "hay trabajo: en cola DEVKIT-90 (Lista)"
caso "comentario del humano en un PR con OK" comentario_humano 1 1 \
  "hay trabajo: pr DEVKIT-501 fix-humano #208" "hay trabajo: PR #208 de DEVKIT-501 por corregir"
caso "card desbloqueada que vuelve a Lista" desbloqueada 1 1 \
  "hay trabajo: cola DEVKIT-90 Lista" "hay trabajo: en cola DEVKIT-90 (Lista)"
caso "hija en Backlog de una Épica en Lista" hija_en_backlog 1 1 \
  "hay trabajo: cola DEVKIT-91 Backlog" "hay trabajo: en cola DEVKIT-91 (Backlog)"
caso "card En progreso con la VM apagada" spot_expulsada 1 1 \
  "hay trabajo: vuelo DEVKIT-70 En progreso" \
  "hay trabajo atascado, sin agente vivo: DEVKIT-70 está en En progreso"

caso "tablero vacío" tablero_vacio 0 0 "$sin" "$nada"
caso "solo cards en Lista para merge que esperan al humano" esperando_al_humano 0 0 "$sin" "$nada"
caso "Épica sin hijas y sin Criterios" sin_criterios 0 0 "$sin" "$nada"
caso "Épica sin hijas con Agente humano" del_humano 0 0 "$sin" "$nada"
caso "Épica sin hijas con una dependencia sin Hecha" retenida 0 0 "$sin" "$nada"

caso "Épica sin hijas planificable: un solo encendido" planificable 1 1 \
  "hay trabajo: cola DEVKIT-60 Lista" "hay trabajo: en cola DEVKIT-60 (Lista)"

exit "$fallos"
