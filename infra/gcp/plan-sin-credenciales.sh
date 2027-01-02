#!/usr/bin/env bash
# `terraform plan` de este módulo sin credenciales de GCP (DEVKIT-596). Lo corre
# el job `linters` en cada PR; también lo puede correr una persona.
# Uso: bash infra/gcp/plan-sin-credenciales.sh
#      TERRAFORM=/ruta/terraform bash infra/gcp/plan-sin-credenciales.sh
#
# Planifica una copia temporal del módulo con un backend local vacío: no hay
# estado que refrescar y el proveedor no llama a la API. Por eso el plan lista
# todo como nuevo; no es lo que haría un `apply` sobre la infraestructura real.
# El override del backend vive solo en la copia: en el repo haría que un `apply`
# real usara un estado local. Nunca hace `apply`.
#
# Después del plan comprueba, con seis casos más, que un sondeo nuevo nace según
# `sondeo_pausado` y que Terraform no cambia la pausa de uno que ya existe. Sale
# distinto de cero si alguno no se cumple. Necesita `jq`.
set -euo pipefail

terraform="${TERRAFORM:-terraform}"
origen="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
copia="$(mktemp -d)"
trap 'rm -rf "$copia"' EXIT

cp -R "$origen/." "$copia/"
# Lo que un `init` o un `plan` a mano dejan junto al módulo: con el registro del
# backend `gcs` o con un estado, el plan pediría credenciales reales. El
# proveedor ya descargado (`.terraform/providers`) sí se reusa.
rm -rf "$copia/.terraform/terraform.tfstate" "$copia/.terraform/environment" \
  "$copia"/terraform.tfstate* "$copia"/*.tfplan
printf 'terraform {\n  backend "local" {}\n}\n' >"$copia/backend_override.tf"

# Estas dos sacarían a terraform de la copia.
unset TF_DATA_DIR TF_WORKSPACE
# Sin un token el proveedor no se configura. Pisa el que traiga el entorno.
export GOOGLE_OAUTH_ACCESS_TOKEN=falso

"$terraform" -chdir="$copia" init -no-color -input=false -lockfile=readonly
# Las variables sin valor por defecto, con valores de relleno.
planifica() {
  "$terraform" -chdir="$copia" plan -no-color -input=false \
    -var devkit_user=dev \
    -var devkit_version=dev \
    -var devkit_repo=https://github.com/byroncz/dotfiles.git "$@"
}
planifica -out=vacio.tfplan

# La pausa del sondeo (DEVKIT-651): Terraform decide cómo nace y después no la
# toca. Cada caso es otro plan, sobre un estado vacío o sobre uno simulado con
# el sondeo ya creado. Su salida solo se imprime si falla, y los veredictos van
# juntos al final: el revisor lee las últimas líneas del log.
veredictos=
fallos=0

# caso <acción> <paused antes> <paused después> <nombre> [argumentos del plan]...
caso() {
  local accion="$1" antes="$2" despues="$3" nombre="$4"
  shift 4
  if planifica -refresh=false -out=caso.tfplan "$@" >"$copia/caso.log" 2>&1 &&
    "$terraform" -chdir="$copia" show -json caso.tfplan |
    jq -e --arg accion "$accion" --argjson antes "$antes" --argjson despues "$despues" '
      [.resource_changes[] | select(.address == "google_cloud_scheduler_job.sondeo").change]
      | length == 1 and (.[0] | .actions == [$accion]
        and .before.paused == $antes and .after.paused == $despues)' >/dev/null; then
    veredictos="${veredictos}ok    $nombre"$'\n'
  else
    printf '\nPlan del caso que falló: %s\n' "$nombre"
    cat "$copia/caso.log"
    veredictos="${veredictos}FAIL  $nombre"$'\n'
    fallos=1
  fi
}

# con_sondeo <true|false>: escribe el estado como si el sondeo del primer plan ya
# existiera, pausado o activo.
con_sondeo() {
  "$terraform" -chdir="$copia" show -json vacio.tfplan | jq --argjson pausado "$1" '
    (.planned_values.root_module.resources[]
      | select(.address == "google_cloud_scheduler_job.sondeo")) as $r
    | {version: 4, terraform_version: .terraform_version, serial: 1,
       lineage: "11111111-2222-3333-4444-555555555555", outputs: {},
       resources: [{mode: "managed", type: $r.type, name: $r.name,
         provider: "provider[\"registry.terraform.io/hashicorp/google\"]",
         instances: [{schema_version: $r.schema_version, sensitive_attributes: [],
           attributes: ($r.values + {id: "simulado", paused: $pausado,
             state: (if $pausado then "PAUSED" else "ENABLED" end)})}]}],
       check_results: null}' >"$copia/terraform.tfstate"
}

caso create null true "sin sondeo, sin -var: nace pausado"
caso create null false "sin sondeo, sondeo_pausado=false: nace activo" \
  -var sondeo_pausado=false
for estado in true false; do
  con_sondeo "$estado"
  for variable in true false; do
    caso no-op "$estado" "$estado" \
      "sondeo con paused=$estado, sondeo_pausado=$variable: no cambia" \
      -var "sondeo_pausado=$variable"
  done
done

printf '\nLa pausa del sondeo:\n%s' "$veredictos"
exit "$fallos"
