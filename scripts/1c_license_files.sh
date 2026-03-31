#!/bin/bash
#
# Мониторинг 1С Предприятия 8.3 — файлы программных лицензий (*.lic)
#
# Режимы:
#   list                -> LLD-обнаружение файлов *.lic по диску (НЕ зависит от ring)
#   check <file.lic>    -> статус лицензии по файлу:
#                          OK / MISMATCH_HW / INVALID_RC_* / NOT_FOUND_IN_RING /
#                          CORRUPTED_OR_UNREADABLE / RING_LIST_FAILED_* /
#                          RING_LIST_BAD_FORMAT / SCRIPT_FORK_FAIL
#   status              -> глобальный статус получения списка лицензий через ring license list:
#                          OK / RING_NOT_FOUND / RING_LIST_FAILED_* /
#                          RING_LIST_BAD_FORMAT / SCRIPT_FORK_FAIL
#   meta                -> агрегированные метаданные по всем лицензиям в JSON:
#                          fingerprint, updated_at, data[{file}].pin / number / company / error / updated_at
#                          Используется общий JSON-cache с инкрементальным обновлением
#                          только изменившихся файлов лицензий
#   info                -> сводка по файлам лицензий (тип, количество пользователей, срок действия)
#   count               -> количество *.lic файлов в хранилище лицензий
#   fingerprint         -> sha256-отпечаток набора файлов лицензий (имя|размер|mtime)
#   newest_file         -> самый новый файл *.lic по mtime
#
# ВАЖНО:
# - Discovery (list) выполняется по диску, а не через ring — иначе LLD "умирает"
#   при проблемах ring / таймаутах / fork-ошибках Git Bash.
# - Для ring license list используется диск-кэш (атомарный) + fingerprint набора файлов.
# - Для режима meta используется единый JSON-cache:
#   * если fingerprint набора файлов не изменился — возвращается готовый cache
#   * если fingerprint изменился — пересчитываются только изменившиеся файлы
#     по их file_fp (имя|размер|mtime)
# - Для сборки meta требуется jq.
#
# (c) 2026, Долгий Владислав Геннадьевич

set -u

# -----------------------------
# Определение ОС (GNU/Linux или MS Windows Git-Bash/Cygwin/MSYS)
# -----------------------------
case "$(uname -s)" in
  Linux*)   IS_WINDOWS=0 ;;
  MINGW*|MSYS*|CYGWIN*) IS_WINDOWS=1 ;;
  *)        IS_WINDOWS=0 ;;
esac

# -----------------------------
# БАЗОВЫЕ ПАПКИ ДЛЯ ЛИЦЕНЗИЙ/КЭША/RING (Windows/Linux)
# -----------------------------
if [[ "${IS_WINDOWS:-0}" -eq 1 ]]; then
  LICENSE_DIR="/c/ProgramData/1C/licenses"
  ZBX_CACHE_BASE="${ZBX_CACHE_BASE:-/c/ProgramData/Zabbix/cache}"
  RING_CONF="/c/ProgramData/1C/1CE/ring-commands.cfg"
else
  LICENSE_DIR="/var/1C/licenses"
  ZBX_CACHE_BASE="${ZBX_CACHE_BASE:-/var/tmp/zabbix}"
  RING_CONF="/etc/1C/1CE/ring-commands.cfg"
fi

mkdir -p "$ZBX_CACHE_BASE" 2>/dev/null || true

# КЭШ ring license list (диск)
RING_LIST_DISK_CACHE="${RING_LIST_DISK_CACHE:-$ZBX_CACHE_BASE/1c_ring_license_list.cache}"
mkdir -p "$(dirname "$RING_LIST_DISK_CACHE")" 2>/dev/null || true

META_JSON_CACHE="${META_JSON_CACHE:-$ZBX_CACHE_BASE/1c_licenses_meta_cache.json}"

# Внутрипроцессный кэш (в рамках одного запуска)
RING_LIST_CACHE=""
RING_LIST_CACHE_SET=0

# -----------------------------
# Проблемы Git-Bash fork (если вдруг)
# -----------------------------
is_fork_failure_text() {
  grep -qiE 'child_copy|dofork|fork: retry|Resource temporarily unavailable|0xC0000142|Win32 error 299'
}

