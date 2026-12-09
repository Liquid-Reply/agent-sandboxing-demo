variable "name" {
  description = "Name of the cluster and prefix for all AWS resources."
  type        = string
  default     = "agent-sandbox"
}

variable "region" {
  type    = string
  default = "eu-central-1"
}

variable "kubernetes_version" {
  type    = string
  default = "1.36"
}

variable "gvisor_release" {
  description = "gVisor release installed on the sandbox nodes, see https://gvisor.dev/docs/user_guide/install/."
  type        = string
  default     = "20260921"
}

variable "sandbox_instance_type" {
  description = "Any Nitro instance works: gVisor's default platform (systrap) needs no bare metal or nested virtualization."
  type        = string
  default     = "m7i.xlarge"
}

variable "sandbox_nodes_max" {
  type    = number
  default = 3
}

variable "endpoint_public_access_cidrs" {
  description = "Who may reach the Kubernetes API. Restrict to your office or VPN range."
  type        = list(string)
  default     = ["0.0.0.0/0"]
}
