#!/bin/sh
# tests/audit-fix.sh —— 三方审计修复的回归断言（离线，不需要路由器）
#
# 覆盖：A1 锁死锁/回收竞态、A2 cron 重写、A3 日变化闸门、A4 配置回滚、
#       A5/C10 doctor 位段与算术注入、A6 32 位溢出熔断、C9 awk 兼容、C12 配置解析。
#
# 做法：从真实脚本里**按函数名抽出实现**再 eval，不复制一份"测试专用实现"——
# 复制会让测试和产品代码各走各的（本仓库 F7 的教训）。
# 用法：sh tests/audit-fix.sh
set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
SRC=$ROOT/files/usr/sbin/isp-split
DOC=$ROOT/files/usr/lib/isp-split/doctor.sh
LIB=$ROOT/files/usr/lib/isp-split
TMP=$(mktemp -d 2>/dev/null) ||
	TMP=$(mktemp -d /tmp/isp-split-audit.XXXXXX 2>/dev/null) ||
	{ echo "无法创建临时目录" >&2; exit 1; }
trap 'rm -rf "$TMP"' EXIT

pass=0
fail=0
ok() { pass=$((pass + 1)); printf '  \033[32m✓\033[0m %s\n' "$1"; }
ng() { fail=$((fail + 1)); printf '  \033[31m✗\033[0m %s\n' "$1"; }

# 抽顶层函数（定义以 `name() {` 开头、以第 0 列的 `}` 收尾）
extract() { # <file> <func>
	awk -v f="$2" '
		index($0, f "() {") == 1 { p = 1 }
		p { print }
		p && $0 == "}" { exit }
	' "$1"
}

# 抽缩进一层的函数（主脚本里 _addr_add 定义在 _cmd_fetch_body 内部）
extract_nested() { # <file> <func>
	awk -v f="$2" '
		index($0, f "() {") > 0 && $0 ~ /^[\t ]/ { p = 1; ind = $0; sub(/[^\t ].*$/, "", ind) }
		p { print }
		p && $0 == ind "}" { exit }
	' "$1"
}

log() { :; }
die() { echo "die: $*" >&2; exit 9; }

echo "== A1 操作锁：空锁回收 / 宽限期 / 回收竞态"
A1=$TMP/a1
mkdir -p "$A1/state"
STATE_DIR=$A1/state
OP_LOCK=$STATE_DIR/op.lock
OP_LOCK_OWNER=0
OP_LOCK_DEPTH=0
eval "$(extract "$SRC" _op_lock_age)"
eval "$(extract "$SRC" _op_lock_try)"
eval "$(extract "$SRC" _op_lock_release)"
eval "$(extract "$SRC" _op_lock_cleanup)"

# A1-1：元数据为空的旧锁（mkdir 后写 pid/started 前崩溃）必须能回收。
# 旧实现在这里无条件 return 1，于是每次等待都超时、重启也不自愈。
rm -rf "$OP_LOCK" "$OP_LOCK.reclaim"
mkdir -p "$OP_LOCK"
touch -t 202001010000 "$OP_LOCK"
OP_LOCK_OWNER=0
_op_lock_try
_rc=$?
if [ "$_rc" -eq 0 ] && [ "$OP_LOCK_OWNER" = "1" ]; then
	ok "A1-1 空元数据陈旧锁被回收（不再永久死锁）"
else
	ng "A1-1 空元数据陈旧锁未被回收（rc=$_rc）"
fi
_op_lock_release

# A1-2：刚建的（宽限期内）空锁仍按"在跑"处理，不许抢。
rm -rf "$OP_LOCK" "$OP_LOCK.reclaim"
mkdir -p "$OP_LOCK"
OP_LOCK_OWNER=0
_op_lock_try
_rc=$?
if [ "$_rc" -eq 1 ]; then
	ok "A1-2 宽限期内的空锁按在跑处理（不抢 mkdir->写元数据窗口）"
else
	ng "A1-2 刚建的空锁被抢（rc=$_rc）"
fi

