# La pasada del vigilante en GCP (DEVKIT-565): un job de Cloud Run que corre
# `vigilante/pasada.sh`, con su imagen y su identidad. El `apply` construye la
# imagen: no queda nada que desplegar a mano. Los valores de los dos secretos no
# pasan por Terraform; sin ellos, cada ejecución del job falla.

locals {
  region_run    = coalesce(var.region_run, var.region)
  region_sondeo = coalesce(var.region_sondeo, local.region_run)

  # La etiqueta sale del nombre y el contenido de cada archivo del contexto: un
  # cambio en `vigilante/` es una imagen nueva, y por eso otra construcción.
  vigilante_hash = sha1(join("\n", [
    for archivo in fileset("${path.module}/vigilante", "**") :
    "${archivo} ${filesha1("${path.module}/vigilante/${archivo}")}"
  ]))
  imagen_vigilante = "${google_artifact_registry_repository.vigilante.location}-docker.pkg.dev/${var.project_id}/${google_artifact_registry_repository.vigilante.repository_id}/vigilante:${local.vigilante_hash}"
}

# `disable_on_destroy = false`: un `destroy` no apaga APIs que puede usar el
# resto del proyecto.
resource "google_project_service" "vigilante" {
  for_each = toset([
    "artifactregistry.googleapis.com",
    "cloudbuild.googleapis.com",
    "cloudscheduler.googleapis.com",
    "run.googleapis.com",
    "secretmanager.googleapis.com",
  ])

  service            = each.value
  disable_on_destroy = false
}

# Imagen ----------------------------------------------------------------------

resource "google_artifact_registry_repository" "vigilante" {
  repository_id = "devkit-vigilante"
  description   = "Imagen del vigilante de la VM de devkit"
  location      = local.region_run
  format        = "DOCKER"

  # Cada cambio en `vigilante/` es una imagen nueva y el almacenamiento se
  # paga: quedan las 3 más recientes, para poder volver atrás. KEEP gana sobre
  # DELETE; sin la primera regla, KEEP sola no borra nada.
  cleanup_policy_dry_run = false

  cleanup_policies {
    id     = "borrar-las-demas"
    action = "DELETE"
    condition {
      tag_state = "ANY"
    }
  }

  cleanup_policies {
    id     = "conservar-las-3-ultimas"
    action = "KEEP"
    most_recent_versions {
      keep_count = 3
    }
  }

  depends_on = [google_project_service.vigilante]
}

# Cuenta solo para construir. Sin ella, Cloud Build usa una cuenta por defecto
# que, según cuándo se creó el proyecto, no tiene ningún rol (y el `apply`
# fallaría) o tiene Editor sobre todo el proyecto.
resource "google_service_account" "construccion" {
  account_id   = "devkit-construccion"
  display_name = "devkit: construir la imagen del vigilante"
}

# El código que sube `gcloud` y los logs de la construcción.
resource "google_storage_bucket" "construccion" {
  name                        = "${var.project_id}-devkit-construccion"
  location                    = local.region_run
  uniform_bucket_level_access = true
  public_access_prevention    = "enforced"
  force_destroy               = true

  lifecycle_rule {
    condition {
      age = 30
    }
    action {
      type = "Delete"
    }
  }
}

# Cloud Build pide `storage.admin` sobre un bucket de logs propio.
resource "google_storage_bucket_iam_member" "construccion" {
  bucket = google_storage_bucket.construccion.name
  role   = "roles/storage.admin"
  member = google_service_account.construccion.member
}

resource "google_artifact_registry_repository_iam_member" "construccion" {
  location   = google_artifact_registry_repository.vigilante.location
  repository = google_artifact_registry_repository.vigilante.name
  role       = "roles/artifactregistry.writer"
  member     = google_service_account.construccion.member
}

