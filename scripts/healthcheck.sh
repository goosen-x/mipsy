#!/bin/bash
# Алерты: раз в 5 минут проверяем, что сайт жив и в журнале нет новых ошибок.
# Ставится в cron на VPS:
#   */5 * * * * /root/mipsy-healthcheck.sh >> /var/log/mipsy-health.log 2>&1
#
# Куда слать: если в /root/mipsy-alert-email лежит адрес — уходит письмо тем же
# SMTP, что и уведомления сервиса (curl с хоста). Без файла алерты только пишутся в лог.
# Проверка без отправки: DRY_RUN=1 /root/mipsy-healthcheck.sh
set -uo pipefail

SITE=https://psyo.ru
URL=$SITE/api/health
STATE=/root/mipsy-health.state
ALERT_FILE=/root/mipsy-alert-email
RUN_SCRIPT=/root/mipsy-run.sh
NOW=$(date '+%F %T')

# SMTP-настройки берём у боевого контейнера (docker inspect видит их и у
# остановленного), а если контейнера нет вовсе — из /root/mipsy-run.sh.
smtp_env() {
  local name="$1" val
  val=$(docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' mipsy 2>/dev/null \
    | sed -n "s/^$name=//p" | head -1)
  if [ -z "$val" ] && [ -r "$RUN_SCRIPT" ]; then
    val=$(sed -n "s/.*-e '$name=\([^']*\)'.*/\1/p" "$RUN_SCRIPT" | head -1)
  fi
  printf '%s' "$val"
}

# Письмо уходит curl'ом прямо с хоста: в standalone-образе нет nodemailer, а
# контейнер в момент аварии может лежать. DRY_RUN=1 — собрать письмо и показать,
# куда бы оно ушло, ничего не отправляя.
send_alert() {
  local subject="$1" body="$2"
  echo "$NOW ALERT: $subject — $body"
  [ -s "$ALERT_FILE" ] || return 0
  local to host port user pass from from_addr msg
  to=$(head -1 "$ALERT_FILE" | tr -d '[:space:]')
  host=$(smtp_env SMTP_HOST); port=$(smtp_env SMTP_PORT); port=${port:-587}
  user=$(smtp_env SMTP_USER); pass=$(smtp_env SMTP_PASSWORD); from=$(smtp_env SMTP_FROM)
  from_addr=$(printf '%s' "$from" | sed -n 's/.*<\([^>]*\)>.*/\1/p')
  from_addr=${from_addr:-$from}
  if [ -z "$host" ] || [ -z "$from_addr" ] || [ -z "$to" ]; then
    echo "$NOW не удалось отправить письмо-алерт: нет SMTP-настроек или адреса"
    return 0
  fi

  msg=$(mktemp)
  {
    printf 'From: %s\r\n' "$from"
    printf 'To: %s\r\n' "$to"
    printf 'Subject: =?UTF-8?B?%s?=\r\n' "$(printf 'mipsy: %s' "$subject" | base64 -w0)"
    printf 'Date: %s\r\n' "$(LC_ALL=C date -R)"
    printf 'MIME-Version: 1.0\r\nContent-Type: text/plain; charset=UTF-8\r\nContent-Transfer-Encoding: 8bit\r\n\r\n'
    printf '%s\r\n\r\nВремя: %s\r\n' "$body" "$NOW"
  } > "$msg"

  if [ "${DRY_RUN:-0}" = 1 ]; then
    echo "$NOW DRY_RUN: smtp://$host:$port, $user, $from_addr → $to"
    cat "$msg"
    rm -f "$msg"
    return 0
  fi

  # Пароль передаём через stdin-конфиг, а не аргументом: так его не видно в ps.
  if printf 'user = "%s:%s"\n' "$user" "$(printf '%s' "$pass" | sed 's/[\\"]/\\&/g')" \
      | curl -sS --max-time 30 --ssl-reqd --url "smtp://$host:$port" \
          --mail-from "$from_addr" --mail-rcpt "$to" --upload-file "$msg" -K - ; then
    echo "$NOW alert sent"
  else
    echo "$NOW не удалось отправить письмо-алерт"
  fi
  rm -f "$msg"
}

# 1. Доступность
CODE=$(curl -s -o /tmp/mipsy-health.json -w '%{http_code}' --max-time 20 "$URL")
CODE=${CODE:-000}
PREV=$(cat "$STATE" 2>/dev/null || echo ok)

if [ "$CODE" != "200" ]; then
  [ "$PREV" = "down" ] || send_alert "сайт не отвечает" "Проверка $URL вернула код $CODE. Контейнер: $(docker inspect -f '{{.State.Status}}' mipsy 2>/dev/null || echo 'не найден')."
  echo down > "$STATE"
  exit 1
fi

if [ "$PREV" = "down" ]; then
  send_alert "сайт снова работает" "Проверка $URL вернула 200."
fi
echo ok > "$STATE"

# 2. Новые ошибки в журнале приложения
ERRORS=$(docker exec mipsy node -e "
  const d = require('better-sqlite3')('/app/data/mipsy.db', { readonly: true });
  console.log(d.prepare(\"SELECT count(*) c FROM error_log WHERE seen = 0 AND created_at > datetime('now','-1 hour')\").get().c);
" 2>/dev/null | tr -dc '0-9')

if [ -n "${ERRORS:-}" ] && [ "$ERRORS" -gt 0 ]; then
  LAST_REPORT=$(cat /root/mipsy-errors.state 2>/dev/null || echo 0)
  if [ "$ERRORS" != "$LAST_REPORT" ]; then
    send_alert "ошибки в приложении" "За последний час новых ошибок: $ERRORS. Смотрите $SITE/admin/errors"
    echo "$ERRORS" > /root/mipsy-errors.state
  fi
else
  echo 0 > /root/mipsy-errors.state
fi

echo "$NOW ok · код $CODE · ошибок за час: ${ERRORS:-0}"
