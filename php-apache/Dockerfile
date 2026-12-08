# Usar la imagen base de PHP con Apache
# (el valor real viene de PHP_VERSION en .env; el default solo evita el
# warning InvalidDefaultArgInFrom de BuildKit)
ARG PHP_VERSION=8.5
FROM php:${PHP_VERSION}-apache

# Recibir argumentos de construcción
ARG UID=1000
ARG GID=1000

# Sincronizar IDs con el host
RUN groupmod -g ${GID} www-data && \
    usermod -u ${UID} -g www-data www-data

# Habilitar mod_rewrite y configurar ServerName
RUN a2enmod rewrite headers && \
    echo "ServerName localhost" >> /etc/apache2/apache2.conf

# Copiar configuración personalizada de Apache
COPY config/apache/000-default.conf /etc/apache2/sites-available/000-default.conf

# PIE (PHP Installer for Extensions): sustituto oficial de pecl. Desde PHP 8.6
# la imagen oficial ya no incluye pecl/pear ("pecl: not found").
COPY --from=ghcr.io/php/pie:bin /pie /usr/bin/pie

# Instalar dependencias del sistema y extensiones PHP en una sola capa
RUN apt-get update && apt-get install -y \
    acl \
    libxml2-dev \
    libcurl4-openssl-dev \
    libonig-dev \
    libicu-dev \
    libzip-dev \
    libpng-dev \
    libjpeg-dev \
    libfreetype6-dev \
    unzip \
    git \
    libmagickwand-dev \
    libmemcached-dev \
    zlib1g-dev \
    --no-install-recommends \
    # imagick 3.8.1 y memcached 3.4.0 (últimas estables) no compilan en PHP 8.6
    # (usan XtOffsetOf/zval_dtor, eliminados). Sus ramas master sí: se usan solo
    # en >= 8.6. Quitar el condicional cuando salgan versiones estables con soporte.
    && if php -r 'exit(PHP_VERSION_ID >= 80600 ? 0 : 1);'; then EXT_VER=":dev-master"; else EXT_VER=""; fi \
    && pie install "imagick/imagick${EXT_VER}" \
    && pie install "php-memcached/php-memcached${EXT_VER}" \
    && docker-php-ext-configure gd --with-freetype --with-jpeg \
    && docker-php-ext-install -j$(nproc) \
        bcmath \
        gd \
        pdo_mysql \
        mysqli \
        zip \
        intl \
        soap \
        curl \
        mbstring \
        fileinfo \
        xml \
    && apt-get clean \
    && rm -rf /var/lib/apt/lists/*

# Instalar Composer
COPY --from=composer:latest /usr/bin/composer /usr/bin/composer

# Configurar entrypoint
COPY docker-entrypoint.sh /usr/local/bin/
RUN chmod +x /usr/local/bin/docker-entrypoint.sh

ENTRYPOINT ["docker-entrypoint.sh"]
CMD ["apache2-foreground"]
