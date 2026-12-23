#!/bin/bash
# Amazon Linux 2023 · kernel 6.18 · x86_64。用 build.sh 从模块重建，部署仅复制生成文件。
set +x +v
set -Eeuo pipefail
# MySQL root 密码填在下方单引号内。12–128 位，含大小写字母和数字，符号可选。含单引号请留空，按提示输入。
if [[ -z ${MYSQL_ROOT_PASSWORD:-} ]]; then
    MYSQL_ROOT_PASSWORD=''
fi
# Redis default 密码填在下方单引号内。16–256 位，不含空格。密码含单引号请留空，按提示输入。
if [[ -z ${REDIS_PASSWORD:-} ]]; then
    REDIS_PASSWORD=''
fi
# 填入密码的脚本请仅限本人读取，不要分享、上传或提交到仓库。
CDN_ORIGIN_KEY=${CDN_ORIGIN_KEY-}
export -n MYSQL_ROOT_PASSWORD REDIS_PASSWORD CDN_ORIGIN_KEY
umask 027
export LC_ALL=C
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
unset CDPATH BASH_ENV ENV MYSQL_PWD REDISCLI_AUTH
readonly STATE=/var/lib/al2023-deploy
readonly AVAILABLE='nginx mysql es redis jdk17 rocketmq node_exporter'
ADMIN_DOMAIN=${ADMIN_DOMAIN:-dome.com}
AGENT_DOMAIN=${AGENT_DOMAIN:-agent.agent.com}
H5_DOMAINS=${H5_DOMAINS:-test.com}
IP_MODE=${IP_MODE:-compat}
MYSQL_PORT=${MYSQL_PORT:-32060}
MYSQL_ROOT_HOST=${MYSQL_ROOT_HOST:-%}
# 默认监听所有 IPv4 接口。请在安全组中仅允许应用服务器访问数据库端口。
MYSQL_BIND=${MYSQL_BIND:-0.0.0.0}
REDIS_BIND=${REDIS_BIND:-0.0.0.0}
ES_EXPOSE=${ES_EXPOSE:-1}
ES_CORS=${ES_CORS:-0}
MQ_IP=${MQ_IP:-auto}
MQ_NAMESRV_EXTERNAL=${MQ_NAMESRV_EXTERNAL:-1}
MQ_AUTO_CREATE=${MQ_AUTO_CREATE:-true}
NODE_EXPORTER_BIND=${NODE_EXPORTER_BIND:-auto}
NODE_EXPORTER_PORT=${NODE_EXPORTER_PORT:-9100}
REQUIRE_DATA_MOUNT=${REQUIRE_DATA_MOUNT:-0}
WORK= AUDIT_FILE= BACKUP_DIR= component=preflight action=install selected= config= destination=
die() { printf '[停止] %s\n' "$*" >&2; exit 1; }

audit() {
    local line
    printf -v line '{"time":"%s","pid":%s,"action":"%s","component":"%s","event":"%s","status":"%s"}' \
        "$(date -u +%FT%TZ)" "$$" "$action" "$component" "$1" "${2:-ok}"
    printf '%s\n' "$line" >&2
    if [[ -n $AUDIT_FILE ]]; then printf '%s\n' "$line" >> "$AUDIT_FILE"; fi
}

cleanup() {
    local rc=$?
    trap - EXIT
    if [[ $WORK =~ ^/var/tmp/al2023-deploy[.][A-Za-z0-9]{10}$ && -d $WORK && ! -L $WORK ]]; then
        find "$WORK" -xdev -depth -delete || rc=1
    fi
    if (( rc != 0 )); then audit stopped error; fi
    exit "$rc"
}

# 不 source 配置文件，只接受固定键名和单行字面量。
read_config() {
    local line key
    [[ $config == /* && -f $config && ! -L $config && -O $config ]] ||
        die '--env 需要运行账号拥有的普通文件绝对路径'
    python3 -I - "$config" <<'PY' || die '配置路径须规范且权限为 600 或 400'
from pathlib import Path
import stat
import sys
path = Path(sys.argv[1])
sys.exit(path.resolve(strict=True) != path or stat.S_IMODE(path.stat().st_mode) not in (0o400, 0o600))
PY
    while IFS= read -r line || [[ -n $line ]]; do
        line=${line%$'\r'}
        [[ -z $line || $line == '#'* ]] && continue
        [[ $line == *=* && $line != *$'\r'* ]] || die '配置行格式错误'
        key=${line%%=*}
        # 空模板不清除脚本里已填的口令。
        case $line in MYSQL_ROOT_PASSWORD=|REDIS_PASSWORD=) continue ;; esac
        case $key in
            ADMIN_DOMAIN|AGENT_DOMAIN|H5_DOMAINS|IP_MODE|CDN_ORIGIN_KEY|MYSQL_ROOT_PASSWORD|MYSQL_BIND|MYSQL_PORT|\
            REDIS_BIND|REDIS_PASSWORD|MYSQL_ROOT_HOST|ES_EXPOSE|ES_CORS|MQ_IP|MQ_NAMESRV_EXTERNAL|MQ_AUTO_CREATE|\
            NODE_EXPORTER_BIND|NODE_EXPORTER_PORT|REQUIRE_DATA_MOUNT)
                printf -v "$key" '%s' "${line#*=}" ;;
            *) die '配置中存在未支持的字段' ;;
        esac
    done < "$config"
}

# 仅在安装或检查时要求 IP 确实配置在本机网卡上。
local_ip() {
    [[ $1 == 127.0.0.1 ]] && return 0
    python3 -I - "$1" <<'PY' || die '仅支持本机 RFC1918 内网 IPv4 或 127.0.0.1'
from ipaddress import IPv4Address, IPv4Network
import sys
try:
    address = IPv4Address(sys.argv[1])
except ValueError:
    sys.exit(1)
sys.exit(not any(address in IPv4Network(block) for block in ("10.0.0.0/8","172.16.0.0/12","192.168.0.0/16")))
PY
    if [[ $action == install || $action == check || $action == reconfigure ]]; then
        ip -o -4 addr show | awk -v a="$1" '{split($4,ip,"/"); if (ip[1]==a) ok=1} END{exit !ok}' ||
            die '指定的地址不在本机，不能绑定'
    fi
}

valid_secret() {
    local name=$1 secret
    [[ -n ${!name} ]] && return 0
    [[ -t 0 ]] || die "$name 为空，非交互使用时请通过 --env 或环境变量提供"
    read -r -s -p "请输入 $name（隐藏输入） " secret || die '口令读取失败'
    printf '\n' >&2
    printf -v "$name" '%s' "$secret"
}

validate_component() {
    local real=0 nic
    if [[ $action == install || $action == check || $action == reconfigure ]]; then real=1; fi
    case $component in
        nginx)
            if [[ $action != check && $action != reconfigure ]]; then
                if [[ $IP_MODE == cdn && $action == install ]]; then valid_secret CDN_ORIGIN_KEY; fi
                nginx_validate
                if [[ $IP_MODE == compat ]]; then
                    printf '%s\n' '[警告] compat 采信未经认证的请求头，不能用于鉴权、封禁或可信审计。' >&2
                fi
            fi ;;
        mysql)
            [[ $MYSQL_ROOT_HOST == '%' || $MYSQL_ROOT_HOST == localhost ]] || die 'MYSQL_ROOT_HOST 仅支持 % 或 localhost'
            [[ $MYSQL_BIND == 0.0.0.0 ]] || local_ip "$MYSQL_BIND"
            [[ $MYSQL_PORT =~ ^[1-9][0-9]{0,4}$ ]] && (( MYSQL_PORT <= 65535 )) || die 'MYSQL_PORT 需为 1–65535'
            if (( real )); then valid_secret MYSQL_ROOT_PASSWORD; mysql_validate_secret; fi ;;
        redis)
            [[ $REDIS_BIND == 0.0.0.0 ]] || local_ip "$REDIS_BIND"
            if (( real )); then valid_secret REDIS_PASSWORD; redis_validate_secret; fi ;;
        es) [[ $ES_EXPOSE == 0 || $ES_EXPOSE == 1 ]] || die 'ES_EXPOSE 仅允许 0 或 1'
            [[ $ES_CORS == 0 || $ES_CORS == 1 ]] || die 'ES_CORS 仅允许 0 或 1' ;;
        rocketmq)
            [[ $MQ_AUTO_CREATE == true || $MQ_AUTO_CREATE == false ]] || die 'MQ_AUTO_CREATE 仅允许 true 或 false'
            [[ $MQ_NAMESRV_EXTERNAL == 0 || $MQ_NAMESRV_EXTERNAL == 1 ]] || die 'MQ_NAMESRV_EXTERNAL 仅允许 0 或 1'
            if [[ $MQ_IP == auto ]]; then
                if (( real )); then
                    nic=$(ip -4 route show default | awk '{for(i=1;i<NF;i++) if($i=="dev" && !seen++) print $(i+1)}')
                    [[ $nic =~ ^[a-zA-Z0-9][a-zA-Z0-9_.-]{0,14}$ ]] || die '无法确定默认网卡，请设置 MQ_IP'
                    MQ_IP=$(ip -o -4 addr show dev "$nic" scope global | awk '!seen++ {split($4,a,"/");print a[1]}')
                else
                    MQ_IP=127.0.0.1
                    printf '%s\n' '[预览] MQ_IP=auto 在安装时取实际私网地址，离线预览使用 127.0.0.1' >&2
                fi
            fi
            local_ip "$MQ_IP" ;;
        jdk17) : ;;
        node_exporter) node_exporter_validate ;;
        *) die '组件无效' ;;
    esac
}

# state 和数据根目录均不能由普通账号写入，防止重定向安装路径。
check_parent() {
    local path=$1
    [[ $path == /* && $(realpath -m -- "$path") == "$path" ]] || die "存在软链接或非规范路径 $path"
    while [[ ! -e $path ]]; do path=${path%/*}; [[ $path ]] || path=/; done
    [[ -d $path && $(stat -c %u -- "$path") == 0 && -z $(find "$path" -maxdepth 0 -perm /022 -print) ]] ||
        die "目录需归属 root 且不允许其他用户写入 $path"
}

# 仅允许显式更新对应的受管配置，备份目录仅 root 可读。
config_target() {
    case $1 in
        /usr/local/nginx/conf/vhost/web/admin.conf|/usr/local/nginx/conf/vhost/web/agent.conf|\
        /usr/local/nginx/conf/vhost/web/h5.conf)
            [[ $action == update-web-cache && $component == nginx ]] || die '仅允许显式更新站点缓存'
            check_parent /usr/local/nginx
            check_parent /usr/local/nginx/conf
            check_parent /usr/local/nginx/conf/vhost
            [[ -z $(find "$1" -maxdepth 0 -perm /022 -print) ]] || die "站点配置可被其他账号修改 $1" ;;
        /etc/elasticsearch/elasticsearch.yml|/etc/kibana/kibana.yml|/etc/elasticsearch/jvm.options|\
        /etc/elasticsearch/jvm.options.d/al2023.options|/usr/local/rocketmq/conf/namesrv.conf|\
        /etc/systemd/system/rocketmq-namesrv.service)
            [[ $action == reconfigure ]] || die '仅允许显式更新受管配置' ;;
        *) die '配置路径不在允许清单' ;;
    esac
    [[ -f $1 && ! -L $1 && $(realpath -e -- "$1") == "$1" &&
       $(stat -c %u:%h -- "$1") == 0:1 ]] || die "受管配置路径或属主异常 $1"
    check_parent "${1%/*}"
}

backup_config() {
    local path=$1
    config_target "$path"
    if [[ -z $BACKUP_DIR ]]; then
        BACKUP_DIR=$(mktemp -d "$STATE/backup-$(date -u +%Y%m%dT%H%M%SZ)-XXXXXXXX")
        printf '本次配置备份目录 %s\n' "$BACKUP_DIR" >&2
        audit "${BACKUP_DIR##*/}" ok
    fi
    [[ ! -e $BACKUP_DIR$path ]] || die "本轮已备份 $path"
    mkdir -p -m 0700 -- "$BACKUP_DIR${path%/*}"
    cp -p -- "$path" "$BACKUP_DIR$path"
    audit backup_config ok
}

replace_config() {
    local path=$1 source tmp
    (config_target "$path") || return 1
    [[ $BACKUP_DIR == "$STATE"/backup-* && -f $BACKUP_DIR$path && ! -L $BACKUP_DIR$path ]] || return 1
    source="$WORK/${path##*/}"
    if [[ ${2-} == restore ]]; then source=$BACKUP_DIR$path; fi
    [[ -s $source && ! -L $source ]] || return 1
    # 与目标同一文件系统原子替换，保留原属主和权限。
    tmp=$(mktemp "$path.XXXXXXXX") || return 1
    if cp -p -- "$BACKUP_DIR$path" "$tmp" && cat "$source" > "$tmp" && mv -fT -- "$tmp" "$path"; then
        return 0
    fi
    unlink "$tmp" || audit temp_cleanup error
    return 1
}

restore_config() {
    replace_config "$1" restore || return 1
    audit restore_config ok
}

fresh_paths() {
    local path
    for path; do
        [[ ! -e $path && ! -L $path ]] || die "已有文件或目录，拒绝覆盖 $path"
        check_parent "${path%/*}"
    done
}

ensure_data() {
    check_parent /data
    if [[ $REQUIRE_DATA_MOUNT == 1 ]]; then mountpoint -q /data || die '/data 不是独立挂载点'; fi
    if [[ ! -d /data ]]; then install -d -m 0755 /data; audit create_data ok; fi
    # 安装账号是 root，真正访问业务子目录的是独立的非特权服务账号。
    if [[ -z $(find /data -maxdepth 0 -perm -001 -print) ]]; then
        local account
        case $component in
            mysql) account=mysql ;;
            rocketmq) account=rocketmq ;;
            es) account=elasticsearch ;;
            *) die '不支持的数据目录使用者' ;;
        esac
        id "$account" >/dev/null 2>&1 && runuser -u "$account" -- test -x /data ||
            die "请先授权 $account 穿越 /data（仅目录执行权限），脚本保留原权限"
    fi
}

cache_mb() {
    awk -v d="$1" -v maximum="$2" '/^MemTotal:/ {n=int($2/1024/d); print (n>maximum ? maximum : n); ok=1} END{exit !ok}' /proc/meminfo
}
service_user() {
    local user=$1 home=$2 shell gid
    [[ $user == nginx || $user == omp-redis || $user == rocketmq || $user == node_exporter ]] || die '未允许的服务用户'
    if ! getent group "$user" >/dev/null; then groupadd --system "$user"; fi
    if ! id "$user" >/dev/null 2>&1; then
        useradd --system --no-create-home --home-dir "$home" --shell /sbin/nologin --gid "$user" "$user"
    fi
    [[ $(id -u "$user") != 0 && $(id -g "$user") != 0 && $(id -gn "$user") == "$user" ]] ||
        die "服务账号 $user 不符合要求"
    shell=$(getent passwd "$user" | cut -d: -f7)
    [[ $shell == /sbin/nologin || $shell == /usr/sbin/nologin || $shell == /bin/false ]] ||
        die "$user 已存在且可登录，拒绝复用"
    gid=$(id -g "$user")
    getent group "$user" | awk -F: -v u="$user" 'NF==4 && ($4=="" || $4==u) {ok=1} END{exit !ok}' &&
        getent passwd | awk -F: -v g="$gid" -v u="$user" '$4==g && $1!=u {bad=1} END{exit bad}' ||
        die "服务组 $user 存在其他成员，拒绝共享凭据"
    audit service_account ok
}
listening() {
    local result
    result=$(ss -H -lnt "sport = :$1") || die 'ss 无法检查端口'
    [[ -n $result ]]
}
ensure_free_ports() {
    local port
    for port; do
        [[ $port =~ ^[0-9]{1,5}$ ]] || die '端口格式错误'
        if listening "$port"; then die "端口 $port 已被占用，不终止现有进程"; fi
    done
}

install_packages() {
    local name
    for name; do [[ $name =~ ^[a-zA-Z0-9][a-zA-Z0-9._+-]*$ ]] || die '不支持的软件包名'; done
    audit dnf_install start
    dnf -qy install "$@" || die 'dnf 安装失败，请检查 /var/log/dnf.log'
}

# 下载目标与 URL 都受限。不跟随重定向，归档文件在使用前另行核对固定摘要。
fetch() {
    local url=$1 out=$2
    case $url in
        https://nginx.org/download/nginx-1.30.9.tar.gz|\
        https://repo.mysql.com/RPM-GPG-KEY-mysql-2025|\
        https://download.redis.io/releases/redis-7.2.17.tar.gz|\
        https://artifacts.elastic.co/GPG-KEY-elasticsearch|\
        https://artifacts.elastic.co/downloads/elasticsearch/elasticsearch-7.14.0-x86_64.rpm|\
        https://artifacts.elastic.co/downloads/kibana/kibana-7.14.0-x86_64.rpm|\
        https://archive.apache.org/dist/rocketmq/5.1.3/rocketmq-all-5.1.3-bin-release.zip) ;;
        *) die '不在下载白名单内' ;;
    esac
    [[ $out == "$WORK/"* && $(realpath -m -- "$out") == "$out" && ! -e $out && ! -L $out ]] || die '下载目标异常'
    audit download start
    curl -q --proto '=https' --retry 3 --connect-timeout 15 --max-time 1800 -fsS -o "$out" "$url" ||
        die "下载失败 $url"
}

