variable "project_id" {
  description = "Proyecto de GCP donde vive la VM. Ya debe existir y tener facturación."
  type        = string
  default     = "devkit-dcz"
}

variable "region" {
  description = "Región de la subred."
  type        = string
  default     = "northamerica-south1"
}

variable "zone" {
  description = "Zona de la VM. Debe pertenecer a la región y ofrecer el tipo de máquina."
  type        = string
  default     = "northamerica-south1-a"
}

variable "network_name" {
  description = "Nombre de la red VPC."
  type        = string
  default     = "devkit"
}

variable "subnet_name" {
  description = "Nombre de la subred."
  type        = string
  default     = "devkit"
}

variable "subnet_cidr" {
  description = "Rango IP interno de la subred."
  type        = string
  default     = "10.10.0.0/24"
}

variable "firewall_name" {
  description = "Nombre de la regla que permite SSH desde IAP."
  type        = string
  default     = "allow-ssh-from-iap"
}

variable "network_tag" {
  description = "Etiqueta de red que une la VM con la regla de firewall."
  type        = string
  default     = "devkit"
}

variable "instance_name" {
  description = "Nombre de la VM."
  type        = string
  default     = "devkit"
}

variable "machine_type" {
  description = "Tipo de máquina. c4a-* es ARM64."
  type        = string
  default     = "c4a-standard-2"
}

variable "provisioning_model" {
  description = "Modelo de aprovisionamiento de la VM: SPOT (más barata, GCP puede expulsarla) o STANDARD."
  type        = string
  default     = "SPOT"

  validation {
    condition     = contains(["SPOT", "STANDARD"], var.provisioning_model)
    error_message = "provisioning_model debe ser SPOT o STANDARD."
  }
}

variable "boot_image" {
  description = "Imagen de arranque. Debe ser ARM64 si la máquina lo es."
  type        = string
  default     = "projects/debian-cloud/global/images/family/debian-13-arm64"
}

variable "boot_disk_size_gb" {
  description = "Tamaño del disco de arranque, en GB."
  type        = number
  default     = 15
}

variable "boot_disk_type" {
  description = "Tipo del disco de arranque."
  type        = string
  default     = "hyperdisk-balanced"
}

variable "devkit_user" {
  description = "Usuario de la VM dueño de ~/.devkit (`id -un` dentro de la VM). Sin valor por defecto: depende de la cuenta que instaló devkit."
  type        = string

  validation {
    condition     = can(regex("^[a-z_][a-z0-9_.-]*$", var.devkit_user))
    error_message = "devkit_user debe ser un nombre de usuario de Linux."
  }
}

variable "devkit_project" {
  description = "Proyecto devkit que el arranque de la VM levanta (ver `devkit ls`)."
  type        = string
  default     = "devkit"

  validation {
    condition     = can(regex("^[A-Za-z0-9_-]+$", var.devkit_project))
    error_message = "devkit_project solo admite letras, números, guion y guion bajo."
  }
}

variable "devkit_version" {
  description = "Versión del devkit de la VM: X.Y.Z o `dev`. Sin valor por defecto: cada despliegue declara la suya."
  type        = string

  validation {
    condition     = can(regex("^([0-9]+\\.[0-9]+\\.[0-9]+|dev)$", var.devkit_version))
    error_message = "devkit_version debe ser X.Y.Z o dev."
  }
}

variable "devkit_repo" {
  description = "URL https del repositorio que clona el proyecto. Sin valor por defecto: el del template sería el equivocado en otro proyecto."
  type        = string

  validation {
    condition     = can(regex("^https://[^\\s'\"]+$", var.devkit_repo))
    error_message = "devkit_repo debe ser una URL https:// sin espacios ni comillas."
  }
}

variable "service_account_id" {
  description = "Nombre corto de la cuenta de servicio de la VM."
  type        = string
  default     = "devkit-vm"
}

variable "respaldo_dias_versiones" {
  description = "Días que se conserva una versión vieja de las credenciales respaldadas."
  type        = number
  default     = 30
}

variable "github_repository" {
  description = "Único repositorio de GitHub que puede encender la VM, como dueño/nombre."
  type        = string
  default     = "byroncz/dotfiles"

  validation {
    condition     = can(regex("^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$", var.github_repository))
    error_message = "github_repository debe tener la forma dueño/nombre."
  }
}

variable "github_repository_id" {
  description = "Id numérico de ese repositorio (`gh api repos/<dueño>/<nombre> --jq .id`)."
  type        = string
  default     = "1299973545"

  validation {
    condition     = can(regex("^[0-9]+$", var.github_repository_id))
    error_message = "github_repository_id es un número."
  }
}

variable "wif_pool_id" {
  description = "Nombre corto del pool de identidad federada."
  type        = string
  default     = "devkit-github"
}

variable "region_run" {
  description = "Región de Cloud Run y de Artifact Registry. Sin valor, la de `region`; cámbiala si Cloud Run no está disponible allí."
  type        = string
  default     = null
}

# `us-south1` (Dallas) y no la de `region` (DEVKIT-603): Cloud Scheduler no existe
# en northamerica-south1 (`gcloud scheduler locations list`, 2026-12-31). Con la
# herencia de Cloud Run, los valores de este archivo, que describen devkit-dcz, no
# se podían aplicar: un despliegue nuevo fallaba al crear el sondeo y, como cambiar
# la región de un sondeo lo reemplaza, un `apply` sin `-var` sobre devkit-dcz proponía
# borrar el sondeo de us-south1 y crear otro donde no se puede.
# En contra: sorprende que no siga a la región del proyecto, y quien despliegue en
# una región con Cloud Scheduler lo tendrá en Dallas si no pasa la suya. Se acepta:
# el `plan` muestra la región y el sondeo llama al job por su URL completa, así que
# funciona desde otra región; con el valor anterior, el despliegue fallaba.
variable "region_sondeo" {
  description = "Región de Cloud Scheduler. Por defecto `us-south1`, no la de `region`: Cloud Scheduler no existe en northamerica-south1. Cambiarla reemplaza el sondeo. Vacía, la de Cloud Run."
  type        = string
  default     = "us-south1"
}

variable "cron_sondeo" {
  description = "Cada cuánto Cloud Scheduler lanza la pasada, en formato cron, mientras el job no esté pausado (ver README)."
  type        = string
  default     = "*/10 * * * *"
}

# `true` porque los valores de este archivo describen devkit-dcz, donde el sondeo
# está pausado por decisión (DEVKIT-548). Solo decide cómo nace: pasada.tf ignora
# después los cambios de `paused`. Un reemplazo (por ejemplo, al cambiar
# `region_sondeo`) crea un sondeo nuevo, que vuelve a nacer con este valor.
variable "sondeo_pausado" {
  description = "Si un sondeo nuevo nace pausado. No cambia uno que ya existe: eso se hace con `gcloud`."
  type        = bool
  default     = true
  # Un nulo equivale a no declarar `paused`, y el proveedor reanudaría el sondeo.
  nullable = false
}

variable "watch_bot" {
  description = "Login de GitHub de la cuenta máquina, dueña del token de GitHub de la pasada. Con otro, sus comentarios en los PRs contarían como humanos."
  type        = string
  default     = "byroncz-bot"

  validation {
    condition     = can(regex("^[A-Za-z0-9-]+$", var.watch_bot))
    error_message = "watch_bot debe ser un login de GitHub."
  }
}
