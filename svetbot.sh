#!/bin/sh
# svetbot: Telegram-бот для роутера. Следит за светом, интернетом и устройствами.
# Работает в busybox ash, из зависимостей только curl.

DIR=${SVETBOT_DIR:-/etc/svetbot}
. "$DIR/config" || exit 1
: "${TOKEN:?нет TOKEN в config}" "${CHAT_ID:?нет CHAT_ID в config}"

API=${API:-https://api.telegram.org}
BEAT_EVERY=${BEAT_EVERY:-60}      # как часто писать отметку "я жив", сек
POLL=${POLL:-25}                  # long polling, сек
NET_MIN=${NET_MIN:-120}           # обрывы интернета короче этого не считаем
SCAN_WAIT=${SCAN_WAIT:-8}         # сколько ждать ответов устройств
LAN_IF=${LAN_IF:-br-lan}
LEASES=${LEASES:-/tmp/dhcp.leases}
PROC=${PROC:-/proc}
SYSNET=${SYSNET:-/sys/class/net}
export TZ="${TZ_BOT:-EET-2EEST,M3.5.0/3,M10.5.0/4}"

BEAT=$DIR/beat          # "время boot_id" последней отметки
LOG=$DIR/outages        # "начало конец" по строке на отключение
KNOWN=$DIR/known        # MAC-адреса, о которых уже сообщали
ADBLOCK=${ADBLOCK:-/etc/init.d/adblock}   # служба блокировщика рекламы
PLANNED=$DIR/planned    # есть файл = перезагрузку попросили через бота
BLOCKED=$DIR/blocked    # MAC заблокированных устройств, по строке
DEVMAP=$DIR/devmap      # нумерация из последнего /devices: "N MAC IP имя"
BL_TABLE="inet svetbot" # таблица nftables под блокировки
TMP=/tmp/svetbot.$$
mkdir -p "$TMP"
trap 'rm -rf "$TMP"' EXIT
trap 'exit 0' INT TERM

OFFSET=0; CLOCK=; QUEUE=; NET_LOST=; LAST_BEAT=0; LAST_HC=-999
NL='
'

# --- Время. У роутера нет батарейки, после включения его часы врут,
# поэтому берём время из ответов Telegram и считаем от аптайма.
uptime_s() { cut -d. -f1 "$PROC/uptime"; }
now() { echo $((CLOCK + $(uptime_s))); }

sync_clock() {
    e=$(tr -d '\r' < "$TMP/head" | awk 'tolower($1)=="date:" {
        m=(index("JanFebMarAprMayJunJulAugSepOctNovDec",$4)+2)/3
        y=$5; d=$3; split($6,t,":")
        if (m<=2) { y--; m+=12 }
        days=365*y+int(y/4)-int(y/100)+int(y/400)+int((153*(m-3)+2)/5)+d-1-719468
        printf "%d", days*86400+t[1]*3600+t[2]*60+t[3]; exit }')
    [ -n "$e" ] && CLOCK=$((e - $(uptime_s)))
}

# --- Telegram. URL с токеном идёт через stdin, чтобы не светился в ps.
api() {
    m=$1; shift
    printf 'url = "%s/bot%s/%s"\n' "$API" "$TOKEN" "$m" |
        curl -sS $CURL_OPTS -K - --connect-timeout 10 -m $((POLL + 10)) \
            -D "$TMP/head" "$@" 2>"$TMP/err" >"$TMP/out" || return 1
    sync_clock
    grep -q '"ok":true' "$TMP/out"
}
send() {
    api sendMessage --data-urlencode "chat_id=$CHAT_ID" --data-urlencode "text=$1"
}
send_kb() {   # $1 текст, $2 JSON инлайн-клавиатуры
    api sendMessage --data-urlencode "chat_id=$CHAT_ID" \
        --data-urlencode "text=$1" --data-urlencode "reply_markup=$2"
}
notify() { QUEUE="$QUEUE${QUEUE:+$NL$NL}$1"; }   # уйдёт, как только будет связь
flush() { [ -z "$QUEUE" ] || { send "$QUEUE" && QUEUE=; }; }

# --- Формат
dur() {
    s=$1; d=$((s / 86400)); h=$((s % 86400 / 3600)); mi=$((s % 3600 / 60))
    if [ $d -gt 0 ]; then echo "$d д $h ч $mi мин"
    elif [ $h -gt 0 ]; then echo "$h ч $mi мин"
    elif [ $mi -gt 0 ]; then echo "$mi мин"
    else echo "$s сек"; fi
}
at() { date -d "@$1" '+%d.%m %H:%M'; }

# --- Свет
write_beat() {
    n=$(now)
    [ $((n - LAST_BEAT)) -lt "$BEAT_EVERY" ] && return
    # через mv: если свет пропадёт посреди записи, старая отметка уцелеет
    echo "$n $BOOT_ID" > "$BEAT.new" && mv "$BEAT.new" "$BEAT" && sync
    LAST_BEAT=$n
}
check_power() {
    BOOT_ID=$(cat "$PROC/sys/kernel/random/boot_id")
    old=; old_id=
    [ -f "$BEAT" ] && read -r old old_id < "$BEAT"
    if [ -z "$old" ]; then
        notify "👋 Бот запущен. Слежу за светом. Команды: /help"
    elif [ "$old_id" != "$BOOT_ID" ]; then
        up=$CLOCK                       # момент загрузки ядра
        [ "$up" -lt "$old" ] && up=$old
        if [ -f "$PLANNED" ]; then
            notify "🔄 Роутер перезагрузился"
        else
            echo "$old $up" >> "$LOG"
            notify "💡 Свет есть!
Пропал: ~$(at "$old")
Появился: $(at "$up")
Не было: ~$(dur $((up - old)))"
        fi
    fi
    rm -f "$PLANNED"
}
total_since() {   # $1 = с какого момента; печатает "сколько_раз секунд"
    [ -f "$LOG" ] || { echo "0 0"; return; }
    awk -v f="$1" '$2>f { s=$1<f?f:$1; n++; t+=$2-s } END { printf "%d %d\n", n, t }' "$LOG"
}
cmd_stats() {
    n=$(now)
    echo "📊 Отключения света"
    for p in 1 7 30; do
        set -- $(total_since $((n - p * 86400)))
        case $p in 1) l="За сутки";; *) l="За $p дней";; esac
        echo "$l: $1 раз, всего $(dur "$2")"
    done
    [ -s "$LOG" ] || return
    echo; echo "Последние:"
    tail -n 10 "$LOG" | while read -r a b; do
        echo "• $(at "$a") → $(at "$b") ($(dur $((b - a))))"
    done
}

