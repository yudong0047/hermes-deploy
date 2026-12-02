#!/usr/bin/env bash
# ============================================================
# DSH Web 登录循环修复（远端执行，需 root/sudo）
# 根因: nginx auth_basic 层凭据校验永远失败 -> 浏览器反复弹账号密码框
# 动作: 备份 -> 诊断 -> 重写 htpasswd(apr1) -> 补 DSH --trusted-host -> reload -> 验证
# ============================================================
set -u
TS=$(date +%Y%m%d-%H%M%S)
REPORT=/tmp/dsh_login_fix_report_${TS}.txt
exec > >(tee -a "$REPORT") 2>&1

say(){ echo; echo "======== $* ========"; }

say "0) 环境"
echo "时间: $(date -Is)"
echo "主机: $(hostname)  用户: $(whoami)"
echo "nginx: $(nginx -v 2>&1 | head -1)"

# ---------- 1. 备份 ----------
say "1) 备份 /etc/nginx"
BK="/etc/nginx.bak-dshlogin-${TS}"
cp -a /etc/nginx "$BK" && echo "已备份到: $BK"
echo "回滚方法: rm -rf /etc/nginx && cp -a $BK /etc/nginx && systemctl reload nginx"

# ---------- 2. 诊断：列出所有认证相关配置 ----------
say "2) nginx 认证相关配置"
grep -rn "auth_basic\|auth_basic_user_file\|3080\|3090\|proxy_pass\|proxy_set_header[[:space:]]\+Host\|satisfy\|realm" \
  /etc/nginx/sites-enabled/ /etc/nginx/conf.d/ /etc/nginx/nginx.conf 2>/dev/null | head -80

say "2b) 站点文件清单"
ls -la /etc/nginx/sites-enabled/ 2>/dev/null

# ---------- 3. 收集 htpasswd 文件 ----------
say "3) 定位 htpasswd 凭据文件"
# 搜索范围覆盖所有 nginx 配置目录（sites-enabled/conf.d/snippets/主配置）
NG_SEARCH="/etc/nginx"
HTFILES_RAW="$(grep -rh 'auth_basic_user_file' $NG_SEARCH 2>/dev/null \
  | sed 's/.*auth_basic_user_file[[:space:]]*//; s/;.*$//' \
  | tr -d '"'"'"'' | tr -s ' ' | sort -u)"
if [ -z "$HTFILES_RAW" ]; then
  echo "!! 未找到 auth_basic_user_file —— 可能用的是 ngx_http_auth_request / auth_request 子请求"
  echo "   第 8 节会给出该路径的排查输出"
  HTFILES=""
else
  HTFILES="$HTFILES_RAW"
  for f in $HTFILES; do
    echo "候选文件: $f  存在=$([ -f "$f" ] && echo yes || echo NO)  可读=$([ -r "$f" ] && echo yes || echo NO)"
  done
fi

# ---------- 4. 哈希算法诊断 ----------
say "4) 哈希算法诊断（关键：nginx 只支持 \$1\$(apr1) / \$2y\$(bcrypt,需libxcrypt) / \$5\$,\$6\$(sha-crypt) / {SHA} / 明文）"
for f in $HTFILES; do
  [ -f "$f" ] || continue
  echo "--- $f  (行数=$(wc -l < "$f"), 权限=$(stat -c '%a %U:%G' "$f"))"
  while IFS= read -r line; do
    [ -z "$line" ] && continue
    u="${line%%:*}"; h="${line#*:}"
    case "$h" in
      '$apr1$'*)  alg="apr1 (nginx OK)" ;;
      '$1$'*)     alg="md5-crypt (nginx OK)" ;;
      '$2y$'*|'$2a$'*|'$2b$'*) alg="bcrypt (nginx 需 libxcrypt bcrypt 支持)" ;;
      '$5$'*)     alg="sha256-crypt (nginx OK)" ;;
      '$6$'*)     alg="sha512-crypt (nginx OK)" ;;
      '$argon2'*) alg="argon2 (** nginx 不支持 -> 永远 401 **)" ;;
      '{SHA}'*)   alg="SHA1 (nginx OK)" ;;
      '')         alg="空密码(明文空)" ;;
      *'$'*)      alg="含\$的未知格式 (** 可能是转义被吃掉 **)" ;;
      *)          alg="疑似明文" ;;
    esac
    echo "    用户=[$u] 算法=[$alg] 哈希前12=[${h:0:12}]"
    echo "      完整行: $line"
  done < "$f"
  # CRLF / 行尾损坏检查
  if grep -qU $'\r' "$f" 2>/dev/null; then echo "    !! 文件含 CRLF 行尾，可能导致校验失败"; fi
  if [ ! -r "$f" ]; then echo "    !! nginx 运行用户可能读不到此文件"; fi