enable_services() {
    local unit
    audit systemd_start start
    systemctl daemon-reload
    for unit; do
        systemctl enable --now "$unit" || die "启动失败，请查看 journalctl -u $unit"
        systemctl is-active --quiet "$unit" || die "服务未运行 $unit"
    done
}

wait_ready() {
    local count=$1 i
    shift
    for (( i=1; i<=count; i++ )); do
        if "$@"; then return 0; fi
        if (( i < count )); then sleep 2; fi
    done
    die "$component 健康检查超时，保留现有数据，请排查日志"
}
managed() { [[ -f $STATE/$1.installed && ! -L $STATE/$1.installed ]]; }

platform() {
    local os_id os_version kernel
    [[ $(uname -s) == Linux && $(uname -m) == x86_64 && -r /etc/os-release ]] || die '只在 Amazon Linux 2023 x86_64 安装。离线查看请用 --plan'
    os_id=$(awk -F= '$1=="ID" {gsub(/"/,"",$2); print $2}' /etc/os-release)
    os_version=$(awk -F= '$1=="VERSION_ID" {gsub(/"/,"",$2); print $2}' /etc/os-release)
    kernel=$(uname -r)
    [[ $os_id == amzn && $os_version == 2023 && $kernel == 6.18.* ]] || die '需要 AL2023 内核 6.18 的 x86_64 AMI，不自动改内核'
    (( EUID == 0 )) || die '安装或服务检查需要 sudo，业务进程将由独立账号运行'
    [[ -d /run/systemd/system ]] || die '需要运行中的 systemd'
    export HOME=/root
    local tool
    for tool in dnf rpm systemctl curl ss ip python3 runuser timeout flock; do
        command -v "$tool" >/dev/null || die "缺少基础工具 $tool，请使用完整 AL2023 AMI"
    done
    # 预检标准父目录，避免安装到被重定向的目录中。
    local dir
    for dir in /usr/local /etc/systemd/system /usr/bin /var/lib; do check_parent "$dir"; done
    check_parent "$STATE"
    if [[ ! -d $STATE ]]; then install -d -m 0700 "$STATE"; fi
    [[ $(stat -c %a "$STATE") == 700 ]] || die '安装状态目录需要 root 独占'
    exec 9< "$STATE"
    flock -n 9 || die '有另一项安装或检查正在运行'
    AUDIT_FILE=$STATE/audit.jsonl
    [[ ! -L $AUDIT_FILE && ( ! -e $AUDIT_FILE || -f $AUDIT_FILE ) ]] || die '审计文件路径异常'
    WORK=$(mktemp -d /var/tmp/al2023-deploy.XXXXXXXXXX)
    trap cleanup EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    audit platform ok
}

# AL2023 的 rz/sz 来自 AWS SPAL。复用现有仓库，缺少时不持久添加仓库或导入全局公钥。
lrzsz_render() {
    printf '%s\n' 'lrzsz  rz / sz  已安装则复用，缺少时使用 Amazon Linux SPAL'
}

lrzsz_check() {
    type -P rz >/dev/null && type -P sz >/dev/null
}

# 公钥取自 AWS spal-release-2023-5.amzn2023.noarch.rpm，仅导入本次安装的临时 RPM 数据库。
lrzsz_spal_rpm() {
    local digest=fb54bae32e1857c5f0b90f1ac98f54160805f2ae5ad1c86995804fece2a2197b
    local file=lrzsz-0.12.21rc%2B20200308_8cb2a6a-1.8.spal2023.x86_64.rpm
    local dir="$WORK/lrzsz" sig
    [[ -d $WORK && ! -L $WORK && $(realpath -- "$WORK") == "$WORK" ]] || return 1
    mkdir -m 0700 -- "$dir" "$dir/rpmdb" || return 1
    audit lrzsz_download start
    curl -q --proto '=https' -fsS --retry 2 --connect-timeout 10 --max-time 90 \
        -o "$dir/lrzsz.rpm" "https://cdn.amazonlinux.com/al2023/supplemental/blobstore/$digest/$file" || return 1
    printf '%s  %s\n' "$digest" "$dir/lrzsz.rpm" | sha256sum -c - || return 1
    cat > "$dir/spal.asc" <<'SPAL_KEY' || return 1
-----BEGIN PGP PUBLIC KEY BLOCK-----
Comment: 2ACC 8D68 2540 DB87 CC3C  A2EE 89B0 1E27 10C8 1A08
Comment: Amazon Linux amazon-linux@amazon.com

xsFNBGi+8a0BEACXuD0owoKZXWIYjf9JJ/Z0Spt5iwYTLSwp7vLQjppco7YglPYX
jv91ZJCgIAqa+Oq4Zz/9zXNOKnaAmZmFPguhwElkowCco4SUSsXBj+bHKBGKTkqx
3Icv7EzsfexPcKHXQ9LUjhK2n1wK/M5crCsEi5QGlqqgsDL7gzO5Xyda5xvp+73M
gN+Gk1H4fk/tjOY1IEZxM3h3dondOrFMPt+dXVqgs0z9U8LAe84dpzosBb1t8pUo
9FKWmC7sOpo3wLFaM+5qaVZnZkwcAsYDLWkHdPlKkuAtHowo2Uvqm8i35iPDAeAE
6DT5MZWV1KtlWAz+7d6gSXoO4V295yHF6BMd/rthlmlIB9w1QAa30An5yZzfYI61
09NPhCB3GQzUPwL+z3K3fjuOBXNSlH12Um4RuWYC3nsV8K0dCFr9IaHyxrK8iXmP
ypSfcGeeyfPVHzLe6QiaunFYXial1m/+y8AgaHrrrxhY+0CyEjEvPDU+JJ+XY35F
dOPx93JOKIAQbmpO5nb6wlKgrElGFNt9E4LsZTcsXekU5agKok1Qwn6+3HR8OTnl
E7C6sw1sGiGkAVXqXcJ8dEdJp5TNwtgu09GrDapBEEMd+FsnQu2PLkHFaKOnjbpy
xxTJTiSDG+EWbVuLXB1ICesdC0ESRfBLhN0hJENhZ9Nr/WZKjMbH32Kk6wARAQAB
zSRBbWF6b24gTGludXggYW1hem9uLWxpbnV4QGFtYXpvbi5jb23Cwb4EEwEKAHIF
gmjRyoAJEImwHicQyBoIRxQAAAAAAB4AIHNhbHRAbm90YXRpb25zLnNlcXVvaWEt
cGdwLm9yZz6Ew7/4vQyD0REvqHMNrRF8XRb9A1E/Mp2nfkcUUF6hApsDFiEEKsyN
aCVA24fMPKLuibAeJxDIGggAAFHiD/sE87LDK1uin2AM6TvqESDDPAoDb6OuAuFo
XTGnMswDCnI5DgQOx+HPwPnFu6YmF1CJDcPFeseU0p4nMK3qYNH52FFMk4T2GLRz
4hJGz+utrqsx/uwZ2r9W9sVudvCVaTGr4rn2jF1WxmcJ4tRksVm9NiAq4lPqG92C
rJ1DpHGj+6VPAXJMvMZi8W6QkyHEjAAhXuLduEuAWbBtdfCggrq7sCJMxYB4OFIR
UfKSc5nnjBoBTgtl752WgTtnGdoeSS7rk3bqftYEmPBHg+fSxvYVNlzygK63cefI
WEeg6r9cSNdCS+Qvx57yHJ8hdM6cIsOOmk6fbbhHJt6g2Ei7lj+/+sIal6pmsXIB
EHUG1AvelQORzLVVC3mCoy3P6C9SPsxZQVylbO9rkpPI0LCPr5q9vi4qaHrZ5eQr
tVFhB3ptieaL3/SZiXXcd9H7hpj59c+oyEMz105Gg7CN9VMfx/JKl5lnLx5lx8Re
z29Kv5nlZIb+4CSXwQJE6d7Xe2aXxhmb39Ct+X6uF6Cwa5f2tRoO22Db960L63IJ
Eh16TpyepZqgQTDk6y3LwkMMp050hWRpdPqU6A925Mp9Q7k7oRhrXbQry5QD4yO/
jcz5JKX50oKCg5wOjh0bC+pru47Y/XTPIuyznzSSmfEPaH5O73U6vs5+MZPpuwEF
844rl3to+g==
=ud5P
-----END PGP PUBLIC KEY BLOCK-----
SPAL_KEY
    rpm --dbpath "$dir/rpmdb" --initdb || return 1
    rpmkeys --dbpath "$dir/rpmdb" --import "$dir/spal.asc" || return 1
    sig=$(rpmkeys --dbpath "$dir/rpmdb" --checksig --verbose "$dir/lrzsz.rpm") || return 1
    grep -Eqi 'Signature, key ID [[:xdigit:]]*10c81a08: OK' <<<"$sig" || return 1
    audit lrzsz_verified ok
    dnf -qy --disablerepo='*' install "$dir/lrzsz.rpm"
}

lrzsz_install() {
    local component=lrzsz
    if lrzsz_check; then audit lrzsz_existing skip; return 0; fi
    audit lrzsz_install start
    if rpm -q spal-release >/dev/null 2>&1; then
        dnf -qy --repo=amazonlinux --repo=amazonlinux-spal --setopt=amazonlinux.gpgcheck=1 \
            --setopt=amazonlinux-spal.gpgcheck=1 install lrzsz
    else
        lrzsz_spal_rpm
    fi && lrzsz_check && { audit lrzsz_install ok; return 0; }
    audit lrzsz_install error
    printf '%s\n' '[警告] lrzsz 安装或 rz/sz 检查失败，请核对 AWS SPAL、cdn.amazonlinux.com 和 dnf 日志。' >&2
    return 1
}

# /usr/bin 在 AL2023 的交互式 shell、sudo 和定时任务 PATH 中均可用。
nginx_command_check() {
    local binary="$NGX_HOME/sbin/nginx" cmd
    hash -r
    cmd=$(type -P nginx) || die 'nginx 命令不在 PATH，请执行 --reconfigure nginx'
    [[ -x $binary && ! -L $binary && -L /usr/bin/nginx &&
       /usr/bin/nginx -ef $binary && $cmd -ef $binary ]] ||
        die 'nginx 命令未指向本次安装，请检查 /usr/bin/nginx 和 PATH'
}

nginx_command_install() {
    local binary="$NGX_HOME/sbin/nginx" cmd
    check_parent "$NGX_HOME/sbin"
    [[ -f $binary && -x $binary && ! -L $binary && $(stat -c %u:%a "$binary") =~ ^0:[57][0145][0145]$ ]] ||
        die 'Nginx 程序路径或权限不安全'
    cmd=$(type -P nginx || true)
    [[ -z $cmd || $cmd -ef $binary ]] || die "已有其他 nginx 命令 $cmd，保留原文件"
    if [[ ! -L /usr/bin/nginx && ! -e /usr/bin/nginx ]]; then
        audit nginx_link start
        ln -sT -- "$binary" /usr/bin/nginx
    fi
    nginx_command_check
    audit nginx_link ok
}

nginx_reconfigure() {
    nginx_service_check
    nginx_command_install
    nginx_rotation_install
    nginx_check
}
# Nginx 与原包使用同一源码、摘要、编译模块和容量参数。
readonly NGX_VERSION=1.30.9
readonly NGX_SHA256=ac9d2bdee6da1f98e12eedf25775048dab2ca2253a4979f54f0402eaaf414039
readonly NGX_HOME=/usr/local/nginx

nginx_validate() {
    local domain names=' ' label
    local -a labels h5
    [[ $H5_DOMAINS =~ ^[A-Za-z0-9.-]+(,[A-Za-z0-9.-]+)*$ ]] || die 'H5_DOMAINS 必须为英文逗号分隔的域名'
    IFS=, read -ra h5 <<< "$H5_DOMAINS"
    for domain in "$ADMIN_DOMAIN" "$AGENT_DOMAIN" "${h5[@]}"; do
        [[ $domain =~ ^[a-zA-Z0-9.-]+[.][a-zA-Z0-9-]+$ && $domain != *..* && ${#domain} -le 253 ]] ||
            die '域名不合法，请填写纯域名，不含协议、端口或路径'
        IFS=. read -ra labels <<< "$domain"
        for label in "${labels[@]}"; do
            [[ $label =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?$ ]] || die '域名标签不合法'
        done
        domain=$(printf '%s' "$domain" | tr 'A-Z' 'a-z')
        [[ $names != *" $domain "* ]] || die '站点域名重复'
        names+="$domain "
    done
    case "$IP_MODE" in
        peer|compat) ;;
        cdn) [[ $CDN_ORIGIN_KEY =~ ^[a-f0-9]{64}$ ]] || die 'cdn 模式需要 64 位小写十六进制 CDN_ORIGIN_KEY' ;;
        *) die 'IP_MODE 仅允许 peer、compat 或 cdn' ;;
    esac
}

