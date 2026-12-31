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
set -eu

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
"$terraform" -chdir="$copia" plan -no-color -input=false \
  -var devkit_user=dev \
  -var devkit_version=dev \
  -var devkit_repo=https://github.com/byroncz/dotfiles.git
