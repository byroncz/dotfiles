#!/usr/bin/env bash
# Prueba de plan-sin-credenciales.sh sin GCP ni proveedor: `terraform` es un
# doble. Uso: bash infra/gcp/plan-sin-credenciales-test.sh
set -u
aqui="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
raiz="$(git -C "$aqui" rev-parse --show-toplevel)" || exit 1
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

# El doble deja en $REGISTRO, numerado por llamada: los argumentos, el entorno y
# los archivos que hay en el directorio de `-chdir`; y en `planes`, cada `plan`
# con la pausa del sondeo que había en el estado. FALLA=init|plan hace que ese
# subcomando salga con 1, y FALLA=caso, solo los planes de los casos.
#
# Cada `plan` deja en su `-out` lo que `show -json` devolverá: sin estado, crea
# el sondeo con `sondeo_pausado`; con él, no lo cambia. ROTO imita los dos
# defectos: sin_variable (nace siempre activo) y sin_ignore (impone la variable).
cat >"$tmp/terraform" <<'FIN'
#!/usr/bin/env bash
n=$(($(cat "$REGISTRO/llamadas" 2>/dev/null || echo 0) + 1))
echo "$n" >"$REGISTRO/llamadas"
printf '%s\n' "$@" >"$REGISTRO/args.$n"
env >"$REGISTRO/env.$n"
dir="${1#-chdir=}"
echo "$dir" >"$REGISTRO/dir.$n"
(cd "$dir" && find . -type f | sort) >"$REGISTRO/archivos.$n"
cat "$dir/backend_override.tf" >"$REGISTRO/override.$n" 2>/dev/null
[ "${FALLA:-}" != "$2" ] || exit 1
[ "$2" != show ] || exec cat "$dir/$4"
[ "$2" = plan ] || exit 0

variable=true salida=
for a; do
  case "$a" in
    sondeo_pausado=*) variable="${a#*=}" ;;
    -out=*) salida="${a#-out=}" ;;
  esac
done
estado=null
[ ! -f "$dir/terraform.tfstate" ] ||
  estado="$(jq '.resources[0].instances[0].attributes.paused' "$dir/terraform.tfstate")"
echo "estado=$estado ${*:2}" >>"$REGISTRO/planes"
echo "PLAN $salida"
[ "${FALLA:-}" != caso ] || [ "$salida" != caso.tfplan ] || exit 1

accion=no-op despues="$estado"
if [ "$estado" = null ]; then
  accion=create despues="$variable"
  [ "${ROTO:-}" != sin_variable ] || despues=false
elif [ "${ROTO:-}" = sin_ignore ] && [ "$variable" != "$estado" ]; then
  accion=update despues="$variable"
fi
jq -n --arg accion "$accion" --argjson antes "$estado" --argjson despues "$despues" '
  {address: "google_cloud_scheduler_job.sondeo",
   type: "google_cloud_scheduler_job", name: "sondeo"} as $sondeo
  | {terraform_version: "0.0.0",
     planned_values: {root_module: {resources: [$sondeo + {schema_version: 0, values: {}}]}},
     resource_changes: [$sondeo + {change: {actions: [$accion],
       before: (if $antes == null then null else {paused: $antes} end),
       after: {paused: $despues}}}]}' >"$dir/$salida"
FIN
chmod +x "$tmp/terraform"

fallos=0
ok() { echo "ok    $1"; }
falla() { echo "FAIL  $1"; sed 's/^/      /' "$tmp/salida"; fallos=1; }
# comprueba <nombre> <comando>...
comprueba() {
  local nombre="$1"; shift
  if "$@"; then ok "$nombre"; else falla "$nombre"; fi
}

# corre <script> [VAR=valor]...: con un registro nuevo y un TMPDIR propio, para
# saber si queda la copia.
corre() {
  local script="$1"; shift
  rm -rf "$tmp/registro" "$tmp/copias"
  mkdir "$tmp/registro" "$tmp/copias"
  env TMPDIR="$tmp/copias" REGISTRO="$tmp/registro" TERRAFORM="$tmp/terraform" "$@" \
    bash "$script" >"$tmp/salida" 2>&1
  rc=$?
}
llamadas() { cat "$tmp/registro/llamadas" 2>/dev/null || echo 0; }
args() { paste -sd ' ' "$tmp/registro/args.$1" | sed 's/^-chdir=[^ ]* //'; }
sin_copia() { [ -z "$(ls -A "$tmp/copias")" ] && [ ! -e "$(cat "$tmp/registro/dir.1")" ]; }
veredictos() { grep -c "^$1 " "$tmp/salida"; }

script="$aqui/plan-sin-credenciales.sh"
antes="$(git -C "$raiz" status --porcelain)"
corre "$script" GOOGLE_OAUTH_ACCESS_TOKEN=real TF_DATA_DIR=/ajeno TF_WORKSPACE=ajeno

comprueba "plan correcto: sale con 0" [ "$rc" -eq 0 ]
comprueba "primero init, sin escribir el lock" \
  [ "$(args 1)" = "init -no-color -input=false -lockfile=readonly" ]
base="plan -no-color -input=false -var devkit_user=dev -var devkit_version=dev \
-var devkit_repo=https://github.com/byroncz/dotfiles.git"
caso="$base -refresh=false -out=caso.tfplan"
# El primer plan y los seis casos, cada uno con su estado y su variable.
planes="estado=null $base -out=vacio.tfplan
estado=null $caso
estado=null $caso -var sondeo_pausado=false
estado=true $caso -var sondeo_pausado=true
estado=true $caso -var sondeo_pausado=false
estado=false $caso -var sondeo_pausado=true
estado=false $caso -var sondeo_pausado=false"
comprueba "planifica el módulo y los seis casos" \
  [ "$(cat "$tmp/registro/planes")" = "$planes" ]
