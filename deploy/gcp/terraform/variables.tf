variable "project_id" {
  description = "Google Cloud project ID."
  type        = string
}

variable "region" {
  description = "Region for the static IP and subnet."
  type        = string
  default     = "europe-central2"
}

variable "zone" {
  description = "Zone for the VM and data disk."
  type        = string
  default     = "europe-central2-a"
}

variable "name" {
  description = "Prefix for every resource name."
  type        = string
  default     = "tagline"
}

variable "machine_type" {
  description = "Compute Engine machine type. e2-micro is the smallest; raise to e2-small/e2-medium if memory gets tight."
  type        = string
  default     = "e2-micro"
}

variable "boot_disk_size_gb" {
  type    = number
  default = 10
}

variable "data_disk_size_gb" {
  description = "Persistent disk mounted at /var/lib/tagline for SQLite databases and keys."
  type        = number
  default     = 10
}

variable "ssh_user" {
  description = "Linux user created on the VM for the SSH key below."
  type        = string
  default     = "tagline-admin"
}

variable "ssh_public_key" {
  description = "OpenSSH public key contents authorized for ssh_user."
  type        = string
}

variable "ssh_source_ranges" {
  description = "CIDRs allowed to reach SSH on port 22."
  type        = list(string)
}

variable "allow_iap_ssh" {
  description = "Also allow SSH from Google IAP (gcloud compute ssh --tunnel-through-iap), useful when the operator IP changes."
  type        = bool
  default     = true
}