# --- Устройства
# Кто к какой сети подключён. В $TMP/nets порядок сетей, в $TMP/macnet
# строки "MAC сеть". Wi-Fi берём из списка клиентов точки, кабель из моста.
scan_nets() {
    : > "$TMP/nets"; : > "$TMP/macnet"; : > "$TMP/ports"
    iwinfo 2>/dev/null | sed -n 's/^\([^ ]*\) .*ESSID: "\(.*\)".*/\1 \2/p' > "$TMP/aps"
    while read -r ifc ssid; do
        case $(iwinfo "$ifc" info 2>/dev/null </dev/null | grep -o '([0-9.]* GHz)' | head -n 1) in
            "(2."*) band=" (2.4 ГГц)" ;;
            "(5."*) band=" (5 ГГц)" ;;
            *)      band= ;;
        esac
        net="📶 $ssid$band"
        echo "$net" >> "$TMP/nets"
        iwinfo "$ifc" assoclist 2>/dev/null </dev/null |
            awk '$1 ~ /^[0-9A-Fa-f][0-9A-Fa-f]:/ {print tolower($1)}' |
            while read -r m; do echo "$m $net"; done >> "$TMP/macnet"
    done < "$TMP/aps"
    echo "🔌 Кабель" >> "$TMP/nets"
    # в мосту помним и порт: телефон, только что ушедший с Wi-Fi, ещё
    # висит в ARP, и без этой проверки он попал бы в "Кабель"
    for d in "$SYSNET/$LAN_IF/brif"/*; do
        [ -f "$d/port_no" ] || continue
        echo "$(($(cat "$d/port_no"))) ${d##*/}" >> "$TMP/ports"
    done
    brctl showmacs "$LAN_IF" 2>/dev/null |
        awk -v pf="$TMP/ports" -v af="$TMP/aps" '
            BEGIN { while ((getline l < af) > 0) { split(l,a," "); wifi[a[1]]=1 }
                    while ((getline l < pf) > 0) { split(l,a," "); port[a[1]]=a[2] } }
            $3=="no" && port[$1]!="" && !(port[$1] in wifi) { print tolower($2), "🔌 Кабель" }' >> "$TMP/macnet"
}
cmd_devices() {
    # пингуем всех, чтобы роутер перепроверил, кто на месте: телефоны
    # на ping могут молчать, но на ARP отвечают
    for ip in $({ awk '{print $3}' "$LEASES"
                  awk -v i="$LAN_IF" '$6==i {print $1}' "$PROC/net/arp"; } 2>/dev/null | sort -u); do
        ping -c 1 -W 1 "$ip" >/dev/null 2>&1 &
    done
    sleep "$SCAN_WAIT"
    scan_nets
    f=$LEASES; [ -f "$f" ] || { : > "$TMP/none"; f=$TMP/none; }
    : > "$DEVMAP"
    awk -v i="$LAN_IF" -v lf="$f" -v bl="$BLOCKED" -v dm="$DEVMAP" -v kb="$TMP/kb.json" \
        -v nf="$TMP/nets" -v mf="$TMP/macnet" '
        BEGIN {
            while ((getline m < bl) > 0) { gsub(/ /,"",m); blocked[tolower(m)]=1 }
            while ((getline m < nf) > 0) if (!(m in seen)) { seen[m]=1; net[++nn]=m }
            net[++nn]="❔ Сеть не определена"
            while ((getline m < mf) > 0) {
                k=substr(m,1,17); if (!(k in at)) at[k]=substr(m,19) } }
        FILENAME==lf { name[tolower($2)]=$4; next }
        $6==i && $3=="0x2" {
            m=tolower($4)      # один MAC с несколькими IP = одно устройство
            if (m in idx) { ips[idx[m]]=ips[idx[m]] ", " $1; next }
            c++; idx[m]=c; dmac[c]=m; dip[c]=ips[c]=$1
            g[c]=(dmac[c] in at) ? at[dmac[c]] : net[nn]; cnt[g[c]]++ }
        END {
            for (k=1; k<=nn; k++) {
                if (!cnt[net[k]]) continue
                r=r "\n\n" net[k] ": " cnt[net[k]]
                for (j=1; j<=c; j++) {
                    if (g[j]!=net[k]) continue
                    mac=dmac[j]; x=name[mac]; if (x=="" || x=="*") x="без имени"
                    n++; print n, mac, dip[j], x >> dm
                    tag = blocked[mac] ? "  ⛔заблокирован" : ""
                    r=r "\n" n ". " x tag "\n    " ips[j] "  " mac
                    safe=x; gsub(/["\\]/,"",safe)
                    if (blocked[mac]) btn="{\"text\":\"✅ Вернуть " safe "\",\"callback_data\":\"u:" mac "\"}"
                    else              btn="{\"text\":\"⛔ Отключить " safe "\",\"callback_data\":\"b:" mac "\"}"
                    rows=rows (rows?",":"") "[" btn "]"
                }
            }
            printf "{\"inline_keyboard\":[%s]}", rows > kb
            printf "📱 Сейчас в сети: %d%s\n\nЖми кнопку под списком, или: /block <имя|номер>\n/blocked — кто отключён", n, r }' "$f" "$PROC/net/arp"
}

# --- Блокировка устройств (nftables-дроп по MAC + deauth с Wi-Fi) ---
deauth_mac() {   # $1 = MAC: сбросить с Wi-Fi, чтобы отвал был мгновенным
    for ifc in $(iwinfo 2>/dev/null | awk '/ESSID/{print $1}'); do
        ubus call "hostapd.$ifc" del_client \
            "{\"addr\":\"$1\",\"deauthenticate\":true,\"ban_time\":60000}" >/dev/null 2>&1
    done
}
apply_blocks() {   # создать таблицу (если нет) и залить в неё список из файла
    command -v nft >/dev/null || return
    if ! nft list table $BL_TABLE >/dev/null 2>&1; then
        nft add table $BL_TABLE
        nft add set $BL_TABLE blocked '{ type ether_addr; }'
        nft add chain $BL_TABLE fwd '{ type filter hook forward priority -1; policy accept; }'
        nft add rule $BL_TABLE fwd ether saddr @blocked drop
        nft add rule $BL_TABLE fwd ether daddr @blocked drop
        nft add chain $BL_TABLE inp '{ type filter hook input priority -1; policy accept; }'
        nft add rule $BL_TABLE inp ether saddr @blocked drop
    fi
    nft flush set $BL_TABLE blocked 2>/dev/null
    [ -f "$BLOCKED" ] || return
    while read -r m; do
        m=$(echo "$m" | tr -d ' '); [ -n "$m" ] || continue
        nft add element $BL_TABLE blocked "{ $m }" 2>/dev/null
        deauth_mac "$m"
    done < "$BLOCKED"
}
by_name() {   # $1 = подстрока имени -> RMAC/RNAME, либо RERR (нет/неоднозначно)
    q=$(echo "$1" | tr 'A-Z' 'a-z'); n=0; RMAC=; RNAME=; list=
    while read -r idx mac ip rest; do
        [ -n "$rest" ] || continue
        case $(echo "$rest" | tr 'A-Z' 'a-z') in
            *"$q"*) n=$((n+1)); RMAC=$mac; RNAME=$rest; list="$list
• $rest" ;;
        esac
    done < "$DEVMAP"
    if [ "$n" -eq 0 ]; then RMAC=; RERR="Не нашёл устройство с именем «$1». Глянь /devices."
    elif [ "$n" -gt 1 ]; then RMAC=; RERR="Под «$1» подходит несколько:$list
Уточни имя или нажми кнопку в /devices."
    fi
}
resolve() {   # $1 = имя|номер|MAC|IP -> RMAC RNAME RIP; код 0 если нашли MAC
    RMAC=; RNAME=; RIP=; RERR=; orig=$1
    case $orig in
        *:*:*:*)     RMAC=$(echo "$orig" | tr 'A-F' 'a-f') ;;
        *.*.*.*)     RIP=$orig
                     RMAC=$(awk -v ip="$orig" -v i="$LAN_IF" '$1==ip && $6==i{print tolower($4); exit}' "$PROC/net/arp")
                     [ -n "$RMAC" ] || RERR="По адресу $orig никого не вижу. /devices." ;;
        ''|*[!0-9]*) by_name "$orig" ;;
        *)           set -- $(awk -v n="$orig" '$1==n{print $2, $3; for(k=4;k<=NF;k++)printf "%s ",$k}' "$DEVMAP")
                     RMAC=$1; RIP=$2; shift 2 2>/dev/null; RNAME=$*
                     [ -n "$RMAC" ] || RERR="Нет устройства №$orig в списке. Обнови /devices." ;;
    esac
    [ -z "$RMAC" ] || [ -n "$RNAME" ] || RNAME=$(awk -v m="$RMAC" '$2==m{for(k=4;k<=NF;k++)printf "%s ",$k; exit}' "$DEVMAP")
    [ -n "$RNAME" ] || RNAME="устройство"
    [ -n "$RMAC" ]
}
cmd_block() {
    resolve "$1" || { send "${RERR:-Не нашёл «$1». Сначала /devices.}"; return; }
    if grep -qix "$RMAC" "$BLOCKED" 2>/dev/null; then send "⛔ $RNAME уже отключён ($RMAC)"; return; fi
    echo "$RMAC" >> "$BLOCKED"; sync
    apply_blocks
    send "⛔ Отключил: $RNAME
$RMAC — сети больше нет.
Вернуть: /unblock $RMAC"
}
cmd_unblock() {
    resolve "$1" || { send "${RERR:-Не нашёл «$1»}"; return; }
    if [ -f "$BLOCKED" ]; then grep -vix "$RMAC" "$BLOCKED" > "$BLOCKED.new" 2>/dev/null; mv "$BLOCKED.new" "$BLOCKED"; sync; fi
    apply_blocks
    send "✅ Включил обратно: $RNAME
$RMAC — доступ в сеть вернулся"
}
cmd_blocked() {
    if [ ! -s "$BLOCKED" ]; then echo "🔓 Отключённых устройств нет"; return; fi
    echo "⛔ Отключены:"
    while read -r m; do [ -n "$m" ] || continue
        nm=$(awk -v x="$m" '$2==x{for(k=4;k<=NF;k++)printf "%s ",$k; exit}' "$DEVMAP")
        [ -n "$nm" ] || nm="?"
        echo "• $nm  $m"
    done < "$BLOCKED"
    echo
    echo "Вернуть: /unblock <MAC или номер из /devices>"
}
check_new() {
    [ -s "$LEASES" ] || return
    if [ ! -f "$KNOWN" ]; then          # первый запуск: запоминаем молча
        awk '{print tolower($2)}' "$LEASES" > "$KNOWN"; return
    fi
    while read -r _ mac ip name _; do
        mac=$(echo "$mac" | tr A-F a-f)
        grep -qxF "$mac" "$KNOWN" && continue
        echo "$mac" >> "$KNOWN"
        [ "$name" = "*" ] && name="без имени"
        notify "🆕 Новое устройство: $name
$ip  $mac"
    done < "$LEASES"
}