# -----------------------------
# Поиск ring.exe / ring (возвращает путь или пусто)
# -----------------------------
check_ring_license() {
  [[ -f "$RING_CONF" ]] || return 1

  local lic_tool
  lic_tool="$(grep -m1 "license-tools" "$RING_CONF" \
    | sed -r 's/.+file: //; s/\\/\//g; s/^(.{1}):/\/\1/')"

  [[ -n "$lic_tool" ]] || return 1

  ls "${lic_tool%/*/*}"/*ring*/ring* 2>/dev/null | head -n1
}

# -----------------------------
# Вспомогательные функции по файлам
# -----------------------------
licenses_count() {
  find "$LICENSE_DIR" -maxdepth 1 -name "*.lic" -print 2>/dev/null \
    | wc -l | awk '{print $1}'
}

newest_lic_file() {
  find "$LICENSE_DIR" -maxdepth 1 -name "*.lic" -print 2>/dev/null \
    | while read -r f; do
        [[ -f "$f" ]] || continue
        local mt
        mt="$(stat -c %Y "$f" 2>/dev/null || echo 0)"
        echo "$mt $(basename "$f")"
      done | sort -nr | head -n1 | awk '{print $2}'
}

licenses_fingerprint() {
  find "$LICENSE_DIR" -maxdepth 1 -name "*.lic" -print 2>/dev/null \
    | while read -r f; do
        [[ -f "$f" ]] || continue
        local base sz mt
        base="$(basename "$f")"
        sz="$(stat -c %s "$f" 2>/dev/null || echo 0)"
        mt="$(stat -c %Y "$f" 2>/dev/null || echo 0)"
        echo "$base|$sz|$mt"
      done \
    | sort \
    | sha256sum | awk '{print $1}'
}

license_file_fingerprint() {
  local file="$1"
  local full="$LICENSE_DIR/$file"
  [[ -f "$full" ]] || return 1

  local sz mt
  sz="$(stat -c %s "$full" 2>/dev/null || echo 0)"
  mt="$(stat -c %Y "$full" 2>/dev/null || echo 0)"

  printf '%s|%s|%s\n' "$file" "$sz" "$mt"
}

# -----------------------------
# ring license list (с диск-кэшем по fingerprint)
# Возвращает:
#   - нормализованный список строками: PIN-NUMBER file.lic
#   - или статус-строку ошибки: SCRIPT_FORK_FAIL / RING_LIST_FAILED_RC_* / RING_LIST_BAD_FORMAT
# -----------------------------
ring_license_list_out() {
  local ring="$1"
  local cache_file="$RING_LIST_DISK_CACHE"
  local meta_file="${cache_file}.meta"
  local tmp_file="${cache_file}.$$.$RANDOM.tmp"

  # 1) Внутрипроцессный кэш
  if [[ ${RING_LIST_CACHE_SET:-0} -eq 1 ]]; then
    printf '%s\n' "$RING_LIST_CACHE"
    return 0
  fi

  # Текущий fingerprint
  local fp_now fp_old
  fp_now="$(licenses_fingerprint 2>/dev/null || echo "")"

  # 2) Cache hit по fingerprint
  if [[ -s "$cache_file" && -s "$meta_file" && -n "$fp_now" ]]; then
    fp_old="$(cat "$meta_file" 2>/dev/null || echo "")"
    if [[ "$fp_old" == "$fp_now" ]]; then
      local cached
      cached="$(cat "$cache_file" 2>/dev/null || true)"
      RING_LIST_CACHE="$cached"
      RING_LIST_CACHE_SET=1
      printf '%s\n' "$cached"
      return 0
    fi
  fi

  # 3) Запускаем ring list
  local raw rc out
  raw=$("$ring" license list --send-statistics false 2>&1)
  rc=$?

  # fork/msys проблемы (git-bash)
  if printf '%s' "$raw" | is_fork_failure_text; then
    echo "SCRIPT_FORK_FAIL"
    return 0
  fi

  # нормализуем переводы строк
  raw="$(printf '%s' "$raw" | tr -d '\r')"

  # если ring list упал — не кэшируем
  if [[ $rc -ne 0 ]]; then
    echo "RING_LIST_FAILED_RC_${rc}"
    return 0
  fi

  # 4) Нормализуем вывод в компактный ASCII-формат:
  #    PIN-NUMBER file.lic
  out="$(printf '%s\n' "$raw" | awk '
    match($0, /^([0-9]+-[0-9]+).*"([0-9]{6,}\.lic)"/, a) { print a[1] " " a[2] }
  ')"

  # Должна быть хотя бы одна валидная строка
  if ! printf '%s\n' "$out" | grep -qE '^[0-9]+-[0-9]+ [0-9]{6,}\.lic$'; then
    echo "RING_LIST_BAD_FORMAT"
    return 0
  fi

  # 5) Пишем кэш атомарно
  printf '%s\n' "$out" > "$tmp_file" 2>/dev/null || true
  mv -f "$tmp_file" "$cache_file" 2>/dev/null || true

  # meta (fingerprint) атомарно
  if [[ -n "$fp_now" ]]; then
    local tmp_meta="${meta_file}.$$.$RANDOM.tmp"
    printf '%s' "$fp_now" > "$tmp_meta" 2>/dev/null || true
    mv -f "$tmp_meta" "$meta_file" 2>/dev/null || true
  fi

  # внутрипроцессный кэш
  RING_LIST_CACHE="$out"
  RING_LIST_CACHE_SET=1

  printf '%s\n' "$out"
}

