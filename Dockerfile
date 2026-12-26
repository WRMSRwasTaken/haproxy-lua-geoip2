FROM haproxy:lts-alpine

USER root

RUN apk add --no-cache lua5.4 wget

RUN mkdir -p /var/lib/GeoIP /etc/haproxy/geoip

# Download IPInfo sample database so the image works out of the box.
# Mount your own files of IPinfo or MaxMind to override this.
RUN wget -q "https://raw.githubusercontent.com/ipinfo/sample-database/main/IPinfo%20Lite/ipinfo_lite_sample.mmdb" \
    -O /var/lib/GeoIP/ipinfo.mmdb

COPY mmdb.lua haproxy_mmdb.lua /etc/haproxy/geoip/
COPY haproxy.cfg /usr/local/etc/haproxy/haproxy.cfg

USER haproxy

EXPOSE 80
