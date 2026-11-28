
variable "subscription_id" {
  description = "Azure subscription ID"
  type        = string
}

variable "resource_group_name" {
  description = "Existing Azure resource group"
  type        = string
  default     = "rg-henkel-dev"
}

variable "name_prefix" {
  description = "Prefix for Azure resource names"
  type        = string
  default     = "henkel"
}

variable "acr_prefix" {
  description = "Lowercase alphanumeric ACR name prefix"
  type        = string
  default     = "henkel"
}

variable "node_count" {
  description = "AKS development node count"
  type        = number
  default     = 1
}

variable "node_vm_size" {
  description = "AKS node virtual machine size"
  type        = string
  default     = "Standard_D2s_v5"
}

variable "location" {
  description = "Azure region for Henkel infrastructure"
  type        = string
  default     = "swedencentral"
}

variable "github_actions_object_id" {
  description = "GitHub Actions service principal object ID"
  type        = string
}