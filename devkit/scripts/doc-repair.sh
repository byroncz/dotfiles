#!/usr/bin/env bash
# Repara las entradas de Documentación que notion.sh escribió con el Markdown
# literal antes de DEVKIT-403. Se corre una vez por proyecto; una segunda
# pasada no cambia nada.
#
# Uso:
#   doc-repair.sh [opciones] <código>...
#     --seco               cuenta lo que cambiaría, sin escribir
#     --desde AAAA-MM-DD   entradas creadas desde esa fecha (por defecto
#                          2026-09-18, el commit de DEVKIT-92)
#     --excluir <Clave>    deja sin tocar la entrada de esa card (repetible)
#     --respaldo <dir>     guarda los bloques originales de cada página antes
#                          de tocarla (<dir>/<id>.json)
#   doc-repair.sh --test   autoprueba, sin red
#
# Solo revisa las páginas que creó la integración del devkit: las del MCP de
# Notion ya se ven bien. Imprime una línea por página cambiada, lista para
# pegar en la card.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
NOTION="${DEVKIT_NOTION_BIN:-$HERE/notion.sh}"
# Son miles de peticiones: el límite por minuto de la API se agota seguro.
export DEVKIT_NOTION_RETRIES="${DEVKIT_NOTION_RETRIES:-8}"

reparar() {
  local seco="" desde=2026-09-18 respaldo="" excluidas=" " codigo bot docs
  local id url titulo res cambios manuales paginas=0 fallas=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --seco) seco=--seco; shift ;;
      --desde) desde=${2:?fecha}; shift 2 ;;
      --excluir) excluidas+="${2:?Clave} "; shift 2 ;;
      --respaldo) respaldo=${2:?dir}; shift 2 ;;
      -*) echo "doc-repair: opción desconocida: $1" >&2; return 64 ;;
      *) break ;;
    esac
  done
  [ $# -gt 0 ] || { echo "uso: doc-repair.sh [opciones] <código>..." >&2; return 64; }
  [ -z "$respaldo" ] || mkdir -p "$respaldo" || return 1
  bot=$("$NOTION" yo) || return 1

  for codigo in "$@"; do
    docs=$("$NOTION" listar-docs "$codigo" "$desde") || return 1
    while IFS=$'\t' read -r id url titulo <&3; do
      case "$excluidas" in *" ${titulo%%:*} "*) continue ;; esac
      # El primer respaldo es el original: no se pisa al reintentar.
      if [ -n "$respaldo" ] && [ -z "$seco" ] && [ ! -s "$respaldo/$id.json" ]; then
        if ! "$NOTION" bloques "$id" >"$respaldo/$id.json"; then
          rm -f "$respaldo/$id.json"; echo "FALLA $url $titulo"; fallas=$((fallas + 1)); continue
        fi
      fi
      if ! res=$("$NOTION" reparar-doc "$id" $seco); then
        echo "FALLA $url $titulo"; fallas=$((fallas + 1)); continue
      fi
      cambios=$(jq -r .cambios <<<"$res")
      manuales=$(jq -r .manuales <<<"$res")
      [ "$cambios" -gt 0 ] || [ "$manuales" -gt 0 ] || continue
      paginas=$((paginas + 1))
      printf -- '- %s · %s bloques%s · %s\n' "${titulo%%:*}" "$cambios" \
        "$([ "$manuales" -eq 0 ] || printf ', %s a mano' "$manuales")" "$url"
    done 3< <(jq -r --arg bot "$bot" '.[] | select(.creado_por == $bot)
                 | [.id, .url, (.titulo | gsub("\\s+"; " "))] | @tsv' <<<"$docs")
  done
  printf 'doc-repair: %s páginas%s, %s fallas\n' "$paginas" \
    "$([ -z "$seco" ] || printf ' por cambiar')" "$fallas"
  [ "$fallas" -eq 0 ]
}

run_tests() {
  local tmp fail=0 got
  tmp=$(mktemp -d)
  trap 'rm -rf "$tmp"' RETURN
  check() {
    if [ "$2" = "$3" ]; then
      printf 'ok   %-58s %s\n' "$1" "$(printf '%s' "$3" | head -1 | cut -c1-60)"
    else
      printf 'FAIL %-58s esperado %s, obtenido %s\n' "$1" "$2" "${3:-<vacío>}"
      fail=1
    fi
  }
  cat >"$tmp/notion.sh" <<'FIN'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$FAKE/llamadas"
case "$1" in
  yo) echo bot ;;
  listar-docs) echo '[{"id":"a","url":"u/a","titulo":"X-1: rota","creado_por":"bot"},
    {"id":"b","url":"u/b","titulo":"X-2: a mano","creado_por":"bot"},
    {"id":"c","url":"u/c","titulo":"X-3: del MCP","creado_por":"persona"},
    {"id":"d","url":"u/d","titulo":"X-4: sana","creado_por":"bot"}]' ;;
  bloques) echo '[]' ;;
  reparar-doc) case "$2" in a) echo '{"cambios":3,"manuales":0}' ;; *) echo '{"cambios":0,"manuales":0}' ;; esac ;;
esac
FIN
  chmod +x "$tmp/notion.sh"
  local entorno=(FAKE="$tmp" DEVKIT_NOTION_BIN="$tmp/notion.sh")

  got=$(env "${entorno[@]}" bash "$HERE/doc-repair.sh" --excluir X-2 --respaldo "$tmp/resp" X)
  check "lista las páginas cambiadas" "- X-1 · 3 bloques · u/a
doc-repair: 1 páginas, 0 fallas" "$got"
  check "salta la excluida y la que no creó la integración" "reparar-doc a
reparar-doc d" "$(grep '^reparar-doc' "$tmp/llamadas" | sed 's/ $//')"
  check "respalda antes de reparar" "a.json d.json" "$(ls "$tmp/resp" | tr '\n' ' ' | sed 's/ $//')"
  check "fecha por defecto: la de DEVKIT-92" "listar-docs X 2026-09-18" "$(grep '^listar-docs' "$tmp/llamadas")"
  : >"$tmp/llamadas"
  env "${entorno[@]}" bash "$HERE/doc-repair.sh" --seco X >/dev/null
  check "--seco llega a reparar-doc y no respalda" "3 0" \
    "$(grep -c '^reparar-doc . --seco$' "$tmp/llamadas") $(grep -c '^bloques' "$tmp/llamadas")"
  return $fail
}

case "${1:-}" in
  --test) run_tests ;;
  *) reparar "$@" ;;
esac
