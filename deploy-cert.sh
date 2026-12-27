#!/usr/bin/env bash
#
# deploy-cert.sh — SSTP 服务端证书：路径登记 + 校验 + 自动生效（可回滚）
#
# 为什么需要它：sstpd (sstp-server 0.7.x) 源码里没有任何信号处理，不响应 SIGHUP，
# 所以换证书只能重启进程。本脚本负责「先校验 → 再重启 → 失败自动回滚」，
# 让 ACME 续期 / 手工替换都能安全落地，而不是把一个好服务换成一张坏证书。
#
# 证书路径由你手工指定并登记在 /etc/sstpd/cert-path.env；续期工具直接往这两个路径写即可：
#
#   acme.sh   : acme.sh --install-cert -d sstp.example.com \
#                 --fullchain-file /etc/sstpd/certs/fullchain.pem \
#                 --key-file       /etc/sstpd/certs/privkey.key \
#                 --renew-hook "/usr/local/bin/sstpd-deploy-cert maybe"
#   certbot   : certbot renew --deploy-hook "/usr/local/bin/sstpd-deploy-cert install --certbot"
#   手工      : sstpd-deploy-cert install --cert /path/fullchain.pem --key /path/privkey.key
#   全自动    : sstpd-cert.path(文件一变) + sstpd-cert.timer(每小时兜底) -> sstpd-deploy-cert maybe
#
# 子命令
#   set      --cert P --key P [--host 域名]     只登记路径，不动服务
#   install  (--cert P --key P | --certbot | --acme)  把新证书写入登记路径 + 校验 + 生效
#   reload [--force]                            校验登记路径里的文件并生效（指纹没变则跳过）
#   maybe                                       同 reload，但静默，给 systemd 用
#   check                                       只校验，不重启
#   status                                      路径/指纹/剩余天数/单元状态/上次部署记录
#
# 全局开关: --env FILE  --no-restart  --quiet  --yes  --force
# 环境变量: CERT_ENV / SSTP_INI / CERT_STATE_DIR 可覆盖默认路径
set -uo pipefail

ENV_FILE=${CERT_ENV:-/etc/sstpd/cert-path.env}
INI=${SSTP_INI:-/etc/sstpd/sstpd.ini}
STATE_DIR=${CERT_STATE_DIR:-/var/lib/sstpd}
FPR_FILE=$STATE_DIR/cert-deployed.fpr
PREV_DIR=$STATE_DIR/prev
SSTP_SERVICE=${SSTP_SERVICE:-sstpd}

ORIG_ARGS=("$@")
MODE=""; SRC_CERT=""; SRC_KEY=""; SRC_KIND=""; ARG_CERT=""; ARG_KEY=""; ARG_HOST=""
NO_RESTART=0; QUIET=0; ASSUME_YES=0; FORCE=0; REASON="manual"
SSTP_CERT=""; SSTP_KEY=""; SSTP_HOSTNAME=""; SSTP_RESTART_CMD="systemctl try-restart $SSTP_SERVICE"

log(){ [ "$QUIET" = 1 ] || printf '\033[1;32m[+]\033[0m %s\n' "$*"; }
wrn(){ printf '\033[1;33m[!]\033[0m %s\n' "$*" >&2; }
err(){ printf '\033[1;31m[x]\033[0m %s\n' "$*" >&2; }
note(){ logger -t sstpd-cert -- "$*" 2>/dev/null || true; }

while [ $# -gt 0 ]; do
    case "$1" in
        set|install|reload|maybe|check|status) MODE=$1 ;;
        --env)       ENV_FILE=${2:?--env 需要参数}; shift ;;
        --cert)      ARG_CERT=${2:?--cert 需要参数}; shift ;;
        --key)       ARG_KEY=${2:?--key 需要参数};  shift ;;
        --host)      ARG_HOST=${2:?--host 需要参数}; shift ;;
        --reason)    REASON=${2:?--reason 需要参数}; shift ;;
        --certbot|--acme) SRC_KIND=${1#--} ;;
        --no-restart) NO_RESTART=1 ;;
        --quiet|-q)   QUIET=1 ;;
        --yes|-y)     ASSUME_YES=1 ;;
        --force)      FORCE=1 ;;
        -h|--help)    sed -n '1,36p' "$0"; exit 0 ;;
        *) err "未知参数: $1"; exit 2 ;;
    esac
    shift
done
[ -n "$MODE" ] || { err "缺少子命令 (set/install/reload/maybe/check/status)"; exit 2; }