nginx_main_conf() {
    cat <<'NGX'
# systemd 使用 nginx:nginx 和 CAP_NET_BIND_SERVICE 运行 master 及 worker。
worker_processes auto;
worker_rlimit_nofile 200000;
pid logs/nginx.pid;
error_log logs/error.log warn;
events {
    worker_connections 100000;
    multi_accept off;
}
stream {
    log_format tcpproxy '$remote_addr [$time_local] $protocol $status $bytes_sent $bytes_received '
                        '$session_time "$upstream_addr" "$upstream_bytes_sent" '
                        '"$upstream_bytes_received" "$upstream_connect_time"';
    access_log logs/tcp-access.log tcpproxy buffer=64k flush=5s;
    proxy_timeout 300s;
    proxy_connect_timeout 30s;
    include vhost/tcp/*.conf;
}
http {
    server_names_hash_bucket_size 512;
    map_hash_bucket_size 1024;
    client_body_temp_path tio_client_body_temp;
    proxy_temp_path tio_proxy_temp;
    fastcgi_temp_path tio_fastcgi_temp;
    scgi_temp_path tio_scgi_temp;
    uwsgi_temp_path tio_uwsgi_temp;
    include mime.types;
    default_type application/octet-stream;
    server_tokens off;
    sendfile on;
    tcp_nopush on;
    tcp_nodelay on;
    keepalive_timeout 75s;
    keepalive_requests 1000;
    client_header_timeout 30s;
    client_body_timeout 60s;
    send_timeout 30s;
    large_client_header_buffers 4 32k;
    client_max_body_size 200m;
    # 拒绝 X_Real_IP 等可能被上游框架规范化的别名。
    underscores_in_headers off;
    ignore_invalid_headers on;
    gzip on;
    gzip_min_length 1k;
    gzip_buffers 16 8k;
    gzip_comp_level 4;
    gzip_types text/plain text/css application/javascript application/xml image/svg+xml;
    gzip_vary on;
    proxy_headers_hash_max_size 1024;
    proxy_headers_hash_bucket_size 128;
    proxy_http_version 1.1;
    proxy_connect_timeout 5s;
    proxy_send_timeout 60s;
    proxy_read_timeout 60s;
    proxy_buffer_size 32k;
    proxy_buffers 32 32k;
    proxy_busy_buffers_size 64k;
    proxy_cache off;
    proxy_next_upstream off;

    map $http_user_agent $deny_ua {
        default 0;
        "~*(?:sqlmap|nikto|masscan|zgrab|nmap[ /]|acunetix)" 1;
    }
    map $http_upgrade $connection_upgrade {
        default "";
        websocket upgrade;
    }
    map $http_connection $ws_ok {
        default 0;
        "~*(^|,)[ \t]*upgrade[ \t]*(,|$)" 1;
    }
    include snippets/identity.conf;
    log_format access escape=json
        '{"ts":"$time_iso8601","id":"$request_id","ip":"$real_ip","source":"$ip_source","peer":"$remote_addr",'
        '"host":"$host","method":"$request_method","status":$status,"bytes":$body_bytes_sent,'
        '"elapsed":$request_time,"upstream":"$upstream_addr","upstream_status":"$upstream_status"}';
    access_log logs/access.log access;
    include vhost/default/*.conf;
    include vhost/web/*.conf;
}
NGX
}

# 仅在兼容模式推断未经认证的地址；日志始终独立记录原始 TCP 对端。
nginx_identity() {
    if [[ $IP_MODE == peer ]]; then
        cat <<'NGX'
map $remote_addr $real_ip { default $remote_addr; }
map $remote_addr $ip_source { default peer; }
NGX
        return
    fi
    if [[ $IP_MODE == cdn ]]; then
        cat <<'NGX'
map $http_x_origin_token $origin_ok {
    default 0;
NGX
        printf '    "~^%s$" 1;\n' "$CDN_ORIGIN_KEY"
        cat <<'NGX'
}
map $http_x_cdn_real_ip $raw_ip { default $http_x_cdn_real_ip; }
map "$origin_ok:$ip_ok" $ip_source {
    default peer;
    "1:1" cdn;
}
NGX
    else
        cat <<'NGX'
# 只取最后一个非空地址。尾部有空元素或端口时拒绝，不向前查找。
map $http_x_forwarded_for $xff_last {
    default "";
    "~(?:^|,)[ \t]*(?<forwarded_tail>[0-9a-fA-F.:]{1,39})[ \t]*$" $forwarded_tail;
}
map $http_x_cdn_real_ip $raw_ip {
    "" $xff_last;
    default $http_x_cdn_real_ip;
}
map $http_x_cdn_real_ip $ip_hint {
    "" unverified_xff;
    default unverified_cdn;
}
map $ip_ok $ip_source {
    default peer;
    1 $ip_hint;
}
NGX
    fi
    cat <<'NGX'
# 第一层严格限制词法（无链、无端口、无前导零、无 zone id）。
map $raw_ip $candidate_ip {
    default 255.255.255.255;
    "~^(?:(?:25[0-5]|2[0-4][0-9]|1[0-9]{2}|[1-9]?[0-9])[.]){3}(?:25[0-5]|2[0-4][0-9]|1[0-9]{2}|[1-9]?[0-9])$" $raw_ip;
    "~[0-9A-Fa-f]:$" 255.255.255.255;
    "~^[0-9A-Fa-f]{1,4}:[0-9A-Fa-f:]{1,34}$" $raw_ip;
}
# 第二层交给 Nginx IP 解析器，非法地址按 255.255.255.255 处理。
geo $candidate_ip $ip_ok {
    0.0.0.0/0 1;
    0.0.0.0/8 0;
    10.0.0.0/8 0;
    100.64.0.0/10 0;
    127.0.0.0/8 0;
    169.254.0.0/16 0;
    172.16.0.0/12 0;
    192.0.0.0/24 0;
    192.0.2.0/24 0;
    192.168.0.0/16 0;
    198.18.0.0/15 0;
    198.51.100.0/24 0;
    203.0.113.0/24 0;
    224.0.0.0/3 0;
    ::/0 0;
    2000::/3 1;
    2001:db8::/32 0;
}
map $ip_source $real_ip {
    peer $remote_addr;
    default $candidate_ip;
}
NGX
}

# 新装、导出及受管升级共用这一段。H5 沿用站点安全头，Admin 和 Agent 保留 10M 限速。
nginx_web_cache() {
    local filter=''
    case $1 in
        admin|agent)
            printf '%s\n' '    add_header_inherit merge;' '    add_header X-Content-Type-Options nosniff always;' ;;
        h5) filter='/^        limit_rate 10M;$/d' ;;
        *) die '未知的 Nginx 站点' ;;
    esac
    sed "$filter" <<'NGX'

    # WebView 直接访问线上域名。入口和可能同名更新的代码，每次都从网络获取。
    location ~* \.(?:html?|m?js|css|json|webmanifest|wasm|map)$ {
        expires off;
        etag off;
        if_modified_since off;
        add_header Cache-Control "no-store" always;
        limit_rate 10M;
        try_files $uri =404;
    }
    # 图片、字体等允许保存，但每次使用前需验证。代码规则必须排在本规则之前。
    location ~* (?:^/(?:assets|static)/|\.(?:png|jpe?g|gif|svg|ico|webp|avif|woff2?|ttf|otf|eot)$) {
        expires off;
        add_header Cache-Control "no-cache";
        limit_rate 10M;
        try_files $uri @missing_asset;
    }
    location @missing_asset {
        add_header Cache-Control "no-store" always;
        return 404;
    }
    # SPA 深层路由仍回到首页。API 和 WS 继续走原有的精确匹配或 ^~ 前缀。
NGX
}

# 仅替换上一版静态规则，其他行按原字节保留。新配置先写到安装器私有工作目录。
nginx_stage_web_cache() {
    local path=$1 site=$2
    nginx_web_cache "$site" > "$WORK/$site.cache"
    python3 -I - "$path" "$WORK" > "$WORK/$site.conf" <<'PY' || die "无法安全匹配旧版缓存规则，保留全部站点配置 $path"
import hashlib
from pathlib import Path
import re
import sys

path, work = map(Path, sys.argv[1:])
site = path.stem
data = path.read_bytes()
rules = (work / f"{site}.cache").read_bytes()
anchor = b"    location / {\n"
if site not in ("admin", "agent", "h5") or not rules or data.count(anchor) != 1:
    sys.exit(1)
prefix, _, tail = data.partition(anchor)
if prefix.endswith(rules):
    sys.exit(0)

# 已发布模板从首页 location 到 SPA location 之前的原始内容（含 H5 分隔空行）。
legacy = ("45a45e164e00f11dd268ac5e4cf0f7621cfc1c449f093881f8a9815a0572d21b" if site == "h5"
          else "17919ab6dc35b559e350724affe16bbdd37cef8d1d394e2379c14f80a85ea4d3")
start = prefix.find(b"    location = /index.html {") - int(site == "h5")
if start < 0 or hashlib.sha256(prefix[start:]).hexdigest() != legacy:
    sys.exit(1)
other = prefix[:start] + anchor + tail
# 自定义 location 可能比新正则优先。遇到其他路由结构时保留原文件，避免错误接管。
locations = [b"location / {", b"location ^~ /prod-api/ {"]
if site == "h5":
    locations[1:1] = [b"location = /prod-api/ws {", b"location ^~ /prod-api/ws/ {"]
if [line.strip() for line in other.splitlines() if re.match(rb"\s*location\s", line)] != locations:
    sys.exit(1)
if re.search(rb"(?im)^[ \t]*(?:expires\s|add_header\s+Cache-Control\s)", other):
    sys.exit(1)
if site != "h5" and re.search(rb"(?im)^[ \t]*(?:add_header_inherit\s|add_header\s+X-Content-Type-Options\s)", other):
    sys.exit(1)
sys.stdout.buffer.write(prefix[:start] + rules + anchor + tail)
PY
}

nginx_update_web_cache() {
    local site path applied=0 failed=0 reload=0
    local -a changes=()
    audit nginx_web_cache start
    nginx_service_check
    for site in admin agent h5; do
        path="$NGX_HOME/conf/vhost/web/$site.conf"
        config_target "$path"
        nginx_stage_web_cache "$path" "$site"
        if [[ -s $WORK/$site.conf ]]; then changes+=("$path"); fi
    done
    if (( ! ${#changes[@]} )); then
        audit nginx_web_cache skip
        return 0
    fi
    for path in "${changes[@]}"; do backup_config "$path"; done
    for path in "${changes[@]}"; do
        if ! replace_config "$path"; then failed=1; break; fi
        applied=$((applied+1))
        audit "nginx_cache_${path##*/}" ok
    done
    if (( ! failed )) && (nginx_config_test); then
        reload=1
        if systemctl reload nginx.service && nginx_ready; then
            audit nginx_web_cache ok
            return 0
        fi
    fi
    # 配置检查、替换或重载出错时，逐个恢复本次已写入的文件。
    failed=0
    while (( applied > 0 )); do
        applied=$((applied-1))
        restore_config "${changes[applied]}" || failed=1
    done
    if (( reload && ! failed )); then
        (nginx_config_test) && systemctl reload nginx.service && nginx_ready || failed=1
    fi
    if (( failed )); then
        audit nginx_web_cache_rollback error
        die "站点缓存回滚未完成，请核查备份 $BACKUP_DIR"
    fi
    audit nginx_web_cache_rollback ok
    die '站点缓存更新失败，已恢复原配置'
}