# El proveedor de Google no construye imágenes: lo hace `gcloud`, que en Cloud
# Shell ya está autenticado. `output` es la imagen, y quien la usa espera a que
# exista.
resource "terraform_data" "imagen_vigilante" {
  input            = local.imagen_vigilante
  triggers_replace = local.imagen_vigilante

  # Los reintentos cubren el primer `apply`: una API o un rol recién dados
  # tardan unos minutos en valer.
  provisioner "local-exec" {
    interpreter = ["bash", "-c"]
    working_dir = "${path.module}/vigilante"
    command     = <<-EOT
      for intento in 1 2 3 4; do
        gcloud builds submit . --project="$PROYECTO" --tag="$IMAGEN" \
          --service-account="$CUENTA" --timeout=20m \
          --gcs-source-staging-dir="gs://$BUCKET/fuente" \
          --gcs-log-dir="gs://$BUCKET/log" && exit 0
        [ "$intento" = 4 ] || sleep 60
      done
      exit 1
    EOT
    environment = {
      PROYECTO = var.project_id
      IMAGEN   = self.input
      CUENTA   = google_service_account.construccion.name
      BUCKET   = google_storage_bucket.construccion.name
    }
  }

  depends_on = [
    google_project_service.vigilante,
    google_storage_bucket_iam_member.construccion,
    google_artifact_registry_repository_iam_member.construccion,
  ]
}

# Identidad -------------------------------------------------------------------

# Sin llaves: el job toma su identidad del servidor de metadatos.
resource "google_service_account" "pasada" {
  account_id   = "devkit-pasada"
  display_name = "devkit: la pasada del vigilante"
}

# Los mismos dos roles que el workflow de GitHub (ver encender.tf).
resource "google_compute_instance_iam_member" "pasada_arrancar_vm" {
  zone          = google_compute_instance.devkit.zone
  instance_name = google_compute_instance.devkit.name
  role          = google_project_iam_custom_role.arrancar_vm.name
  member        = google_service_account.pasada.member

  # El permiso se borra con la instancia (ver `arrancar_vm` en encender.tf).
  lifecycle {
    replace_triggered_by = [google_compute_instance.devkit.instance_id]
  }
}

resource "google_project_iam_member" "pasada_ver_operaciones" {
  project = var.project_id
  role    = google_project_iam_custom_role.ver_operaciones.name
  member  = google_service_account.pasada.member
}

# Secretos --------------------------------------------------------------------

# Sin versión a propósito: el valor se carga fuera de Terraform y así no queda
# ni en el repositorio ni en el estado.
resource "google_secret_manager_secret" "pasada" {
  for_each = {
    notion = "devkit-notion-token"
    github = "devkit-github-token"
  }

  secret_id = each.value

  replication {
    auto {}
  }

  depends_on = [google_project_service.vigilante]
}

resource "google_secret_manager_secret_iam_member" "pasada" {
  for_each = google_secret_manager_secret.pasada

  secret_id = each.value.id
  role      = "roles/secretmanager.secretAccessor"
  member    = google_service_account.pasada.member
}

# Job -------------------------------------------------------------------------

