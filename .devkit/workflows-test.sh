#!/usr/bin/env bash
# El CI que ejecuta el código de un PR no recibe credenciales (DEVKIT-594). Ese
# código es de la rama y aún sin revisar: se puede correr porque el workflow no
# tiene nada que robar. Esta prueba pone CI en rojo si eso deja de ser cierto.
#
# Revisa cada workflow de `.github/workflows/` que se dispara con `pull_request`
# (lo decide `devkit/scripts/ci-pr.sh`) y falla, con archivo y línea, si:
#   - usa `secrets`;
#   - no declara `permissions` para todo el workflow;
#   - pide, en el workflow o en un job, algo distinto de `contents: read`;
#   - hace checkout sin `persist-credentials: false`;
#   - llama a un workflow reutilizable: correría en ese CI sin esta revisión.
# Además falla si cualquier workflow nombra `pull_request_target`, que corre con
# los secretos del repo.
#
# No hay parser de YAML en la imagen: lee líneas. Ante una forma que no reconoce
# falla en vez de darla por buena; se arregla escribiéndola en bloque.
#
# Evita que un descuido llegue a main. No contiene a un autor malicioso: el
# workflow del PR corre antes de la revisión y el PR puede cambiar esta prueba.
#
# Corre sin argumentos: primero sobre los archivos reales y después sobre copias
# temporales alteradas.
set -u
raiz=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd) || exit 1
ci_pr="$raiz/devkit/scripts/ci-pr.sh"
tmp=$(mktemp -d) || exit 1
trap 'rm -rf "$tmp"' EXIT
fail=0

# shellcheck disable=SC2016 # es un programa de awk, no de la shell
programa='
function falta(n, motivo) { printf "%s:%d: %s\n", ruta, n, motivo; mal = 1 }
function sin_bordes(s) { sub(/^ +/, "", s); return s }

