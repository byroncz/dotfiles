# VM de devkit en GCP (DEVKIT-456): red, subred, regla de IAP e instancia, y el
# bucket de respaldo con su cuenta de servicio (DEVKIT-479).
# Uso, acceso y desmontaje en README.md.

terraform {
  required_version = ">= 1.5"

  required_providers {
    google = {
      source  = "hashicorp/google"
      version = "~> 8.0"
    }
  }

  # Sin `bucket` a propósito: un backend no admite variables, así que se pasa en
  # `terraform init -backend-config="bucket=<project_id>-tfstate"`.
  backend "gcs" {
    prefix = "devkit-vm"
  }
}

provider "google" {
  project = var.project_id
  region  = var.region
  zone    = var.zone
}

resource "google_compute_network" "devkit" {
  name                    = var.network_name
  description             = "Red dedicada a la instancia de devkit"
  auto_create_subnetworks = false
}

resource "google_compute_subnetwork" "devkit" {
  name          = var.subnet_name
  description   = "Subred unica, en la region de la VM"
  region        = var.region
  network       = google_compute_network.devkit.id
  ip_cidr_range = var.subnet_cidr
}

# Única regla de entrada: SSH desde el rango de IAP.
resource "google_compute_firewall" "ssh_desde_iap" {
  name          = var.firewall_name
  description   = "SSH solo desde el rango de IAP"
  network       = google_compute_network.devkit.id
  direction     = "INGRESS"
  source_ranges = ["35.235.240.0/20"]
  target_tags   = [var.network_tag]

  allow {
    protocol = "tcp"
    ports    = ["22"]
  }
}

# Respaldo de las credenciales de Claude (DEVKIT-479): la VM escribe y lee un
# solo bucket. La cuenta no tiene ningún rol sobre el proyecto: su único permiso
# es el de abajo, sobre ese bucket.
resource "google_service_account" "devkit" {
  account_id   = var.service_account_id
  display_name = "VM de devkit: solo el bucket de respaldo"
}

resource "google_storage_bucket" "respaldo" {
  # El nombre lo derivan igual claude-respaldo.sh y proxy/entrypoint.sh a partir
  # del proyecto: no lo cambies sin cambiarlos.
  name                        = "${var.project_id}-devkit-respaldo"
  location                    = var.region
  uniform_bucket_level_access = true
  public_access_prevention    = "enforced"
  # `terraform destroy` lo borra con su contenido, como el resto.
  force_destroy = true

  versioning {
    enabled = true
  }

  # Cada card sobrescribe los objetos: sin esto, las versiones crecen sin fin.
  lifecycle_rule {
    condition {
      days_since_noncurrent_time = var.respaldo_dias_versiones
    }
    action {
      type = "Delete"
    }
  }
}

# `objectUser` y no `objectCreator`: sobrescribir un objeto exige poder borrarlo.
resource "google_storage_bucket_iam_member" "respaldo" {
  bucket = google_storage_bucket.respaldo.name
  role   = "roles/storage.objectUser"
  member = google_service_account.devkit.member
}

resource "google_compute_instance" "devkit" {
  name         = var.instance_name
  description  = "Instancia de devkit para desarrollar el propio template"
  machine_type = var.machine_type
  zone         = var.zone
  tags         = [var.network_tag]

  # Poner la cuenta de servicio en una VM que ya existe exige apagarla: el
  # apply la detiene, la actualiza y la vuelve a encender. Ese cambio por sí
  # solo no la recrea; cambiar var.provisioning_model sí la reemplaza y borra su
  # disco. El tamaño del disco no la reemplaza: se cambia en sitio y GCP solo
  # permite agrandarlo.
  allow_stopping_for_update = true

  # Spot cuesta menos, pero GCP puede expulsar la VM en cualquier momento. Con
  # STOP la expulsión la apaga y conserva el disco, y el vigilante la vuelve a
  # encender. Todo el bloque sale de var.provisioning_model: GCP no admite
  # reinicio automático ni migración en una VM Spot.
  scheduling {
    provisioning_model          = var.provisioning_model
    preemptible                 = var.provisioning_model == "SPOT"
    automatic_restart           = var.provisioning_model != "SPOT"
    on_host_maintenance         = var.provisioning_model == "SPOT" ? "TERMINATE" : "MIGRATE"
    instance_termination_action = var.provisioning_model == "SPOT" ? "STOP" : null

    # 120 segundos de aviso antes de la expulsión; sin el bloque, el aviso es 0.
    # Nada en la VM reacciona todavía al aviso: lo que protege el trabajo es que
    # STOP conserva el disco.
    dynamic "preemption_notice_duration" {
      for_each = var.provisioning_model == "SPOT" ? [120] : []
      content {
        seconds = preemption_notice_duration.value
      }
    }
  }

  service_account {
    email = google_service_account.devkit.email
    # Segundo límite, además del rol: el token de la VM solo sirve para Storage.
    scopes = ["https://www.googleapis.com/auth/devstorage.read_write"]
  }

  # Levanta devkit en cada arranque (startup.sh) e instala el apagado
  # automático (apagado.sh). Se usa la clave de metadatos
  # y no `metadata_startup_script`: con ese atributo, el proveedor recrea la VM
  # (y borra su disco) al agregarlo o cambiarlo.
  metadata = {
    startup-script = join("\n", [
      "#!/bin/bash",
      "DEVKIT_USER='${var.devkit_user}'",
      "DEVKIT_PROJECT='${var.devkit_project}'",
      "DEVKIT_VERSION='${var.devkit_version}'",
      "DEVKIT_REPO='${var.devkit_repo}'",
      "DEVKIT_APAGADO_B64='${filebase64("${path.module}/apagado.sh")}'",
      file("${path.module}/startup.sh"),
    ])
  }

  boot_disk {
    initialize_params {
      image = var.boot_image
      size  = var.boot_disk_size_gb
      # C4A solo admite Hyperdisk; con Persistent Disk el apply falla.
      type = var.boot_disk_type
    }
  }

  network_interface {
    subnetwork = google_compute_subnetwork.devkit.id

    # IP externa efímera, solo para salida (más barata que Cloud NAT). La
    # entrada la limita la regla de firewall.
    access_config {}
  }
}
