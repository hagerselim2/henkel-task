
terraform {
  required_version = ">= 1.6.0"

  backend "azurerm" {
    resource_group_name  = "rg-henkel-tfstate"
    storage_account_name = "sthenkelstate12345"
    container_name       = "tfstate"
    key                  = "henkel.terraform.tfstate"
    use_azuread_auth     = true
  }

  required_providers {
    azurerm = {
      source  = "hashicorp/azurerm"
      version = "~> 4.0"
    }

    random = {
      source  = "hashicorp/random"
      version = "~> 3.6"
    }
  }
}

provider "azurerm" {
  features {}

  subscription_id = var.subscription_id
}

data "azurerm_resource_group" "main" {
  name = var.resource_group_name
}

data "azurerm_client_config" "current" {}

resource "random_string" "suffix" {
  length  = 6
  special = false
  upper   = false
}

locals {
  acr_name = "${var.acr_prefix}${random_string.suffix.result}"
}

# Azure Container Registry
resource "azurerm_container_registry" "main" {
  name                = local.acr_name
  resource_group_name = data.azurerm_resource_group.main.name
  location            = var.location

  sku           = "Basic"
  admin_enabled = false
}

# Log Analytics
resource "azurerm_log_analytics_workspace" "main" {
  name                = "${var.name_prefix}-law"
  location            = var.location
  resource_group_name = data.azurerm_resource_group.main.name

  sku               = "PerGB2018"
  retention_in_days = 30
}

# AKS
# The API server stays public because GitHub-hosted runners deploy from
# dynamic IP ranges. Access is protected by Entra ID + Azure RBAC and
# local accounts are disabled. Restrict authorized IP ranges (or use a
# private cluster with self-hosted runners) for production.
# trivy:ignore:AZU-0041
resource "azurerm_kubernetes_cluster" "main" {
  name                = "${var.name_prefix}-aks"
  location            = var.location
  resource_group_name = data.azurerm_resource_group.main.name

  dns_prefix             = "${var.name_prefix}-k8s"
  kubernetes_version     = "1.36.5"
  local_account_disabled = true

  oidc_issuer_enabled       = true
  workload_identity_enabled = true

  default_node_pool {
    name            = "system"
    node_count      = var.node_count
    vm_size         = var.node_vm_size
    os_disk_size_gb = 30
    type            = "VirtualMachineScaleSets"

    # Matches the AKS default so plans stay clean (no perpetual diff)
    upgrade_settings {
      max_surge                     = "10%"
      drain_timeout_in_minutes      = 0
      node_soak_duration_in_minutes = 0
    }
  }

  identity {
    type = "SystemAssigned"
  }

  azure_active_directory_role_based_access_control {
    tenant_id          = data.azurerm_client_config.current.tenant_id
    azure_rbac_enabled = true
  }

  network_profile {
    network_plugin      = "azure"
    network_plugin_mode = "overlay"
    network_policy      = "azure"

    service_cidr   = "10.20.0.0/16"
    dns_service_ip = "10.20.0.10"
    pod_cidr       = "10.244.0.0/16"

    load_balancer_sku = "standard"
    outbound_type     = "loadBalancer"
  }

  tags = {
    environment = "dev"
    project     = "henkel-assessment"
    managed_by  = "terraform"
  }
}
# Allow AKS nodes to pull images from ACR
resource "azurerm_role_assignment" "acr_pull" {
  scope                = azurerm_container_registry.main.id
  role_definition_name = "AcrPull"
  principal_id         = azurerm_kubernetes_cluster.main.kubelet_identity[0].object_id
}

# Allow GitHub Actions to read the resource group (terraform plan / drift detection)
resource "azurerm_role_assignment" "github_rg_reader" {
  scope                = data.azurerm_resource_group.main.id
  role_definition_name = "Reader"
  principal_id         = var.github_actions_object_id
}

# Allow GitHub Actions to push images to ACR
resource "azurerm_role_assignment" "github_acr_push" {
  scope                = azurerm_container_registry.main.id
  role_definition_name = "AcrPush"
  principal_id         = var.github_actions_object_id
}

# Allow GitHub Actions to retrieve AKS credentials
resource "azurerm_role_assignment" "aks_cluster_user" {
  scope                = azurerm_kubernetes_cluster.main.id
  role_definition_name = "Azure Kubernetes Service Cluster User Role"
  principal_id         = var.github_actions_object_id
}

# Allow GitHub Actions to deploy workloads to AKS
resource "azurerm_role_assignment" "aks_rbac_writer" {
  scope                = azurerm_kubernetes_cluster.main.id
  role_definition_name = "Azure Kubernetes Service RBAC Writer"
  principal_id         = var.github_actions_object_id
}