variable "region" {
  description = "AWS region."
  type        = string
  default     = "us-east-1"
}

variable "environment" {
  description = "Environment name: staging or production."
  type        = string

  validation {
    condition     = contains(["staging", "production"], var.environment)
    error_message = "environment must be staging or production."
  }
}

variable "instance_type" {
  description = "EC2 instance type."
  type        = string
  default     = "t3.micro"
}

variable "container_image" {
  description = "Container image to run on first boot. Later releases are deployed by CI through SSM."
  type        = string
  default     = "ghcr.io/kishan9182736/devops-task:1.0.0"
}

variable "app_port" {
  description = "Host port the application is published on."
  type        = number
  default     = 8080
}

variable "log_level" {
  description = "LOG_LEVEL passed to the container."
  type        = string
  default     = "INFO"
}

variable "allowed_cidrs" {
  description = "CIDR blocks allowed to reach the application port."
  type        = list(string)
  default     = ["0.0.0.0/0"]
}

variable "log_retention_days" {
  description = "How long CloudWatch keeps the container logs."
  type        = number
  default     = 14
}

variable "ami_id" {
  description = "AMI id. When null, the latest Amazon Linux 2023 AMI is looked up from the public SSM parameter."
  type        = string
  default     = null
}

variable "vpc_id" {
  description = "VPC id. When null, the default VPC is used."
  type        = string
  default     = null
}

variable "subnet_id" {
  description = "Subnet id. When null, the first subnet of the VPC is used."
  type        = string
  default     = null
}

variable "use_emulator" {
  description = "Set true when applying against a local AWS emulator (skips checks that need real AWS)."
  type        = bool
  default     = false
}

variable "availability_zone" {
  description = "Availability zone for the instance. Leave null on real AWS (it is taken from the subnet); the local emulator needs it set explicitly."
  type        = string
  default     = null
}
