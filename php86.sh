#!/bin/bash
############################################
# PHP 8.6 (Remi SCL php86) for BigScoots WPO servers, installed side by side
# with the other phpXX versions. AlmaLinux 9 only.
# Based on php85.sh (centminmod.com multiple PHP-FPM installer, George Liu).
#
# install exits non-zero, and does not start a stopped FPM, if a package or
# extension WordPress sites depend on is missing: multiphp.sh then reports the
# version change as failed and the site stays on the PHP it had.
############################################
V=86
PHP="php${V}"
PORT=26000     # 83=20000 84=22000 85=24000
DT=$(date +"%d%m%y-%H%M%S")
repoopt='--disableplugin=priorities,versionlock --disableexcludes=main,remi --enablerepo=remi,remi-safe'

ETC="/etc/opt/remi/${PHP}"
VAR="/var/opt/remi/${PHP}"
WWWCONF="${ETC}/php-fpm.d/www.conf"
NGXCONF="/usr/local/nginx/conf/${PHP}-remi.conf"
PHPBIN="/opt/remi/${PHP}/root/usr/bin/php"
FPMBIN="/opt/remi/${PHP}/root/usr/sbin/php-fpm"
TEMPLATE='/bigscoots/wpo/phpfpm/templates/php-version-pool.conf.template'

# php86-php-<name>. "a|b" means the first one Remi has. Not every extension
# exists for a new PHP branch; the ones that don't are listed and skipped (Dec
# 2026: no imap or mysql for 8.6). opcache is built into PHP, no package.
extensions='fpm devel embedded mysqlnd bcmath enchant gd rlerdorf-geoip gmp
  pecl-igbinary pecl-igbinary-devel
  pecl-imagick-im6|pecl-imagick|pecl-imagick-im7
  pecl-imagick-im6-devel|pecl-imagick-devel|pecl-imagick-im7-devel
  imap|pecl-imap intl pecl-json-post ldap pecl-mailparse mbstring
  mcrypt|pecl-mcrypt pecl-memcache pecl-memcached pecl-mysql pdo-dblib
  pspell|pecl-pspell pecl-redis6|pecl-redis5|pecl-redis snmp soap tidy xml
  xmlrpc|pecl-xmlrpc pecl-zip|zip sodium brotli zstd zstd-devel process'

# extensions that must load or the install is a failure
required_modules=(mysqli pdo_mysql curl dom xml simplexml mbstring gd intl
  bcmath soap zip exif sodium igbinary redis imagick "Zend OPcache")

export LC_ALL=en_US.UTF-8 LANG=en_US.UTF-8 LANGUAGE=en_US.UTF-8 LC_CTYPE=en_US.UTF-8

fail() { echo "ERROR: $*" >&2; exit 1; }

[[ "$(uname -m)" == 'x86_64' ]] || fail "64bit only"
[[ "$(. /etc/os-release 2>/dev/null; echo "${ID}${VERSION_ID%%.*}")" == 'almalinux9' ]] \
  || fail "PHP 8.6 is only supported on AlmaLinux 9"