# 读取已登记的路径；没有登记文件时退回解析 sstpd.ini
inival(){ awk -F= -v k="$1" '$1~"^[ \t]*"k"[ \t]*$"{gsub(/^[ \t]+|[ \t]+$/,"",$2);print $2;exit}' "$INI" 2>/dev/null; }
if [ -r "$ENV_FILE" ]; then
    set -a; . "$ENV_FILE" 2>/dev/null || true; set +a
fi
if [ "$MODE" != set ] && { [ -z "$SSTP_CERT" ] || [ -z "$SSTP_KEY" ]; }; then
    SSTP_CERT=${SSTP_CERT:-$(inival pem_cert)}; SSTP_KEY=${SSTP_KEY:-$(inival pem_key)}
fi
if [ "$MODE" != set ] && { [ -z "$SSTP_CERT" ] || [ -z "$SSTP_KEY" ]; }; then
    err "还没登记证书路径。先执行: $0 set --cert /path/fullchain.pem --key /path/privkey.key --host 你的域名"
    exit 1
fi
[ -n "$ARG_CERT" ] && SRC_CERT=$ARG_CERT
[ -n "$ARG_KEY"  ] && SRC_KEY=$ARG_KEY

leaf(){ awk '/BEGIN CERT/{n++} n>1{exit} {print}' "$1" 2>/dev/null; }        # 只取第一段=叶子
fpr(){ [ -f "$1" ] && leaf "$1" | openssl x509 -noout -fingerprint -sha256 2>/dev/null | sed 's/.*=//'; }
tpub(){ openssl x509 -noout -pubkey 2>/dev/null | openssl pkey -pubin -pubout -outform DER 2>/dev/null | sha256sum | cut -c1-16; }
kpub(){ openssl pkey -pubout -outform DER 2>/dev/null | sha256sum | cut -c1-16; }
san_of(){ openssl x509 -in "$1" -noout -ext subjectAltName 2>/dev/null | tail -n +2 | tr -d ' ' | tr '\n' ',' ; }

verify_cert(){
    local c=$1 k=$2 rc=0 t n first rest s i host san base m
    [ -n "$c" ] && [ -r "$c" ] || { err "读不到证书: ${c:-（空）}"; return 1; }
    [ -n "$k" ] && [ -r "$k" ] || { err "读不到私钥: ${k:-（空）}"; return 1; }
    leaf "$c" | openssl x509 -noout >/dev/null 2>&1 || { err "$c 里没有可解析的 PEM 证书"; return 1; }

    t=$(mktemp -d) || return 1
    n=$(awk '/BEGIN CERT/{i++} END{print i+0}' "$c")
    awk -v out="$t" '/BEGIN CERT/{i++; f=out "/c" i ".pem"} i>0{print > f} /END CERT/{close(f)}' "$c"
    first=$t/c1.pem
    if [ "$n" -gt 1 ]; then
        # 只看「相邻两张的签发关系」，不要求把根证书放进来（fullchain 本来就不该含根）。
        prev=$first; i=2
        while [ "$i" -le "$n" ]; do
            cur=$t/c$i.pem
            pl=$(openssl x509 -in "$prev" -noout -issuer  2>/dev/null); pl=${pl#issuer=}
            cs=$(openssl x509 -in "$cur"  -noout -subject 2>/dev/null); cs=${cs#subject=}
            if [ "${pl//[[:space:]]/}" != "${cs//[[:space:]]/}" ] || [ -z "${pl//[[:space:]]/}" ]; then
                err "证书链顺序不对/缺中间证书：第 1 张必须是叶子，其后依次是签发它的中间 CA（第 $i 张对不上）"; rc=1
                break
            fi
            prev=$cur; i=$((i+1))
        done
        rest=$t/rest.pem
        { for f in "$t"/c2.pem "$t"/c3.pem "$t"/c4.pem "$t"/c5.pem; do [ -f "$f" ] && cat "$f"; done; } > "$rest" 2>/dev/null
        openssl verify -CAfile "$rest" "$first" >/dev/null 2>&1 \
            || wrn "用文件里的中间证书验证叶子没通过（自签链/系统里没有对应根时会这样，不阻断生效）"
    else
        s=$(openssl x509 -in "$first" -noout -subject); i=$(openssl x509 -in "$first" -noout -issuer)
        if [ "${s#subject=}" = "${i#issuer=}" ]; then
            wrn "只有 1 张证书且是自签：客户端开启证书校验时会失败（RouterOS 需 verify-server-certificate=no）"
        else
            wrn "只有 1 张证书、缺中间 CA：部分客户端会报「无法验证证书链」"
        fi
    fi

    if [ "$(leaf "$c" | tpub)" != "$(openssl pkey -in "$k" | kpub)" ]; then
        err "私钥与叶子证书的公钥不匹配: $k"; rc=1
    fi
    openssl x509 -in "$first" -checkend 0     >/dev/null 2>&1 || { err "证书已过期 (notAfter=$(openssl x509 -in "$first" -noout -enddate|cut -d= -f2))"; rc=1; }
    openssl x509 -in "$first" -checkend 86400 >/dev/null 2>&1 || wrn "24 小时内到期，请检查续期任务"

    host=${ARG_HOST:-$SSTP_HOSTNAME}
    if [ -n "$host" ]; then
        san="$(san_of "$first"),"            # 每条 SAN 以逗号结尾，便于精确匹配
        base="*.${host#*.}"                  # 通配符证书也算命中
        if ! grep -qiF "DNS:${host}," <<<"$san" && ! grep -qiF "DNS:${base}," <<<"$san"; then
            err "证书 SAN 里没有 ${host}（实际: ${san%,}）→ 客户端校验会失败"; rc=1
        fi
    fi
    m=$(stat -c %a "$k" 2>/dev/null || echo '?')
    case "$m" in 600|640|400) : ;; *) wrn "私钥权限 $m，建议 600";; esac
    rm -rf "$t"
    return $rc
}