# Возвращает:
#  - stdout: нормализованный list
#  - или stdout: код ошибки (SCRIPT_FORK_FAIL / RING_LIST_FAILED_RC_* / RING_LIST_BAD_FORMAT)
#  - return 0 при успехе, 1 при ошибке
get_ring_list_or_error() {
  local ring="$1"
  local out
  out="$(ring_license_list_out "$ring")"

  case "$out" in
    SCRIPT_FORK_FAIL|RING_LIST_BAD_FORMAT|RING_LIST_FAILED_RC_*)
      echo "$out"
      return 1
      ;;
    *)
      echo "$out"
      return 0
      ;;
  esac
}

# Поиск PIN/NUMBER по файлу из вывода ring list
pin_number_by_file_out() {
  local out="$1"
  local target="$2"

  printf '%s\n' "$out" | awk -v file="$target" '
    $2 == file {
      split($1, a, "-")
      print a[1], a[2]
      exit 0
    }
    END { exit 1 }
  '
}

# -----------------------------
# Основные Zabbix-режимы
# -----------------------------
license_check_by_file() {
  local ring="$1"
  local file="$2"

  local out pin number
  out="$(get_ring_list_or_error "$ring")" || { echo "$out"; return 0; }

  if ! read -r pin number < <(pin_number_by_file_out "$out" "$file"); then
    if [[ -f "$LICENSE_DIR/$file" ]]; then
      echo "CORRUPTED_OR_UNREADABLE"
    else
      echo "NOT_FOUND_IN_RING"
    fi
    return 0
  fi

  local name vrc status
  name="${pin}-${number}"

  "$ring" license validate --name "$name" --send-statistics false >/dev/null 2>&1
  vrc=$?

  case "$vrc" in
    0) status="OK" ;;
    1) status="MISMATCH_HW" ;;
    *) status="INVALID_RC_${vrc}" ;;
  esac

  echo "$status"
  return 0
}

ring_list_status() {
  local ring="$1"
  local out
  out="$(get_ring_list_or_error "$ring")" || { echo "$out"; return 0; }
  echo "OK"
}

get_license_company() {
  local ring="$1"
  local name="$2"

  local raw_file="$ZBX_CACHE_BASE/1c_ring_license_info_${name}.raw"
  local raw rc company

  local attempt
  for attempt in 1 2 3; do
    if [[ "${IS_WINDOWS:-0}" -eq 1 ]]; then
      cmd.exe //d //c "ring license info --name $name --send-statistics false" > "$raw_file" 2>&1
      rc=$?
      raw="$(iconv -f CP1251 -t UTF-8 "$raw_file" 2>/dev/null || cat "$raw_file" 2>/dev/null)"
    else
      raw=$("$ring" license info --name "$name" --send-statistics false 2>&1)
      rc=$?
    fi

    raw="$(printf '%s' "$raw" | tr -d '\r')"

    if [[ $rc -eq 0 ]]; then
      break
    fi

    sleep $((attempt * 1))
  done

  rm -f "$raw_file" 2>/dev/null || true

  if [[ $rc -ne 0 ]]; then
    echo "RING_INFO_FAILED_RC_${rc}"
    return 1
  fi

  company="$(printf '%s\n' "$raw" | awk -F': ' '
    BEGIN{IGNORECASE=1}
    /Компания/ {print $2; exit}
  ')"

  if [[ -z "$company" ]]; then
    echo "RING_INFO_BAD_FORMAT"
    return 1
  fi

  sleep 0.2
  printf '%s\n' "$company"
  return 0
}