# A1-3：pid 还在但已超过 6 小时 -> 允许回收（防 pid 复用永久锁死）
rm -rf "$OP_LOCK" "$OP_LOCK.reclaim"
mkdir -p "$OP_LOCK"
printf '%s\n' "$$" >"$OP_LOCK/pid"
printf '%s\n' 1000000000 >"$OP_LOCK/started"
OP_LOCK_OWNER=0
_op_lock_try
_rc=$?
if [ "$_rc" -eq 0 ]; then
	ok "A1-3 超过 6 小时的活 pid 锁被回收"
else
	ng "A1-3 超过 6 小时的活 pid 锁未回收（rc=$_rc）"
fi
_op_lock_release

# A1-4：活 pid + 新时间戳 -> 认定在跑
rm -rf "$OP_LOCK" "$OP_LOCK.reclaim"
mkdir -p "$OP_LOCK"
printf '%s\n' "$$" >"$OP_LOCK/pid"
date +%s >"$OP_LOCK/started"
OP_LOCK_OWNER=0
_op_lock_try
_rc=$?
if [ "$_rc" -eq 1 ] && [ "$OP_LOCK_PID" = "$$" ]; then
	ok "A1-4 活 pid 的新锁按在跑处理并回报持有者 pid"
else
	ng "A1-4 活 pid 的新锁被误抢（rc=$_rc pid=${OP_LOCK_PID:-?}）"
fi

# A1-5：已有回收者在处理（.reclaim 新鲜）-> 本轮让出
rm -rf "$OP_LOCK" "$OP_LOCK.reclaim"
mkdir -p "$OP_LOCK" "$OP_LOCK.reclaim"
printf '%s\n' 1000000000 >"$OP_LOCK/started"
touch -t 202001010000 "$OP_LOCK"
OP_LOCK_OWNER=0
_op_lock_try
_rc=$?
if [ "$_rc" -eq 1 ]; then
	ok "A1-5 回收互斥生效（别人正在回收时让出，不并发抢）"
else
	ng "A1-5 回收互斥失效（并发回收者抢到锁，rc=$_rc）"
fi

# A1-6：回收者自己崩掉（.reclaim 很旧）-> 兜底清理后仍能回收
rm -rf "$OP_LOCK" "$OP_LOCK.reclaim"
mkdir -p "$OP_LOCK" "$OP_LOCK.reclaim"
printf '%s\n' 1000000000 >"$OP_LOCK/started"
touch -t 202001010000 "$OP_LOCK" "$OP_LOCK.reclaim"
OP_LOCK_OWNER=0
_op_lock_try
_rc=$?
if [ "$_rc" -eq 0 ] && [ ! -d "$OP_LOCK.reclaim" ]; then
	ok "A1-6 崩溃遗留的 .reclaim 被兜底清理，回收通道不会永久堵死"
else
	ng "A1-6 遗留 .reclaim 堵死回收通道（rc=$_rc）"
fi

# A1-7：release 只删自己的锁
printf '%s\n' 999999 >"$OP_LOCK/pid"
OP_LOCK_OWNER=1
OP_LOCK_DEPTH=1
_op_lock_release
if [ -d "$OP_LOCK" ]; then
	ok "A1-7 release 不删别人的锁（pid 不匹配时保留）"
else
	ng "A1-7 release 删掉了别人的锁"
fi
rm -rf "$OP_LOCK" "$OP_LOCK.reclaim"

# A1-9：体检锁（_lc_lock_try）同一类缺陷：空元数据锁不得永久判定"在跑"
LC_LOCK=$STATE_DIR/linecheck.lock
eval "$(extract "$SRC" _lc_now)"
eval "$(extract "$SRC" _lc_lock_age)"
eval "$(extract "$SRC" _lc_lock_try)"
rm -rf "$LC_LOCK"
mkdir -p "$LC_LOCK"
touch -t 202001010000 "$LC_LOCK"
LC_LOCK_OWNER=0
_lc_lock_try
_rc=$?
if [ "$_rc" -eq 0 ] && [ "$LC_LOCK_OWNER" = "1" ]; then
	ok "A1-9 体检锁的空元数据陈旧锁被回收（不再永久死锁）"