save_env(){
    install -d -m 755 "$(dirname "$ENV_FILE")" || return 1
    {
        echo "# managed-by: deploy-cert.sh / install-sstpd.sh"
        echo "# 证书与私钥的固定路径：续期工具直接往这里写，sstpd-cert.path/timer 会自动让服务重载"
        echo "SSTP_CERT=$SSTP_CERT"
        echo "SSTP_KEY=$SSTP_KEY"
        echo "SSTP_HOSTNAME=${ARG_HOST:-$SSTP_HOSTNAME}"
        echo "SSTP_RESTART_CMD=$SSTP_RESTART_CMD"
    } > "$ENV_FILE.tmp" && install -m 640 "$ENV_FILE.tmp" "$ENV_FILE" && rm -f "$ENV_FILE.tmp"
    log "已登记路径 -> $ENV_FILE"
}

in_sync(){ [ "$(inival pem_cert)" = "$SSTP_CERT" ] && [ "$(inival pem_key)" = "$SSTP_KEY" ]; }

restart_service(){
    local cmd=${SSTP_RESTART_CMD:-systemctl try-restart $SSTP_SERVICE} port
    log "生效: $cmd"
    bash -c "$cmd" || { err "重启命令失败: $cmd"; return 1; }
    sleep 2
    systemctl is-active --quiet "$SSTP_SERVICE" || { err "$SSTP_SERVICE 重启后未运行"; return 1; }
    port=$(inival listen_port); port=${port:-443}
    ss -tlnH "sport = :$port" 2>/dev/null | grep -q . || { err "重启后 :$port 没有监听"; return 1; }
    return 0
}

rollback(){
    [ -f "$PREV_DIR/fullchain.pem" ] || { err "没有旧证书副本可回滚（$PREV_DIR 为空）"; return 1; }
    wrn "回滚到上一次的证书并重启"
    install -d -m 700 "$STATE_DIR" "$PREV_DIR"
    install -m 640 "$PREV_DIR/fullchain.pem" "$SSTP_CERT"
    [ -f "$PREV_DIR/privkey.key" ] && install -m 600 "$PREV_DIR/privkey.key" "$SSTP_KEY"
    restart_service && note "rolled back to previous certificate after failed reload" \
        || err "回滚后仍未起来，手工看: journalctl -u $SSTP_SERVICE -n 50"
}

