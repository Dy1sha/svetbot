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
WAN_NET=${WAN_NET:-wan}           # имя WAN-интерфейса в OpenWrt
PROBES=${PROBES:-1.1.1.1 8.8.8.8 9.9.9.9}   # кого пинговать, проверяя интернет
WAKE_WAIT=${WAKE_WAIT:-180}       # сколько ждать, пока компьютер проснётся
export TZ="${TZ_BOT:-EET-2EEST,M3.5.0/3,M10.5.0/4}"

BEAT=$DIR/beat          # "время boot_id" последней отметки
LOG=$DIR/outages        # "начало конец" по строке на отключение
NETLOG=$DIR/netlog      # "начало конец причина" по строке на обрыв интернета
KNOWN=$DIR/known        # MAC-адреса, о которых уже сообщали
ADBLOCK=${ADBLOCK:-/etc/init.d/adblock}   # служба блокировщика рекламы
PLANNED=$DIR/planned    # есть файл = перезагрузку попросили через бота
BLOCKED=$DIR/blocked    # MAC заблокированных устройств, по строке
DEVMAP=$DIR/devmap      # нумерация из последнего /devices: "N MAC IP имя"
BL_TABLE=${BL_TABLE:-inet svetbot} # таблица nftables под блокировки
TMP=/tmp/svetbot.$$
mkdir -p "$TMP"
trap 'rm -rf "$TMP"' EXIT
trap 'exit 0' INT TERM

OFFSET=0; CLOCK=; QUEUE=; NET_LOST=; NET_WHY=; WAKE_AT=; MSG_ID=; LAST_BEAT=0; LAST_HC=-999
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
edit_kb() {   # как send_kb, но переписывает сообщение, под которым нажали кнопку
    [ -n "$MSG_ID" ] || { send_kb "$1" "$2"; return; }
    api editMessageText -d "chat_id=$CHAT_ID" -d "message_id=$MSG_ID" \
        --data-urlencode "text=$1" --data-urlencode "reply_markup=$2" && return
    grep -q 'not modified' "$TMP/out" || send_kb "$1" "$2"
}
btn() { printf '{"text":"%s","callback_data":"%s"}' "$1" "$2"; }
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
    # провайдер мог подняться позже света: первые минуты уходят на загрузку
    if [ -n "$old" ] && [ "$old_id" != "$BOOT_ID" ] && [ "$(uptime_s)" -ge $((NET_MIN + 60)) ]; then
        echo "$CLOCK $(now) boot" >> "$NETLOG"
        notify "🌐 Интернет появился только через $(dur "$(uptime_s)") после включения роутера"
    fi
}
total_since() {   # $1 = с какого момента, $2 = журнал; печатает "сколько_раз секунд"
    [ -f "${2:-$LOG}" ] || { echo "0 0"; return; }
    awk -v f="$1" '$2>f { s=$1<f?f:$1; n++; t+=$2-s } END { printf "%d %d\n", n, t }' "${2:-$LOG}"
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

# --- Интернет. Молчание Telegram ещё не обрыв, поэтому проверяем пингом
net_ok() {
    for ip in $PROBES; do ping -c 1 -W 2 "$ip" >/dev/null 2>&1 && return 0; done
    return 1
}
net_why() {   # link = нет сигнала в кабеле, ip = не выдали адрес, isp = дальше не пускает
    st=$(ubus call "network.interface.$WAN_NET" status 2>/dev/null)
    dev=$(echo "$st" | jsonfilter -e '@.l3_device' 2>/dev/null)
    [ -n "$dev" ] || dev=$(echo "$st" | jsonfilter -e '@.device' 2>/dev/null)
    if [ -n "$dev" ] && [ "$(cat "$SYSNET/$dev/carrier" 2>/dev/null)" != 1 ]; then echo link
    elif [ -z "$(echo "$st" | jsonfilter -e '@["ipv4-address"][0].address' 2>/dev/null)" ]; then echo ip
    else echo isp; fi
}
why_text() {
    case $1 in
        link) echo "не было сигнала в кабеле провайдера" ;;
        ip)   echo "провайдер не выдавал адрес" ;;
        isp)  echo "кабель в порядке, сбой у провайдера" ;;
        boot) echo "после включения роутера" ;;
    esac
}
net_down() {
    [ -z "$NET_LOST" ] || return
    NET_LOST=$(now); NET_WHY=$(net_why)
}
net_back() {
    [ -n "$NET_LOST" ] || return
    n=$(now); gap=$((n - NET_LOST))
    if [ $gap -ge "$NET_MIN" ]; then
        echo "$NET_LOST $n $NET_WHY" >> "$NETLOG"
        notify "🌐 Интернет вернулся. Свет был, а интернета нет.
Пропал: ~$(at "$NET_LOST")
Появился: ~$(at "$n")
Не было: ~$(dur $gap)
Причина: $(why_text "$NET_WHY")"
    fi
    NET_LOST=
}
cmd_net() {
    n=$(now)
    echo "🌐 Обрывы интернета (от $(dur "$NET_MIN"))"
    for p in 1 7 30; do
        set -- $(total_since $((n - p * 86400)) "$NETLOG")
        case $p in 1) l="За сутки";; *) l="За $p дней";; esac
        echo "$l: $1 раз, всего $(dur "$2")"
    done
    [ -s "$NETLOG" ] || return
    echo; echo "Последние:"
    tail -n 10 "$NETLOG" | while read -r a b w; do
        echo "• $(at "$a") → $(at "$b") ($(dur $((b - a)))), $(why_text "$w")"
    done
}