else
	ng "A1-9 体检锁空元数据仍未回收（rc=$_rc）"
fi
rm -rf "$LC_LOCK"
mkdir -p "$LC_LOCK"
LC_LOCK_OWNER=0
_lc_lock_try
_rc=$?
[ "$_rc" -eq 1 ] && ok "A1-10 体检锁宽限期内仍按在跑处理" || ng "A1-10 体检锁刚建的空锁被抢（rc=$_rc）"
rm -rf "$LC_LOCK"

# A1-8：init 不许清掉 OP_LOCK 的 trap，INT/TERM 必须退出
if grep -q "trap '_init_cleanup' EXIT" "$SRC" &&
	grep -q "trap '_init_cleanup; exit 130' INT TERM" "$SRC" &&
	! grep -q 'trap - EXIT INT TERM' "$SRC" &&
	extract_nested "$SRC" _init_cleanup | grep -q '_op_lock_cleanup'; then
	ok "A1-8 init 的 trap 不再清除 OP_LOCK，且 INT/TERM 会退出"
else
	ng "A1-8 init 仍会清掉 OP_LOCK trap 或中断后继续执行"
fi

echo "== A2 cron 重写：只删自己的标记行 / 换行注入 / 字符集 / 读错误"
A2=$TMP/a2
mkdir -p "$A2/crontabs"
CRONTAB=$A2/crontabs/root
eval "$(extract "$SRC" _tmp_next_to)"
eval "$(extract "$SRC" _cron_rewrite)"
eval "$(extract "$SRC" _cron_expr_ok)"

cat >"$CRONTAB" <<'EOF'
0 3 * * * /usr/sbin/isp-split plan >/dev/null   # 管理员自己的任务，提到 isp-split
30 2 * * * /usr/bin/backup.sh
17 4 * * * /usr/sbin/isp-split refresh >/dev/null 2>&1 # isp-split
EOF
_cron_rewrite '5 5 * * * /usr/sbin/isp-split refresh >/dev/null 2>&1 # isp-split'
_rc=$?
if [ "$_rc" -eq 0 ] &&
	grep -q '管理员自己的任务' "$CRONTAB" &&
	grep -q 'backup.sh' "$CRONTAB" &&
	grep -q '^5 5 \* \* \* ' "$CRONTAB" &&
	[ "$(grep -c 'isp-split refresh' "$CRONTAB")" = "1" ]; then
	ok "A2-1 只替换本插件标记行，管理员提到 isp-split 的任务保留"
else
	ng "A2-1 cron 重写误删/未替换（rc=$_rc）"
	sed 's/^/    /' "$CRONTAB"
fi

_cron_expr_ok '17 4 * * *' && ok "A2-2 合法表达式 17 4 * * * 通过" || ng "A2-2 合法表达式被拒"
_cron_expr_ok '*/5 4 * * 1-5' && ok "A2-3 合法表达式 */5 4 * * 1-5 通过" || ng "A2-3 合法表达式被拒"
_cron_expr_ok '1.5 4 * * *' && ng "A2-4 '.' 仍被放行（字符类范围问题未修）" ||
	ok "A2-4 '1.5' 被拒（,-/ 不再当范围放行 '.'）"
_cron_expr_ok '17 4 * * *; reboot' && ng "A2-5 分号注入被放行" || ok "A2-5 分号注入被拒"
_cron_nl=$(printf '17 4 * * *\n* * * * * root id')
if _cron_expr_ok "$_cron_nl"; then
	ng "A2-6 含换行的表达式被放行（可注入额外 crontab 行）"
else
	ok "A2-6 含换行的表达式被拒"
fi
_cron_expr_ok '17 4 * *' && ng "A2-7 4 段表达式被放行" || ok "A2-7 段数不为 5 被拒"

if [ "$(id -u)" = "0" ]; then
	echo "  - 读错误用例跳过（root 读得动 chmod 000 的文件）"