# --- Реклама (пакет adblock). Выключение через uci, поэтому переживает ребут
cmd_ads() {   # $1 = on | off | пусто
    [ -x "$ADBLOCK" ] || { echo "Блокировщик рекламы не установлен (пакет adblock)"; return; }
    case $1 in
        on|off)
            [ "$1" = on ] && v=1 || v=0
            if uci set adblock.global.adb_enabled=$v && uci commit adblock &&
                "$ADBLOCK" restart </dev/null >/dev/null 2>&1; then
                if [ $v = 1 ]; then echo "🛡 Включаю блокировку рекламы. Списки загрузятся за пару минут, проверить: /ads"
                else echo "⚪ Выключаю блокировку рекламы. Вернуть: /ads on"; fi
            else echo "⚠️ Не вышло переключить блокировку рекламы"; fi ;;
        '')
            if [ "$(uci -q get adblock.global.adb_enabled)" = 1 ]; then
                echo "🛡 Блокировка рекламы включена"
                "$ADBLOCK" status 2>/dev/null </dev/null | awk -F ' *: *' '
                    /adblock_status/  { st=$2; if (st=="processing") print "Списки ещё загружаются"
                                        else if (st!="enabled") print "Состояние: " st }
                    /blocked_domains/ && st=="enabled" { print "Доменов в списке: " $2 }'
                echo "Выключить: /ads off"
            else echo "⚪ Блокировка рекламы выключена
