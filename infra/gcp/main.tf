# VM de devkit en GCP (DEVKIT-456): red, subred, regla de IAP e instancia.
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

# Sin bloque `service_account`: la VM nace sin cuenta de servicio.
resource "google_compute_instance" "devkit" {
  name         = var.instance_name
  description  = "Instancia de devkit para desarrollar el propio template"
  machine_type = var.machine_type
  zone         = var.zone
  tags         = [var.network_tag]

  # Levanta devkit en cada arranque (startup.sh). Se usa la clave de metadatos
  # y no `metadata_startup_script`: con ese atributo, el proveedor recrea la VM
  # (y borra su disco) al agregarlo o cambiarlo.
  metadata = {
    startup-script = join("\n", [
      "#!/bin/bash",
      "DEVKIT_USER='${var.devkit_user}'",
      "DEVKIT_PROJECT='${var.devkit_project}'",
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
