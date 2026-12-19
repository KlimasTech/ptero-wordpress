FROM ubuntu:24.04

LABEL org.opencontainers.image.source="https://github.com/KlimasTech/ptero-wordpress" \
      org.opencontainers.image.description="WordPress + nginx + PHP-FPM + MariaDB + Redis dla Pterodactyla" \
      org.opencontainers.image.licenses="MIT" \
      ContainerType="server_process" \
      Service="Pterodactyl" \
      description="WordPress + nginx + PHP-FPM + MariaDB + Redis dla Pterodactyla (jeden port HTTP)" \
      maintainer="kontakt@klimastech.eu.org" \
      net.unraid.docker.icon="https://s.w.org/about/images/logos/wordpress-logo-notext-rgb.png"

ENV DEBIAN_FRONTEND=noninteractive

# Wings startuje kazdy serwer jako uid 988 z systemem plikow root tylko do odczytu
# (zapis tylko w /home/container i /tmp), wiec wszystkie uslugi dzialaja bez roota
# i trzymaja dane w /home/container (konfiguracje generuje entrypoint.sh).
RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        ca-certificates curl unzip less procps tzdata \
        nginx \
        php8.3-cli php8.3-fpm php8.3-mysql php8.3-curl php8.3-gd php8.3-mbstring \
        php8.3-xml php8.3-zip php8.3-intl php8.3-imagick php8.3-redis php8.3-bcmath \
        php8.3-soap php8.3-exif php8.3-opcache \
        mariadb-server mariadb-client \
        redis-server \
    && rm -rf /var/lib/apt/lists/*

RUN curl -fsSL -o /usr/local/bin/wp https://raw.githubusercontent.com/wp-cli/builds/gh-pages/phar/wp-cli.phar \
    && chmod 755 /usr/local/bin/wp \
    && (getent group 988 >/dev/null || groupadd -g 988 pterodactyl) \
    && (getent passwd 988 >/dev/null || useradd -u 988 -g 988 -d /home/container -s /bin/bash -M pterodactyl) \
    && mkdir -p /home/container && chown 988:988 /home/container

# phpMyAdmin (najnowsza stabilna wersja); config.inc.php to symlink do pliku generowanego przy starcie
RUN VER=$(curl -fsSL https://www.phpmyadmin.net/home_page/version.json | grep -m1 '"version"' | sed -E 's/.*"version": *"([^"]+)".*/\1/') \
    && test -n "$VER" \
    && mkdir -p /opt/phpmyadmin \
    && curl -fsSL "https://files.phpmyadmin.net/phpMyAdmin/${VER}/phpMyAdmin-${VER}-all-languages.tar.gz" \
       | tar -xz -C /opt/phpmyadmin --strip-components=1 \
    && rm -rf /opt/phpmyadmin/setup /opt/phpmyadmin/examples /opt/phpmyadmin/doc \
    && ln -s /home/container/etc/pma-config.inc.php /opt/phpmyadmin/config.inc.php \
    && echo "phpMyAdmin ${VER}"

COPY entrypoint.sh /entrypoint.sh
RUN chmod 755 /entrypoint.sh

USER 988:988
WORKDIR /home/container

CMD ["/bin/bash", "/entrypoint.sh"]
