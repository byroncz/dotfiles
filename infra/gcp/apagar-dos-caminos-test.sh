#!/usr/bin/env bash
# Prueba de que README.md apaga el vigilante por los dos caminos (DEVKIT-585) y
# no reanuda por su cuenta un sondeo pausado a propósito (DEVKIT-548), sin GCP ni
# red:
#   - todo `gh workflow disable` va en un bloque `sh` que además pausa el sondeo,
#     con el nombre de pasada.tf;
#   - el sondeo se reanuda en un solo sitio, «Pausar y reanudar el sondeo», que
#     además dice cómo comprobar su estado; quien reactiva el workflow enlaza ahí;
#   - cada `describe|pause|resume` del sondeo apunta a us-south1, donde vive
#     (DEVKIT-602);
#   - `region_sondeo` vale us-south1 y los runbooks la nombran (DEVKIT-603);
#   - cada runbook que toca el vigilante trae los comandos;
#   - el plan de «Recrear la VM» nombra cada permiso que se reemplaza con la VM;
#   - cada bloque `sh` pasa `bash -n` y cada enlace interno lleva a un título.
# Uso: bash infra/gcp/apagar-dos-caminos-test.sh
set -u
export LC_ALL=C.UTF-8
aqui="$(cd "$(dirname "$0")" && pwd)"
readme="${README_PRUEBA:-$aqui/README.md}"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/bloques"

fallos=0
ok() { echo "ok    $1"; }
falla() {
  echo "FAIL  $1"
  [ -z "${2:-}" ] || printf '%s\n' "$2" | sed 's/^/      /'
  fallos=1
}

# Un archivo por bloque `sh`, con el número de línea donde abre como nombre.
awk -v d="$tmp/bloques" '
  !b && /^ *```sh$/ { b = 1; match($0, /^ */); s = RLENGTH; o = d "/" NR ".sh"; next }
  b && /^ *```$/ { b = 0; close(o); next }
  b { print substr($0, s + 1) >o }' "$readme"