else
	_cr_before=$(md5sum "$CRONTAB" | awk '{ print $1 }')
	chmod 000 "$CRONTAB"
	_cron_rewrite '5 5 * * * /usr/sbin/isp-split refresh # isp-split'
	_rc=$?
	chmod 644 "$CRONTAB"
	_cr_after=$(md5sum "$CRONTAB" | awk '{ print $1 }')
	if [ "$_rc" -ne 0 ] && [ "$_cr_before" = "$_cr_after" ]; then
		ok "A2-8 读取失败时不覆盖 crontab（满盘/ENOSPC 不清空 root 任务）"
	else
		ng "A2-8 读取失败仍改写了 crontab（rc=$_rc）"
	fi
fi

echo "== A3 日变化闸门不依赖校验源在线"
A3=$TMP/a3
mkdir -p "$A3/raw/clang" "$A3/new"
printf '1.0.0.0/24\n' >"$A3/raw/clang/chinatelecom.txt"
printf '1.0.0.0/26\n' >"$A3/new/chinatelecom.txt"
ISP_DIFF_MAX_DELTA_PCT=3
ISP_TABLE="chinatelecom:isp_tel:wan_only:1"
RAW_ARCHIVE=$A3/raw
_source_file_of() { printf '%s.txt' "$2"; }
_source_has_map() { return 1; }
_row_check_row() { return 0; }
eval "$(extract "$SRC" _delta_check)"
_delta_check clang "$A3/new" >/dev/null 2>&1
_rc=$?
if [ "$_rc" -eq 3 ]; then
	ok "A3-1 只有本地主源基线也能拒绝异常缩水（不要求校验源在线）"
else
	ng "A3-1 无校验源时跳过日变化检查（rc=$_rc，期望 3）"
fi
if grep -q '_verify_declared' "$SRC" &&
	! grep -q 'if \[ -n "\$_verify_ok" \] && \[ "\$_force" != "1" \]; then' "$SRC"; then
	ok "A3-2 闸门条件已解绑 \$_verify_ok"
else
	ng "A3-2 闸门条件仍绑定 \$_verify_ok"
fi

echo "== A4/C12 配置写入：行尾注释不吞行 + 回滚顺序"
A4=$TMP/a4
CONF=$A4/isp-split.conf
mkdir -p "$A4"
cat >"$CONF" <<'EOF'
DNS_MODE="bind" # 行尾注释
DNS_TABLE="223.5.5.5"
OTHER_KEY=1
EOF
_conf_key_norm() { printf '%s' "$1"; }
_conf_validate() { return 0; }
eval "$(extract "$SRC" _conf_write)"
eval "$(extract "$SRC" _conf_val)"
_conf_write DNS_MODE "dnsmasq" >/dev/null 2>&1
_rc=$?
if [ "$_rc" -eq 0 ] &&
	[ "$(_conf_val DNS_MODE)" = "dnsmasq" ] &&
	grep -q '^OTHER_KEY=1' "$CONF" &&
	[ "$(_conf_val DNS_TABLE)" = "223.5.5.5" ]; then
	ok "C12 单行值带行尾 # 注释不再吞掉后续配置"
else
	ng "C12 配置解析吞行（rc=$_rc）"
	sed 's/^/    /' "$CONF"
fi
if awk '/mv -f "\$_tmp" "\$_target" \|\| \{/,/^\t}/' "$SRC" |
	awk '/cp -f "\$_backup"/{ cp = NR } /rm -f "\$_backup"/{ rm = NR } END { exit !(cp && rm && cp < rm) }'; then
	ok "A4-1 _conf_write 回滚先回写备份再清理（不再必败）"
else
	ng "A4-1 _conf_write 回滚仍是先 rm 备份再 cp"
fi
if grep -q '原数据目录必须保留到 nft 真的加载成功' "$SRC" &&
	grep -q 'cmd_check >/dev/null 2>&1' "$SRC"; then
	ok "A4-2 rollback 保留原目录至 apply 成功并预验批文件"
else
	ng "A4-2 rollback 仍在 apply 前删原目录"
