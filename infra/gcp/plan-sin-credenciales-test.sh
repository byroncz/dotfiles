#!/usr/bin/env bash
# Prueba de plan-sin-credenciales.sh sin GCP ni proveedor: `terraform` es un
# doble. Uso: bash infra/gcp/plan-sin-credenciales-test.sh
set -u
aqui="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
raiz="$(git -C "$aqui" rev-parse --show-toplevel)" || exit 1
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

# El doble deja en $REGISTRO, numerado por llamada: los argumentos, el entorno y
# los archivos que hay en el directorio de `-chdir`. FALLA=init|plan hace que
# ese subcomando salga con 1.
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

script="$aqui/plan-sin-credenciales.sh"
antes="$(git -C "$raiz" status --porcelain)"
corre "$script" GOOGLE_OAUTH_ACCESS_TOKEN=real TF_DATA_DIR=/ajeno TF_WORKSPACE=ajeno

comprueba "plan correcto: sale con 0" [ "$rc" -eq 0 ]
comprueba "llama dos veces a terraform" [ "$(llamadas)" = 2 ]
comprueba "primero init, sin escribir el lock" \
  [ "$(args 1)" = "init -no-color -input=false -lockfile=readonly" ]
comprueba "después plan, con los tres valores de relleno" [ "$(args 2)" = "plan -no-color -input=false \
-var devkit_user=dev -var devkit_version=dev -var devkit_repo=https://github.com/byroncz/dotfiles.git" ]
for n in 1 2; do
  comprueba "llamada $n: token falso aunque el entorno traiga otro" \
    grep -qx 'GOOGLE_OAUTH_ACCESS_TOKEN=falso' "$tmp/registro/env.$n"
  comprueba "llamada $n: sin TF_DATA_DIR ni TF_WORKSPACE" \
    [ "$(grep -cE '^TF_(DATA_DIR|WORKSPACE)=' "$tmp/registro/env.$n")" = 0 ]
  comprueba "llamada $n: corre en la copia, no en el repo" \
    grep -q "^$tmp/copias/" "$tmp/registro/dir.$n"
  comprueba "llamada $n: la copia trae el backend local" \
    grep -q 'backend "local"' "$tmp/registro/override.$n"
done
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