sondeo="$(awk '/^resource "google_cloud_scheduler_job" "sondeo"/ { s = 1 }
  s && $1 == "name" { gsub(/"/, "", $3); print $3; exit }' "$aqui/pasada.tf")"
[ -n "$sondeo" ] || falla "no encontré el nombre del sondeo en pasada.tf"

# Apagar: los dos caminos en el mismo bloque.
malos=""
for bloque in "$tmp/bloques"/*.sh; do
  grep -q "gh workflow disable " "$bloque" || continue
  grep -qF "gcloud scheduler jobs pause $sondeo " "$bloque" ||
    malos+="bloque de la línea $(basename "$bloque" .sh): disable sin pause"$'\n'
done
# Fuera de un bloque `sh` no hay forma de poner el sondeo al lado.
sueltos="$(awk '/^ *```/ { b = !b; next }
  !b && /gh workflow (disable|enable)/ { print "línea " NR ": " $0 }' "$readme")"
if [ -z "$malos$sueltos" ]; then
  ok "todo disable del workflow va con la pausa del sondeo"
else
  falla "disable del workflow sin el sondeo, o fuera de un bloque" "$malos$sueltos"
fi

# Cloud Scheduler no existe en northamerica-south1: el sondeo vive en us-south1.
malos="$(awk -v c="gcloud scheduler jobs (describe|pause|resume) $sondeo " '
  $0 ~ c { n = NR; l = $0; if (/\\$/ && (getline s) > 0) l = l s
    if (l !~ /--location=us-south1([^a-z0-9-]|$)/) print "línea " n }' "$readme")"
if [ -z "$malos" ]; then
  ok "el sondeo se consulta, pausa y reanuda en us-south1"
else
  falla "describe|pause|resume del sondeo sin --location=us-south1" "$malos"
fi

# seccion <título>: desde ese título hasta el siguiente.
seccion() {
  awk -v t="$1" '/^```/ { b = !b }
    !b && /^#+ / { s = ($0 == t) }
    s' "$readme"
}
# El valor por defecto es la región que nombran esos comandos.
region="$(awk '/^variable "region_sondeo"/ { s = 1 }
  s && $1 == "default" { gsub(/"/, "", $3); print $3; exit }' "$aqui/variables.tf")"
if [ "$region" = us-south1 ]; then
  ok "region_sondeo vale us-south1"
else
  falla "region_sondeo vale '$region', no us-south1"
fi
for titulo in '## Desplegar desde cero' '## El vigilante que la enciende' \
  '### Ponerlo en marcha (una sola vez)'; do
  if seccion "$titulo" | grep -q 'region_sondeo'; then
    ok "«${titulo#* }» nombra region_sondeo"
  else
    falla "«${titulo#* }» no nombra region_sondeo"
  fi
done

# apaga <título>: pausa el sondeo y desactiva el workflow.
apaga() {
  local texto
  texto="$(seccion "$1")"
  if grep -qF "gcloud scheduler jobs pause $sondeo " <<<"$texto" &&
    grep -q "gh workflow disable " <<<"$texto"; then
    ok "«${1#* }»: pause y disable"
  else
    falla "«${1#* }»: falta pause del sondeo o disable del workflow"
  fi
}
# enciende <título>: reactiva el workflow y enlaza a cómo reanudar el sondeo.
enciende() {
  local texto
  texto="$(seccion "$1")"
  if grep -q "gh workflow enable " <<<"$texto" &&
    grep -qF '](#pausar-y-reanudar-el-sondeo)' <<<"$texto"; then
    ok "«${1#* }»: enable y enlace al sondeo"
  else
    falla "«${1#* }»: falta enable del workflow o el enlace al sondeo"
  fi
}
apaga '### 1. Comprobar'
apaga '## Ciclo de ahorro: apagar y encender'
apaga '### Desactivarlo y reactivarlo'
apaga '## Desmontar'
enciende '#### Si abandonas antes del `apply`'
enciende '### 5. Comprobar'
enciende '## Ciclo de ahorro: apagar y encender'
enciende '### Desactivarlo y reactivarlo'

# Reanudar deshace una decisión: el comando vive en un solo sitio.
sitio='### Pausar y reanudar el sondeo'
total="$(grep -cF "gcloud scheduler jobs resume $sondeo " "$readme")"
if [ "$total" = 1 ] &&
  seccion "$sitio" | grep -qF "gcloud scheduler jobs resume $sondeo "; then
  ok "el sondeo se reanuda solo en «${sitio#* }»"
else
  falla "resume del sondeo: debe salir una vez, en «${sitio#* }» (hay $total)"
fi
if seccion "$sitio" | grep -qF "gcloud scheduler jobs describe $sondeo "; then
  ok "«${sitio#* }» dice cómo comprobar el estado"
else
  falla "«${sitio#* }» no trae el describe del sondeo"
fi

# El plan de «3. Un solo `apply`»: la instancia más cada permiso sobre ella.
permisos="$(awk '/^resource / { n = ($2 == "\"google_compute_instance_iam_member\"") ? $3 : "" }
  n != "" && /replace_triggered_by.*google_compute_instance\.devkit/ {
    gsub(/"/, "", n); print n }' "$aqui"/*.tf)"
[ -n "$permisos" ] || falla "no encontré permisos sobre la instancia en los .tf"
plan="$(seccion '### 3. Un solo `apply`: Spot y 15 GB juntos')"
total=1
for p in $permisos; do
  total=$((total + 1))
  if grep -qF "google_compute_instance_iam_member.$p will be replaced" <<<"$plan"; then
    ok "el plan nombra $p"
  else
    falla "el plan no nombra $p"
  fi
done
if grep -q "^Plan: $total to add, .*, $total to destroy\.$" <<<"$plan"; then
  ok "el plan reemplaza $total recursos"
else
  falla "el plan no dice $total to add y $total to destroy"
fi

malos=""
for bloque in "$tmp/bloques"/*.sh; do
  salida="$(bash -n <"$bloque" 2>&1)" ||
    malos+="bloque de la línea $(basename "$bloque" .sh) del README:"$'\n'"$salida"$'\n'
done
if [ -z "$malos" ]; then ok "bash -n de los bloques sh"; else falla "bash -n" "$malos"; fi

# Los enlaces `](#ancla)`, contra los títulos tal como los ancla GitHub.
awk '/^```/ { b = !b } !b && /^#+ /' "$readme" |
  sed -E 's/^#+ //; s/.*/\L&/; s/[^[:alnum:]_ -]//g; s/ /-/g' >"$tmp/anclas"
rotos=""
# En una línea: un enlace puede partirse entre su texto y su ancla.
for ancla in $(tr '\n' ' ' <"$readme" | grep -oE '\]\(#[^)]+\)' |
  sed -E 's/^\]\(#//; s/\)$//' | sort -u); do
  grep -qxF -- "$ancla" "$tmp/anclas" || rotos+="#$ancla"$'\n'
done
if [ -z "$rotos" ]; then ok "enlaces internos"; else falla "enlaces sin título" "$rotos"; fi

# La prueba sobre un README roto: dice la línea del bloque y el ancla sin título.
if [ -z "${README_PRUEBA:-}" ]; then
  printf 'intro\n\n```sh\nif\n```\n[roto](#no-existe)\n' >"$tmp/roto.md"
  salida="$(README_PRUEBA="$tmp/roto.md" bash "$0")"
  if grep -qF 'bloque de la línea 3 del README' <<<"$salida" &&
    grep -qF '#no-existe' <<<"$salida"; then
    ok "detecta el bloque y el enlace rotos"
  else
    falla "no detecta el bloque o el enlace rotos" "$salida"
  fi
fi

exit "$fallos"
