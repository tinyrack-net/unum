#!/bin/sh
set -eu
umask 077
# The password never appears in Compose metadata, the image or stdout.
openssl rand -hex 16 > /run/viewer-password
htpasswd -ci /config/webauth-htpasswd preview < /run/viewer-password
