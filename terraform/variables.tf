# Fill in terraform.tfvars

variable "tenancy_ocid" {
  description = "The \"tenancy\" line that the Oracle console shows for the API key."
  type        = string
}

variable "user_ocid" {
  description = "The \"user\" line."
  type        = string
}

variable "fingerprint" {
  description = "The \"fingerprint\" line."
  type        = string
}

variable "region" {
  description = "The \"region\" line. It must be the home region."
  type        = string
}

variable "tailscale_auth_key" {
  description = "Tailscale auth key. No tag, because Taildrop does not work with tagged devices."
  type        = string
  sensitive   = true
}

# The defaults fit, change them only if needed

variable "availability_domain_number" {
  description = "Which availability domain of the region, from 1. Try another one when there is no capacity."
  type        = number
  default     = 1
}

variable "ocpus" {
  type    = number
  default = 1
}

variable "memory_gb" {
  type    = number
  default = 6
}

variable "boot_volume_gb" {
  type    = number
  default = 100
}

variable "ssh_source_cidr" {
  description = "Who may reach SSH. For only your own address: \"203.0.113.7/32\"."
  type        = string
  default     = "0.0.0.0/0"
}

variable "repo_ssh_url" {
  type    = string
  default = "git@github.com:prasadvamer/OkuriPetti.git"
}