nginx_write_conf() {
    local conf=$1 site domain
    nginx_validate
    mkdir -p "$conf"/vhost/{web,tcp,default} "$conf/snippets"
    nginx_main_conf > "$conf/nginx.conf"
    cat > "$conf/mime.types" <<'MIME'

types {
    text/html                                        html htm shtml;
    text/css                                         css;
    text/xml                                         xml;
    image/gif                                        gif;
    image/jpeg                                       jpeg jpg;
    application/javascript                           js mjs;
    application/vnd.android.package-archive           apk;
    application/atom+xml                             atom;
    application/rss+xml                              rss;

    text/mathml                                      mml;
    text/plain                                       txt;
    text/vnd.sun.j2me.app-descriptor                 jad;
    text/vnd.wap.wml                                 wml;
    text/x-component                                 htc;

    image/avif                                       avif;
    image/png                                        png;
    image/svg+xml                                    svg svgz;
    image/tiff                                       tif tiff;
    image/vnd.wap.wbmp                               wbmp;
    image/webp                                       webp;
    image/x-icon                                     ico;
    image/x-jng                                      jng;
    image/x-ms-bmp                                   bmp;

    font/woff                                        woff;
    font/woff2                                       woff2;

    application/java-archive                         jar war ear;
    application/json                                 json;
    application/mac-binhex40                         hqx;
    application/msword                               doc;
    application/pdf                                  pdf;
    application/postscript                           ps eps ai;
    application/rtf                                  rtf;
    application/vnd.apple.mpegurl                    m3u8;
    application/vnd.google-earth.kml+xml             kml;
    application/vnd.google-earth.kmz                 kmz;
    application/vnd.ms-excel                         xls;
    application/vnd.ms-fontobject                    eot;
    application/vnd.ms-powerpoint                    ppt;
    application/vnd.oasis.opendocument.graphics      odg;
    application/vnd.oasis.opendocument.presentation  odp;
    application/vnd.oasis.opendocument.spreadsheet   ods;
    application/vnd.oasis.opendocument.text          odt;
    application/vnd.openxmlformats-officedocument.presentationml.presentation
                                                     pptx;
    application/vnd.openxmlformats-officedocument.spreadsheetml.sheet
                                                     xlsx;
    application/vnd.openxmlformats-officedocument.wordprocessingml.document
                                                     docx;
    application/vnd.wap.wmlc                         wmlc;
    application/wasm                                 wasm;
    application/x-7z-compressed                      7z;
    application/x-cocoa                              cco;
    application/x-java-archive-diff                  jardiff;
    application/x-java-jnlp-file                     jnlp;
    application/x-makeself                           run;
    application/x-perl                               pl pm;
    application/x-pilot                              prc pdb;
    application/x-rar-compressed                     rar;
    application/x-redhat-package-manager             rpm;
    application/x-sea                                sea;
    application/x-shockwave-flash                    swf;
    application/x-stuffit                            sit;
    application/x-tcl                                tcl tk;
    application/x-x509-ca-cert                       der pem crt;
    application/x-xpinstall                          xpi;
    application/xhtml+xml                            xhtml;
    application/xspf+xml                             xspf;
    application/zip                                  zip;

    application/octet-stream                         bin exe dll;
    application/octet-stream                         deb;
    application/octet-stream                         dmg;
    application/octet-stream                         iso img;
    application/octet-stream                         msi msp msm;

    audio/midi                                       mid midi kar;
    audio/mpeg                                       mp3;
    audio/ogg                                        ogg;
    audio/x-m4a                                      m4a;
    audio/x-realaudio                                ra;

    video/3gpp                                       3gpp 3gp;
    video/mp2t                                       ts;
    video/mp4                                        mp4;
    video/mpeg                                       mpeg mpg;
    video/quicktime                                  mov;
    video/webm                                       webm;
    video/x-flv                                      flv;
    video/x-m4v                                      m4v;
    video/x-mng                                      mng;
    video/x-ms-asf                                   asx asf;
    video/x-ms-wmv                                   wmv;
    video/x-msvideo                                  avi;
}
MIME
    nginx_identity > "$conf/snippets/identity.conf"
    chmod 0600 "$conf/snippets/identity.conf"
    cat > "$conf/vhost/default/default.conf" <<'NGX'
server {
    listen 80 default_server;
    server_name _;
    return 444;
}
NGX
    if [[ $IP_MODE == cdn ]]; then
        cat >> "$conf/vhost/default/default.conf" <<'NGX'
server {
    listen 443 ssl default_server;
    ssl_reject_handshake on;
    return 444;
}
NGX
        cat > "$conf/snippets/entry.conf" <<'NGX'
listen 443 ssl;
ssl_certificate /etc/pki/tls/certs/omp-origin.crt;
ssl_certificate_key /etc/pki/tls/private/omp-origin.key;
ssl_protocols TLSv1.2 TLSv1.3;
if ($origin_ok = 0) { return 403; }
if ($ip_ok = 0) { return 400; }
NGX
    else
        printf 'listen 80;\n' > "$conf/snippets/entry.conf"
    fi
    # 不透传任意客户端身份头。额外业务头在这个文件内显式添加。
    cat > "$conf/snippets/proxy.conf" <<'NGX'
proxy_pass_request_headers off;
proxy_set_header Host $host;
proxy_set_header X-Real-IP $real_ip;
proxy_set_header X-IP-Source $ip_source;
proxy_set_header X-Forwarded-For $real_ip;
proxy_set_header REMOTE-HOST $real_ip;
proxy_set_header X-Forwarded-Proto $scheme;
proxy_set_header X-Forwarded-Host $host;
proxy_set_header X-Request-ID $request_id;
proxy_set_header Authorization $http_authorization;
proxy_set_header Cookie $http_cookie;
proxy_set_header Content-Type $http_content_type;
proxy_set_header Content-Encoding $http_content_encoding;
proxy_set_header Accept $http_accept;
proxy_set_header Accept-Encoding $http_accept_encoding;
proxy_set_header Accept-Language $http_accept_language;
proxy_set_header User-Agent $http_user_agent;
proxy_set_header Referer $http_referer;
proxy_set_header Origin $http_origin;
proxy_set_header Range $http_range;
proxy_set_header If-None-Match $http_if_none_match;
proxy_set_header If-Modified-Since $http_if_modified_since;
proxy_set_header Access-Control-Request-Method $http_access_control_request_method;
proxy_set_header Access-Control-Request-Headers $http_access_control_request_headers;
proxy_set_header X-Requested-With $http_x_requested_with;
proxy_set_header X-CSRF-Token $http_x_csrf_token;
proxy_set_header X-Token $http_x_token;
proxy_set_header Token $http_token;
NGX
    cat > "$conf/snippets/ws.conf" <<'NGX'
if ($connection_upgrade != upgrade) { return 444; }
if ($ws_ok = 0) { return 444; }
include snippets/proxy.conf;
proxy_http_version 1.1;
proxy_set_header Upgrade websocket;
proxy_set_header Connection upgrade;
proxy_set_header Sec-WebSocket-Key $http_sec_websocket_key;
proxy_set_header Sec-WebSocket-Version $http_sec_websocket_version;
proxy_set_header Sec-WebSocket-Protocol $http_sec_websocket_protocol;
proxy_set_header Sec-WebSocket-Extensions $http_sec_websocket_extensions;
proxy_read_timeout 300s;
proxy_send_timeout 300s;
proxy_buffering off;
NGX
    for site in admin agent; do
        if [[ $site == admin ]]; then domain=$ADMIN_DOMAIN; else domain=$AGENT_DOMAIN; fi
        {
            printf 'server {\n    include snippets/entry.conf;\n    server_name %s;\n' "$domain"
            printf '    charset utf-8;\n    access_log logs/%s.log access;\n' "$site"
            printf '    root /usr/local/nginx/data/prod-%s-web/dist;\n' "$site"
            if [[ $site == admin ]]; then printf '%s\n' '    if ($deny_ua) { return 444; }'; fi
            nginx_web_cache "$site"
            cat <<'NGX'
    location / {
        index index.html index.htm index.php pc.html;
        try_files $uri $uri/ /index.html;
        limit_rate 10M;
    }
    location ^~ /prod-api/ {
        include snippets/proxy.conf;
        proxy_set_header Connection "";
NGX
            if [[ $site == admin ]]; then
                printf '        proxy_pass http://127.0.0.1:8082/;\n'
            else
                printf '        proxy_pass http://127.0.0.1:8081/;\n'
            fi
            printf '    }\n}\n'
        } > "$conf/vhost/web/$site.conf"
    done
    printf 'server_name\n%s\n;\n' "${H5_DOMAINS//,/$'\n'}" > "$conf/vhost/web/h5.txt"
    cat > "$conf/vhost/web/h5.conf" <<'NGX'
upstream api {
    least_conn;
    server 127.0.0.1:8081 max_fails=3 fail_timeout=10s;
    keepalive 1024;
    keepalive_timeout 60s;
    keepalive_requests 100000;
}
upstream apiws {
    least_conn;
    server 127.0.0.1:8083 max_fails=3 fail_timeout=10s;
    keepalive 1024;
    keepalive_timeout 60s;
    keepalive_requests 100000;
}
server {
    include snippets/entry.conf;
    include vhost/web/h5.txt;
    access_log logs/h5.log access buffer=64k flush=5s;
    if ($deny_ua) { return 444; }
    add_header_inherit merge;
    add_header X-Content-Type-Options nosniff always;
    add_header X-Frame-Options SAMEORIGIN always;
    add_header X-Robots-Tag "noindex, nofollow, noarchive" always;
    root /usr/local/nginx/data/prod-h5-web/dist;
NGX
    nginx_web_cache h5 >> "$conf/vhost/web/h5.conf"
    cat >> "$conf/vhost/web/h5.conf" <<'NGX'
    location / {
        try_files $uri $uri/ /index.html;
    }
    location = /prod-api/ws {
        include snippets/ws.conf;
        proxy_pass http://apiws/ws;
    }
    location ^~ /prod-api/ws/ {
        include snippets/ws.conf;
        proxy_pass http://apiws/ws/;
    }
    location ^~ /prod-api/ {
        include snippets/proxy.conf;
        proxy_set_header Connection "";
        proxy_buffering on;
        proxy_pass http://api/;
    }
}
NGX
}

nginx_service() {
    cat <<'UNIT'
[Unit]
Description=Nginx 1.30.9 for Admin, Agent and H5
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=nginx
Group=nginx
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
NoNewPrivileges=yes
ExecStartPre=/usr/local/nginx/sbin/nginx -t -q
ExecStart=/usr/local/nginx/sbin/nginx -g "daemon off;"
ExecReload=/usr/local/nginx/sbin/nginx -t -q
ExecReload=/usr/local/nginx/sbin/nginx -s reload
KillSignal=SIGQUIT
KillMode=mixed
TimeoutStopSec=60
Restart=on-failure
LimitNOFILE=200000
UMask=0027
PrivateTmp=yes
ProtectHome=yes
ProtectSystem=strict
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectControlGroups=yes
ReadWritePaths=/usr/local/nginx/logs /usr/local/nginx/tio_client_body_temp /usr/local/nginx/tio_proxy_temp /usr/local/nginx/tio_fastcgi_temp /usr/local/nginx/tio_scgi_temp /usr/local/nginx/tio_uwsgi_temp

[Install]
WantedBy=multi-user.target
UNIT
}

# 由 nginx 账号处理自己的六个日志，不运行来自日志目录的程序，也不信任可写的 nginx.pid。
nginx_rotation_script() {
    cat <<'ROTATE'
#!/bin/bash
set -euo pipefail
umask 027
export PATH=/usr/bin:/bin LC_ALL=C
unset CDPATH
readonly logs=/usr/local/nginx/logs
readonly keep_days=30
names=(access admin agent error h5 tcp-access)
pending=0 moved=0 packed=0 deleted=0 cutoff=

report() {
    printf '{"time":"%s","event":"nginx_rotate","status":"%s","moved":%d,"compressed":%d,"deleted":%d,"keep_days":%d,"oldest_kept":"%s"}\n' \
        "$(date -u +%FT%TZ)" "$1" "$moved" "$packed" "$deleted" "$keep_days" "$cutoff"
}
reopen() {
    [[ $(systemctl show -p MainPID --value nginx.service) == "$pid" ]] && kill -USR1 "$pid"
}
finish() {
    local rc=$?
    # 部分重命名后出错也需要通知 master，避免继续向归档写入。
    if (( pending )); then reopen || rc=1; fi
    if (( rc )); then report error >&2; fi
    exit "$rc"
}
regular() {
    [[ -f $1 && ! -L $1 && -O $1 && -n $(find "$1" -maxdepth 0 -links 1 -print) ]]
}
trap finish EXIT
(( EUID != 0 && $# == 0 ))
cd -P "$logs"
[[ $PWD == "$logs" && -O . ]]
exec 9< .
flock -n -E 75 9 || { rc=$?; if (( rc == 75 )); then report busy; exit 0; fi; exit "$rc"; }
day=$(date -d yesterday +%F)
[[ $day =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]]
# 昨天算第 1 天，保留至第 30 天。对本地日期用 UTC 做日历减法，避免夏令时影响。
cutoff=$(date -u -d "$day $((keep_days-1)) days ago" +%F)
[[ $cutoff =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ && $cutoff < $day ]]
pid=$(systemctl show -p MainPID --value nginx.service)
[[ $pid =~ ^[1-9][0-9]{0,8}$ && $pid != 1 ]]
kill -0 "$pid"
if [[ ! -e archive && ! -L archive ]]; then mkdir -m 0750 archive; fi
[[ -d archive && ! -L archive && -O archive ]]

# 所有源文件先做检查。只允许同文件系统内重命名，重跑不会覆盖当天归档。
for name in "${names[@]}"; do
    src=$name.log old=archive/$name.log-$day
    if [[ -e $src || -L $src ]]; then regular "$src"; fi
    if [[ -e $old || -L $old ]]; then regular "$old"; fi
    [[ ! -e $old.gz && ! -L $old.gz ]]
done
[[ $(stat -c %d .) == "$(stat -c %d archive)" ]]
for name in "${names[@]}"; do
    src=$name.log old=archive/$name.log-$day
    if [[ -e $old ]]; then
        if [[ ! -e $src ]]; then pending=1; fi
    elif [[ -e $src ]]; then
        pending=1
        mv -nT -- "$src" "$old"
        [[ ! -e $src ]]
        moved=$((moved+1))
    fi
done
if (( pending )); then
    reopen
    pending=0
    for name in "${names[@]}"; do
        [[ -e archive/$name.log-$day ]] || continue
        for (( i=0; i<100; i++ )); do
            if [[ -f $name.log ]]; then break; fi
            sleep 0.1
        done
        regular "$name.log"
    done
fi

# 仅在归档目录中处理六类合法日期文件，过期与否按文件名判断，忽略修改时间。
cd -P archive
[[ $PWD == "$logs/archive" && -O . ]]
shopt -s nullglob
for name in "${names[@]}"; do
    for old in "$name".log-????-??-?? "$name".log-????-??-??.gz; do
        stamp=${old#"$name".log-}
        stamp=${stamp%.gz}
        [[ $stamp =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ && $stamp < $day ]] || continue
        [[ $stamp < $cutoff || $old != *.gz ]] || continue
        [[ $stamp != 0000-* && $(date -u -d "$stamp" +%F 2>/dev/null) == "$stamp" ]] || continue
        regular "$old" || continue
        if [[ $stamp < $cutoff ]]; then
            unlink "$old"
            deleted=$((deleted+1))
            printf '{"time":"%s","event":"nginx_archive_delete","file":"%s","status":"ok"}\n' "$(date -u +%FT%TZ)" "$old"
        else
            # 延后一轮压缩，给仍在刷新缓冲区的 worker 留出时间。
            [[ ! -e $old.gz && ! -L $old.gz ]]
            gzip -1 -- "$old"
            packed=$((packed+1))
        fi
    done
done
report ok
ROTATE
}

nginx_rotation_service() {
    cat <<'UNIT'
[Unit]
Description=Rotate local Nginx logs without restarting workers
After=nginx.service

[Service]
Type=oneshot
User=nginx
Group=nginx
ExecStart=/usr/local/sbin/omp-nginx-rotate
Nice=10
IOSchedulingClass=idle
NoNewPrivileges=yes
CapabilityBoundingSet=
PrivateTmp=yes
ProtectHome=yes
ProtectSystem=strict
ReadWritePaths=/usr/local/nginx/logs
UNIT
}

nginx_rotation_timer() {
    cat <<'UNIT'
[Unit]
Description=Rotate Nginx logs at local midnight

[Timer]
OnCalendar=*-*-* 00:00:00
AccuracySec=1s
Persistent=true
Unit=omp-nginx-rotate.service

[Install]
WantedBy=timers.target
UNIT
}

nginx_rotation_render() {
    printf '# /usr/local/sbin/omp-nginx-rotate\n'
    nginx_rotation_script
    printf '\n# /etc/systemd/system/omp-nginx-rotate.service\n'
    nginx_rotation_service
    printf '\n# /etc/systemd/system/omp-nginx-rotate.timer\n'
    nginx_rotation_timer
}

# 只升级本套脚本发布过的无清理版本。用户改动的脚本和单元文件不自动覆盖。
nginx_rotation_upgrade() {
    local mode=$1 dst=$2 tmp backup="$STATE/omp-nginx-rotate.legacy.bak"
    local legacy=012a5e125b36d1cf70f16e9f487f09251884d879b9d36e9edee1f55160bd1b57
    [[ $(sha256sum "$dst" | awk '{print $1}') == "$legacy" ]] ||
        die "日志切割脚本已自定义，保留原文件 $dst"
    [[ $mode != check ]] || die '日志切割脚本缺少 30 天清理规则，请执行 --reconfigure nginx'
    if [[ -e $backup || -L $backup ]]; then
        [[ -f $backup && ! -L $backup && $(stat -c '%u:%a:%h' "$backup") == 0:600:1 &&
           $(sha256sum "$backup" | awk '{print $1}') == "$legacy" ]] || die "旧版备份异常 $backup"
    fi
    [[ $mode == install ]] || return 0
    audit nginx_rotation_upgrade start
    if [[ ! -e $backup ]]; then
        install -o root -g root -m 0600 "$dst" "$backup"
        audit nginx_rotation_backup ok
    fi
    tmp=$(mktemp "$dst.XXXXXXXX")
    if nginx_rotation_script > "$tmp" && bash -n "$tmp" && chmod 0755 "$tmp" && mv -fT -- "$tmp" "$dst"; then
        audit nginx_rotation_upgrade ok
    else
        unlink "$tmp" || audit temp_cleanup error
        die '日志切割脚本升级失败，保留原脚本'
    fi
}

nginx_rotation_files() {
    local mode=$1 kind dst perm tmp
    for kind in script service timer; do
        if [[ $kind == script ]]; then
            dst=/usr/local/sbin/omp-nginx-rotate
            perm=755
        else
            dst=/etc/systemd/system/omp-nginx-rotate.$kind
            perm=644
        fi
        check_parent "${dst%/*}"
        if [[ -e $dst || -L $dst ]]; then
            [[ -f $dst && ! -L $dst && $(stat -c '%u:%a:%h' "$dst") == "0:$perm:1" ]] ||
                die "日志切割文件路径或权限异常 $dst"
            if [[ $(<"$dst") != "$(nginx_rotation_"$kind")" ]]; then
                [[ $kind == script ]] || die "日志切割单元已更改，保留原文件 $dst"
                nginx_rotation_upgrade "$mode" "$dst"
            fi
        elif [[ $mode == install ]]; then
            tmp=$WORK/omp-nginx-rotate.$kind
            "nginx_rotation_$kind" > "$tmp"
            install -o root -g root -m "$perm" "$tmp" "$dst"
        elif [[ $mode == check ]]; then
            die "缺少日志切割文件 $dst"
        fi
    done
}

nginx_rotation_check() {
    nginx_rotation_files check
    systemctl is-enabled --quiet omp-nginx-rotate.timer &&
        systemctl is-active --quiet omp-nginx-rotate.timer || die '日志切割定时器未启用或未运行'
    if systemctl is-failed --quiet omp-nginx-rotate.service; then
        die '日志切割失败，请检查 journalctl -u omp-nginx-rotate.service'
    fi
}

nginx_rotation_install() {
    local unit path
    for unit in omp-nginx-rotate.service omp-nginx-rotate.timer; do
        fresh_paths "/etc/systemd/system/$unit.d"
        for path in /usr/lib/systemd/system /usr/local/lib/systemd/system /run/systemd/system; do
            fresh_paths "$path/$unit" "$path/$unit.d"
        done
    done
    nginx_rotation_files preflight
    audit nginx_rotation start
    if [[ ! -d /usr/local/sbin ]]; then install -d -m 0755 /usr/local/sbin; fi
    nginx_rotation_files install
    enable_services omp-nginx-rotate.timer
    nginx_rotation_check
    audit nginx_rotation ok
}

nginx_render() {
    nginx_validate
    printf '# %s/conf/nginx.conf\n' "$NGX_HOME"
    nginx_main_conf
    printf '\n# nginx.service\n'
    nginx_service
    printf '\n# 导出完整虚拟主机配置请使用 --export-nginx /新的绝对路径\n'
}

nginx_ready() {
    systemctl is-active --quiet nginx.service && listening 80 || return 1
    if grep -q '443 ssl' "$NGX_HOME/conf/snippets/entry.conf"; then listening 443 || return 1; fi
}

nginx_config_test() {
    # nginx -t 也会尝试 bind 80/443，沿用服务的低权限账号与低端口能力。
    systemd-run --quiet --wait --collect --pipe -p User=nginx -p Group=nginx \
        -p AmbientCapabilities=CAP_NET_BIND_SERVICE -p CapabilityBoundingSet=CAP_NET_BIND_SERVICE \
        -p NoNewPrivileges=yes -p LimitNOFILE=200000 -p UMask=0027 \
        -- "$NGX_HOME/sbin/nginx" -t -q || die 'Nginx 配置、文件权限或端口检查失败'
}

nginx_service_check() {
    local version
    version=$("$NGX_HOME/sbin/nginx" -v 2>&1)
    [[ $version == "nginx version: nginx/$NGX_VERSION" ]] || die 'Nginx 版本不符'
    nginx_config_test
    nginx_ready || die 'nginx.service 或监听端口未就绪'
    local site
    for site in admin agent h5; do
        if ! runuser -u nginx -- test -r "$NGX_HOME/data/prod-$site-web/dist/index.html"; then
            printf '[待发布] %s/data/prod-%s-web/dist/index.html\n' "$NGX_HOME" "$site"
        fi
    done
}

nginx_check() {
    nginx_service_check
    nginx_command_check
    nginx_rotation_check
}

nginx_install() {
    local unit=/etc/systemd/system/nginx.service src="$WORK/nginx-$NGX_VERSION" jobs temp
    nginx_validate
    command -v systemd-run >/dev/null || die '请安装 systemd-run'
    if managed nginx; then
        nginx_service_check
        nginx_command_install
        nginx_rotation_install
        printf '%s\n' '保留现有站点配置。若要升级旧版 WebView 缓存规则，请使用 --update-web-cache。'
        audit nginx_existing skip
        return 0
    fi
    fresh_paths "$NGX_HOME" "$unit" /usr/lib/systemd/system/nginx.service /etc/systemd/system/nginx.service.d
    if command -v nginx >/dev/null || systemctl cat nginx.service >/dev/null 2>&1; then
        die '检测到已有 Nginx，不覆盖'
    fi
    ensure_free_ports 80
    if [[ $IP_MODE == cdn ]]; then
        ensure_free_ports 443
        [[ -s /etc/pki/tls/certs/omp-origin.crt && -s /etc/pki/tls/private/omp-origin.key ]] ||
            die 'CDN 模式须预置 HTTPS 回源证书与私钥'
    fi
    install_packages gcc make pcre2-devel openssl-devel zlib-devel ca-certificates tar gzip
    service_user nginx "$NGX_HOME"
    if [[ $IP_MODE == cdn ]]; then
        runuser -u nginx -- test -r /etc/pki/tls/private/omp-origin.key ||
            die '需授予 nginx 账号读取专用回源私钥的权限，不可全局可读'
    fi
    audit nginx_source start
    fetch "https://nginx.org/download/nginx-$NGX_VERSION.tar.gz" "$WORK/nginx.tgz"
    printf '%s  %s\n' "$NGX_SHA256" "$WORK/nginx.tgz" | sha256sum -c - || die 'Nginx 官方源码校验失败'
    tar --no-same-owner -xzf "$WORK/nginx.tgz" -C "$WORK"
    jobs=$(nproc)
    if (( jobs > 4 )); then jobs=4; fi
    audit nginx_build start
    (
        cd "$src"
        ./configure --prefix="$NGX_HOME" --user=nginx --group=nginx \
            --with-http_realip_module --with-http_ssl_module --with-http_v2_module \
            --with-stream --with-stream_ssl_module --with-cc-opt='-O2 -fstack-protector-strong' \
            --with-ld-opt='-Wl,-z,relro,-z,now' > "$WORK/configure.log" 2>&1 ||
            { tail -40 "$WORK/configure.log" >&2; exit 1; }
        make -j"$jobs" > "$WORK/make.log" 2>&1 || { tail -40 "$WORK/make.log" >&2; exit 1; }
    )
    nginx_write_conf "$WORK/conf"
    # 只有日志和临时目录可由运行用户写入，配置、页面、二进制文件归 root。
    install -d -m 0755 "$NGX_HOME"/{sbin,data} "$NGX_HOME"/data/prod-{admin,agent,h5}-web/dist
    install -m 0755 "$src/objs/nginx" "$NGX_HOME/sbin/nginx"
    cp -R -- "$WORK/conf" "$NGX_HOME/conf"
    find "$NGX_HOME/conf" -type d -exec chmod 0755 {} +
    find "$NGX_HOME/conf" -type f -exec chmod 0640 {} +
    find "$NGX_HOME/conf" -type f -exec chgrp nginx {} +
    for temp in logs tio_{client_body,proxy,fastcgi,scgi,uwsgi}_temp; do
        install -d -m 0750 -o nginx -g nginx "$NGX_HOME/$temp"
    done
    nginx_config_test
    nginx_service > "$WORK/nginx.service"
    install -m 0644 "$WORK/nginx.service" "$unit"
    enable_services nginx.service
    wait_ready 10 nginx_ready
    nginx_service_check
    nginx_command_install
    nginx_rotation_install
}

# MySQL 8.4 LTS。仅新库或显式 --reconfigure 才调整管理员的 Host，保留原密码和授权。
mysql_validate_secret() {
    [[ ${MYSQL_ROOT_PASSWORD-} =~ ^[[:graph:]]{12,128}$ &&
       $MYSQL_ROOT_PASSWORD =~ [A-Z] && $MYSQL_ROOT_PASSWORD =~ [a-z] &&
       $MYSQL_ROOT_PASSWORD =~ [0-9] ]] ||
        die 'MYSQL_ROOT_PASSWORD 需要 12 至 128 位可见 ASCII 字符，含大小写字母和数字，符号可选，不含空格'
}

mysql_render() {
    local mysql_pool=${1:-1024} mysql_listen=$MYSQL_BIND
    [[ $MYSQL_PORT =~ ^[1-9][0-9]{0,4}$ ]] && (( MYSQL_PORT <= 65535 )) || die 'MYSQL_PORT 不合法'
    [[ $mysql_pool =~ ^[1-9][0-9]*$ ]] || die 'MySQL 缓冲池大小不合法'
    # MySQL 的通配地址必须单独使用。指定内网 IP 时仍保留本机连接。
    if [[ $MYSQL_BIND != 0.0.0.0 && $MYSQL_BIND != 127.0.0.1 ]]; then
        mysql_listen="127.0.0.1,$MYSQL_BIND"
    fi
    cat <<MYCNF
[client]
port=$MYSQL_PORT
socket=/data/mysql-run/mysql.sock
default-character-set=utf8mb4

[mysqld]
user=mysql
port=$MYSQL_PORT
bind-address=$mysql_listen
mysqlx=OFF
require_secure_transport=ON
datadir=/data/datafile
socket=/data/mysql-run/mysql.sock
pid-file=/data/mysql-run/mysqld.pid
log-error=/data/log/mysqld.log
tmpdir=/data/tmp
skip-name-resolve
lower_case_table_names=1
default_time_zone=+08:00
character_set_server=utf8mb4
collation_server=utf8mb4_unicode_ci
server_id=3306
max_connections=500
max_connect_errors=10000
back_log=1024
open_files_limit=65535
table_open_cache=4096
thread_cache_size=64
sql_mode=STRICT_TRANS_TABLES,NO_ZERO_IN_DATE,NO_ZERO_DATE,ERROR_FOR_DIVISION_BY_ZERO,NO_ENGINE_SUBSTITUTION
default_storage_engine=InnoDB
innodb_buffer_pool_size=${mysql_pool}M
innodb_redo_log_capacity=1G
innodb_log_buffer_size=64M
innodb_flush_log_at_trx_commit=1
innodb_flush_method=O_DIRECT
innodb_file_per_table=1
innodb_lock_wait_timeout=50
innodb_rollback_on_timeout=1
max_allowed_packet=256M
log_bin=/data/log/mysql-bin
binlog_expire_logs_seconds=604800
sync_binlog=1
slow_query_log=1
slow_query_log_file=/data/log/slow.log
long_query_time=1
performance_schema=ON
local_infile=0
MYCNF
}

# 口令仅通过临时私有客户端文件传入，不放在命令行、审计记录或系统环境中。
mysql_client_file() {
    local mysql_value=$1
    mysql_value=${mysql_value//\\/\\\\}
    mysql_value=${mysql_value//\"/\\\"}
    (umask 077; printf '[client]\npassword="%s"\n' "$mysql_value" > "$WORK/mysql-client.cnf")
}

mysql_socket_client() {
    /usr/bin/mysql --defaults-file="$WORK/mysql-client.cnf" --no-login-paths \
        --protocol=SOCKET --socket=/data/mysql-run/mysql.sock --user=root --connect-timeout=5 \
        --batch --skip-column-names --binary-mode --default-character-set=utf8mb4 "$@"
}

mysql_ready() {
    local mysql_result
    systemctl is-active --quiet mysqld.service || return 1
    [[ $MYSQL_ROOT_HOST == '%' || $MYSQL_ROOT_HOST == localhost ]] || return 1
    mysql_result=$(mysql_socket_client --execute="SELECT CURRENT_USER()='root@$MYSQL_ROOT_HOST'
        AND VERSION() LIKE '8.4.%' AND @@port=$MYSQL_PORT
        AND @@datadir='/data/datafile/' AND @@require_secure_transport=1" 2>/dev/null) || return 1
    [[ $mysql_result == 1 ]]
}

mysql_check() {
    mysql_validate_secret
    [[ $MYSQL_PORT =~ ^[1-9][0-9]{0,4}$ ]] && (( MYSQL_PORT <= 65535 )) || die 'MYSQL_PORT 不合法'
    mysql_client_file "$MYSQL_ROOT_PASSWORD"
    mysql_ready || die "MySQL 本机 socket 认证、root@$MYSQL_ROOT_HOST、版本、端口、数据路径或 TLS 检查失败。旧版受管库可用 --reconfigure mysql"
}

# 只处理当前脚本管理的单一 root，避免账号冲突、匿名账号遮蔽或产生孤立的 DEFINER。
mysql_preflight_host() {
    local current refs
    [[ $MYSQL_ROOT_HOST == '%' || $MYSQL_ROOT_HOST == localhost ]] || die 'MySQL 管理员来源不合法'
    [[ $MYSQL_PORT =~ ^[1-9][0-9]{0,4}$ ]] && (( MYSQL_PORT <= 65535 )) || die 'MySQL 端口不合法'
    mysql_client_file "$MYSQL_ROOT_PASSWORD"
    current=$(mysql_socket_client --execute="SELECT CURRENT_USER()
        WHERE VERSION() LIKE '8.4.%' AND @@port=$MYSQL_PORT AND @@datadir='/data/datafile/'
        AND @@require_secure_transport=1 AND @@global.partial_revokes=0
        AND (SELECT COUNT(*) FROM mysql.user WHERE User IN ('root',''))=1
        AND EXISTS (SELECT 1 FROM mysql.user WHERE User='root'
          AND plugin='caching_sha2_password' AND authentication_string <> '' AND account_locked='N')" 2>/dev/null) ||
        die '本机 MySQL 登录或预检失败，请填写当前 root 密码并核对 socket'
    case $current in
        root@localhost) MYSQL_CURRENT_HOST=localhost ;;
        'root@%') MYSQL_CURRENT_HOST='%' ;;
        *) die '发现账号冲突、认证方式、版本、数据目录、端口或安全配置不匹配，未改账号' ;;
    esac
    if [[ $MYSQL_CURRENT_HOST == "$MYSQL_ROOT_HOST" ]]; then return 0; fi
    refs=$(mysql_socket_client --execute="SELECT
        EXISTS(SELECT 1 FROM information_schema.VIEWS WHERE DEFINER=CURRENT_USER()) OR
        EXISTS(SELECT 1 FROM information_schema.ROUTINES WHERE DEFINER=CURRENT_USER()) OR
        EXISTS(SELECT 1 FROM information_schema.TRIGGERS WHERE DEFINER=CURRENT_USER()) OR
        EXISTS(SELECT 1 FROM information_schema.EVENTS WHERE DEFINER=CURRENT_USER())" 2>/dev/null) ||
        die '无法核对数据库对象的 DEFINER，未改账号'
    [[ $refs == 0 ]] || die "存在以 root@$MYSQL_CURRENT_HOST 为 DEFINER 的数据库对象，需先迁移这些对象的定义者"
}

mysql_reconfigure() {
    mysql_preflight_host
    if [[ $MYSQL_CURRENT_HOST != "$MYSQL_ROOT_HOST" ]]; then
        if [[ $MYSQL_ROOT_HOST == '%' ]]; then
            printf '%s\n' '[警告] root@% 可从任意可达地址认证，请只向可信主机开放 MySQL 端口。' >&2
            audit mysql_root_remote start
            mysql_socket_client --execute="RENAME USER 'root'@'localhost' TO 'root'@'%'" ||
                die 'MySQL 管理员 Host 变更失败，未新建或删除任何账号'
        else
            audit mysql_root_local start
            mysql_socket_client --execute="RENAME USER 'root'@'%' TO 'root'@'localhost'" ||
                die 'MySQL 管理员 Host 恢复失败'
        fi
    fi
    # 另建 socket 会话，确保账号修改后仍可认证。
    mysql_check
    audit mysql_root_verified ok
}

# 只在本次 dnf 事务启用 Oracle EL9 x86_64 的 8.4 仓库，验证密钥指纹及 RPM 签名。
mysql_install_rpm() {
    local mysql_key="$WORK/mysql-2025.asc" mysql_signer
    if ! command -v gpg >/dev/null; then install_packages gnupg2; fi
    fetch https://repo.mysql.com/RPM-GPG-KEY-mysql-2025 "$mysql_key"
    mysql_signer=$(gpg --batch --no-options --homedir "$WORK" --with-colons --show-keys "$mysql_key" |
        awk -F: '$1=="pub"{p=1} $1=="fpr" && p{print $10; p=0}')
    [[ $mysql_signer == BCA43417C3B485DD128EC6D4B7B3B788A8D3785C ]] || die 'Oracle MySQL RPM 签名密钥指纹不符'
    dnf -qy --repofrompath='deploy-mysql84,https://repo.mysql.com/yum/mysql-8.4-community/el/9/x86_64/' \
        --setopt=deploy-mysql84.gpgcheck=1 --setopt="deploy-mysql84.gpgkey=file://$mysql_key" \
        --setopt=deploy-mysql84.sslverify=1 --setopt='deploy-mysql84.includepkgs=mysql-community-*' \
        install 'mysql-community-server-8.4.*' 'mysql-community-client-8.4.*' >/dev/null ||
        die 'MySQL RPM 安装失败，请检查仓库签名、EL9 依赖及 /var/log/dnf.log'
    [[ $(rpm -q --qf '%{VERSION}' mysql-community-server) == 8.4.* ]] || die 'MySQL 服务端版本不符'
}

# 首次登录只能修改本机 root 的过期口令。SQL 字符串与客户端配置的转义规则不同。
mysql_set_initial_password() {
    local mysql_pass
    mysql_pass=${MYSQL_ROOT_PASSWORD//\\/\\\\}
    mysql_pass=${mysql_pass//\'/\'\'}
    if ! printf "ALTER USER 'root'@'localhost' IDENTIFIED BY '%s';\n" "$mysql_pass" |
        mysql_socket_client --connect-expired-password >/dev/null 2>"$WORK/mysql-init.err"; then
        # 日志只报告错误类别，不回显 SQL、临时密码或客户端原始输出。
        if grep -Eq '^ERROR 1819([[:space:]]|$)' "$WORK/mysql-init.err"; then
            die 'MySQL 服务器密码策略拒绝初始密码（1819），请按服务器策略设置密码。数据已初始化，请勿删除数据目录或重复初始化'
        fi
        die '本机 root 初始口令设置失败，保留现有数据，请检查本地日志'
    fi
}

mysql_install() {
    local mysql_pool mysql_temp
    mysql_validate_secret
    if managed mysql; then
        mysql_check
        audit mysql_existing skip
        return 0
    fi

    [[ $MYSQL_PORT =~ ^[1-9][0-9]{0,4}$ ]] && (( MYSQL_PORT <= 65535 )) || die 'MYSQL_PORT 不合法'
    ensure_free_ports "$MYSQL_PORT"
    if [[ $MYSQL_BIND == 0.0.0.0 ]]; then
        printf '[提示] MySQL 将监听 0.0.0.0:%s，请仅向应用服务器放行该端口。\n' "$MYSQL_PORT" >&2
        audit mysql_bind_all_ipv4 start
    fi
    fresh_paths /data/datafile /data/log /data/tmp /data/backup /data/mysql-run /data/mysql.sock \
        /var/lib/mysql /etc/my.cnf /usr/sbin/mysqld /etc/systemd/system/mysqld.service \
        /etc/systemd/system/mysqld.service.d /usr/lib/systemd/system/mysqld.service
    if systemctl is-active --quiet mariadb.service || systemctl is-active --quiet mysqld.service; then
        die '发现正在运行的数据库，保留现有服务'
    fi
    ensure_data
    mysql_pool=$(cache_mb 5 10240)
    mysql_render "$mysql_pool" > "$WORK/mysql-server.cnf"
    audit mysql_packages start
    mysql_install_rpm
    [[ ! -L /etc/my.cnf && $(id -u mysql) != 0 ]] || die 'MySQL 软件包配置路径或服务用户异常'
    install -o root -g root -m 0644 "$WORK/mysql-server.cnf" /etc/my.cnf
    install -d -o mysql -g mysql -m 0750 /data/{datafile,log,tmp,backup,mysql-run}
    install -o mysql -g mysql -m 0640 /dev/null /data/log/mysqld.log
    ln -sT /data/mysql-run/mysql.sock /data/mysql.sock

    # 路径未挂载时禁止自动生成空数据目录。
    install -d -m 0755 /etc/systemd/system/mysqld.service.d
    cat > /etc/systemd/system/mysqld.service.d/20-data.conf <<'MYSQL_UNIT'
[Unit]
RequiresMountsFor=/data/datafile
ConditionPathIsDirectory=/data/datafile/mysql
[Service]
User=mysql
Group=mysql
Environment=NO_INIT=true
LimitNOFILE=65535
UMask=0027
MYSQL_UNIT
    /usr/sbin/mysqld --defaults-file=/etc/my.cnf --validate-config || die 'MySQL 配置校验失败'
    audit mysql_initialize start
    /usr/sbin/mysqld --defaults-file=/etc/my.cnf --initialize --user=mysql >/dev/null 2>&1 ||
        die '新库初始化失败，请在本机查看 /data/log/mysqld.log，切勿外发临时口令'
    mysql_temp=$(awk '/A temporary password is generated for root@localhost: /{p=$NF} END{print p}' /data/log/mysqld.log)
    [[ -n $mysql_temp ]] || die '未找到首次初始化口令，保留数据目录并停止'
    mysql_client_file "$mysql_temp"
    unset mysql_temp
    enable_services mysqld.service
    mysql_set_initial_password
    mysql_reconfigure
    audit mysql_initialized ok
}

# Elasticsearch + Kibana 7.14.0 单机。认证关闭时务必先用安全组限制来源。
es_bind_address() {
    case ${ES_EXPOSE:-1} in
        0) printf '127.0.0.1\n' ;;
        1) printf '0.0.0.0\n' ;;
        *) die 'ES_EXPOSE 仅允许 0 或 1' ;;
    esac
}

es_server_yaml() {
    local host
    host=$(es_bind_address) || return 1
    cat <<YAML
cluster.name: my-application
node.name: node-1
node.attr.rack: r1
path.data: /data/elasticsearch/lib/elasticsearch
path.logs: /data/elasticsearch/log/elasticsearch
bootstrap.memory_lock: true
discovery.type: single-node
network.host: "$host"
http.port: 9200
transport.host: "$host"
transport.port: 9300
xpack.security.enabled: false
YAML
    if [[ ${ES_CORS:-0} == 1 ]]; then
        cat <<'YAML'
http.cors.enabled: true
http.cors.allow-origin: "*"
http.cors.allow-headers: Authorization,X-Requested-With,Content-Type,Content-Length
YAML
    else
        printf '%s\n' 'http.cors.enabled: false'
    fi
    # RPM 通常设为 262144。受限主机上直接关闭 mmap，不主动调整外部内核配置。
    if [[ -r /proc/sys/vm/max_map_count ]] && (( $(< /proc/sys/vm/max_map_count) < 262144 )); then
        printf '%s\n' 'node.store.allow_mmap: false'
    fi
}

es_jvm_options() {
    # 堆参数只写主文件。覆盖文件保持 IPv4 栈和历史版本兼容项。
    printf '%s\n' -Djava.net.preferIPv4Stack=true -Dlog4j2.formatMsgNoLookups=true
}

es_preflight() {
    local total
    total=$(awk '/^MemTotal:/ {print $2}' /proc/meminfo)
    [[ $total =~ ^[0-9]+$ ]] && (( total > 4194304 )) || die 'ES 的 4 GiB 固定堆需要更多物理内存，请先扩容'
    if (( total < 8388608 )); then
        printf '%s\n' '[警告] 4 GiB 已超过可见物理内存一半，请为 ES、系统和其他服务预留足够内存。' >&2
    fi
    if [[ $(es_bind_address) == 0.0.0.0 ]]; then
        printf '%s\n' '[警告] 当前单机模板关闭认证，9200、9300、5601 将监听所有 IPv4 接口。安全组仅允许必要来源，9300 单机无需对外放行。' >&2
        audit es_public_bind start
    fi
}

es_kibana_yaml() {
    local host
    host=$(es_bind_address) || return 1
    cat <<YAML
server.port: 5601
server.host: "$host"
elasticsearch.hosts: ["http://127.0.0.1:9200"]
xpack.security.enabled: false
YAML
}

es_render() {
    printf '%s\n' '# /etc/elasticsearch/elasticsearch.yml'
    es_server_yaml || return 1
    printf '%s\n' '---' '# /etc/kibana/kibana.yml'
    es_kibana_yaml
    printf '%s\n' '---' '# /etc/elasticsearch/jvm.options（仅列出堆参数）' -Xms4g -Xmx4g
    printf '%s\n' '---' '# /etc/elasticsearch/jvm.options.d/al2023.options'
    es_jvm_options
}

# 官方 SHA512 摘要和签名双重验证。使用临时 RPM 数据库，避免永久信任新密钥。
es_fetch_rpms() {
    local db="$WORK/elastic-rpmdb" key="$WORK/elastic.asc" pkg rpm_file digest signature
    audit es_download start
    fetch 'https://artifacts.elastic.co/GPG-KEY-elasticsearch' "$key"
    printf '%s  %s\n' db52809c5f6b27f9c2bed45cb43e398c659275f3d35305653c6750a0db90f5eb "$key" |
        sha256sum -c - || die 'Elastic 签名公钥摘要不符'
    install -d -m 0700 "$db"
    rpm --dbpath "$db" --initdb
    rpmkeys --dbpath "$db" --import "$key"
    for pkg in elasticsearch kibana; do
        case $pkg in
            elasticsearch) digest=c650114c509629c9fee6605e9aa616c4075f611ac5baa6e5d0f3076760062031461b5eeb58d7740327f8bec26e942be9ad4998581151c257f08d3a795d123999 ;;
            kibana) digest=89e5a013b1c39f13931ba131ac2b372ccae2dd6baf0686944821058af69d63211df29158664688c2f9b055081d047e3fe633aeab29c64f5dbd31d7aac1618d23 ;;
        esac
        rpm_file="$WORK/$pkg-7.14.0-x86_64.rpm"
        fetch "https://artifacts.elastic.co/downloads/$pkg/$pkg-7.14.0-x86_64.rpm" "$rpm_file"
        printf '%s  %s\n' "$digest" "$rpm_file" | sha512sum -c - || die "$pkg SHA512 不符"
        signature=$(LC_ALL=C rpmkeys --dbpath "$db" --checksig --verbose "$rpm_file") || die "$pkg RPM 签名无效"
        grep -Eqi 'Signature, key ID [[:xdigit:]]*d88e42b4: OK' <<<"$signature" || die "$pkg 非预期签名"
        [[ $(rpm --dbpath "$db" -qp --qf '%{NAME}-%{VERSION}-%{RELEASE}.%{ARCH}' "$rpm_file") == "$pkg-7.14.0-1.x86_64" ]] ||
            die "$pkg 版本或架构不符"
    done
    audit es_verified ok
}

es_node_ready() {
    local requests=(curl -q --noproxy '*' -fs --connect-timeout 2 --max-time 5)
    "${requests[@]}" http://127.0.0.1:9200/_cluster/health |
        jq -e '(.status == "green" or .status == "yellow") and .number_of_nodes == 1' >/dev/null &&
    "${requests[@]}" 'http://127.0.0.1:9200/_nodes/_local/process?filter_path=nodes.*.process.mlockall,nodes.*.version' |
        jq -e '[.nodes[] | (.process.mlockall == true and .version == "7.14.0")] == [true]' >/dev/null
}

es_ui_ready() {
    curl -q --noproxy '*' -fs --connect-timeout 2 --max-time 5 http://127.0.0.1:5601/api/status |
        jq -e '.version.number == "7.14.0" and (.status.overall.state == "green" or .status.overall.level == "available")' >/dev/null
}

es_listening() {
    local host port
    host=$(es_bind_address) || return 1
    for port; do
        ss -H -4 -lnt "sport = :$port" |
            awk -v h="$host" -v p="$port" '$4 == h ":" p || (h=="0.0.0.0" && $4 == "*:" p) {ok=1} END {exit !ok}' || return 1
    done
}

es_node_matches() {
    systemctl is-active --quiet elasticsearch.service && es_listening 9200 9300 && es_node_ready &&
        curl -q --noproxy '*' -fs --connect-timeout 2 --max-time 5 \
            'http://127.0.0.1:9200/_nodes/_local/jvm?filter_path=nodes.*.jvm.mem' |
        jq -e '[.nodes[].jvm.mem | (.heap_init_in_bytes == 4294967296 and .heap_max_in_bytes == 4294967296)] == [true]' >/dev/null
}

es_ui_matches() {
    systemctl is-active --quiet kibana.service && es_listening 5601 && es_ui_ready
}

es_check() {
    es_node_matches || die '请核对 ES 9200/9300、4 GiB 堆、内存锁、单节点状态及版本。旧配置需用 --reconfigure es 更新'
    es_ui_matches || die '请核对 Kibana 7.14.0 的 5601 监听地址、运行状态及 journalctl -u kibana'
}

# 只替换旧版受管模板中的独立键，不重新生成整份文件。保留注释、CORS、目录及其他业务配置。
es_stage_config() {
    python3 -I - "$1" "$2" <<'PY'
import re
import sys
from pathlib import Path

path = Path(sys.argv[1])
host = sys.argv[2]
if host not in ("127.0.0.1", "0.0.0.0"):
    raise SystemExit("监听地址不合法")
text = path.read_text(encoding="utf-8")
if path.name == "jvm.options":
    # 保留发行版注释及其他选项。先删除启用的堆参数，防止重复或二次执行叠加。
    text = re.sub(r"(?m)^(?:[0-9-]+:)?-Xm[sx].*\n?", "", text)
    text = "-Xms4g\n-Xmx4g\n" + text
elif path.name == "al2023.options":
    flags = r"(?m)^(?:[0-9-]+:)?(?:-Xm[sx]|-Djava\.net\.preferIPv4Stack=).*"
    for other in path.parent.glob("*.options"):
        if other == path:
            continue
        if other.is_symlink() or not other.is_file() or re.search(flags, other.read_text(encoding="utf-8")):
            raise SystemExit(f"请先处理冲突的 JVM 选项或异常路径 {other}")
    text = re.sub(flags + r"\n?", "", text)
    text = "-Djava.net.preferIPv4Stack=true\n" + text
else:
    keys = ["server.host"] if path.name == "kibana.yml" else ["network.host", "transport.host"]
    if path.name == "elasticsearch.yml":
        if re.search(r"(?m)^(?:http|network|transport)\.bind_host\s*:", text):
            raise SystemExit("检测到自定义 bind_host，请先核对监听范围")
        if re.search(r"(?m)^http\.host\s*:", text):
            keys.append("http.host")
    for key in keys:
        pattern = rf"(?m)^({re.escape(key)}[ \t]*:[ \t]*)[^\s#]+(?=[ \t]*(?:#.*)?$)"
        text, count = re.subn(pattern, lambda m: m[1] + '"' + host + '"', text)
        if count != 1:
            raise SystemExit(f"{key} 缺失、重复或不是受管的单行配置，保留原文件")
sys.stdout.write(text)
PY
}

# 在子 shell 中等待服务，超时后由调用方恢复变更前的文件。
es_restart_check() (
    if (( $1 )); then systemctl restart elasticsearch.service || exit 1; fi
    wait_ready 60 "$3"
    if (( $2 )); then systemctl restart kibana.service || exit 1; fi
    wait_ready 90 "$4"
)

es_reconfigure() {
    local path host node=0 ui=0 failed=0 restored=1
    local -a changed=()
    managed es || die '仅允许调整已受管的 ES 和 Kibana'
    host=$(es_bind_address) || die 'ES 监听地址配置错误'
    es_preflight
    systemctl is-active --quiet elasticsearch.service && systemctl is-active --quiet kibana.service &&
        es_node_ready && es_ui_ready || die '修改前 ES 或 Kibana 未就绪，未修改配置'
    for path in /etc/elasticsearch/elasticsearch.yml /etc/elasticsearch/jvm.options /etc/elasticsearch/jvm.options.d/al2023.options /etc/kibana/kibana.yml; do
        config_target "$path"
        es_stage_config "$path" "$host" > "$WORK/${path##*/}" || die "无法生成新配置 $path"
        if cmp -s "$path" "$WORK/${path##*/}"; then continue; else
            [[ $? == 1 ]] || die "配置对比失败 $path"
        fi
        changed+=("$path")
        if [[ $path == /etc/kibana/* ]]; then ui=1; else node=1; fi
    done
    if (( ! node && ! ui )); then
        es_check
        audit es_unchanged skip
        return 0
    fi
    for path in "${changed[@]}"; do backup_config "$path"; done
    audit es_apply start
    for path in "${changed[@]}"; do
        if ! replace_config "$path"; then failed=1; break; fi
    done
    if (( ! failed )) && es_restart_check "$node" "$ui" es_node_matches es_ui_matches; then
        audit es_apply ok
        return 0
    fi
    audit es_rollback start
    for path in "${changed[@]}"; do restore_config "$path" || restored=0; done
    if (( restored )) && es_restart_check "$node" "$ui" es_node_ready es_ui_ready; then
        audit es_rollback ok
        die 'ES 更新失败，已恢复原配置及服务'
    fi
    audit es_rollback error
    die "ES 更新或回滚未通过检查，请立即核对日志及备份 $BACKUP_DIR"
}

es_install() {
    local drop=/etc/systemd/system/elasticsearch.service.d
    if managed es; then
        es_check
        audit es_existing skip
        return 0
    fi
    es_preflight
    ensure_data
    ensure_free_ports 9200 9300 5601
    fresh_paths /data/elasticsearch /etc/{elasticsearch,kibana} /etc/sysconfig/{elasticsearch,kibana} \
        /usr/share/{elasticsearch,kibana} /var/{lib,log}/{elasticsearch,kibana} \
        /etc/systemd/system/{elasticsearch,kibana}.service{,.d} /usr/lib/systemd/system/{elasticsearch,kibana}.service
    if rpm -q elasticsearch >/dev/null || rpm -q kibana >/dev/null; then die '检测到已有 Elastic RPM，拒绝覆盖'; fi
    install_packages jq
    es_fetch_rpms
    # ES 7.14.0 官方 RPM 自带 sysctl.d/ 配置和 postinst，可能重载 systemd-sysctl。
    audit es_rpm_install start
    env -u JAVA_HOME -u ES_JAVA_HOME -u JAVA_TOOL_OPTIONS -u JDK_JAVA_OPTIONS -u _JAVA_OPTIONS \
        dnf -qy install "$WORK/elasticsearch-7.14.0-x86_64.rpm" "$WORK/kibana-7.14.0-x86_64.rpm"
    [[ $(id -u elasticsearch) =~ ^[1-9][0-9]*$ && $(id -u kibana) =~ ^[1-9][0-9]*$ ]] ||
        die 'Elastic RPM 服务账号无效'
    audit es_configure start
    install -d -m 0750 -o root -g elasticsearch /data/elasticsearch{,/lib,/log}
    install -d -m 0750 -o elasticsearch -g elasticsearch /data/elasticsearch/{lib,log}/elasticsearch
    # 只替换本次全新 RPM 的默认文件，保留安装包提供的原配置供对照。
    local pkg conf
    for pkg in elasticsearch kibana; do
        conf="/etc/$pkg/$pkg.yml"
        [[ -f $conf && ! -L $conf ]] || die "$pkg 配置路径异常"
        cp -p -- "$conf" "$STATE/$pkg.yml.rpm-default"
    done
    es_server_yaml > "$WORK/elasticsearch.yml"
    es_kibana_yaml > "$WORK/kibana.yml"
    install -m 0640 -o root -g elasticsearch "$WORK/elasticsearch.yml" /etc/elasticsearch/elasticsearch.yml
    install -m 0640 -o root -g kibana "$WORK/kibana.yml" /etc/kibana/kibana.yml
    [[ -f /etc/elasticsearch/jvm.options && ! -L /etc/elasticsearch/jvm.options ]] || die 'ES RPM 缺少 jvm.options'
    cp -p -- /etc/elasticsearch/jvm.options "$STATE/jvm.options.rpm-default"
    es_stage_config /etc/elasticsearch/jvm.options "$host" > "$WORK/jvm.options"
    install -m 0640 -o root -g elasticsearch "$WORK/jvm.options" /etc/elasticsearch/jvm.options
    es_jvm_options > "$WORK/heap.options"
    install -m 0640 -o root -g elasticsearch "$WORK/heap.options" /etc/elasticsearch/jvm.options.d/al2023.options
    install -d -m 0755 "$drop"
    cat > "$drop/al2023.conf" <<'UNIT'
[Unit]
RequiresMountsFor=/data/elasticsearch
[Service]
User=elasticsearch
Group=elasticsearch
Environment=ES_JAVA_HOME=/usr/share/elasticsearch/jdk
LimitMEMLOCK=infinity
TimeoutStartSec=240
UNIT
    # 7.14.0 内置 JDK 16.0.1。仅在 cgroup v2 + /proc 缺失 memory 控制器时规避旧 JDK 探测异常。
    if [[ -f /sys/fs/cgroup/cgroup.controllers ]] && ! grep -Eq '^memory[[:space:]]' /proc/cgroups; then
        printf '%s\n' 'Environment=JDK_JAVA_OPTIONS=-XX:-UseContainerSupport' >> "$drop/al2023.conf"
        audit es_cgroup_compat ok
    fi
    enable_services elasticsearch.service
    wait_ready 60 es_node_matches
    enable_services kibana.service
    wait_ready 90 es_ui_matches
    es_check
}


# Redis 7.2.17，延续原包的纯缓存用途。重启不保留缓存内容。
redis_validate_secret() {
    [[ ${REDIS_PASSWORD-} =~ ^[[:graph:]]+$ ]] && (( ${#REDIS_PASSWORD} >= 16 && ${#REDIS_PASSWORD} <= 256 )) ||
        die 'REDIS_PASSWORD 需要 16 至 256 位可见 ASCII 字符，不含空格'
}

# 预览时使用禁用的账号占位，正式安装只写 Redis ACL 口令摘要。
redis_render() {
    local redis_limit=${1:-512} redis_hash=${2:-} redis_listen=$REDIS_BIND
    [[ $redis_limit =~ ^[1-9][0-9]*$ ]] || die 'Redis 缓存大小不合法'
    if [[ $REDIS_BIND != 0.0.0.0 && $REDIS_BIND != 127.0.0.1 ]]; then
        redis_listen="127.0.0.1 $REDIS_BIND"
    fi
    cat <<REDIS_CONF
bind $redis_listen
protected-mode yes
port 6379
daemonize no
logfile ""
dir /usr/local/redis/data
maxclients 100000
tcp-backlog 2048
tcp-keepalive 300
maxmemory ${redis_limit}mb
maxmemory-policy allkeys-lru
save ""
appendonly no
io-threads 4
io-threads-do-reads yes
hz 100
dynamic-hz yes
lazyfree-lazy-eviction yes
lazyfree-lazy-expire yes
lazyfree-lazy-server-del yes
lazyfree-lazy-user-del yes
lua-time-limit 2000
slowlog-log-slower-than 5000
slowlog-max-len 256
REDIS_CONF
    if [[ -z $redis_hash ]]; then
        printf '%s\n' 'user default reset off'
    else
        [[ $redis_hash =~ ^[a-f0-9]{64}$ ]] || die 'Redis ACL 摘要格式异常'
        printf 'user default reset on #%s ~* &* +@all -@admin -@dangerous +info\n' "$redis_hash"
    fi
}

redis_unit() {
    cat <<'REDIS_UNIT'
[Unit]
Description=Redis 7.2 Cache
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=omp-redis
Group=omp-redis
WorkingDirectory=/usr/local/redis/data
ExecStart=/usr/local/redis/bin/redis-server /usr/local/redis/conf/redis.conf
LimitNOFILE=1048576
Restart=on-failure
RestartSec=5
UMask=0077
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=strict
ProtectHome=true
ProtectKernelTunables=true
ProtectKernelModules=true
ProtectControlGroups=true
ReadWritePaths=/usr/local/redis/data

[Install]
WantedBy=multi-user.target
REDIS_UNIT
}

redis_ready() {
    local redis_cli=/usr/local/redis/bin/redis-cli redis_reply
    systemctl is-active --quiet redis.service || return 1
    # 用无认证和认证两次 PING 确保没有意外开放匿名访问。
    redis_reply=$(env -u REDISCLI_AUTH timeout 4 "$redis_cli" --raw -h 127.0.0.1 -p 6379 PING 2>&1) || return 1
    [[ $redis_reply == *NOAUTH* ]] || return 1
    redis_reply=$(REDISCLI_AUTH="$REDIS_PASSWORD" timeout 4 "$redis_cli" --raw -h 127.0.0.1 -p 6379 PING 2>/dev/null) || return 1
    [[ $redis_reply == PONG ]]
}

redis_check() {
    redis_validate_secret
    redis_ready || die 'Redis 认证检查失败，请检查密码、127.0.0.1:6379 和 redis.service'
}

redis_install() {
    local redis_base=/usr/local/redis redis_service=/etc/systemd/system/redis.service
    local redis_name=redis-7.2.17 redis_digest=07c679c013fd82513299733bddf91999bbbc830351ec9ea985a533b09a595d76
    local redis_hash redis_limit redis_tool
    redis_validate_secret
    if managed redis; then
        redis_check
        audit redis_existing skip
        return 0
    fi
    ensure_free_ports 6379
    if [[ $REDIS_BIND == 0.0.0.0 ]]; then
        printf '%s\n' '[提示] Redis 将监听 0.0.0.0:6379，请仅向应用服务器放行该端口。' >&2
        audit redis_bind_all_ipv4 start
    fi
    fresh_paths "$redis_base" "$redis_service" /usr/lib/systemd/system/redis.service \
        /etc/systemd/system/redis.service.d /usr/bin/redis-server /usr/bin/redis-cli /etc/redis /var/lib/redis
    redis_hash=$(printf %s "$REDIS_PASSWORD" | sha256sum | awk '{print $1}')
    redis_limit=$(cache_mb 6 10240)
    (umask 077; redis_render "$redis_limit" "$redis_hash" > "$WORK/redis.conf")
    audit redis_build start
    install_packages gcc make tar gzip openssl-devel
    fetch "https://download.redis.io/releases/$redis_name.tar.gz" "$WORK/redis.tar.gz"
    printf '%s  %s\n' "$redis_digest" "$WORK/redis.tar.gz" | sha256sum -c - ||
        die 'Redis 源码校验失败，请核对 redis-hashes'
    tar --no-same-owner -xzf "$WORK/redis.tar.gz" -C "$WORK"
    make -s -C "$WORK/$redis_name" -j2 BUILD_TLS=yes >/dev/null ||
        die 'Redis 编译失败，请检查 gcc、OpenSSL 开发包和可用内存'
    service_user omp-redis "$redis_base"
    install -d -o root -g root -m 0755 "$redis_base"/{bin,conf}
    install -d -o omp-redis -g omp-redis -m 0750 "$redis_base/data"
    for redis_tool in server cli; do
        install -o root -g root -m 0755 "$WORK/$redis_name/src/redis-$redis_tool" "$redis_base/bin/redis-$redis_tool"
        ln -sT "$redis_base/bin/redis-$redis_tool" "/usr/bin/redis-$redis_tool"
    done
    install -o root -g omp-redis -m 0640 "$WORK/redis.conf" "$redis_base/conf/redis.conf"
    redis_unit > "$WORK/redis.service"
    install -o root -g root -m 0644 "$WORK/redis.service" "$redis_service"
    enable_services redis.service
    wait_ready 10 redis_ready
    audit redis_verified ok
}

# 仅管理 Corretto 17 的专用入口，不写 /etc/profile 或调用 alternatives。
jdk17_render() {
    printf '%s\n' '# java-17-amazon-corretto-devel' 'export JAVA_HOME=/usr/local/java' 'export PATH="$JAVA_HOME/bin:$PATH"'
}

jdk17_home() {
    local binary
    binary=$(rpm -ql java-17-amazon-corretto-devel | awk '/^\/usr\/lib\/jvm\/java-17-amazon-corretto[^/]*\/bin\/javac$/ && !seen++ {print}') || return 1
    [[ -n $binary && -x $binary && -x ${binary%/javac}/java ]] || return 1
    realpath -e -- "${binary%/bin/javac}"
}

jdk17_check() {
    local home output
    home=$(jdk17_home) || return 1
    [[ -L /usr/local/java && $(realpath -e /usr/local/java) == "$home" ]] || return 1
    output=$("$home/bin/java" -version 2>&1) || return 1
    [[ $output == *'version "17.'* && $output == *Corretto* ]] || return 1
    "$home/bin/javac" -version 2>&1 | grep -E '^javac 17\.'
}

jdk17_install() {
    local home
    if jdk17_check 2>/dev/null; then audit jdk17_present skip; return 0; fi
    fresh_paths /usr/local/java
    install_packages java-17-amazon-corretto-devel
    home=$(jdk17_home) || die '无法定位 Corretto 17 开发包的 java 和 javac'
    ln -sT -- "$home" /usr/local/java
    jdk17_check || die 'Corretto 17 校验未通过'
    audit jdk17_ready ok
}

# RocketMQ 5.1.3 单主模式，沿用 Remoting 客户端，不启用 gRPC Proxy。
rocketmq_namesrv_bind() {
    if [[ $MQ_NAMESRV_EXTERNAL == 1 ]]; then printf '%s\n' 0.0.0.0; else printf '%s\n' 127.0.0.1; fi
}

rocketmq_config() {
    case $1 in
        namesrv)
            printf 'bindAddress=%s\nlistenPort=9876\n' "$(rocketmq_namesrv_bind)" ;;
        broker)
            # 5.1.3 从根目录推导 consumequeue、index、checkpoint 和 abort。
            cat <<MQCONF
brokerClusterName=DefaultCluster
brokerName=broker-a
brokerId=0
brokerRole=ASYNC_MASTER
flushDiskType=ASYNC_FLUSH
deleteWhen=04
fileReservedTime=48
bindAddress=$MQ_IP
brokerIP1=$MQ_IP
brokerIP2=$MQ_IP
listenPort=10911
haListenPort=10912
namesrvAddr=127.0.0.1:9876
autoCreateTopicEnable=$MQ_AUTO_CREATE
storePathRootDir=/data/rocketmq/store
storePathCommitLog=/data/rocketmq/store/commitlog
MQCONF
            ;;
        *) die 'RocketMQ 配置类型无效' ;;
    esac
}

# 直接启动官方入口类，使 systemd 跟踪 JVM，避免原脚本固定预分配 4G 和 8G。
rocketmq_unit() {
    local role=$1 heap=$2 entry after=network-online.target ipv4=''
    case $role in
        namesrv) entry=org.apache.rocketmq.namesrv.NamesrvStartup; ipv4='Environment=JAVA_TOOL_OPTIONS=-Djava.net.preferIPv4Stack=true' ;;
        broker) entry=org.apache.rocketmq.broker.BrokerStartup; after+=' rocketmq-namesrv.service' ;;
        *) die 'RocketMQ 服务类型无效' ;;
    esac
    [[ $heap =~ ^[0-9]{3,4}$ ]] || die 'RocketMQ 堆大小无效'
    cat <<UNIT
[Unit]
Description=Apache RocketMQ 5.1.3 $role
After=$after
Wants=$after
RequiresMountsFor=/data/rocketmq

[Service]
Type=simple
User=rocketmq
Group=rocketmq
WorkingDirectory=/usr/local/rocketmq
Environment=JAVA_HOME=/usr/local/java
Environment=ROCKETMQ_HOME=/usr/local/rocketmq
Environment=HOME=/data/rocketmq
$ipv4
ExecStart=/usr/local/java/bin/java -server -Xms128m -Xmx${heap}m -XX:MaxDirectMemorySize=${heap}m -XX:+UseG1GC -XX:+ExitOnOutOfMemoryError -Duser.home=/data/rocketmq -Dfile.encoding=UTF-8 -Drocketmq.client.logUseSlf4j=true --add-exports=java.base/sun.nio.ch=ALL-UNNAMED --add-opens=java.base/sun.nio.ch=ALL-UNNAMED --add-opens=java.base/java.nio=ALL-UNNAMED --add-opens=java.base/java.lang=ALL-UNNAMED --add-opens=java.base/java.util=ALL-UNNAMED -Drmq.logback.configurationFile=/usr/local/rocketmq/conf/rmq.$role.logback.xml -cp /usr/local/rocketmq/conf:/usr/local/rocketmq/lib/* $entry -c /usr/local/rocketmq/conf/$role.conf
Restart=on-failure
RestartSec=8s
TimeoutStopSec=90s
LimitNOFILE=65535
UMask=0027
NoNewPrivileges=yes
PrivateTmp=yes
ProtectHome=yes
ProtectSystem=strict
ReadWritePaths=/data/rocketmq
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectControlGroups=yes
CapabilityBoundingSet=
RestrictSUIDSGID=yes

[Install]
WantedBy=multi-user.target
UNIT
}

rocketmq_render() {
    local role heap
    for role in namesrv broker; do
        printf '# /usr/local/rocketmq/conf/%s.conf\n' "$role"
        rocketmq_config "$role"
        printf '# /etc/systemd/system/rocketmq-%s.service\n' "$role"
        if [[ $role == namesrv ]]; then heap=256; else heap=1024; fi
        rocketmq_unit "$role" "$heap"
    done
}

# 不只检查监听端口。clusterList 只有在 NameServer 已登记且 Broker 响应时才返回活动主节点。
rocketmq_registered() (
    local base=/usr/local/rocketmq ns=${1:-127.0.0.1}
    systemctl is-active --quiet rocketmq-namesrv.service || return 1
    systemctl is-active --quiet rocketmq-broker.service || return 1
    # 安装器可能在 /root 运行，切换到服务账号可以访问的工作目录。
    cd -- "$base" || return 1
    timeout -k 3s 15s runuser -u rocketmq -- env -i HOME=/data/rocketmq ROCKETMQ_HOME="$base" \
        /usr/local/java/bin/java -Xms32m -Xmx256m -Duser.home=/data/rocketmq \
        --add-opens=java.base/java.nio=ALL-UNNAMED --add-opens=java.base/java.util=ALL-UNNAMED \
        -Drmq.logback.configurationFile="$base/conf/rmq.tools.logback.xml" -cp "$base/conf:$base/lib/*" \
        org.apache.rocketmq.tools.command.MQAdminStartup clusterList -n "$ns:9876" 2>/dev/null |
        awk -v broker="$MQ_IP:10911" '$1=="DefaultCluster" && $2=="broker-a" && $3=="0" && $4==broker && $NF=="true" {ok=1} END {exit !ok}'
)

rocketmq_check() {
    local listen
    listen=$(rocketmq_namesrv_bind)
    ss -H -4 -lnt 'sport = :9876' | awk -v addr="$listen:9876" '$4==addr || (addr=="0.0.0.0:9876" && $4=="*:9876") {found=1} END{exit !found}' &&
        rocketmq_registered
}

# 只改 NameServer 的监听地址和 JVM IPv4 选项，不覆盖 Broker、队列或存储路径。
rocketmq_stage_config() {
    local conf=$1 unit=$2 listen
    listen=$(rocketmq_namesrv_bind)
    awk -v addr="$listen" '
        /^bindAddress=/ {$0="bindAddress=" addr; n++}
        /^listenPort=9876$/ {p++}
        {print}
        END {exit n!=1 || p!=1}' "$conf" > "$WORK/namesrv.conf" || die 'NameServer 配置不符合受管模板'
    awk '
        /^Environment=JAVA_TOOL_OPTIONS=-Djava[.]net[.]preferIPv4Stack=true$/ {next}
        /^Environment=.*JAVA_TOOL_OPTIONS/ {bad=1}
        /^Environment=HOME=\/data\/rocketmq$/ {
            print; print "Environment=JAVA_TOOL_OPTIONS=-Djava.net.preferIPv4Stack=true"; n++; next
        }
        {print}
        END {exit n!=1 || bad}' "$unit" > "$WORK/rocketmq-namesrv.service" ||
        die 'NameServer unit 含自定义 JVM 环境或格式异常，请先核对'
}

rocketmq_restart_check() (
    systemctl daemon-reload && systemctl restart rocketmq-namesrv.service || exit 1
    # Broker 每隔一段时间重新注册，等待注册完成后才能判定 NameServer 可用。
    wait_ready 35 "$@"
)

rocketmq_reconfigure() {
    local conf=/usr/local/rocketmq/conf/namesrv.conf unit=/etc/systemd/system/rocketmq-namesrv.service
    local old=127.0.0.1 path failed=0 restored=1
    local -a changed=()
    config_target "$conf"
    config_target "$unit"
    if grep -Fxq "bindAddress=$MQ_IP" "$conf"; then old=$MQ_IP; fi
    rocketmq_registered "$old" || die '更新前 Broker 未注册，请检查 MQ_IP 和服务状态'
    if [[ $MQ_NAMESRV_EXTERNAL == 0 ]] && ! grep -Fxq 'namesrvAddr=127.0.0.1:9876' /usr/local/rocketmq/conf/broker.conf; then
        die 'Broker 未使用回环地址，不能直接将 NameServer 限制为本机'
    fi
    rocketmq_stage_config "$conf" "$unit"
    for path in "$conf" "$unit"; do
        if cmp -s "$path" "$WORK/${path##*/}"; then continue; else
            [[ $? == 1 ]] || die "配置对比失败 $path"
        fi
        changed+=("$path")
    done
    if (( ! ${#changed[@]} )); then
        rocketmq_check || die '请检查 NameServer 9876 监听和 Broker 状态'
        audit rocketmq_unchanged skip
        return 0
    fi
    for path in "${changed[@]}"; do backup_config "$path"; done
    audit rocketmq_apply start
    for path in "${changed[@]}"; do
        if ! replace_config "$path"; then failed=1; break; fi
    done
    if (( ! failed )) && rocketmq_restart_check rocketmq_check; then
        audit rocketmq_apply ok
        return 0
    fi
    audit rocketmq_rollback start
    for path in "${changed[@]}"; do restore_config "$path" || restored=0; done
    if (( restored )) && rocketmq_restart_check rocketmq_registered "$old"; then
        audit rocketmq_rollback ok
        die 'NameServer 更新失败，已恢复原配置和注册状态'
    fi
    audit rocketmq_rollback error
    die "NameServer 更新和回滚未通过检查，请核对 $BACKUP_DIR"
}

rocketmq_install() {
    local base=/usr/local/rocketmq data=/data/rocketmq units=/etc/systemd/system
    local archive=rocketmq-all-5.1.3-bin-release src role heap
    # 固定 Apache 归档站同名 .zip.sha512 公布的完整摘要。
    local digest=44bf1fc21c0d9cb8018cfad058cbaf96a4b2a47db7add52b60f4c84c3415293b586424fe936d3f72b50657a2aed5c08a8db1a2e3ec332bfbc58f5640d426fa49
    if managed rocketmq; then
        rocketmq_check || die 'RocketMQ 已部署，注册检查失败。请核对 MQ_IP 和服务日志'
        audit rocketmq_present skip
        return 0
    fi
    command -v runuser >/dev/null || die '缺少 util-linux 的 runuser，无法以普通账号校验 RocketMQ'
    fresh_paths "$base" "$data" "$units"/rocketmq-{namesrv,broker}.service
    ensure_free_ports 9876 10909 10911 10912
    ensure_data
    install_packages unzip
    fetch "https://archive.apache.org/dist/rocketmq/5.1.3/$archive.zip" "$WORK/$archive.zip"
    printf '%s  %s\n' "$digest" "$WORK/$archive.zip" | sha512sum --check - ||
        die 'RocketMQ 5.1.3 SHA-512 不符'
    unzip -Z1 "$WORK/$archive.zip" | awk -F/ -v root="$archive" '
        $1 != root {bad=1}
        {for(i=1;i<=NF;i++) if ($i==".." || $i==".") bad=1}
        END {exit bad || !NR}' || die 'RocketMQ ZIP 路径异常'
    unzip -q "$WORK/$archive.zip" -d "$WORK"
    src=$WORK/$archive
    [[ -d $src && ! -L $src && -z $(find "$src" ! -type f ! -type d -print -quit) ]] ||
        die 'RocketMQ 解压内容异常'
    for role in namesrv broker tools; do
        [[ -s $src/conf/rmq.$role.logback.xml && -s $src/lib/rocketmq-$role-5.1.3.jar ]] ||
            die "RocketMQ 发行包缺少 $role 文件"
    done
    jdk17_install
    service_user rocketmq "$data"
    install -d -o root -g rocketmq -m 0750 "$data"
    install -d -o rocketmq -g rocketmq -m 0750 "$data"/{store,logs,namesrv,debug}
    # 只调整新解压的版本目录。应用进程对 jar、启动脚本及配置均只读。
    find "$src" -type d -exec chmod 0755 {} +
    find "$src" -type f -exec chmod 0644 {} +
    find "$src/bin" -type f -exec chmod 0755 {} +
    for role in namesrv broker; do
        rocketmq_config "$role" > "$src/conf/$role.conf"
        chmod 0644 "$src/conf/$role.conf"
        if [[ $role == namesrv ]]; then
            heap=256
        else
            heap=$(cache_mb 8 2048)
            if (( heap < 512 )); then heap=512; fi
        fi
        rocketmq_unit "$role" "$heap" > "$WORK/rocketmq-$role.service"
    done
    mv -T -- "$src" "$base"
    install -m 0644 "$WORK"/rocketmq-{namesrv,broker}.service "$units/"
    enable_services rocketmq-namesrv.service rocketmq-broker.service
    wait_ready 20 rocketmq_check
    audit rocketmq_registered ok
}

# Prometheus Node Exporter 1.9.1，官方 linux-amd64 制品，监听回环及可选私网地址。
node_exporter_validate() {
    local nic
    [[ $NODE_EXPORTER_PORT =~ ^[1-9][0-9]{3,4}$ ]] &&
        (( NODE_EXPORTER_PORT >= 1024 && NODE_EXPORTER_PORT <= 65535 )) ||
        die 'NODE_EXPORTER_PORT 仅支持 1024–65535'
    if [[ $NODE_EXPORTER_BIND == auto ]]; then
        if [[ $action == plan || $action == render ]]; then return 0; fi
        nic=$(ip -4 route show default | awk '{for(i=1;i<NF;i++) if($i=="dev" && !seen++) print $(i+1)}')
        [[ $nic =~ ^[A-Za-z0-9][A-Za-z0-9_.-]{0,14}$ ]] ||
            die '无法确定默认网卡，请设置 NODE_EXPORTER_BIND 为本机私网地址或 127.0.0.1'
        NODE_EXPORTER_BIND=$(ip -o -4 addr show dev "$nic" scope global |
            awk '!seen++ {split($4,a,"/"); print a[1]}')
    fi
    local_ip "$NODE_EXPORTER_BIND"
}

node_exporter_render() {
    local args="--web.listen-address=127.0.0.1:$NODE_EXPORTER_PORT"
    case $NODE_EXPORTER_BIND in
        auto) printf '%s\n' '# 离线预览只显示回环地址。安装时另加默认网卡的本机私网 IPv4。' ;;
        127.0.0.1) ;;
        *) args+=" --web.listen-address=$NODE_EXPORTER_BIND:$NODE_EXPORTER_PORT" ;;
    esac
    # 保留宿主机文件系统视图，避免私有挂载空间影响磁盘监测结果。
    cat <<UNIT
[Unit]
Description=Prometheus Node Exporter 1.9.1
Wants=network-online.target
After=network-online.target

[Service]
Type=simple
User=node_exporter
Group=node_exporter
ExecStart=/usr/local/node_exporter/node_exporter $args
Restart=on-failure
RestartSec=5s
LimitNOFILE=65536
NoNewPrivileges=yes
CapabilityBoundingSet=
RestrictSUIDSGID=yes
RestrictRealtime=yes
LockPersonality=yes
UMask=0077

[Install]
WantedBy=multi-user.target
UNIT
}

# GitHub Release 返回临时下载地址。只允许该项目的一次 HTTPS 跳转，不记录签名链接。
node_exporter_download() {
    local url='https://github.com/prometheus/node_exporter/releases/download/v1.9.1/node_exporter-1.9.1.linux-amd64.tar.gz'
    local out="$WORK/exporter.tar.gz" reply target code
    local -a request=(curl -q --globoff --proto '=https' -fsS --retry 3 --connect-timeout 15 --max-time 300 -o "$out")
    [[ -d $WORK && ! -L $WORK && $(realpath "$WORK") == "$WORK" && ! -e $out && ! -L $out ]] ||
        die 'Node Exporter 临时下载路径不安全'
    audit download start
    reply=$("${request[@]}" -w '%{http_code} %{redirect_url}' "$url") || die 'Node Exporter 发布包下载失败'
    code=${reply%% *}
    if [[ $code == 302 || $code == 307 ]]; then
        target=${reply#* }
        [[ $target == https://release-assets.githubusercontent.com/github-production-release-asset/9524057/* &&
           $target != *[[:space:]]* ]] || die '未允许的 GitHub 下载地址'
        code=$("${request[@]}" -w '%{http_code}' "$target") || die 'GitHub Release 资源下载失败'
    fi
    [[ $code == 200 ]] || die 'Node Exporter 下载未返回 HTTP 200'
}

node_exporter_unpack() {
    local archive="$WORK/exporter.tar.gz" dist=node_exporter-1.9.1.linux-amd64 item
    local digest=becb950ee80daa8ae7331d77966d94a611af79ad0d3307380907e0ec08f5b4e8
    printf '%s  %s\n' "$digest" "$archive" | sha256sum -c - || die 'Node Exporter 1.9.1 SHA-256 不匹配'
    # 仅将三个固定成员的内容写入私有工作目录，不采用归档内的属主、权限或路径。
    for item in node_exporter LICENSE NOTICE; do
        tar -xOzf "$archive" "$dist/$item" > "$WORK/$item" || die "Node Exporter 提取 $item 失败"
        [[ -s $WORK/$item ]] || die "Node Exporter 缺少 $item"
    done
    audit node_exporter_verified ok
}

node_exporter_metrics() {
    curl -q --noproxy '*' --proto '=http' -fs --connect-timeout 2 --max-time 8 \
        "http://$1:$NODE_EXPORTER_PORT/metrics" |
        awk '/^node_exporter_build_info[{]/ && /[,{]version="1[.]9[.]1"[,}]/ && $NF==1 {version=1}
             /^node_cpu_seconds_total[{]/ {cpu=1}
             /^node_memory_MemTotal_bytes / && $2>0 {memory=1}
             END {exit !(version && cpu && memory)}'
}

node_exporter_ready() {
    systemctl is-enabled --quiet node_exporter.service &&
        systemctl is-active --quiet node_exporter.service &&
        [[ $(systemctl show -p User --value node_exporter.service) == node_exporter ]] &&
        node_exporter_metrics 127.0.0.1 || return 1
    if [[ $NODE_EXPORTER_BIND != 127.0.0.1 ]]; then node_exporter_metrics "$NODE_EXPORTER_BIND"; fi
}

node_exporter_check() {
    node_exporter_ready || die 'Node Exporter 运行身份、自启状态、版本或指标异常，请检查监听地址、端口和 journalctl -u node_exporter'
    printf 'Node Exporter 1.9.1 已就绪，采集地址 http://%s:%s/metrics\n' "$NODE_EXPORTER_BIND" "$NODE_EXPORTER_PORT"
}

node_exporter_install() {
    local base=/usr/local/node_exporter unit=/etc/systemd/system/node_exporter.service
    if managed node_exporter; then
        node_exporter_check
        audit node_exporter_existing skip
        return 0
    fi
    fresh_paths "$base" "$unit" "$unit.d" /usr/lib/systemd/system/node_exporter.service \
        /usr/local/bin/node_exporter /usr/bin/node_exporter
    if systemctl cat node_exporter.service >/dev/null 2>&1; then die '检测到已有 node_exporter 服务，拒绝覆盖'; fi
    ensure_free_ports "$NODE_EXPORTER_PORT"
    if [[ $NODE_EXPORTER_BIND != 127.0.0.1 ]]; then
        printf '[提示] 指标接口未启用认证，安全组仅向 Prometheus 放行 TCP %s。\n' "$NODE_EXPORTER_PORT" >&2
    fi
    install_packages tar gzip ca-certificates
    node_exporter_download
    node_exporter_unpack
    node_exporter_render > "$WORK/node_exporter.service"
    service_user node_exporter "$base"
    audit node_exporter_files start
    install -d -m 0755 -o root -g root "$base"
    install -m 0755 -o root -g root "$WORK/node_exporter" "$base/node_exporter"
    install -m 0644 -o root -g root "$WORK/LICENSE" "$WORK/NOTICE" "$base/"
    install -m 0644 -o root -g root "$WORK/node_exporter.service" "$unit"
    enable_services node_exporter.service
    wait_ready 8 node_exporter_ready
    printf 'Node Exporter 1.9.1 已就绪，采集地址 http://%s:%s/metrics\n' "$NODE_EXPORTER_BIND" "$NODE_EXPORTER_PORT"
}

usage() {
    cat <<'HELP'
Amazon Linux 2023 · x86_64 · kernel 6.18
  sudo bash al2023-deploy.sh                        # 交互选择，可多选
  sudo bash al2023-deploy.sh nginx                  # 安装指定组件
  sudo bash al2023-deploy.sh --env /root/deploy.env mysql redis
  sudo bash al2023-deploy.sh --check nginx          # 实机健康检查
  sudo bash al2023-deploy.sh --reconfigure all      # 更新已受管的 Nginx、ES、MQ、MySQL
  sudo bash al2023-deploy.sh --reconfigure nginx    # 补命令软链，更新午夜切割及 30 天清理规则
  sudo bash al2023-deploy.sh --update-web-cache     # 仅升级已有三个站点的 WebView 静态缓存规则
  sudo bash al2023-deploy.sh --tools                # 仅补装 rz、sz
  bash al2023-deploy.sh --plan all                  # 查看计划，不安装
  bash al2023-deploy.sh --render es                 # 查看配置样例，不输出凭据
  bash al2023-deploy.sh --export-nginx /绝对路径/新目录
  bash al2023-deploy.sh --example                   # 输出 .env 示例
独立版可省略组件名。选项写在组件名之前。安装和配置更新默认包含 lrzsz。
1 nginx       2 mysql       3 es（含 Kibana）
4 redis       5 jdk17       6 rocketmq（需要 Corretto 17）
7 node_exporter（Prometheus 主机指标）
兼容 install_nginx / install_nginxd / install_mysql / install_sql /
install_es / install_redis / install_rds / install_jdk17 / install_rocketmq / install_node_exporter
HELP
    printf '本文件提供 %s\n' "$AVAILABLE"
}

select_one() {
    local name
    case $1 in
        1|nginx|install_nginx|install_nginxd) name=nginx ;;
        2|mysql|install_sql|install_mysql) name=mysql ;;
        3|es|elasticsearch|install_es) name=es ;;
        4|redis|install_redis|install_rds) name=redis ;;
        5|jdk17|install_jdk17) name=jdk17 ;;
        6|rocketmq|mq|install_rocketmq|install_mq) name=rocketmq ;;
        7|node_exporter|node-exporter|install_node_exporter) name=node_exporter ;;
        all) selected=$AVAILABLE; return ;;
        *) die '未知组件，使用 --help 查看参数' ;;
    esac
    [[ " $AVAILABLE " == *" $name "* ]] || die "本独立版只提供 $AVAILABLE"
    if [[ " $selected " != *" $name "* ]]; then selected+="${selected:+ }$name"; fi
}