done

# ---------- 5. 重写目标用户密码（apr1，nginx 通用支持） ----------
say "5) 重写 htpasswd 凭据"
NEWPW="$(head -c 12 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 14)"
NEWHASH="$(openssl passwd -apr1 "$NEWPW")"
echo "新生成密码明文: $NEWPW"
echo "新 apr1 哈希  : $NEWHASH"
TARGET_USER=""
for f in $HTFILES; do
  [ -f "$f" ] || continue
  u="$(cut -d: -f1 "$f" | grep -v '^#' | head -1)"
  if [ -z "$u" ]; then u="dsh"; fi
  TARGET_USER="$u"
  echo "目标文件: $f  目标用户: $u"
  cp -a "$f" "${f}.bak-dshlogin-${TS}"
  # 替换该用户行；保留其它用户
  TMPF="$(mktemp)"
  awk -v u="$u" -v h="$NEWHASH" '
    BEGIN{done=0}
    /^#/ {print; next}
    {
      cur=$0; sub(/:.*/,"",cur)
      if(cur==u && done==0){ print u ":" h; done=1 } else { print }
    }
    END{ if(done==0) print u ":" h }
  ' "$f" > "$TMPF"
  cat "$TMPF" > "$f"     # 保持 inode/权限
  rm -f "$TMPF"
  chmod 644 "$f" 2>/dev/null
  chown root:root "$f" 2>/dev/null
  echo "已写入 -> $(cut -d: -f1,2 "$f" | head -5)"
done
if [ -z "$TARGET_USER" ]; then
  echo "!! 无 htpasswd 可改 —— 若是 auth_request 模式，见第 8 节诊断输出"
fi

# ---------- 6. DSH --trusted-host ----------
say "6) 检查 DSH 启动参数（--trusted-host 缺失会导致登录后每个 API 403 -> 表现为反复要认证）"
DSH_PROC="$(ps -eo pid,args --no-headers 2>/dev/null | grep -E '(^|[/ ])(dsh|deepseek-harness)( |$)|node .*/dsh|dsh web|harness web' | grep -v 'grep -E' | head -5)"
echo "进程:"; echo "$DSH_PROC"
DSH_UNIT="$(systemctl list-units --all --no-pager --no-legend 2>/dev/null | grep -Ei '(^|\.)(dsh|harness)' | awk '{print $1}' | head -3)"
if [ -z "$DSH_UNIT" ]; then
  DSH_UNIT="$(systemctl list-unit-files --no-pager --no-legend 2>/dev/null | grep -Ei '(^|\.)(dsh|harness)' | awk '{print $1}' | head -3)"
fi
echo "候选 systemd 单元: ${DSH_UNIT:-无}"
AUTHORITIES="124.221.18.54 124.221.18.54:3080 yudong0047.top yudong0047.top:3080 www.yudong0047.top localhost:3090"
for unit in $DSH_UNIT; do
  UF="/etc/systemd/system/${unit}.service"
  [ -f "$UF" ] || UF="/lib/systemd/system/${unit}.service"
  [ -f "$UF" ] || continue
  echo "--- 单元文件: $UF"
  grep -n "ExecStart\|Environment" "$UF" | head -10
  if grep -q "dsh\|harness" "$UF" && ! grep -q -- "--trusted-host" "$UF"; then
    echo "    >> 缺 --trusted-host，准备补入"
    cp -a "$UF" "${UF}.bak-dshlogin-${TS}"
    # 在 ExecStart 行末追加
    python3 - "$UF" "$AUTHORITIES" <<'PY'
import sys,re
uf,auth=sys.argv[1],sys.argv[2].split()
lines=open(uf,encoding='utf-8').read().splitlines(True)
out=[]
for ln in lines:
    if ln.lstrip().startswith('ExecStart=') and '--trusted-host' not in ln:
        add=''
        for a in auth:
            add+=f" --trusted-host {a}"
        ln=ln.rstrip('\n')+add+'\n'
    out.append(ln)
open(uf,'w',encoding='utf-8').write(''.join(out))
print("    已追加 --trusted-host:", len(auth), "个")
PY
    systemctl daemon-reload && echo "    daemon-reload OK"
    systemctl restart "$unit" && echo "    restart $unit OK" || echo "    restart $unit 失败（可稍后手动处理）"
    sleep 3
  else
    echo "    >> 无需处理（已含 --trusted-host 或非 DSH 单元）"
  fi
done

# ---------- 7. nginx 校验 + reload ----------
say "7) nginx -t && reload"
if nginx -t 2>&1 | tail -5 | grep -q "test is successful"; then
  echo "nginx -t 通过"
  systemctl reload nginx && echo "reload OK" || systemctl restart nginx && echo "restart OK"