do_install(){
    local c=$1 k=$2
    [ -r "$c" ] && [ -r "$k" ] || { err "源文件不存在或不可读: $c / $k"; exit 1; }
    if [ "$(readlink -f "$c")" = "$(readlink -f "$SSTP_CERT")" ] && [ "$(readlink -f "$k")" = "$(readlink -f "$SSTP_KEY")" ]; then
        log "源文件就是登记路径本身（symlink 也认），跳过拷贝，直接校验生效"; return 0
    fi
    install -d -m 755 "$(dirname "$SSTP_CERT")" "$(dirname "$SSTP_KEY")" "$STATE_DIR" "$PREV_DIR"
    if [ -f "$SSTP_CERT" ]; then install -m 640 "$SSTP_CERT" "$PREV_DIR/fullchain.pem"; fi
    if [ -f "$SSTP_KEY"  ]; then install -m 600 "$SSTP_KEY"  "$PREV_DIR/privkey.key";  fi
    install -m 644 "$c" "$SSTP_CERT"
    install -m 600 "$k" "$SSTP_KEY"
    log "已写入登记路径（旧文件备份在 $PREV_DIR）"
}

do_reload(){
    if [ "$NO_RESTART" = 1 ]; then
        verify_cert "$SSTP_CERT" "$SSTP_KEY" && log "--no-restart：校验通过，未重启" || { err "校验失败"; exit 1; }
        exit 0
    fi
    in_sync || wrn "$INI 里的 pem_cert/pem_key 与登记路径不一致 → 重跑 install-sstpd.sh (TLS_CERT/TLS_KEY)"
    local now old
    now=$(fpr "$SSTP_CERT")
    [ -n "$now" ] || { err "取不到证书指纹: $SSTP_CERT"; exit 1; }
    old=$(awk '{print $1; exit}' "$FPR_FILE" 2>/dev/null)
    if [ "$FORCE" != 1 ] && [ "$now" = "$old" ] && systemctl is-active --quiet "$SSTP_SERVICE"; then
        if verify_cert "$SSTP_CERT" "$SSTP_KEY" 2>/dev/null; then
            log "指纹未变化（${now:0:20}…），不重启"; exit 0
        fi
        wrn "指纹没变，但磁盘上的证书/私钥校验不通过 → 运行中的服务没事，下次重启会失败，请修"
        exit 0
    fi
    [ -n "$old" ] || wrn "没有历史部署记录，本次是首次生效（会重启一次 sstpd）"
    # 拿到锁后重读指纹（见文件头的整进程 flock 包装）：保证一次续期只重启一次
    old=$(awk '{print $1; exit}' "$FPR_FILE" 2>/dev/null)
    if [ "$FORCE" != 1 ] && [ "$now" = "$old" ] && systemctl is-active --quiet "$SSTP_SERVICE"; then
        log "另一个实例已把这张证书生效过了（${now:0:20}…），跳过"; exit 0
    fi
    verify_cert "$SSTP_CERT" "$SSTP_KEY" || { err "证书校验不通过 → 保持当前服务不动"; note "skip reload: invalid certificate at $SSTP_CERT"; exit 1; }
    if [ "$ASSUME_YES" != 1 ] && [ -t 0 ] && [ "$QUIET" != 1 ]; then
        printf '即将重启 %s（隧道会瞬断重连）。继续? [y/N] ' "$SSTP_SERVICE"
        read -r a; [ "$a" = y ] || [ "$a" = Y ] || { echo "已取消"; exit 0; }
    fi
    install -d -m 700 "$STATE_DIR" "$PREV_DIR"
    if [ -n "$old" ]; then
        install -m 640 "$SSTP_CERT" "$PREV_DIR/fullchain.pem"
        install -m 600 "$SSTP_KEY"  "$PREV_DIR/privkey.key"
    fi
    if restart_service; then
        printf '%s\t%s\t%s\n' "$now" "$(date -Is)" "$REASON" > "$FPR_FILE"
        chmod 600 "$FPR_FILE"
        log "证书已生效: ${now}"
        log "notAfter=$(openssl x509 -in "$SSTP_CERT" -noout -enddate | cut -d= -f2)  reason=$REASON"
        note "certificate applied fp=$now reason=$REASON"
    else
        rollback || true
        exit 1
    fi
}

# 一次续期往往会连写证书+私钥两个文件，sstpd-cert.path 会被触发多次；
# 用整进程文件锁把它们串行化，后到的那次会因为「指纹已部署」直接退出，不会重复重启 sstpd。
case "$MODE" in install|reload|maybe)
    mkdir -p "$STATE_DIR" && chmod 700 "$STATE_DIR" 2>/dev/null || true
    if [ -z "${SSTP_CERT_LOCKED:-}" ] && command -v flock >/dev/null 2>&1 \
       && [ -d "$STATE_DIR" ] && [ -w "$STATE_DIR" ]; then
        export SSTP_CERT_LOCKED=1
        SELF=$(readlink -f "$0" 2>/dev/null || echo "$0")
        exec flock -w 120 "$STATE_DIR/.lock" "$SELF" "${ORIG_ARGS[@]}"
    fi