plan() {
    case $component in
        nginx) printf 'Nginx 1.30.9  %s  %s / %s / %s  IP_MODE=%s  /usr/bin/nginx  三站 WebView 缓存优化  00:00 日志切割，归档保留 30 天，超期自动删除\n' "$NGX_HOME" "$ADMIN_DOMAIN" "$AGENT_DOMAIN" "$H5_DOMAINS" "$IP_MODE" ;;
        mysql) printf 'MySQL 8.4 LTS  %s:%s  /data/datafile  root@%s\n' "$MYSQL_BIND" "$MYSQL_PORT" "$MYSQL_ROOT_HOST" ;;
        redis) printf 'Redis 7.2.17  %s:6379  /usr/local/redis  纯缓存\n' "$REDIS_BIND" ;;
        jdk17) printf 'Amazon Corretto JDK 17  /usr/local/java\n' ;;
        es) printf 'Elasticsearch + Kibana 7.14.0  9200 / 9300 / 5601  堆 4g  无认证 ES_EXPOSE=%s ES_CORS=%s\n' "$ES_EXPOSE" "$ES_CORS" ;;
        rocketmq) printf 'RocketMQ 5.1.3 + Corretto 17  %s:9876 / 10911 / 10909 / 10912  自动建 Topic=%s\n' "$(rocketmq_namesrv_bind)" "$MQ_AUTO_CREATE" ;;
        node_exporter) printf 'Node Exporter 1.9.1  /usr/local/node_exporter  监听=%s  端口=%s  /metrics\n' "$NODE_EXPORTER_BIND" "$NODE_EXPORTER_PORT" ;;
    esac
}

