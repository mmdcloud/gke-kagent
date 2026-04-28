# ------------------------------------------------------------------------
# Crossplane Namespace
# ------------------------------------------------------------------------
resource "kubernetes_namespace" "crossplane_system" {
  metadata {
    name = var.crossplane_namespace

    labels = {
      "app.kubernetes.io/managed-by" = "terraform"
    }
  }

  depends_on = [
    google_container_node_pool.system,
    google_container_node_pool.apps
  ]
}

# ------------------------------------------------------------------------
# Crossplane — installed via Helm
# Docs: https://docs.crossplane.io/latest/software/install/
# ------------------------------------------------------------------------
resource "helm_release" "crossplane" {
  name       = "crossplane"
  repository = "https://charts.crossplane.io/stable"
  chart      = "crossplane"
  version    = var.crossplane_version
  namespace  = kubernetes_namespace.crossplane_system.metadata[0].name
  set = [
    {
      name  = "args[0]"
      value = "--enable-composition-revisions"
    },
    {
      name  = "args[1]"
      value = "--leader-election"
    },
    {
      name  = "resourcesCrossplane.limits.cpu"
      value = "500m"
    },
    {
      name  = "resourcesCrossplane.limits.memory"
      value = "512Mi"
    },
    {
      name  = "resourcesCrossplane.requests.cpu"
      value = "100m"
    },
    {
      name  = "resourcesCrossplane.requests.memory"
      value = "256Mi"
    },
    {
      name  = "tolerations[0].key"
      value = "node-role"
    },
    {
      name  = "tolerations[0].value"
      value = "system"
    },
    {
      name  = "tolerations[0].effect"
      value = "NoSchedule"
    }
  ]
  wait          = true
  wait_for_jobs = true
  timeout       = 300

  depends_on = [kubernetes_namespace.crossplane_system]
}

# Wait for Crossplane CRDs to be established before installing providers
resource "time_sleep" "wait_for_crossplane" {
  depends_on = [helm_release.crossplane]

  create_duration = "60s"
}

# ------------------------------------------------------------------------
# LOCAL: kubeconfig env vars shared across all kubectl provisioners
# Avoids the plan-time API server connection that kubernetes_manifest
# requires to fetch OpenAPI schemas — which fails when the cluster
# doesn't exist yet on a fresh apply.
# ------------------------------------------------------------------------
locals {
  kubectl_env = {
    CLOUDSDK_CORE_PROJECT   = var.project_id
    CLOUDSDK_COMPUTE_REGION = var.region
  }

  # Reusable gcloud auth command — used at the top of every provisioner
  gcloud_auth = "gcloud container clusters get-credentials ${google_container_cluster.primary.name} --region ${var.region} --project ${var.project_id}"
}

# ------------------------------------------------------------------------
# Crossplane GCP Provider
# Deployed via null_resource + kubectl to sidestep the plan-time OpenAPI
# schema fetch that kubernetes_manifest makes against the API server.
# When the cluster doesn't exist yet, that fetch fails with "no client config".
# ------------------------------------------------------------------------
resource "null_resource" "crossplane_provider_gcp_config" {
  count = var.install_crossplane_provider_gcp ? 1 : 0

  triggers = {
    # Re-run if the cluster is recreated or the manifest content changes
    cluster_id = google_container_cluster.primary.id
    manifest_hash = sha256(jsonencode({
      tolerations_key = "node-role", limits_cpu = "500m",
      limits_memory   = "512Mi", requests_cpu = "100m", requests_memory = "256Mi"
    }))
  }

  provisioner "local-exec" {
    interpreter = ["/bin/bash", "-c"]
    environment = local.kubectl_env
    command     = <<-EOT
      ${local.gcloud_auth}
      kubectl apply -f - <<EOF
apiVersion: pkg.crossplane.io/v1alpha1
kind: ControllerConfig
metadata:
  name: provider-gcp-config
spec:
  tolerations:
    - key: node-role
      value: system
      effect: NoSchedule
      operator: Equal
  resources:
    limits:
      cpu: "500m"
      memory: "512Mi"
    requests:
      cpu: "100m"
      memory: "256Mi"
EOF
    EOT
  }

  depends_on = [time_sleep.wait_for_crossplane]
}

