variable "REVISION" { default = "local" }

variable "IMAGES" {
  default = ["core", "env-hub", "browser-hub", "vault", "sandbox", "browser"]
}

group "default" {
  targets = IMAGES
}

target "images" {
  matrix = { image = IMAGES }
  name = image
  context = "."
  dockerfile = "deploy/Dockerfile"
  target = image
  args = { WEB_STAGE = "prebuilt-web" }
  tags = ["unum-${image}:${REVISION}"]
  labels = {
    "org.opencontainers.image.source" = "https://github.com/tinyrack-net/unum"
    "org.opencontainers.image.revision" = REVISION
  }
}
