variable "UNUM_CONNECT_ORIGIN" { default = "" }
variable "UNUM_CONNECT_PUSH" { default = "" }
variable "REVISION" { default = "local" }

variable "IMAGES" {
  default = ["server", "browser"]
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
  args = merge({ WEB_STAGE = "prebuilt-web" }, image == "server" ? {
    UNUM_CONNECT_ORIGIN = UNUM_CONNECT_ORIGIN
    UNUM_CONNECT_PUSH   = UNUM_CONNECT_PUSH
  } : {})
  tags = ["unum-${image}:${REVISION}"]
  labels = {
    "org.opencontainers.image.source" = "https://github.com/tinyrack-net/unum"
    "org.opencontainers.image.revision" = REVISION
  }
}
