# The capture box: the test server and tcpdump share one network namespace, so
# the host's browsers reach it over the docker bridge as real 1500-byte frames.
FROM node:22-alpine
RUN apk add --no-cache tcpdump tshark openssl iproute2 ethtool
RUN mkdir /cert && openssl req -x509 -newkey rsa:2048 -nodes -days 3650 \
    -keyout /cert/key.pem -out /cert/cert.pem -subj /CN=tcp.test \
    -addext subjectAltName=DNS:tcp.test,DNS:other.test,DNS:h1.test
COPY server.mjs run.sh flow.sh /
CMD ["sh", "/run.sh"]
