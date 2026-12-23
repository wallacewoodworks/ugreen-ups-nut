FROM debian:trixie-slim

# NUT server stack + the pure-Python UGREEN driver runtime.
RUN apt-get update && apt-get install -y --no-install-recommends \
        nut-server \
        nut-client \
        python3 \
    && rm -rf /var/lib/apt/lists/*

COPY ugreen_ups_driver.py /app/ugreen_ups_driver.py
COPY rootfs/entrypoint.sh /app/entrypoint.sh
RUN chmod 755 /app/entrypoint.sh /app/ugreen_ups_driver.py

EXPOSE 3493

# Both ends must be fresh: upsd can keep serving cached values after the
# driver goes stale, so the driver port is checked as well.
HEALTHCHECK --interval=30s --timeout=10s --start-period=60s \
    CMD sh -c 'upsc "${UPS_NAME:-ugreen}@localhost:${UPSD_PORT:-3493}" ups.status >/dev/null \
        && upsc "ugreen@localhost:${DRIVER_PORT:-3494}" ups.status >/dev/null' || exit 1

ENTRYPOINT ["/app/entrypoint.sh"]
LABEL org.opencontainers.image.source="https://github.com/wallacewoodworks/ugreen-ups-nut"