comprueba "un veredicto por caso, todos ok" [ "$(veredictos ok)" = 6 ]
comprueba "los veredictos cierran la salida" [ "$(tail -n 6 "$tmp/salida" | grep -c '^ok ')" = 6 ]
comprueba "solo sale el primer plan" [ "$(grep '^PLAN ' "$tmp/salida")" = "PLAN vacio.tfplan" ]
comprueba "todas las llamadas: token falso aunque el entorno traiga otro" \
  [ -z "$(grep -Lx 'GOOGLE_OAUTH_ACCESS_TOKEN=falso' "$tmp"/registro/env.*)" ]
comprueba "todas las llamadas: sin TF_DATA_DIR ni TF_WORKSPACE" \
  [ -z "$(grep -lE '^TF_(DATA_DIR|WORKSPACE)=' "$tmp"/registro/env.*)" ]
comprueba "todas las llamadas: corren en la copia, no en el repo" \
  [ -z "$(grep -L "^$tmp/copias/" "$tmp"/registro/dir.*)" ]
comprueba "todas las llamadas: la copia trae el backend local" \
  [ -z "$(grep -L 'backend "local"' "$tmp"/registro/override.*)" ]
comprueba "la copia trae el módulo entero" grep -qx './vigilante/pasada.sh' "$tmp/registro/archivos.1"
comprueba "la copia se borra al salir" sin_copia
comprueba "git status queda igual" [ "$(git -C "$raiz" status --porcelain)" = "$antes" ]

corre "$script" FALLA=init
comprueba "init roto: sale distinto de cero" [ "$rc" -ne 0 ]
comprueba "init roto: no llega a plan" [ "$(llamadas)" = 1 ]
comprueba "init roto: la copia se borra" sin_copia

corre "$script" FALLA=plan
comprueba "plan roto: sale distinto de cero" [ "$rc" -ne 0 ]
comprueba "plan roto: la copia se borra" sin_copia

corre "$script" ROTO=sin_ignore
comprueba "sin ignore_changes: sale distinto de cero" [ "$rc" -ne 0 ]
comprueba "sin ignore_changes: fallan los dos cruces que se contradicen" [ "$(grep '^FAIL ' "$tmp/salida")" = \
"FAIL  sondeo con paused=true, sondeo_pausado=false: no cambia
FAIL  sondeo con paused=false, sondeo_pausado=true: no cambia" ]
comprueba "sin ignore_changes: los otros cuatro pasan" [ "$(veredictos ok)" = 4 ]
comprueba "sin ignore_changes: sale también el plan de cada caso que falla" \
  [ "$(grep -cx 'PLAN caso.tfplan' "$tmp/salida")" = 2 ]
comprueba "sin ignore_changes: la copia se borra" sin_copia

corre "$script" ROTO=sin_variable
comprueba "sin la variable: sale distinto de cero" [ "$rc" -ne 0 ]
comprueba "sin la variable: falla el nacimiento pausado" \
  [ "$(grep '^FAIL ' "$tmp/salida")" = "FAIL  sin sondeo, sin -var: nace pausado" ]

corre "$script" FALLA=caso
comprueba "plan de un caso roto: sale distinto de cero" [ "$rc" -ne 0 ]
comprueba "plan de un caso roto: los seis en FAIL" [ "$(veredictos FAIL)" = 6 ]
comprueba "plan de un caso roto: la copia se borra" sin_copia

# Un módulo donde una persona ya corrió `init` con el backend real y un plan.
mkdir -p "$tmp/modulo/.terraform/providers"
cp "$script" "$tmp/modulo/"
touch "$tmp/modulo/.terraform/terraform.tfstate" "$tmp/modulo/.terraform/environment" \
  "$tmp/modulo/.terraform/providers/proveedor" "$tmp/modulo/terraform.tfstate" \
  "$tmp/modulo/devkit.tfplan"
corre "$tmp/modulo/plan-sin-credenciales.sh"
comprueba "init previo: reusa el proveedor" \
  grep -qx './.terraform/providers/proveedor' "$tmp/registro/archivos.1"
comprueba "init previo: no copia el backend, el workspace, el estado ni el plan" \
  [ "$(grep -cE 'tfstate|environment|tfplan' "$tmp/registro/archivos.1")" = 0 ]
comprueba "init previo: el original queda intacto" [ -f "$tmp/modulo/.terraform/terraform.tfstate" ]

# Terraform mezcla estos nombres con el módulo: uno versionado cambiaría el
# backend de un `apply` real. Sin regla en `.gitignore`, a propósito.
overrides() { grep -E '(^|/)([^/]*_)?override\.tf(\.json)?$'; }
muestra='a/override.tf
backend_override.tf
a/x_override.tf.json
override.tf.json
a/main.tf
a/override.tfvars
a/nooverride.tf'
comprueba "reconoce los cuatro nombres de override y ningún otro" \
  [ "$(overrides <<<"$muestra" | wc -l)" -eq 4 ]
git -C "$raiz" ls-files | overrides >"$tmp/salida"
comprueba "el repo no versiona ningún override de Terraform" [ ! -s "$tmp/salida" ]

exit "$fallos"
