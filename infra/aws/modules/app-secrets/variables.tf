variable "name" {
  description = "Prefix of every identifier, e.g. freightflow-staging."
  type        = string
}

variable "environment" {
  description = "staging or production: the Secrets Manager path freightflow/<environment>/..."
  type        = string
}

variable "kms_key_arn" {
  description = "The environment's key: every secret here, and RDS's master secrets, are encrypted with it."
  type        = string
}

variable "databases" {
  description = "The services' databases, each with an owner and a runtime role (ADR 0041). Keycloak's has an owner only."
  type        = set(string)
  default     = ["banking", "logistics", "notification"]
}

variable "realm_secret_keys" {
  description = "The realm import's placeholders that are secrets (scripts/keycloak_realm_import.py), one value each."
  type        = set(string)
  default = [
    "KEYCLOAK_CARRIER_WALVIS_HAULAGE_SECRET",
    "KEYCLOAK_LOGISTICS_SERVICE_SECRET",
    "KEYCLOAK_PASSWORD_AUDITOR",
    "KEYCLOAK_PASSWORD_CUSTOMER_HANSEATIC_IMPORTS",
    "KEYCLOAK_PASSWORD_CUSTOMER_NAMIB_EXPORTS",
    "KEYCLOAK_PASSWORD_OPERATOR",
    "KEYCLOAK_PASSWORD_SECOND_OPERATOR",
  ]
}

variable "readable_secret_arns" {
  description = "Secrets made elsewhere that External Secrets also syncs: RDS's master secrets, the Valkey user's, the standing ones filled by hand."
  type        = list(string)
}

variable "readable_key_arns" {
  description = "Other keys those secrets are encrypted with (infra/aws/standing's), decrypted through Secrets Manager only."
  type        = list(string)
  default     = []
}

variable "recovery_window_days" {
  description = "Days a deleted generated secret can be restored; 0 deletes it at once, so a rebuilt environment can reuse its name."
  type        = number
  default     = 30
}

variable "cluster_name" {
  type = string
}

variable "password_version" {
  description = "Raise it to rotate every generated password at the next apply (write-only arguments, ADR 0064)."
  type        = number
  default     = 1
}