export_nginx() {
    # 必须是一个新目录，避免误覆盖在线站点或把密钥写入链接。
    [[ $destination =~ ^/[a-zA-Z0-9_./-]+$ && ! -e $destination && ! -L $destination ]] ||
        die '请指定全新的 ASCII 绝对目录'
    python3 -I - "$destination" <<'PY' || die '父目录需存在，禁止路径穿越和软链接'
from pathlib import Path
import sys
dest = Path(sys.argv[1])
sys.exit(not dest.parent.is_dir() or dest.parent.resolve(strict=True) != dest.parent or dest.name in ("", ".", ".."))
PY
    mkdir -m 0700 -- "$destination"
    nginx_write_conf "$destination"
    audit nginx_export ok
    printf '已生成 %s/nginx.conf\n' "$destination"
}

main() {
    local answer file_mode=0
    local -a choices
    while (( $# )); do
        case "$1" in
            --help|-h|help) usage; return 0 ;;
            --example) cat <<'EXAMPLE'
# 选填。建议保存为 /root/deploy.env，权限 600，以 --env /root/deploy.env 显式读取。
# KEY=原文，不用引号，不要写 export。行首 # 为注释。无需全部填写。
ADMIN_DOMAIN=dome.com
AGENT_DOMAIN=agent.agent.com
H5_DOMAINS=test.com
# 默认 compat 按 X-Cdn-Real-Ip / XFF 末项推断，存在被伪造风险。peer 只信 TCP 对端。
# cdn 强制 HTTPS + X-Origin-Token + CDN 覆盖的 X-Cdn-Real-Ip。
IP_MODE=compat
CDN_ORIGIN_KEY=
# 仅在安装或检查对应组件时使用。空值在交互终端会提示隐藏输入。
MYSQL_PORT=32060
# 两个数据库默认监听全部 IPv4 接口。仅允许应用服务器访问对应 TCP 端口。
MYSQL_BIND=0.0.0.0
# % 允许任意可达来源使用 root。只允许受信管理机访问 TCP 32060，限制本机时改为 localhost。
MYSQL_ROOT_HOST=%
# MySQL root 初始密码，12–128 位可见 ASCII，含大小写字母和数字，符号可选，不含空格。
MYSQL_ROOT_PASSWORD=
REDIS_BIND=0.0.0.0
# Redis default 初始密码，16–256 位可见 ASCII，不含空格。改此文件不会自动轮换已装服务的密码。
REDIS_PASSWORD=
# 1 监听所有 IPv4 接口，9200、9300、5601 无认证，必须先在安全组限制来源。
ES_EXPOSE=1
# 首次安装是否开启通配跨域。已安装实例保留原有跨域设置。
ES_CORS=0
# auto 读取默认路由网卡的本机私网 IPv4，支持手工填写本机私网 IPv4。
MQ_IP=auto
# 1 仅把 NameServer 9876 监听改为全部 IPv4 接口，Broker 仍使用本机私网 IP。
MQ_NAMESRV_EXTERNAL=1
MQ_AUTO_CREATE=true
# 默认监听本机回环和默认网卡的内网 IPv4。仅本机采集可改为 127.0.0.1。
# 未启用认证，安全组只允许 Prometheus 访问。需要 9112 时改下方端口。
NODE_EXPORTER_BIND=auto
NODE_EXPORTER_PORT=9100
# 1 要求 /data 已挂载独立数据盘，0 允许使用当前文件系统。
REQUIRE_DATA_MOUNT=0
EXAMPLE
                return 0 ;;
            --env)
                (( $# >= 2 )) && [[ -z $config ]] || die '请用 --env /绝对路径'
                config=$2; shift 2 ;;
            --check|--plan|--render|--install|--export-nginx|--reconfigure|--tools|--update-web-cache)
                (( ! file_mode )) || die '操作模式只能指定一次'
                file_mode=1; action=${1#--}; shift
                if [[ $action == export-nginx ]]; then
                    (( $# == 1 )) || die '请用 --export-nginx /绝对路径/新目录'
                    destination=$1; shift
                    select_one nginx
                fi ;;
            *) select_one "$1"; shift ;;
        esac
    done
    if [[ -n $config ]]; then read_config; fi
    if [[ $action == update-web-cache ]]; then
        [[ -z $selected || $selected == nginx ]] || die '--update-web-cache 仅适用于 nginx'
        select_one nginx
        platform
        component=nginx
        managed nginx || die '未找到本套脚本的 Nginx 安装记录，保留站点配置'
        nginx_update_web_cache
        return
    fi
    if [[ $action == tools ]]; then
        [[ -z $selected ]] || die '--tools 不需要组件名'
        platform
        component=lrzsz
        lrzsz_install
        return
    fi
    if [[ -z $selected ]]; then
        if [[ $AVAILABLE != *" "* ]]; then selected=$AVAILABLE
        elif [[ -t 0 ]]; then
            usage
            read -ra choices -p '输入编号或组件名，可空格分隔，直接回车退出 > ' || return 0
            (( ${#choices[@]} )) || return 0
            for answer in "${choices[@]}"; do select_one "$answer"; done
        else
            usage; die '非交互模式需明确指定组件'
        fi
    fi
    [[ $REQUIRE_DATA_MOUNT == 0 || $REQUIRE_DATA_MOUNT == 1 ]] || die 'REQUIRE_DATA_MOUNT 仅允许 0 或 1'
    if [[ $action == reconfigure ]]; then
        if [[ $selected == "$AVAILABLE" && $AVAILABLE == *" "* ]]; then selected='nginx es rocketmq mysql'; fi
        for component in $selected; do
            case $component in
                mysql|nginx|es|rocketmq) ;;
                *) die '--reconfigure 支持 nginx、mysql、es、rocketmq 或 all' ;;
            esac
        done
    fi
    if [[ $action == install || $action == check || $action == reconfigure ]]; then platform; fi
    # selected 只含 select_one 返回的固定标识，不调用来自参数的任意命令。
    for component in $selected; do
        if [[ $action == reconfigure ]]; then
            managed "$component" || die "未找到 $component 安装标记，请只指定用本套脚本装过的组件"
        fi
        validate_component
        if [[ $action == reconfigure && $component == mysql ]]; then mysql_preflight_host; fi
    done
    if [[ $action == plan ]]; then printf '%s\n' '公共工具 lrzsz（rz / sz）'; fi
    for component in $selected; do
        case $action in
            export-nginx) export_nginx ;;
            plan) plan ;;
            render)
                "${component}_render"
                if [[ $component == nginx ]]; then nginx_rotation_render; fi ;;
            reconfigure)
                audit reconfigure start
                "${component}_reconfigure"
                audit reconfigure ok ;;
            check)
                audit health start
                "${component}_check"
                audit health ok ;;
            install)
                audit install start
                "${component}_install"
                if ! managed "$component"; then
                    fresh_paths "$STATE/$component.installed"
                    date -u +%FT%TZ > "$STATE/$component.installed"
                fi
                audit install ok ;;
            *) die '未知操作' ;;
        esac
    done
    if [[ $action == install || $action == reconfigure ]]; then
        component=lrzsz
        lrzsz_install
    fi
}

main "$@"