# Sets $packages to what Remi has, $missing to what it does not.
resolve_packages() {
  local avail spec alt found
  avail=$(dnf -q repoquery $repoopt --qf '%{name}\n' "${PHP}" "${PHP}-php-*" 2>/dev/null | sort -u)
  grep -qx "${PHP}-php-fpm" <<<"$avail" || fail "no ${PHP} packages visible in the Remi repos"
  packages="${PHP}"; missing=''
  for spec in $extensions; do
    found=''
    for alt in ${spec//|/ }; do
      if grep -qx "${PHP}-php-${alt}" <<<"$avail"; then found="${PHP}-php-${alt}"; break; fi
    done
    if [[ -n "$found" ]]; then packages+=" $found"; else missing+=" $spec"; fi
  done
}

write_ini() {
  local mem ini="${ETC}/php.d/zzz_customphp.ini" opc="${ETC}/php.d/20-opcache.ini"
  local zo lim rp ttl
  mem=$(awk '/MemTotal/ {print $2}' /proc/meminfo)
  if   (( mem <= 262144 ));  then zo=32;  lim=48M;  rp=256k; ttl=14400
  elif (( mem <= 393216 ));  then zo=80;  lim=96M;  rp=320k; ttl=21600
  elif (( mem <= 524288 ));  then zo=112; lim=128M; rp=384k; ttl=28800
  elif (( mem <= 1049576 )); then zo=144; lim=160M; rp=384k; ttl=28800
  elif (( mem <= 2097252 )); then zo=240; lim=320M; rp=384k; ttl=28800
  elif (( mem <= 3145728 )); then zo=304; lim=384M; rp=512k; ttl=43200
  elif (( mem <= 4194304 )); then zo=496; lim=512M; rp=512k; ttl=43200
  else                            zo=784; lim=800M; rp=640k; ttl=86400
  fi

  [[ -f "$ini" ]] && \cp -a "$ini" "${ini}-bak_${DT}"
  cat > "$ini" <<INI
date.timezone = "America/Chicago"
max_execution_time = 60
short_open_tag = On
realpath_cache_size = ${rp}
realpath_cache_ttl = ${ttl}
upload_max_filesize = ${lim}
memory_limit = ${lim}
post_max_size = ${lim}
expose_php = Off
mail.add_x_header = Off
max_input_nesting_level = 128
max_input_vars = 10000
mysqlnd.net_cmd_buffer_size = 16384
pcre.jit=1
INI

  # opcache_manager.sh owns the sizing after this (zz-bigscoots-opcache.ini)
  if [[ ! -f "$opc" ]]; then
    cat > "$opc" <<INI
opcache.memory_consumption=${zo}
opcache.interned_strings_buffer=32
opcache.max_wasted_percentage=5
opcache.max_accelerated_files=24000
opcache.revalidate_freq=180
opcache.enable_cli=0
opcache.save_comments=1
opcache.enable_file_override=1
opcache.validate_timestamps=1
INI
  fi
}

write_pool() {
  [[ -f "$TEMPLATE" ]] || fail "missing $TEMPLATE"
  sed -e "s|PHPVERSION|${PHP}|g" \
      -e "s|^\[www\]|[${PHP}-www]|" \
      -e "s|127\.0\.0\.1:9000|127.0.0.1:${PORT}|" \
      -e "s|^;pm.status_path = /status|pm.status_path = /${PHP}status|" \
      "$TEMPLATE" > "$WWWCONF"
  grep -qx "listen = 127.0.0.1:${PORT}" "$WWWCONF" || fail "$WWWCONF does not listen on port ${PORT}"
}

write_nginx_include() {
  local src=/usr/local/nginx/conf/php.conf tmp="${NGXCONF}.new"
  [[ -f "$src" ]] || fail "missing $src"
  sed -e 's|fastcgi_param  SERVER_NAME        $server_name;|fastcgi_param  SERVER_NAME        $http_host;|' \
      -e 's|9000|'"${PORT}"'|' \
      -e 's|fastcgi_pass dft_php;|#fastcgi_pass dft_php;|g' \
      -e 's|#fastcgi_pass   127.0.0.1|fastcgi_pass   127.0.0.1|g' \
      "$src" > "$tmp"
  # exactly one active fastcgi_pass, to our port; never install anything else
  if [[ "$(grep -E '^[[:space:]]*fastcgi_pass[[:space:]]' "$tmp" | tr -s ' ' | sed 's/^ //')" != "fastcgi_pass 127.0.0.1:${PORT};" ]]; then
    rm -f "$tmp"; fail "could not build $NGXCONF from $src (unexpected fastcgi_pass lines)"
  fi
  mv -f "$tmp" "$NGXCONF"
}

missing_modules() {
  local loaded m out=''
  loaded=$("$PHPBIN" -m 2>/dev/null)
  for m in "${required_modules[@]}"; do
    grep -qixF "$m" <<<"$loaded" || out+=" ${m// /_}"
  done
  echo "${out# }"
}

write_shortcuts() {
  local a
  for a in stop start restart reload status; do
    echo "systemctl ${a} ${PHP}-php-fpm" > "/usr/bin/fpm${V}${a}"; chmod 700 "/usr/bin/fpm${V}${a}"
  done
  echo "nano -w ${WWWCONF}" > "/usr/bin/fpmconf${PHP}"; chmod 700 "/usr/bin/fpmconf${PHP}"
  echo "nano -w ${NGXCONF}" > "/usr/bin/phpinc${PHP}"; chmod 700 "/usr/bin/phpinc${PHP}"
}

phpinstall() {
  local l gone
  [[ -f /etc/yum.repos.d/remi.repo ]] || fail "requires the Remi yum repository"
  resolve_packages
  [[ -z "$missing" ]] || echo "not available from Remi for ${PHP}, skipped:${missing}"
  yum -y install $packages $repoopt --skip-broken || fail "package install failed"
  [[ -x "$PHPBIN" && -x "$FPMBIN" ]] || fail "${PHP} binaries missing after the package install"

  write_ini
  write_pool
  write_nginx_include
  write_shortcuts

  mkdir -p "${VAR}/log/php-fpm" /var/log/php-fpm
  for l in www-error.log www-slow.log; do
    [[ -f "${VAR}/log/php-fpm/$l" ]] && continue
    touch "${VAR}/log/php-fpm/$l"
    chown nginx:nginx "${VAR}/log/php-fpm/$l"; chmod 0666 "${VAR}/log/php-fpm/$l"
  done

  mkdir -p "/etc/systemd/system/${PHP}-php-fpm.service.d"
  printf '[Service]\nLimitNOFILE=262144\nLimitNPROC=16384\n' > "/etc/systemd/system/${PHP}-php-fpm.service.d/limit.conf"
  # Remi ships the session dirs root:apache 0770, which no WPO pool can write to
  chmod 1733 "${VAR}/lib/php/session" "${VAR}/lib/php/wsdlcache"
  [[ -f /bigscoots/wpo/phpfpm/fpm_session_perms.sh ]] && bash /bigscoots/wpo/phpfpm/fpm_session_perms.sh
  systemctl daemon-reload

  gone=$(missing_modules)
  [[ -z "$gone" ]] || fail "required PHP extensions not loaded: ${gone}"
  "$FPMBIN" -t -y "${ETC}/php-fpm.conf" || fail "php-fpm config test failed"

  systemctl enable "${PHP}-php-fpm"
  systemctl restart "${PHP}-php-fpm" || fail "${PHP}-php-fpm did not start"
  systemctl status "${PHP}-php-fpm" --no-pager -l
  echo
  "$PHPBIN" -v
  "$PHPBIN" -m
}

case "$1" in
  install )    phpinstall ;;
  update )     yum -y update "${PHP}*" --disableexcludes=main,remi --enablerepo=remi,remi-safe ;;
  list )       resolve_packages
               echo "available: ${packages}"; echo "missing:${missing:- none}" ;;
  verify )     gone=$(missing_modules)
               [[ -z "$gone" ]] || fail "required PHP extensions not loaded: ${gone}"
               "$FPMBIN" -t -y "${ETC}/php-fpm.conf" ;;
  phpconfig )  "/opt/remi/${PHP}/root/usr/bin/php-config" ;;
  phperrors )  tail -100 "${VAR}/log/php-fpm/www-error.log" ;;
  phpcustom )  nano "${ETC}/php.d/zzz_customphp.ini" ;;
  phpslowlog ) tail -100 /var/log/php-fpm/www-slow.log ;;
  phpini )     "$PHPBIN" --ini ;;
  phpext )     "$PHPBIN" -m ;;
  start|restart )
               gone=$(missing_modules)
               [[ -z "$gone" ]] || fail "not ${1}ing ${PHP}, required PHP extensions not loaded: ${gone}"
               systemctl "$1" "${PHP}-php-fpm" ;;
  stop )       systemctl stop "${PHP}-php-fpm" ;;
  status )     systemctl status "${PHP}-php-fpm" --no-pager -l ;;
  process )    ps aufxw | grep -Ew 'php-fpm|nginx' | grep -v grep ;;
  * ) echo "$0 {install|update|list|verify|phpconfig|phperrors|phpcustom|phpslowlog|phpini|phpext|start|restart|stop|status|process}" ;;
esac
