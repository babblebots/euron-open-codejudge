variable "instance_type" {
  description = "ARM64 machine for the API, worker, web, judge and Redis. t4g.large (2 CPUs, 8 GB) runs the fork's judge settings unchanged."
  type        = string
  default     = "t4g.large"
}

variable "machine_az" {
  description = "Zone for the machine. ap-south-1a had no t4g capacity on staging; zone names map to different physical zones in each account, so if the first apply hangs on the instance, stop it and set this to the other zone."
  type        = string
  default     = "ap-south-1b"
}

variable "teardown" {
  description = "Set true (apply, then destroy) to allow deleting the database, the objects bucket and the image repositories. Leave false otherwise."
  type        = bool
  default     = false
}