;; esac

case "$MODE" in
  set)
    [ -n "$ARG_CERT" ] && [ -n "$ARG_KEY" ] || { err "set 需要 --cert 和 --key"; exit 2; }
    [ -e "$ARG_CERT" ] && [ -e "$ARG_KEY" ] || { err "文件不存在: $ARG_CERT / $ARG_KEY"; exit 1; }
    SSTP_CERT=$ARG_CERT; SSTP_KEY=$ARG_KEY
    verify_cert "$ARG_CERT" "$ARG_KEY" || wrn "校验有问题（路径仍已登记，修好后执行 check 复验）"
    save_env
    echo "  登记证书 : $SSTP_CERT"
    echo "  登记私钥 : $SSTP_KEY"
    echo "  校验域名 : ${ARG_HOST:-${SSTP_HOSTNAME:-（未设置，不校验 SAN）}}"
    echo "  下一步   : TLS_CERT=$SSTP_CERT TLS_KEY=$SSTP_KEY bash install-sstpd.sh"
    ;;
  install)
    c=$SRC_CERT; k=$SRC_KEY
    if [ -z "$c" ] || [ -z "$k" ]; then
        case "$SRC_KIND" in
          certbot) d=${RENEWED_LINEAGE:?--certbot 只能在 certbot deploy-hook 环境里用（缺 RENEWED_LINEAGE）}
                   c="$d/fullchain.pem"; k="$d/privkey.pem" ;;
          acme)    dom=${Le_Domain:-${CE_DOMAIN:?--acme 只能在 acme.sh 钩子里用（缺 Le_Domain）}}
                   d="${CERT_HOME:?--acme 需要 CERT_HOME}/${dom%%,*}"
                   c="$d/fullchain.pem"; k="$d/key.pem" ;;
          *) err "install 需要 --cert/--key，或在续期钩子里用 --certbot / --acme"; exit 2 ;;
        esac
    fi
    do_install "$c" "$k"
    # 不强制：文件指纹变了就生效；万一 path unit 抢先跑过一次，锁+重读指纹会跳过重复重启
    do_reload
    ;;
  reload|maybe)
    [ "$MODE" = maybe ] && QUIET=1
    do_reload
    ;;
  check)
    verify_cert "$SSTP_CERT" "$SSTP_KEY" && { log "校验通过: $SSTP_CERT"; exit 0; } || { err "校验失败: $SSTP_CERT"; exit 1; }
    ;;
  status)
    echo "登记文件 : $ENV_FILE $( [ -r "$ENV_FILE" ] && echo '(存在)' || echo '(不存在)' )"
    echo "证书路径 : ${SSTP_CERT:-（未设置）}"
    echo "私钥路径 : ${SSTP_KEY:-（未设置）}"
    echo "校验域名 : ${SSTP_HOSTNAME:-（未设置）}"
    echo "生效命令 : $SSTP_RESTART_CMD"
    in_sync && echo "ini 一致 : 是" || echo "ini 一致 : 否（重跑 install-sstpd.sh 或手工改 $INI）"
    if [ -f "$SSTP_CERT" ]; then
        exp=$(openssl x509 -in "$SSTP_CERT" -noout -enddate 2>/dev/null | cut -d= -f2)
        echo "当前指纹 : $(fpr "$SSTP_CERT")"
        echo "notAfter : $exp"
        [ -n "$exp" ] && echo "剩余天数 : $(( ( $(date -d "$exp" +%s) - $(date +%s) ) / 86400 ))"
        echo "SAN      : $(san_of "$SSTP_CERT")"
        echo "链张数   : $(awk '/BEGIN CERT/{i++} END{print i+0}' "$SSTP_CERT")"
    else
        echo "当前文件 : 不存在！续期任务可能写错了路径"
    fi
    echo "已部署   : $(cat "$FPR_FILE" 2>/dev/null || echo '（无记录）')"
    echo "服务     : $(systemctl is-active "$SSTP_SERVICE" 2>/dev/null)"
    echo "自动生效 : path=$(systemctl is-enabled sstpd-cert.path 2>/dev/null || echo '-') timer=$(systemctl is-enabled sstpd-cert.timer 2>/dev/null || echo '-')"
    ;;
esac