Включить: /ads on"; fi ;;
        *) echo "Так: /ads, /ads on или /ads off" ;;
    esac
}

# --- Команды
cmd_status() {
    set -- $(total_since $(($(now) - 86400)))
    echo "💡 Свет есть уже $(dur "$(uptime_s)") (с $(at "$CLOCK"))"
    echo "За сутки не было: $(dur "$2")"
    echo "Нагрузка: $(cut -d' ' -f1-3 "$PROC/loadavg")"
    awk '/^MemTotal/{t=$2} /^MemFree|^Buffers|^Cached/{f+=$2}
         END{printf "Память: свободно %d из %d МБ\n", f/1024, t/1024}' "$PROC/meminfo"
}
cmd_help() {
    echo "/status — свет и состояние роутера
/devices — кто сейчас в сети (с кнопками отключения)
/block <имя> — отключить устройство (по имени или номеру)
/unblock <имя> — включить обратно
/blocked — кто сейчас отключён
/ads — блокировка рекламы (/ads on, /ads off)
/stats — статистика отключений
/reboot — перезагрузить роутер"
}
handle() {
    cmd=${1%% *}                                   # первое слово — команда
    case $1 in *" "*) arg=${1#* } ;; *) arg= ;; esac   # остальное — аргумент (имя с пробелами ок)
    case $cmd in
        /start|/help) send "$(cmd_help)" ;;
        /status) send "$(cmd_status)" ;;
        /stats) send "$(cmd_stats)" ;;
        /devices) t=$(cmd_devices); send_kb "$t" "$(cat "$TMP/kb.json" 2>/dev/null)" ;;
        /block) [ -n "$arg" ] && cmd_block "$arg" || send "Укажи имя или номер: /block Серёжин телефон (список — /devices)" ;;
        /unblock) [ -n "$arg" ] && cmd_unblock "$arg" || send "Укажи имя, номер или MAC: /unblock ..." ;;
        /blocked) send "$(cmd_blocked)" ;;
        /ads) send "$(cmd_ads "$arg")" ;;
        /reboot)
            # сперва подтвердить команду, иначе после загрузки она придёт снова
            api getUpdates -d "offset=$OFFSET&timeout=0&limit=1" ||
                { send "Не вышло, попробуй ещё раз"; return; }
            send "🔄 Перезагружаюсь"
            : > "$PLANNED"; sync
            ${REBOOT_CMD:-reboot} ;;
    esac
}
poll() {
    api getUpdates -d "offset=$OFFSET&timeout=$POLL&limit=1" \
        --data-urlencode 'allowed_updates=["message","callback_query"]' || return 1
    id=$(grep -o '"update_id":[0-9]*' "$TMP/out" | head -n 1 | cut -d: -f2)
    [ -n "$id" ] || return 0
    OFFSET=$((id + 1))
    from=$(grep -o '"from":{"id":[0-9]*' "$TMP/out" | head -n 1 | grep -o '[0-9]*$')
    [ "$from" = "$CHAT_ID" ] || return 0        # чужих игнорируем
    if grep -q '"callback_query"' "$TMP/out"; then       # нажата кнопка
        cbid=$(grep -o '"callback_query":{"id":"[0-9]*"' "$TMP/out" | grep -o '[0-9]*')
        data=$(grep -o '"data":"[^"]*"' "$TMP/out" | tail -n 1 | sed 's/^"data":"//; s/"$//')
        case $data in
            b:*) cmd_block "${data#b:}" ;;
            u:*) cmd_unblock "${data#u:}" ;;
        esac
        api answerCallbackQuery --data-urlencode "callback_query_id=$cbid" --data-urlencode "text=Готово ✓" >/dev/null 2>&1
        return 0
    fi
    txt=$(grep -o '"text":"[^"]*"' "$TMP/out" | tail -n 1 | sed 's/^"text":"//; s/"$//')
    [ -n "$txt" ] && handle "$txt"
    return 0
}