# --- Включение компьютера по сети (Wake-on-LAN)
pc_up() {
    m=$(echo "$WAKE_MAC" | tr A-F a-f)
    for ip in $({ awk -v m="$m" 'tolower($2)==m {print $3}' "$LEASES"
                  awk -v m="$m" -v i="$LAN_IF" '$6==i && tolower($4)==m {print $1}' "$PROC/net/arp"; } 2>/dev/null | sort -u); do
        ping -c 1 -W 1 "$ip" >/dev/null 2>&1 && return 0
    done
    return 1
}
cmd_wake() {
    if [ -z "$WAKE_MAC" ]; then send "Впиши MAC компьютера в $DIR/config: WAKE_MAC='aa:bb:cc:dd:ee:ff'"
    elif ! command -v etherwake >/dev/null; then send "Нужен пакет: apk add etherwake"
    elif pc_up; then send "🖥 Компьютер уже включён"
    elif etherwake -b -i "$LAN_IF" "$WAKE_MAC" >/dev/null 2>&1; then
        WAKE_AT=$(uptime_s)
        send "🖥 Бужу компьютер. Напишу, когда он появится в сети"
    else send "⚠️ Не вышло отправить сигнал включения"; fi
}
check_wake() {
    [ -n "$WAKE_AT" ] || return
    gone=$(($(uptime_s) - WAKE_AT))
    if pc_up; then notify "🖥 Компьютер включился"; WAKE_AT=
    elif [ $gone -ge "$WAKE_WAIT" ]; then
        notify "⚠️ Компьютер не появился в сети за $(dur $gone). Проверь, что Wake-on-LAN включён в BIOS и системе. После отключения света он может не работать до первого включения кнопкой"
        WAKE_AT=
    fi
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
            rows=rows (rows?",":"") "[{\"text\":\"🔄 Обновить\",\"callback_data\":\"m:devices\"},{\"text\":\"‹ Меню\",\"callback_data\":\"m:menu\"}]"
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
    # имя fwd брать нельзя: в nft это ключевое слово
    if ! nft list chain $BL_TABLE fwd_drop >/dev/null 2>&1; then
        nft delete table $BL_TABLE 2>/dev/null
        nft add table $BL_TABLE
        nft add set $BL_TABLE blocked '{ type ether_addr; }'
        nft add chain $BL_TABLE fwd_drop '{ type filter hook forward priority -1; policy accept; }'
        nft add rule $BL_TABLE fwd_drop ether saddr @blocked drop
        nft add rule $BL_TABLE fwd_drop ether daddr @blocked drop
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
lease_name() { awk -v m="$1" 'tolower($2)==m && $4!="*" {print $4; exit}' "$LEASES" 2>/dev/null | tr -cd '[:print:]'; }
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
    [ -n "$RNAME" ] || [ -z "$RMAC" ] || RNAME=$(lease_name "$RMAC")
    [ -n "$RNAME" ] || RNAME="устройство"
    [ -n "$RMAC" ]
}
cmd_block() {
    resolve "$1" || { send "${RERR:-Не нашёл «$1». Сначала /devices.}"; return; }
    if grep -qix "$RMAC" "$BLOCKED" 2>/dev/null; then send "⛔ $RNAME уже отключён ($RMAC)"; return; fi
    echo "$RMAC" >> "$BLOCKED"; sync
    apply_blocks
    send_kb "⛔ Отключил: $RNAME
$RMAC — сети больше нет" "{\"inline_keyboard\":[[$(btn "✅ Вернуть" "u:$RMAC")]]}"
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
seen_macs() {   # "MAC IP имя": аренды DHCP плюс те, кто живёт со своим IP
    { awk '{print tolower($2), $3, $4}' "$LEASES"
      awk -v i="$LAN_IF" '$6==i && $3=="0x2" {print tolower($4), $1, "*"}' "$PROC/net/arp"; } 2>/dev/null
}
check_new() {
    [ -z "$NET_LOST" ] || return        # без связи не сообщить, подождём
    seen_macs > "$TMP/macs"
    [ -s "$TMP/macs" ] || return
    if [ ! -f "$KNOWN" ]; then          # первый запуск: запоминаем молча
        awk '{print $1}' "$TMP/macs" | sort -u > "$KNOWN"; return
    fi
    while read -r mac ip _; do
        grep -qixF "$mac" "$KNOWN" && continue
        name=$(lease_name "$mac")
        note=
        case $mac in ?[26ae]:*) note="
MAC случайный: так делают телефоны, это может быть и уже знакомый" ;; esac
        # запоминаем только после доставки, иначе сообщение может потеряться
        send_kb "🆕 Новое устройство: ${name:-без имени}
$ip  $mac$note" "{\"inline_keyboard\":[[$(btn "⛔ Отключить" "b:$mac"),$(btn "✅ Свой" "k:$mac")]]}" || return
        echo "$mac" >> "$KNOWN"
    done < "$TMP/macs"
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
/stats — статистика отключений света
/net — обрывы интернета
/wake — включить компьютер
/menu — всё то же кнопками
/reboot — перезагрузить роутер"
}
menu_kb() {
    w=; [ -n "$WAKE_MAC" ] && w="[$(btn "🖥 Включить компьютер" w)],"
    echo "{\"inline_keyboard\":[[$(btn "📱 Устройства" m:devices),$(btn "📊 Роутер" m:status)],[$(btn "💡 Свет" m:stats),$(btn "🌐 Интернет" m:net)],$w[$(btn "🛡 Реклама" m:ads),$(btn "🔄 Перезагрузка" m:reboot)]]}"
}
page() {   # $1 = раздел меню; рисуется в том же сообщении
    back=$(btn "‹ Меню" m:menu); extra=
    case $1 in
        menu)    edit_kb "Что показать?" "$(menu_kb)"; return ;;
        devices) edit_kb "⏳ Опрашиваю сеть…" '{"inline_keyboard":[]}'
                 t=$(cmd_devices); edit_kb "$t" "$(cat "$TMP/kb.json")"; return ;;
        reboot)  edit_kb "Точно перезагрузить роутер? Интернет пропадёт на пару минут" \
                     "{\"inline_keyboard\":[[$(btn "🔄 Да, перезагрузить" r),$back]]}"; return ;;
        status)  t=$(cmd_status) ;;
        stats)   t=$(cmd_stats) ;;
        net)     t=$(cmd_net) ;;
        ads)     t=$(cmd_ads) ;;
        ads_on)  t=$(cmd_ads on) ;;
        ads_off) t=$(cmd_ads off) ;;
        *) return ;;
    esac
    case $1 in ads*)
        if [ "$(uci -q get adblock.global.adb_enabled)" = 1 ]; then extra="[$(btn "⚪ Выключить" m:ads_off)],"
        elif [ -x "$ADBLOCK" ]; then extra="[$(btn "🛡 Включить" m:ads_on)],"; fi ;;
    esac
    r=$1; case $r in ads_*) r=ads ;; esac
    edit_kb "$t" "{\"inline_keyboard\":[$extra[$(btn "🔄 Обновить" "m:$r"),$back]]}"
}
handle() {
    cmd=${1%% *}                                   # первое слово — команда
    case $1 in *" "*) arg=${1#* } ;; *) arg= ;; esac   # остальное — аргумент (имя с пробелами ок)
    case $cmd in
        /start|/menu) send_kb "Что показать?" "$(menu_kb)" ;;
        /help) send "$(cmd_help)" ;;
        /net) send "$(cmd_net)" ;;
        /wake) cmd_wake ;;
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
    t=$POLL
    [ -n "$WAKE_AT" ] && t=5            # ждём компьютер, проверяем чаще
    [ -n "$NET_LOST" ] && t=0           # узнать о возврате связи сразу
    api getUpdates -d "offset=$OFFSET&timeout=$t&limit=1" \
        --data-urlencode 'allowed_updates=["message","callback_query"]' || return 1
    id=$(grep -o '"update_id":[0-9]*' "$TMP/out" | head -n 1 | cut -d: -f2)
    [ -n "$id" ] || return 0
    OFFSET=$((id + 1))
    from=$(grep -o '"from":{"id":[0-9]*' "$TMP/out" | head -n 1 | grep -o '[0-9]*$')
    [ "$from" = "$CHAT_ID" ] || return 0        # чужих игнорируем
    if grep -q '"callback_query"' "$TMP/out"; then       # нажата кнопка
        cbid=$(grep -o '"callback_query":{"id":"[0-9]*"' "$TMP/out" | grep -o '[0-9]*')
        data=$(grep -o '"data":"[^"]*"' "$TMP/out" | tail -n 1 | sed 's/^"data":"//; s/"$//')
        MSG_ID=$(grep -o '"message_id":[0-9]*' "$TMP/out" | head -n 1 | cut -d: -f2)
        # отвечаем сразу, чтобы кнопка не крутилась, пока идёт работа
        api answerCallbackQuery --data-urlencode "callback_query_id=$cbid"
        case $data in
            m:*) page "${data#m:}" ;;
            w) cmd_wake ;;
            r) edit_kb "🔄 Перезагрузка роутера" '{"inline_keyboard":[]}'; handle /reboot ;;
            k:*) nm=$(lease_name "${data#k:}")
                 edit_kb "✅ Свой: ${nm:-без имени}
${data#k:}" '{"inline_keyboard":[]}' ;;
            b:*) cmd_block "${data#b:}" ;;
            u:*) cmd_unblock "${data#u:}" ;;
        esac
        MSG_ID=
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
api setMyCommands --data-urlencode 'commands=[{"command":"menu","description":"Меню с кнопками"},{"command":"status","description":"Свет и роутер"},{"command":"devices","description":"Кто в сети"},{"command":"block","description":"Отключить устройство (номер из /devices)"},{"command":"unblock","description":"Включить устройство обратно"},{"command":"blocked","description":"Кто сейчас отключён"},{"command":"ads","description":"Блокировка рекламы: on / off"},{"command":"stats","description":"Статистика отключений"},{"command":"net","description":"Обрывы интернета"},{"command":"wake","description":"Включить компьютер"},{"command":"reboot","description":"Перезагрузить роутер"}]'

while :; do
    write_beat
    heartbeat_url
    check_wake
    flush
    check_new
    if poll; then net_back
    else
        if net_ok; then net_back; else net_down; fi
        sleep 5
    fi
done