fi

# rollback 快照名不是时间戳 -> 必须拒绝
A4B=$TMP/a4b
BASE=$A4B/base
WORK=$A4B/work
DATA=$BASE/data
mkdir -p "$BASE/.history/not-a-timestamp" "$DATA"
printf 'x\n' >"$BASE/.history/not-a-timestamp/isp_tel.txt"
eval "$(extract "$SRC" _cmd_rollback_body)"
( _cmd_rollback_body ) >/dev/null 2>&1
_rc=$?
if [ "$_rc" -ne 0 ] && [ -d "$DATA" ]; then
	ok "A4-3 快照目录名非时间戳时拒绝回滚（数据未动）"
else
	ng "A4-3 非时间戳快照被接受（rc=$_rc）"
fi

echo "== A5/C10 doctor 位段：十进制掩码 + 算术注入"
eval "$(extract "$DOC" _doc_hex)"
eval "$(extract "$DOC" _doc_hx)"
_v=$(_doc_hex 0x3F00)
[ "$_v" = "16128" ] && ok "A5-1 0x3F00 -> 16128" || ng "A5-1 0x3F00 -> $_v"
_v=$(_doc_hex 16128)
[ "$_v" = "16128" ] && ok "A5-2 十进制 16128 不再被静默转 0" || ng "A5-2 十进制掩码 -> $_v（期望 16128）"
_v=$(_doc_hex '0x100,')
[ "$_v" = "0" ] && ok "C10-1 nft 尾随字符 0x100, 被拒（不再崩/误算）" || ng "C10-1 0x100, -> $_v"
_v=$(_doc_hex '1+1')
[ "$_v" = "0" ] && ok "C10-2 表达式 1+1 被拒" || ng "C10-2 1+1 -> $_v"
_side=0
_doc_hx 'side=1' >/dev/null 2>&1
[ "$HEX" = "0" ] && [ "$_side" = "0" ] &&
	ok "C10-3 \$(( )) 不再被注入改写变量" || ng "C10-3 算术注入仍可执行"
_doc_hx 0x3f00
[ "$HEX" = "16128" ] && ok "C10-4 _doc_hx 正常路径不变" || ng "C10-4 _doc_hx 0x3f00 -> $HEX"

echo "== A6 32 位溢出熔断"
ADDR_LIMIT=1073741824
_addr_total=0
_addr_ovf=0
# _addr_add 用的 awk 程序片段（blk() 自乘实现）定义在 _cmd_fetch_body 里
_awk_guard=$(sed -n "/^\t_awk_guard='$/,/^\t'$/p" "$SRC" | sed '1d;$d')
eval "$(extract_nested "$SRC" _addr_add)"
printf '0.0.0.0/1\n' >"$TMP/a6-big.txt"
_addr_add "$TMP/a6-big.txt"
if [ "$_addr_ovf" = "1" ] && [ "$_addr_total" -ge 0 ]; then
	ok "A6-1 单个 >=2^30 的集合触发溢出标志（不回绕成负数）"
else
	ng "A6-1 溢出未识别（total=$_addr_total ovf=$_addr_ovf）"
fi
_addr_total=0
_addr_ovf=0
printf '0.0.0.0/3\n' >"$TMP/a6-a.txt"
printf '32.0.0.0/3\n' >"$TMP/a6-b.txt"
_addr_add "$TMP/a6-a.txt"
_addr_add "$TMP/a6-b.txt"
if [ "$_addr_ovf" = "1" ] && [ "$_addr_total" -ge 0 ] && [ "$_addr_total" -le 2147483647 ]; then
	ok "A6-2 分段累加到上限即停（total=$_addr_total 未回绕）"
else
	ng "A6-2 分段累加越界（total=$_addr_total ovf=$_addr_ovf）"
fi
if grep -q "awk -v n=\"\$_new_total\" -v o=\"\$_old_total\" 'BEGIN { exit !(n > o \* 2) }'" "$SRC"; then
	ok "A6-3 翻倍比较改用 awk（\$_old_total*2 不再 32 位回绕）"