# Внешний сторож: перестали пинговать = он сам пишет "света нет"
heartbeat_url() {
    [ -n "$HC_URL" ] || return
    u=$(uptime_s)
    [ $((u - LAST_HC)) -lt 60 ] && return
    LAST_HC=$u
    curl -fsS $CURL_OPTS -m 10 -o /dev/null "$HC_URL" 2>/dev/null &
}

# --- Старт: ждём интернет, заодно выкидываем команды, присланные без света
until api getUpdates -d "offset=-1&timeout=0&limit=1"; do
    logger -t svetbot "нет связи с Telegram: $(head -c 200 "$TMP/err")" 2>/dev/null
    sleep 10
done
id=$(grep -o '"update_id":[0-9]*' "$TMP/out" | head -n 1 | cut -d: -f2)
[ -n "$id" ] && OFFSET=$((id + 1))
check_power
apply_blocks            # восстановить блокировки после перезагрузки
api setMyCommands --data-urlencode 'commands=[{"command":"status","description":"Свет и роутер"},{"command":"devices","description":"Кто в сети"},{"command":"block","description":"Отключить устройство (номер из /devices)"},{"command":"unblock","description":"Включить устройство обратно"},{"command":"blocked","description":"Кто сейчас отключён"},{"command":"ads","description":"Блокировка рекламы: on / off"},{"command":"stats","description":"Статистика отключений"},{"command":"reboot","description":"Перезагрузить роутер"}]'

while :; do
    write_beat
    heartbeat_url
    check_new
    flush
    if poll; then
        if [ -n "$NET_LOST" ]; then
            gap=$(($(now) - NET_LOST))
            [ $gap -ge "$NET_MIN" ] && notify "🌐 Интернет вернулся. Свет был, а интернета не было ~$(dur $gap) (с $(at "$NET_LOST"))"
            NET_LOST=
        fi
    else
        [ -n "$NET_LOST" ] || NET_LOST=$(now)
        sleep 5
    fi
done
