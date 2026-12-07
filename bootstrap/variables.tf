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
  description = "Domain (or delegated subdomain) SwiftDrop is served under, e.g. swiftdrop.example.com. Empty without a custom domain."
  type        = string
  default     = ""
}

variable "create_hosted_zone" {
  description = "Create the public Route 53 zone for hosted_zone_name. False without a custom domain, or if the zone already exists."
  type        = bool
  default     = false
}