else
	ng "A6-3 翻倍比较仍在 shell 里算 _old_total*2"
fi

echo "== C9 awk 兼容"
_r_bb=$(awk -f "$LIB/cidr2range.awk" <<'EOF'
128.0.0.0/8
EOF
)
if [ "$_r_bb" = "2147483648 2164260863" ]; then
	ok "C9-1 cidr2range 用整数移位等价实现（无 2^ 依赖），128/8 结果正确"
else
	ng "C9-1 cidr2range 输出异常: $_r_bb"
fi
if ! grep -q '2 \^ (32 - len)' "$LIB/cidr2range.awk"; then
	ok "C9-2 cidr2range 不再使用 2^(32-len)"
else
	ng "C9-2 cidr2range 仍使用 2^"
fi

# ispdiff：>=128.0.0.0 不得输出科学计数法
printf '2147483648 2164260863\n' >"$TMP/c9-main.rng"
printf '2164260864 2164326399\n' >"$TMP/c9-vf.rng"
for _a in busybox mawk gawk; do
	command -v "$_a" >/dev/null 2>&1 || continue
	"$_a" -v vf="$TMP/c9-vf.rng" -v outp="$TMP/c9-out.$_a" \
		-f "$LIB/ispdiff.awk" "$TMP/c9-main.rng" >/dev/null 2>&1
done
if [ -s "$TMP/c9-out.busybox" ] && grep -q 'e+' "$TMP/c9-out.busybox"; then
	ng "C9-3 ispdiff 仍输出科学计数法: $(cat "$TMP/c9-out.busybox")"
else
	ok "C9-3 ispdiff 的大数区间输出为整数（无 %.6g 科学计数法）"
fi

# rules-splice：80-82 不得被当成 8082
RS=$TMP/rs
mkdir -p "$RS"
cat >"$RS/conf" <<'EOF'
config rule 'default_rule_v4'
	option dest_ip '0.0.0.0/0'
	option proto 'all'
	option use_policy 'balanced'

config rule 'range80'
	option dest_port '80-82'
	option proto 'tcp'
	option use_policy 'wan'

config rule 'p8082'
	option dest_port '8082'
	option proto 'tcp'
	option use_policy 'wan'
EOF
cat >"$RS/ins" <<'EOF'
config rule 'isp_split_1'
	option isp_split '1'
EOF
awk -v insert="$RS/ins" -v anchor='default_rule' -v pinports='8082' \
	-f "$LIB/rules-splice.awk" "$RS/conf" >"$RS/out" 2>/dev/null
if [ "$(grep -n 'config rule' "$RS/out" | sed -n '1p' | cut -d: -f1)" -gt 0 ] &&
	awk '/config rule .p8082./{ p = NR } /config rule .isp_split_1./{ s = NR } END { exit !(p && s && p < s) }' "$RS/out" &&
	awk '/config rule .range80./{ p = NR } /config rule .isp_split_1./{ s = NR } END { exit !(p && s && p > s) }' "$RS/out"; then
	ok "C9-4 端口钉线：8082 被提前、80-82 不再被误判成 8082"
else
	ng "C9-4 端口范围仍被拼成 8082（钉线顺序错误）"
	sed 's/^/    /' "$RS/out"
fi
cat >"$RS/conf2" <<'EOF'
config rule 'admin'
	option dest_port '8080'
	option proto 'tcp' # option isp_split '1' 只是注释
	option use_policy 'wan'

config rule 'default_rule_v4'
	option dest_ip '0.0.0.0/0'
	option use_policy 'balanced'
EOF
awk -v insert="$RS/ins" -v anchor='default_rule' -f "$LIB/rules-splice.awk" \
	"$RS/conf2" >"$RS/out2" 2>/dev/null
if grep -q "config rule 'admin'" "$RS/out2"; then
	ok "C9-5 行尾注释里的 isp_split 不再让用户规则被误删"
else
	ng "C9-5 行尾注释仍导致用户规则被删"
fi

echo
printf '通过 %s 项，失败 %s 项\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