resource "null_resource" "crossplane_provider_gcp" {
  count = var.install_crossplane_provider_gcp ? 1 : 0

  triggers = {
    cluster_id      = google_container_cluster.primary.id
    package_version = "xpkg.upbound.io/upbound/provider-gcp:v0.41.0"
  }

  provisioner "local-exec" {
    interpreter = ["/bin/bash", "-c"]
    environment = local.kubectl_env
    command     = <<-EOT
      ${local.gcloud_auth}
      kubectl apply -f - <<EOF
apiVersion: pkg.crossplane.io/v1
kind: Provider
metadata:
  name: provider-gcp
spec:
  package: xpkg.upbound.io/upbound/provider-gcp:v0.41.0
  packagePullPolicy: IfNotPresent
  controllerConfigRef:
    name: provider-gcp-config
EOF
    EOT
  }

  # ControllerConfig must exist before the Provider references it
  depends_on = [null_resource.crossplane_provider_gcp_config]
}

# ------------------------------------------------------------------------
# Crossplane AWS Provider (optional)
# ------------------------------------------------------------------------
resource "null_resource" "crossplane_provider_aws_config" {
  count = var.install_crossplane_provider_aws ? 1 : 0

  triggers = {
    cluster_id = google_container_cluster.primary.id
    manifest_hash = sha256(jsonencode({
      tolerations_key = "node-role", limits_cpu = "500m"
    }))
  }

  provisioner "local-exec" {
    interpreter = ["/bin/bash", "-c"]
    environment = local.kubectl_env
    command     = <<-EOT
      ${local.gcloud_auth}
      kubectl apply -f - <<EOF
apiVersion: pkg.crossplane.io/v1alpha1
kind: ControllerConfig
metadata:
  name: provider-aws-config
spec:
  tolerations:
    - key: node-role
      value: system
      effect: NoSchedule
      operator: Equal
  resources:
    limits:
      cpu: "500m"
      memory: "512Mi"
    requests:
      cpu: "100m"
      memory: "256Mi"
EOF
    EOT
  }

  depends_on = [time_sleep.wait_for_crossplane]
}

resource "null_resource" "crossplane_provider_aws" {
  count = var.install_crossplane_provider_aws ? 1 : 0

  triggers = {
    cluster_id      = google_container_cluster.primary.id
    package_version = "xpkg.upbound.io/upbound/provider-aws:v0.47.0"
  }

  provisioner "local-exec" {
    interpreter = ["/bin/bash", "-c"]
    environment = local.kubectl_env
    command     = <<-EOT
      ${local.gcloud_auth}
      kubectl apply -f - <<EOF
apiVersion: pkg.crossplane.io/v1
kind: Provider
metadata:
  name: provider-aws
spec:
  package: xpkg.upbound.io/upbound/provider-aws:v0.47.0
  packagePullPolicy: IfNotPresent
  controllerConfigRef:
    name: provider-aws-config
EOF
    EOT
  }

  depends_on = [null_resource.crossplane_provider_aws_config]
}

# ------------------------------------------------------------------------
# Crossplane Helm Provider (optional)
# ------------------------------------------------------------------------
resource "null_resource" "crossplane_provider_helm_release" {
  count = var.install_crossplane_provider_helm ? 1 : 0

  triggers = {
    cluster_id      = google_container_cluster.primary.id
    package_version = "xpkg.upbound.io/crossplane-contrib/provider-helm:v0.18.0"
  }

  provisioner "local-exec" {
    interpreter = ["/bin/bash", "-c"]
    environment = local.kubectl_env
    command     = <<-EOT
      ${local.gcloud_auth}
      kubectl apply -f - <<EOF
apiVersion: pkg.crossplane.io/v1
kind: Provider
metadata:
  name: provider-helm
spec:
  package: xpkg.upbound.io/crossplane-contrib/provider-helm:v0.18.0
  packagePullPolicy: IfNotPresent
EOF
    EOT
  }

  depends_on = [time_sleep.wait_for_crossplane]
}