metaall() {
  local ring="$1"
  local out current_fp now tmp_cache old_cache

  command -v jq >/dev/null 2>&1 || {
    printf '{"status":"JQ_NOT_FOUND","fingerprint":"","updated_at":%s,"data":{}}\n' "$(date +%s)"
    return 0
  }

  out="$(get_ring_list_or_error "$ring")" || {
    printf '{"status":"%s","fingerprint":"","updated_at":%s,"data":{}}\n' "$out" "$(date +%s)"
    return 0
  }

  current_fp="$(licenses_fingerprint 2>/dev/null || echo "")"
  now="$(date +%s)"
  old_cache="$META_JSON_CACHE"
  tmp_cache="${META_JSON_CACHE}.$$.$RANDOM.tmp"

  # Если общий cache актуален по fingerprint — просто отдаём его
  if [[ -s "$old_cache" ]]; then
    local cached_fp
    cached_fp="$(jq -r '.fingerprint // ""' "$old_cache" 2>/dev/null || echo "")"
    if [[ -n "$cached_fp" && "$cached_fp" == "$current_fp" ]]; then
      cat "$old_cache"
      return 0
    fi
  fi

  # Если старого cache нет — создаём пустую основу
  if [[ ! -s "$old_cache" ]]; then
    printf '{"status":"EMPTY","fingerprint":"","updated_at":0,"data":{}}' > "$old_cache"
  fi

  local files=()
  while IFS= read -r f; do
    [[ -f "$f" ]] && files+=("$f")
  done < <(find "$LICENSE_DIR" -maxdepth 1 -name "*.lic" -print 2>/dev/null | sort)

  local entries='{}'
  local lic_file file pin number name company error file_fp
  local old_file_fp old_pin old_number old_company old_error old_updated

  for lic_file in "${files[@]}"; do
    file="$(basename "$lic_file")"
    file_fp="$(license_file_fingerprint "$file" 2>/dev/null || echo "")"

    old_file_fp="$(jq -r --arg f "$file" '.data[$f].file_fp // ""' "$old_cache" 2>/dev/null || echo "")"

    # Если file_fp совпал — переиспользуем старую запись
    if [[ -n "$file_fp" && "$file_fp" == "$old_file_fp" ]]; then
      old_pin="$(jq -r --arg f "$file" '.data[$f].pin // ""' "$old_cache" 2>/dev/null || echo "")"
      old_number="$(jq -r --arg f "$file" '.data[$f].number // ""' "$old_cache" 2>/dev/null || echo "")"
      old_company="$(jq -r --arg f "$file" '.data[$f].company // ""' "$old_cache" 2>/dev/null || echo "")"
      old_error="$(jq -r --arg f "$file" '.data[$f].error // ""' "$old_cache" 2>/dev/null || echo "")"
      old_updated="$(jq -r --arg f "$file" '.data[$f].updated_at // 0' "$old_cache" 2>/dev/null || echo "0")"

      entries="$(jq \
        --arg f "$file" \
        --arg file_fp "$file_fp" \
        --arg pin "$old_pin" \
        --arg number "$old_number" \
        --arg company "$old_company" \
        --arg error "$old_error" \
        --argjson updated_at "${old_updated:-0}" \
        '. + {
          ($f): {
            file_fp: $file_fp,
            pin: $pin,
            number: $number,
            company: $company,
            error: $error,
            updated_at: $updated_at
          }
        }' <<<"$entries")"
      continue
    fi

    # Иначе пересчитываем только этот файл
    pin=""
    number=""
    company=""
    error=""

    if ! read -r pin number < <(pin_number_by_file_out "$out" "$file"); then
      if [[ -f "$LICENSE_DIR/$file" ]]; then
        error="NOT_FOUND_IN_RING"
      else
        error="FILE_NOT_FOUND"
      fi
    else
      name="${pin}-${number}"
      if company="$(get_license_company "$ring" "$name" 2>/dev/null)"; then
        error=""
      else
        error="$company"
        company=""
      fi
    fi

    entries="$(jq \
      --arg f "$file" \
      --arg file_fp "$file_fp" \
      --arg pin "$pin" \
      --arg number "$number" \
      --arg company "$company" \
      --arg error "$error" \
      --argjson updated_at "$now" \
      '. + {
        ($f): {
          file_fp: $file_fp,
          pin: $pin,
          number: $number,
          company: $company,
          error: $error,
          updated_at: $updated_at
        }
      }' <<<"$entries")"
  done

  jq -n \
    --arg status "OK" \
    --arg fingerprint "$current_fp" \
    --argjson updated_at "$now" \
    --argjson data "$entries" \
    '{
      status: $status,
      fingerprint: $fingerprint,
      updated_at: $updated_at,
      data: $data
    }' > "$tmp_cache"

  mv -f "$tmp_cache" "$META_JSON_CACHE" 2>/dev/null || true
  cat "$META_JSON_CACHE"
}
# -----------------------------
# Discovery: список файлов *.lic в JSON (LLD) — строго по диску
# -----------------------------
get_license_list() {
  find "$LICENSE_DIR" -maxdepth 1 -name "*.lic" -print 2>/dev/null \
    | awk '
      BEGIN { print "{ \"data\": ["; n = 0 }
      {
        gsub(/\r/, "")
        sub(/^.*\//, "", $0)
        if ($0 ~ /^[0-9]{6,}\.lic$/) {
          printf "%s{ \"{#FILE}\": \"%s\" }", (n++ ? "," : ""), $0
        }
      }
      END { print "] }" }
    '
}

# -----------------------------
# Сводка по файлам
# -----------------------------
get_licenses_info() {
  find "$LICENSE_DIR" -maxdepth 1 -name "*.lic" -print 2>/dev/null \
    | sort -u \
    | while read -r lic_file; do
        [[ -f "$lic_file" ]] || continue
        local lic_name info lic_type seats valid_till
        lic_name="$(basename "$lic_file")"
        info="$(sed -re 's/\r//g' "$lic_file")"

        lic_type="$(awk -F': ' 'BEGIN{IGNORECASE=1} /Тип лицензии/ {print $2; exit}' <<<"$info")"
        seats="$(awk -F': ' 'BEGIN{IGNORECASE=1} /Количество пользователей/ {gsub(/[^0-9]/,"",$2); print $2; exit}' <<<"$info")"
        seats="${seats:-0}"
        valid_till="$(awk -F': ' 'BEGIN{IGNORECASE=1} /Срок действия|Valid till/ {print $2; exit}' <<<"$info")"
        valid_till="${valid_till:-не ограничен}"

        echo "LIC:${lic_name}:${seats}:${valid_till}"

        if echo "$lic_type" | grep -qi 'сервер'; then
          echo "CNT:server:1"
        else
          echo "CNT:client:${seats}"
        fi
      done | awk -F: -v OFS=: '
        BEGIN { server=0; client=0 }
        $1=="LIC" { print $2,$3,$4; next }
        $1=="CNT" && $2=="server" { server+=1; next }
        $1=="CNT" && $2=="client" { client+=$3; next }
        END { print "summary", server?server:0, client?client:0 }
      '
}

# ----------------- main -----------------
ACTION="${1:-}"
ARG2="${2:-}"

RING_BIN=""
case "$ACTION" in
  check|status|meta)
    RING_BIN="$(check_ring_license)" || { echo "RING_NOT_FOUND"; exit 0; }
    ;;
esac

case "$ACTION" in
  status)       ring_list_status "$RING_BIN" ;;
  list)         get_license_list ;;
  check)        license_check_by_file "$RING_BIN" "$ARG2" ;;
  info)         get_licenses_info ;;
  meta)			metaall "$RING_BIN" ;;
  count)        licenses_count ;;
  fingerprint)  licenses_fingerprint ;;
  newest_file)  newest_lic_file ;;
  *)
    echo "Usage: $0 {check|meta|list|status|info|count|fingerprint|newest_file} [file.lic]"
    exit 1
    ;;
esac
