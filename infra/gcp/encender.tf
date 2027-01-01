# Encender la VM desde GitHub (DEVKIT-475): la Action
# `.github/workflows/encender-vm.yml` corre `vigilante.sh`, que decide si
# enciende, en cada push a `main` y a mano (DEVKIT-535). Su cron no se cumple:
# no se cuenta con él (ver README.md). Entra con Workload Identity Federation,
# sin llaves. GitHub firma un token OIDC por ejecución y GCP lo cambia por uno
# de acceso de corta vida. No hay cuenta de servicio intermedia: el rol se da
# directo a la identidad federada.

resource "google_iam_workload_identity_pool" "github" {
  workload_identity_pool_id = var.wif_pool_id
  display_name              = "GitHub Actions de devkit"
  description               = "Identidades de GitHub que pueden encender la VM"
}

resource "google_iam_workload_identity_pool_provider" "github" {
  workload_identity_pool_id          = google_iam_workload_identity_pool.github.workload_identity_pool_id
  workload_identity_pool_provider_id = "github"
  display_name                       = "GitHub OIDC"

  attribute_mapping = {
    "google.subject"       = "assertion.sub"
    "attribute.repository" = "assertion.repository"
  }

  # Quién puede cambiar un token de GitHub por uno de GCP. El emisor es el mismo
  # para todo GitHub: sin esta condición, cualquier repositorio entraría.
  # `repository_id` además del nombre, porque el nombre se puede reclamar si el
  # repo se renombra o se borra. `workflow_ref` limita a ese único workflow y en
  # su versión de `main`: una rama cualquiera no consigue token.
  attribute_condition = join(" && ", [
    "assertion.repository == '${var.github_repository}'",
    "assertion.repository_id == '${var.github_repository_id}'",
    "assertion.workflow_ref == '${var.github_repository}/.github/workflows/encender-vm.yml@refs/heads/main'",
  ])

  oidc {
    issuer_uri = "https://token.actions.githubusercontent.com"
  }
}

locals {
  github_principal = "principalSet://iam.googleapis.com/${google_iam_workload_identity_pool.github.name}/attribute.repository/${var.github_repository}"
}

# Arrancar y consultar, sobre esta instancia y ninguna otra.
resource "google_project_iam_custom_role" "arrancar_vm" {
  role_id     = "devkitArrancarVm"
  title       = "devkit: arrancar la VM"
  permissions = ["compute.instances.get", "compute.instances.start"]
}

resource "google_compute_instance_iam_member" "arrancar_vm" {
  zone          = google_compute_instance.devkit.zone
  instance_name = google_compute_instance.devkit.name
  role          = google_project_iam_custom_role.arrancar_vm.name
  member        = local.github_principal

  # El permiso es una política de IAM de la instancia y se borra con ella. Al
  # recrear la VM, `zone` e `instance_name` no cambian, así que Terraform no lo
  # tocaría y el vigilante quedaría sin permiso hasta un segundo apply.
  # `instance_id` solo cambia cuando la instancia se reemplaza: un cambio en
  # sitio (por ejemplo de startup.sh) no recrea el permiso.
  lifecycle {
    replace_triggered_by = [google_compute_instance.devkit.instance_id]
  }
}

# `gcloud` espera a que la operación de arranque termine, y las operaciones no
# cuelgan de la instancia: este permiso solo se puede dar en el proyecto. Es de
# lectura, y sin él un arranque fallido (zona sin capacidad) pasaría por bueno.
resource "google_project_iam_custom_role" "ver_operaciones" {
  role_id     = "devkitVerOperaciones"
  title       = "devkit: leer operaciones de zona"
  permissions = ["compute.zoneOperations.get"]
}

resource "google_project_iam_member" "ver_operaciones" {
  project = var.project_id
  role    = google_project_iam_custom_role.ver_operaciones.name
  member  = local.github_principal
}

# No es un secreto: es el nombre del proveedor, y va en una variable del repo.
output "wif_provider" {
  description = "Valor de la variable de GitHub GCP_WIF_PROVIDER."
  value       = google_iam_workload_identity_pool_provider.github.name
}
