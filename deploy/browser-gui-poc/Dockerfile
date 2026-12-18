FROM jlesage/baseimage-gui:debian-13-v4.14.0
RUN add-pkg chromium ca-certificates fonts-noto-core fonts-noto-cjk fonts-noto-color-emoji \
    && set-cont-env APP_NAME 'AGENT Browser Preview'
COPY --chmod=755 password.sh /etc/cont-init.d/09-viewer-password.sh
COPY --chmod=755 start.sh /startapp.sh
COPY welcome.html /opt/preview/index.html