else
  echo "!! nginx -t 失败 —— 立即回滚"
  rm -rf /etc/nginx && cp -a "$BK" /etc/nginx && systemctl reload nginx && echo "已回滚到备份"
fi

# ---------- 7b. 重启 DSH（让新凭据/新 trusted-host 立即生效）----------
say "7b) 重启 DSH 服务（若有 systemd 单元）"
DSH_UNIT2=""
for u in $(systemctl list-units --all --no-pager --no-legend 2>/dev/null | grep -Ei '(^|\.)(dsh|harness)' | awk '{print $1}'); do
  DSH_UNIT2="$u"; break
done
if [ -z "$DSH_UNIT2" ]; then
  # 从进程反查
  PID="$(pgrep -f 'dsh.*web|harness.*web' 2>/dev/null | head -1)"
  if [ -n "$PID" ]; then
    echo "发现 DSH 进程 pid=$PID，重启它"
    kill "$PID" 2>/dev/null
    sleep 3
    if ! pgrep -f 'dsh.*web|harness.*web' >/dev/null 2>&1; then
      echo "进程已退出；若由 supervisor 管理会自动拉起，否则需要手动重启"
      NEWCMD="$(tr '\0' ' ' < /proc/$PID/cmdline 2>/dev/null)"
      echo "原启动命令: $NEWCMD"
      echo "请用该命令重启，例如: cd <工作目录> && $NEWCMD"
    else
      echo "进程仍在运行（可能由 supervisor 拉起）"
    fi
  else
    echo "未发现 DSH 进程/单元 —— 若 DSH 由 Docker 托管，请手工: docker restart <容器>"
  fi
else
  echo "重启单元: $DSH_UNIT2"
  systemctl restart "$DSH_UNIT2" && echo "restart OK" || echo "restart 失败"
  sleep 3
  systemctl is-active "$DSH_UNIT2" && echo "服务已 active" || echo "服务未 active（请查看 journalctl -u $DSH_UNIT2）"
fi

# ---------- 8. auth_request 模式排查（如适用） ----------
say "8) auth_request / 子请求鉴权排查"
grep -rn "auth_request\|auth_request_set\|proxy_set_header[[:space:]]\+X-Original-URI\|satisfy" /etc/nginx/ 2>/dev/null | head -20 || echo "(无)"

# ---------- 9. 取 DSH 启动 token ----------
say "9) 提取 DSH 访问令牌（登录 token 形式，非账号密码）"
for unit in $DSH_UNIT; do
  journalctl -u "$unit" --no-pager -n 400 2>/dev/null | grep -oE 'token=[A-Za-z0-9._~%-]{8,}' | tail -3
done
journalctl --no-pager -n 2000 2>/dev/null | grep -oE 'DSH_WEB_URL=[^ ]*' | tail -2
grep -rhoE 'DSH_WEB_URL=[^ ]*' /etc/systemd/system/ /etc/default/ /home/ubuntu/.bashrc /home/ubuntu/.profile 2>/dev/null | tail -2

# ---------- 10. 验证 ----------
say "10) 验证"
echo "- 3080 无凭据:"
curl -sk -o /dev/null -w "  http_code=%{http_code}\n" --max-time 8 https://127.0.0.1:3080/ -H "Host: 124.221.18.54:3080"
echo "- 3080 带新凭据:"
curl -sk -o /dev/null -w "  http_code=%{http_code}\n" --max-time 8 -u "${TARGET_USER}:${NEWPW}" https://127.0.0.1:3080/ -H "Host: 124.221.18.54:3080"
echo "- 443 /health:"
curl -sk -o /dev/null -w "  http_code=%{http_code}\n" --max-time 8 https://127.0.0.1/health
echo "- 监听端口:"
ss -tlnp 2>/dev/null | grep -E ':(3080|3090|443|80)\b' | head -10

say "完成"
cat <<EOF

================= 修复结果摘要 =================
登录账号: ${TARGET_USER:-见上文}
登录密码: ${NEWPW}
（这是刚重置的新密码，请用这个登录）

访问地址（DSH Web）:
  https://124.221.18.54:3080/
  https://yudong0047.top/hermes/   (443 侧另有独立 Basic Auth)

若登录后仍反复要求认证/白屏：
  1) 清浏览器缓存与 Cookie（DSH 用 dsh-auth-* Cookie，堆积超 16KB 会触发 431）
  2) 换用无痕窗口访问
  3) 优先用带 token 的直连地址（见第 9 节），DSH 本身不需要账号密码

回滚:
  rm -rf /etc/nginx && cp -a ${BK} /etc/nginx && systemctl reload nginx
==================================================
EOF
echo "报告文件: $REPORT"