# revisar_checkout <i>: la línea i es el `uses:` de actions/checkout. Delimita
# su step y busca `persist-credentials: false` dentro de su `with:`.
function revisar_checkout(i,    col, ini, fin, j, k, s, hijo) {
  match(txt[i], /["\047]?uses/); col = RSTART - 1
  ini = 0
  for (j = i; j >= 1; j--) {
    if (txt[j] == "") continue
    if (match(txt[j], /^ *- +/) && RLENGTH == col) { ini = j; break }
    if (ind[j] < col) break
  }
  if (!ini) { falta(i, "checkout de una forma que no reconozco"); return }
  for (fin = i; fin < NR; fin++)
    if (txt[fin + 1] != "" && ind[fin + 1] < col) break
  for (j = ini; j <= fin; j++) {
    s = txt[j]
    if (j == ini) s = sprintf("%*s", col, "") substr(s, col + 1)
    if (s == "" || match(s, /[^ ]/) - 1 != col || sin_bordes(s) != "with:") continue
    hijo = -1
    for (k = j + 1; k <= fin; k++) {
      if (txt[k] == "") continue
      if (ind[k] <= col) break
      if (hijo < 0) hijo = ind[k]
      if (ind[k] == hijo &&
          sin_bordes(txt[k]) ~ /^["\047]?persist-credentials["\047]? *: *["\047]?false["\047]?$/) return
    }
  }
  falta(i, "checkout sin persist-credentials: false")
}

{
  crudo = $0
  l = $0
  sub(/(^|[[:space:]])#.*/, "", l)
  sub(/[[:space:]]+$/, "", l)
  txt[NR] = l
  ind[NR] = match(l, /[^ ]/) - 1

  if (l ~ /(^|[^A-Za-z0-9_])pull_request_target([^A-Za-z0-9_]|$)/)
    falta(NR, "usa pull_request_target")
  if (!es_pr) next

  if (!linea_on && l ~ /^["\047]?on["\047]? *:/) linea_on = NR
  # El texto crudo cubre una expresión tras un `#`, que GitHub sí evalúa.
  # Sin distinguir mayúsculas, como GitHub: `SECRETS.X` entrega igual.
  if (tolower(l) ~ /(^|[^a-z0-9_-])secrets([^a-z0-9_-]|$)/ ||
      tolower(crudo) ~ /[$][{][{](.*[^a-z0-9_-])?secrets[^a-z0-9_-]/)
    falta(NR, "usa secrets")
  if (tolower(l) ~ /uses["\047]? *:.*\.github\/workflows\//)
    falta(NR, "llama a un workflow reutilizable, que no se revisa")

  if (l == "") next
  if (en_permisos) {
    if (ind[NR] > col_permisos) {
      hijos++
      if (sin_bordes(l) !~ /^["\047]?contents["\047]? *: *["\047]?read["\047]?$/)
        falta(NR, "pide un permiso distinto de contents: read")
      next
    }
    en_permisos = 0
    if (!hijos) falta(linea_permisos, "permissions sin un bloque que pueda leer")
  }
  if (l ~ /^ *["\047]?permissions["\047]? *:/) {
    if (ind[NR] == 0) declarado = 1
    valor = l
    sub(/^[^:]*: */, "", valor)
    if (valor == "") {
      en_permisos = 1; hijos = 0; col_permisos = ind[NR]; linea_permisos = NR
    } else if (valor !~ /^[{] *(contents *: *read *)?[}]$/)
      falta(NR, "pide un permiso distinto de contents: read")
  } else if (l ~ /permissions["\047]? *:/)
    falta(NR, "permissions de una forma que no reconozco")
}

END {
  if (es_pr) {
    if (en_permisos && !hijos) falta(linea_permisos, "permissions sin un bloque que pueda leer")
    if (!declarado) falta(linea_on ? linea_on : 1, "no declara permissions")
    for (i = 1; i <= NR; i++) {
      s = tolower(txt[i])
      if (!index(s, "actions/checkout@")) continue
      if (s ~ /^ *(- +)?["\047]?uses["\047]? *: *["\047]?actions\/checkout@/) revisar_checkout(i)
      else falta(i, "checkout de una forma que no reconozco")
    }
  }
  exit mal
}
'

# revisar <dir>: imprime cada falta de los workflows de ese directorio como
# `<archivo>:<línea>: <motivo>` y sale con 1 si hay alguna. También si ninguno
# se dispara con `pull_request`: sería la detección rota dando todo por bueno.
revisar() {
  local f rc es_pr de_pr=0 mal=0
  for f in "$1"/*.yml "$1"/*.yaml; do
    [ -f "$f" ] || continue
    bash "$ci_pr" dispara "$f"
    rc=$?
    case $rc in
      0) es_pr=1; de_pr=$((de_pr + 1)) ;;
      1) es_pr=0 ;;
      *) echo "${f##*/}:1: ci-pr.sh no pudo leerlo (salida $rc)"; mal=1; continue ;;
    esac
    awk -v ruta="${f##*/}" -v es_pr="$es_pr" "$programa" "$f" || mal=1
  done
  [ "$de_pr" -gt 0 ] || { echo "$1: ningún workflow se dispara con pull_request"; mal=1; }
  return "$mal"
}

# --- Los workflows reales ----------------------------------------------------
reales="$raiz/.github/workflows"
if faltas=$(revisar "$reales"); then
  echo "ok   los workflows del repo no dan credenciales al código de un PR"
else
  printf '%s\n' "$faltas" | sed 's|^|FAIL .github/workflows/|'
  fail=1
fi

# --- Casos sobre copias alteradas --------------------------------------------
copia="$tmp/workflows"
# alterar <archivo> <expresión de sed>: deja en $copia los workflows reales con
# ese cambio. Falla si sed no cambió nada: el caso no probaría lo que dice.
alterar() {
  rm -rf "$copia"
  cp -r "$reales" "$copia"
  sed -i -E "$2" "$copia/$1"
  ! cmp -s "$reales/$1" "$copia/$1"
}
# rechaza <nombre> <archivo> <expresión de sed> <marca> <motivo>: con el cambio,
# `revisar` sale con 1 y señala la primera línea del archivo que contiene
# <marca> con ese motivo.
rechaza() {
  local n salida rc
  if ! alterar "$2" "$3"; then
    printf 'FAIL %s: la alteración no cambió %s\n' "$1" "$2"
    fail=1
    return
  fi
  n=$(grep -nF -- "$4" "$copia/$2" | head -n 1 | cut -d: -f1)
  salida=$(revisar "$copia")
  rc=$?
  if [ "$rc" -eq 1 ] && grep -qxF -- "$2:$n: $5" <<<"$salida"; then
    printf 'ok   %s\n' "$1"
  else
    printf 'FAIL %s: esperado salida 1 y "%s:%s: %s", obtenido salida %s\n' "$1" "$2" "$n" "$5" "$rc"
    printf '%s\n' "$salida"
    fail=1
  fi
}
# acepta <nombre> <archivo> <expresión de sed>: con el cambio, sigue pasando.
acepta() {
  local salida
  if alterar "$2" "$3" && salida=$(revisar "$copia"); then
    printf 'ok   %s\n' "$1"
  else
    printf 'FAIL %s: debía cambiar %s y pasar\n%s\n' "$1" "$2" "${salida:-}"
    fail=1
  fi
}

a=autopruebas.yml
primer_job='0,/timeout-minutes: 45/s/timeout-minutes: 45/&'
# Un step más al final del último job de autopruebas.yml.
step() { printf '$a\\      %s' "$1"; }
permiso='pide un permiso distinto de contents: read'
sin_persist='checkout sin persist-credentials: false'

rechaza "un secreto en el env de un job" $a \
  "$primer_job"'\n    env:\n      T: ${{ secrets.X }}/' 'secrets.X' 'usa secrets'
rechaza "un secreto con corchetes" $a \
  "$primer_job"'\n    env:\n      T: ${{ secrets['\''X'\''] }}/' "secrets['X']" 'usa secrets'
rechaza "un secreto en mayúsculas" $a \
  "$primer_job"'\n    env:\n      T: ${{ SECRETS.X }}/' 'SECRETS.X' 'usa secrets'
rechaza "un secreto en mayúsculas con la expresión partida" $a \
  "$primer_job"'\n    env:\n      T: ${{\n        SECRETS.X }}/' 'SECRETS.X' 'usa secrets'
rechaza "secrets: inherit" $a \
  "$primer_job"'\n    secrets: inherit/' 'secrets: inherit' 'usa secrets'
rechaza "un secreto tras un # dentro de un run" $a \
  "$(step '- run: |\n          # ${{ secrets.X }}')" 'secrets.X' 'usa secrets'
rechaza "un secreto sin espacio tras un #" $a \
  "$(step '- run: |\n          # ${{secrets.X}}')" 'secrets.X' 'usa secrets'
acepta "nombrar secrets en un comentario" $a '1i# Este workflow no usa secrets.'

rechaza "sin permissions" $a '/^permissions:/,+1d' 'on:' 'no declara permissions'
rechaza "permissions solo en un job" $a \
  '/^permissions:/,+1d; '"$primer_job"'\n    permissions:\n      contents: read/' \
  'on:' 'no declara permissions'
rechaza "contents: write" $a 's/^  contents: read/  contents: write/' 'contents: write' "$permiso"
rechaza "id-token: write" $a '/^  contents: read/a\  id-token: write' 'id-token' "$permiso"
rechaza "permissions: write-all" $a \
  '/^permissions:/{N;s/.*/permissions: write-all/}' 'write-all' "$permiso"
rechaza "un job que pide escritura" $a \
  "$primer_job"'\n    permissions:\n      pull-requests: write/' 'pull-requests' "$permiso"
rechaza "permisos en una línea con escritura" $a \
  '/^permissions:/{N;s/.*/permissions: {contents: read, id-token: write}/}' 'id-token' "$permiso"
rechaza "permissions vacío" $a '/^  contents: read/d' 'permissions:' \
  'permissions sin un bloque que pueda leer'
acepta "permisos en una línea de solo lectura" $a \
  '/^permissions:/{N;s/.*/permissions: { contents: read }/}'
acepta "sin ningún permiso" $a '/^permissions:/{N;s/.*/permissions: {}/}'

rechaza "checkout sin persist-credentials" $a \
  '0,/persist-credentials: false/{/persist-credentials: false/d}' 'uses: actions/checkout' "$sin_persist"
rechaza "persist-credentials: true" $a \
  '0,/persist-credentials: false/s/persist-credentials: false/persist-credentials: true/' \
  'uses: actions/checkout' "$sin_persist"
rechaza "un checkout sin with" $a "$(step '- uses: actions/checkout@v0')" 'checkout@v0' "$sin_persist"
rechaza "persist-credentials fuera de with" $a \
  "$(step '- uses: actions/checkout@v0\n        env:\n          persist-credentials: false')" \
  'checkout@v0' "$sin_persist"
rechaza "el with del step siguiente no cuenta" $a \
  "$(step '- uses: actions/checkout@v0\n      - uses: a/b@v0\n        with:\n          persist-credentials: false')" \
  'checkout@v0' "$sin_persist"
rechaza "checkout escrito con mayúsculas" $a "$(step '- uses: Actions/Checkout@v0')" \
  'Checkout@v0' "$sin_persist"
rechaza "checkout en una línea con llaves" $a "$(step '- {uses: actions/checkout@v0}')" \
  'checkout@v0' 'checkout de una forma que no reconozco'
acepta "with antes de uses" $a \
  "$(step '- name: otro\n        with:\n          persist-credentials: false\n        uses: actions/checkout@v0')"

rechaza "pull_request_target en un workflow sin pull_request" encender-vm.yml \
  '/^  workflow_dispatch:/a\  pull_request_target:' 'pull_request_target:' 'usa pull_request_target'
rechaza "pull_request_target junto a pull_request" $a \
  '/^  pull_request:/i\  pull_request_target:' 'pull_request_target:' 'usa pull_request_target'
# encender-vm.yml pasa arriba por no dispararse con pull_request; si lo hiciera,
# sus credenciales lo harían fallar.
rechaza "encender-vm.yml con pull_request: su secreto" encender-vm.yml \
  '/^  workflow_dispatch:/a\  pull_request:' 'secrets.NOTION' 'usa secrets'
rechaza "encender-vm.yml con pull_request: su id-token" encender-vm.yml \
  '/^  workflow_dispatch:/a\  pull_request:' 'id-token: write' "$permiso"

rechaza "un job que llama a un workflow reutilizable" $a \
  '$a\  otro:\n    uses: ./.github/workflows/x.yml' 'x.yml' \
  'llama a un workflow reutilizable, que no se revisa'

# Un workflow nuevo, con la otra extensión.
rm -rf "$copia"
cp -r "$reales" "$copia"
printf 'on: [pull_request]\njobs: {}\n' >"$copia/nuevo.yaml"
if salida=$(revisar "$copia"); [ $? -eq 1 ] && grep -qxF 'nuevo.yaml:1: no declara permissions' <<<"$salida"; then
  echo "ok   un workflow .yaml nuevo"
else
  printf 'FAIL un workflow .yaml nuevo:\n%s\n' "$salida"
  fail=1
fi

exit "$fail"
