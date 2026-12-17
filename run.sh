#!/bin/bash
# Ежедневное обновление игровых баз console-games: pull -> парсер -> v2 -> git push
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
cd "$(dirname "$0")"

# Взаимная блокировка (оба бота не должны работать одновременно)
LOCK_FILE="/tmp/rutracker-scraper.lock"
exec 200>"$LOCK_FILE"
if ! flock -w 7200 200; then
    echo "[$(date)] Другой парсер всё ещё активен спустя 2 часа ожидания. Выход."
    exit 1
fi

# Очистка осиротевших временных папок браузера/xvfb
rm -rf /tmp/tmp* /tmp/playwright* /tmp/xvfb* 2>/dev/null || true

if [ -f .env ]; then
    set -a
    . ./.env
    set +a
    export PYTHONUNBUFFERED=1
fi

# Проверяем и включаем sparse-checkout
if [ -d .git ] && ! git sparse-checkout list >/dev/null 2>&1; then
    echo "[$(date)] Настройка sparse-checkout..."
    git sparse-checkout init --cone 2>/dev/null || true
    git sparse-checkout set core data platforms scripts tests 2>/dev/null || true
fi

# Надёжные настройки Git для HTTP/1.1 (предотвращает обрывы HTTP/2) и лечение зависшего rebase
git config http.version HTTP/1.1 2>/dev/null || true
git config http.postBuffer 524288000 2>/dev/null || true
if [ -d .git/rebase-merge ] || [ -d .git/rebase-apply ]; then
    echo "[$(date)] Обнаружен незавершённый rebase — восстанавливаем ветку main..."
    git rebase --abort 2>/dev/null || rm -rf .git/rebase-merge .git/rebase-apply
    git checkout main 2>/dev/null || true
fi

echo "[$(date)] Обновление кода из репозитория..."
if ! timeout 120 git pull --rebase origin main; then
    git rebase --abort 2>/dev/null || true
fi

echo "[$(date)] Запуск парсера консольных игр..."
PYTHON_EXEC="./venv/bin/python3"
if [ ! -f "$PYTHON_EXEC" ]; then
    PYTHON_EXEC="python3"
fi

if command -v xvfb-run >/dev/null 2>&1; then
    timeout 7200 xvfb-run -a $PYTHON_EXEC scraper.py "$@" 200>&-
else
    timeout 7200 $PYTHON_EXEC scraper.py "$@" 200>&-
fi

echo "[$(date)] Обновление индексов ромсетов и генерация каталога v2..."
$PYTHON_EXEC scripts/retro_catalog_builder/rutracker_romset_fetcher.py \
    --data-dir data --stats-file data/console_games_stats.json \
    --out-dir data/.cache/romset_manifests --max-per-console 10 --max-new 15 || true
$PYTHON_EXEC scripts/retro_catalog_builder/build_v2.py \
    --input-dir data --output-dir data/v2 \
    --torrents-dir data/.cache/romset_manifests \
    --libretro-index-dir data/.cache/libretro_index \
    --report || echo "[$(date)] WARNING: build_v2 failed (v1 unaffected)"

rm -rf /tmp/tmp* /tmp/playwright* /tmp/xvfb* 2>/dev/null || true
truncate -s 0 /var/lib/docker/containers/*/*-json.log 2>/dev/null || true

echo "[$(date)] Проверка изменений..."
git add data/*_games.json data/v2/*_games.json data/console_games_stats.json changes.txt run.sh scripts/retro_catalog_builder/ .gitignore 2>/dev/null || true

if git diff --staged --quiet; then
    echo "[$(date)] Изменений нет — коммит не требуется."
else
    echo "[$(date)] Выгрузка изменений на GitHub..."
    git commit -m "Auto-update console-games: $(date +'%Y-%m-%d %H:%M:%S')"
    timeout 60 git fetch origin main || true
    if ! git rebase -X theirs origin/main; then
        git rebase --abort 2>/dev/null || true
        git merge --no-edit -X ours origin/main || true
    fi
    if timeout 240 git push origin main; then
        git gc --auto 2>/dev/null || true
        echo "[$(date)] Успешно завершено!"
    else
        echo "[$(date)] ОШИБКА: git push не удался!"
    fi
fi

# Ротация лога: оставляем последние 3000 строк
LOG_FILE="$(pwd)/cron_log.txt"
if [ -f "$LOG_FILE" ] && [ "$(wc -l < "$LOG_FILE")" -gt 4000 ]; then
    tail -n 3000 "$LOG_FILE" > "${LOG_FILE}.tmp" && mv "${LOG_FILE}.tmp" "$LOG_FILE"
fi