resource "google_cloud_run_v2_job" "pasada" {
  name     = "devkit-pasada"
  location = local.region_run
  # Sin esto, `terraform destroy` falla.
  deletion_protection = false

  template {
    template {
      service_account = google_service_account.pasada.email
      # El mismo límite que el workflow de GitHub: 15 minutos.
      timeout = "900s"
      # Sin reintentos: cada uno se factura como otra ejecución, y la pasada
      # siguiente la lanza el sondeo (abajo) o, si está pausado, un merge.
      max_retries = 0

      containers {
        image   = terraform_data.imagen_vigilante.output
        command = ["bash"]
        args    = ["/opt/vigilante/pasada.sh"]

        # El clon va a /tmp, que en Cloud Run ocupa memoria.
        resources {
          limits = {
            cpu    = "1"
            memory = "1Gi"
          }
        }

        # El entorno que pide la cabecera de pasada.sh.
        dynamic "env" {
          for_each = {
            DEVKIT_PASADA_REPO           = var.devkit_repo
            DEVKIT_PASADA_RAMA           = "main"
            DEVKIT_PASADA_SECRETO_NOTION = google_secret_manager_secret.pasada["notion"].secret_id
            DEVKIT_PASADA_SECRETO_GITHUB = google_secret_manager_secret.pasada["github"].secret_id
            DEVKIT_WATCH_BOT             = var.watch_bot
            DEVKIT_GCP_PROJECT           = var.project_id
            DEVKIT_GCP_ZONE              = google_compute_instance.devkit.zone
            DEVKIT_GCP_INSTANCE          = google_compute_instance.devkit.name
          }
          content {
            name  = env.key
            value = env.value
          }
        }
      }
    }
  }

  depends_on = [
    google_project_service.vigilante,
    google_secret_manager_secret_iam_member.pasada,
  ]
}

# Sondeo ----------------------------------------------------------------------

# Cloud Scheduler lanza la pasada: nada queda expuesto a internet. Esta cuenta
# solo sirve para eso: su único permiso es lanzar el job, dado sobre el job y no
# sobre el proyecto.
resource "google_service_account" "sondeo" {
  account_id   = "devkit-sondeo"
  display_name = "devkit: lanzar la pasada del vigilante"
}

resource "google_cloud_run_v2_job_iam_member" "sondeo_lanzar" {
  name     = google_cloud_run_v2_job.pasada.name
  location = google_cloud_run_v2_job.pasada.location
  role     = "roles/run.invoker"
  member   = google_service_account.sondeo.member

  # El permiso se borra con el job: si se recrea, se vuelve a dar (ver
  # `arrancar_vm` en encender.tf).
  lifecycle {
    replace_triggered_by = [google_cloud_run_v2_job.pasada.uid]
  }
}

# OJO: este job puede estar pausado fuera de Terraform (en devkit-dcz lo está a
# propósito, DEVKIT-548), así que leer este archivo no dice si corre. Terraform
# solo decide cómo nace (`sondeo_pausado`, en variables.tf); después la pausa se
# cambia con `gcloud` y un `apply` la deja como esté. Cómo comprobarlo, pausarlo
# y reanudarlo: README.md, «Pausar y reanudar el sondeo».
resource "google_cloud_scheduler_job" "sondeo" {
  name        = "devkit-sondeo"
  description = "devkit: lanza la pasada del vigilante"
  region      = local.region_sondeo
  schedule    = var.cron_sondeo
  paused      = var.sondeo_pausado

  # Las dos líneas van juntas: sin `paused`, el proveedor reanuda un sondeo
  # pausado; sin `ignore_changes`, un `apply` deshace lo hecho con `gcloud`.
  lifecycle {
    ignore_changes = [paused]
  }

  # Sin reintentos, por lo mismo que el job: la siguiente llega sola.
  retry_config {
    retry_count = 0
  }

  # `attempt_deadline` queda en su valor por defecto (3 minutos): `:run`
  # responde cuando la ejecución queda creada, no cuando termina, así que no
  # depende de lo que dure la pasada. Por lo mismo, el sondeo solo sabe si GCP
  # aceptó el lanzamiento; si la pasada falla después, se ve en el job.
  http_target {
    http_method = "POST"
    uri         = "https://run.googleapis.com/v2/projects/${var.project_id}/locations/${google_cloud_run_v2_job.pasada.location}/jobs/${google_cloud_run_v2_job.pasada.name}:run"

    # OAuth y no OIDC: el destino es una API de Google.
    oauth_token {
      service_account_email = google_service_account.sondeo.email
    }
  }

  # El permiso primero, para que el primer disparo no sea rechazado.
  depends_on = [
    google_project_service.vigilante,
    google_cloud_run_v2_job_iam_member.sondeo_lanzar,
  ]
}
