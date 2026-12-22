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

variable "boot_image" {
  description = "Imagen de arranque. Debe ser ARM64 si la máquina lo es."
  type        = string
  default     = "projects/debian-cloud/global/images/family/debian-13-arm64"
}

variable "boot_disk_size_gb" {
  description = "Tamaño del disco de arranque, en GB."
  type        = number
  default     = 50
}

variable "boot_disk_type" {
  description = "Tipo del disco de arranque."
  type        = string
  default     = "hyperdisk-balanced"
}
