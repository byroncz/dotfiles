# La puerta del vigilante en GCP (DEVKIT-566): un servicio de Cloud Run que
# recibe los avisos de GitHub y de Notion y ejecuta el job de la pasada. Usa la
# imagen de pasada.tf y su propia identidad. Los valores de los dos secretos de
# firma no pasan por Terraform.

# Identidad -------------------------------------------------------------------

# El servicio atiende peticiones de cualquiera: su cuenta solo lee sus dos
# firmas, guarda la de Notion y ejecuta el job. No toca la VM ni los tokens de
# la pasada.
resource "google_service_account" "puerta" {
  account_id   = "devkit-puerta"
  display_name = "devkit: la puerta del vigilante"
}

# Secretos --------------------------------------------------------------------

# Las claves con las que GitHub y Notion firman sus avisos. Sin versión a
# propósito: la de GitHub se carga fuera de Terraform y la de Notion la guarda
# la propia puerta al recibir el alta de la suscripción.
resource "google_secret_manager_secret" "puerta" {
  for_each = {
    github = "devkit-github-webhook"
    notion = "devkit-notion-webhook"
  }

  secret_id = each.value

  replication {
    auto {}
  }

  depends_on = [google_project_service.vigilante]
}

resource "google_secret_manager_secret_iam_member" "puerta_leer" {
  for_each = google_secret_manager_secret.puerta

  secret_id = each.value.id
  role      = "roles/secretmanager.secretAccessor"
  member    = google_service_account.puerta.member
}

resource "google_secret_manager_secret_iam_member" "puerta_guardar_notion" {
  secret_id = google_secret_manager_secret.puerta["notion"].id
  role      = "roles/secretmanager.secretVersionAdder"
  member    = google_service_account.puerta.member
}

# `secretAccessor` lee el valor pero no el estado de una versión. La puerta lo
# consulta para aceptar un token nuevo solo si el guardado está destruido.
resource "google_project_iam_custom_role" "estado_version" {
  role_id     = "devkitEstadoVersion"
  title       = "devkit: consultar el estado de una versión de secreto"
  permissions = ["secretmanager.versions.get"]
}

resource "google_secret_manager_secret_iam_member" "puerta_estado_notion" {
  secret_id = google_secret_manager_secret.puerta["notion"].id
  role      = google_project_iam_custom_role.estado_version.name
  member    = google_service_account.puerta.member
}

# Lanzar la pasada ------------------------------------------------------------

# Un rol propio con un solo permiso, dado sobre el job y no sobre el proyecto.
resource "google_project_iam_custom_role" "lanzar_pasada" {
  role_id     = "devkitLanzarPasada"
  title       = "devkit: ejecutar el job de la pasada"
  permissions = ["run.jobs.run"]
}

resource "google_cloud_run_v2_job_iam_member" "puerta_lanzar" {
  name     = google_cloud_run_v2_job.pasada.name
  location = google_cloud_run_v2_job.pasada.location
  role     = google_project_iam_custom_role.lanzar_pasada.name
  member   = google_service_account.puerta.member

  # El permiso se borra con el job: si se recrea, se vuelve a dar (ver
  # `arrancar_vm` en encender.tf).
  lifecycle {
    replace_triggered_by = [google_cloud_run_v2_job.pasada.uid]
  }
}

# Servicio --------------------------------------------------------------------

resource "google_cloud_run_v2_service" "puerta" {
  name     = "devkit-puerta"
  location = local.region_run
  # Sin esto, `terraform destroy` falla.
  deletion_protection = false
  ingress             = "INGRESS_TRAFFIC_ALL"

  # Pública a propósito: Notion y GitHub solo saben llamar a una URL y no pueden
  # presentar una credencial de Google. La protege la firma de cada aviso, que
  # puerta.sh comprueba antes de lanzar nada. La única petición sin firma que
  # escribe es el alta de Notion, y solo mientras no hay un token vigente. Se
  # apaga la comprobación de IAM en vez de dar `run.invoker` a `allUsers`, que
  # una política de la organización puede prohibir.
  invoker_iam_disabled = true

  template {
    service_account = google_service_account.puerta.email
    # puerta.sh hace hasta cuatro llamadas de 3 segundos como máximo.
    timeout = "30s"

    # Cualquiera puede llamar: el tope acota el gasto. El cuerpo se guarda en
    # /tmp, que ocupa memoria; con hasta 26 MB por aviso, pocos a la vez.
    max_instance_request_concurrency = 4

    scaling {
      max_instance_count = 2
    }

    containers {
      image   = terraform_data.imagen_vigilante.output
      command = ["lighttpd"]
      args    = ["-D", "-f", "/opt/vigilante/lighttpd.conf"]

      resources {
        limits = {
          cpu    = "1"
          memory = "512Mi"
        }
        # CPU solo durante la petición. Con un bloque `resources`, omitirlo
        # deja la CPU siempre asignada, que se factura aunque no haya avisos.
        cpu_idle = true
      }

      # El entorno que pide la cabecera de puerta.sh.
      dynamic "env" {
        for_each = {
          DEVKIT_GCP_PROJECT             = var.project_id
          DEVKIT_GCP_REGION              = google_cloud_run_v2_job.pasada.location
          DEVKIT_PUERTA_JOB              = google_cloud_run_v2_job.pasada.name
          DEVKIT_PUERTA_SECRETO_GITHUB   = google_secret_manager_secret.puerta["github"].secret_id
          DEVKIT_PUERTA_SECRETO_NOTION   = google_secret_manager_secret.puerta["notion"].secret_id
          DEVKIT_PUERTA_PROPIEDAD_ESTADO = var.notion_propiedad_estado
        }
        content {
          name  = env.key
          value = env.value
        }
      }
    }
  }

  depends_on = [
    google_project_service.vigilante,
    google_secret_manager_secret_iam_member.puerta_leer,
    google_secret_manager_secret_iam_member.puerta_guardar_notion,
    google_secret_manager_secret_iam_member.puerta_estado_notion,
    google_cloud_run_v2_job_iam_member.puerta_lanzar,
  ]
}

# No es un secreto: es la dirección que se pega en Notion y en el webhook de
# GitHub.
output "puerta_url" {
  description = "URL de la puerta, para la suscripción de Notion y el webhook de GitHub."
  value       = google_cloud_run_v2_service.puerta.uri
}
