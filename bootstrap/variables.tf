variable "region" {
  description = "Region for the state bucket and lock table. Use the same region as the main stack."
  type        = string
  default     = "ap-south-1"
}

variable "project" {
  description = "Name prefix for every resource."
  type        = string
  default     = "swiftdrop"
}

variable "hosted_zone_name" {
  description = "Domain (or delegated subdomain) SwiftDrop is served under, e.g. swiftdrop.example.com."
  type        = string
}

variable "create_hosted_zone" {
  description = "Create the public Route 53 zone. Set false if the zone already exists in this account."
  type        = bool
  default     = true
}
