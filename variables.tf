variable "service_version" {
default = "latest"
type = string
description = "the version of the service being deployed"
}

variable "region" {

}

variable "project" {
  description = "project name"
}

variable "contact" {
  description = "email contact"
}

variable "env" {
  description = "Current environment (e.g., production, test, dev)"
  type        = string
  default     = "dev"
}
