ARG PHP_VERSION
FROM ${PHP_VERSION}

ARG TZ
ARG PHP_EXTENSIONS
ARG CONTAINER_PACKAGE_URL

# ---------------------------------------------------------------------------
# Debian jessie (PHP 5.5 的基础镜像) 已 EOL：httpredir.debian.org 与各大镜像站
# (含 CONTAINER_PACKAGE_URL 指向的 aliyun) 的 jessie 仓库均已下线返回 404，
# 只有 archive.debian.org 保留归档。因此这里忽略 CONTAINER_PACKAGE_URL，
# 直接写死归档源。
#
# jessie 的包签名同样已过期，apt-get install -y 会报
# "There are problems and -y was used without --force-yes"，需要关闭
# Valid-Until 校验并放行未认证包。写成 apt.conf 是为了让 extensions/install.sh
# 里那 30 处 apt-get install -y 全部生效，无需逐个修改。
# ---------------------------------------------------------------------------
RUN printf 'deb http://archive.debian.org/debian jessie main\ndeb http://archive.debian.org/debian-security jessie/updates main\n' > /etc/apt/sources.list \
    && printf 'Acquire::Check-Valid-Until "false";\nAcquire::AllowInsecureRepositories "true";\nAPT::Get::AllowUnauthenticated "true";\n' > /etc/apt/apt.conf.d/99jessie-eol \
    && apt-get update


# ---------------------------------------------------------------------------
# CA 根证书：jessie 镜像自带的 ca-certificates 停留在 2016 年，无法验证
# prein-sso.marketingforce.com 的证书链
#   *.marketingforce.com
#    -> TrustAsia DV TLS RSA CA 2024
#    -> TrustAsia TLS RSA Root CA
#    -> Certum Trusted Network CA
# 会导致 curl_exec() 返回 false / curl_errno=60
# (SSL certificate problem: unable to get local issuer certificate)，
# 进而 WebUI.php::getSSOinfo() 拿不到 $data 而死循环跳登录页。
#
# 覆盖系统 bundle 让构建期与运行期的 curl/openssl 都可用；
# PHP 侧的 curl.cainfo / openssl.cafile 在 services/php55/php.ini 中指向
# /usr/local/etc/php/cacert.pem —— 注意必须配在宿主机那份 php.ini 里，
# 因为 docker-compose 会把它以 :ro 挂载覆盖镜像内的 php.ini。
# ---------------------------------------------------------------------------
COPY ./cacert.pem /etc/ssl/certs/ca-certificates.crt
COPY ./cacert.pem /usr/local/etc/php/cacert.pem


COPY ./extensions /tmp/extensions
WORKDIR /tmp/extensions
RUN chmod +x install.sh \
    && sh install.sh \
    && rm -rf /tmp/extensions


# Install composer and change it's cache home
RUN curl --cacert /usr/local/etc/php/cacert.pem -o /usr/bin/composer https://mirrors.aliyun.com/composer/composer.phar \
    && chmod +x /usr/bin/composer
ENV COMPOSER_HOME=/tmp/composer


# php image's www-data user uid & gid are 82, change them to 1000 (primary user)
RUN usermod -u 1000 www-data && groupmod -g 1000 www-data


WORKDIR /www
