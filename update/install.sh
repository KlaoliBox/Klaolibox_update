#!/usr/bin/env bash
# ============================================================
# install.sh — 补丁版（数组通用版）：替换 PATCH_FILES 里列出的文件并重新编译
# 本次内容：只替换 src/components/WifiStep.tsx
# 包内容：install.sh + version.txt + WifiStep.tsx（平铺放在包根）
# 调用方式：bash install.sh /home/clawbox/clawbox（由 clawbox-update.sh 交接）
#
# 以后改文件清单只需要动 PATCH_FILES 这一处：
#   单文件：PATCH_FILES=("src/components/WifiStep.tsx")
#   多文件：PATCH_FILES=("src/components/WifiStep.tsx" "src/components/DoneStep.tsx")
#   备份、替换、回滚三个循环会自动跟着数组走，不用改其他任何代码。
# 配套规则：包里的文件按【文件名】平铺（如 WifiStep.tsx），
#           数组里写的是它在项目里的【目标路径】。
# ============================================================
set -euo pipefail

# ==================== 开头：配置区 ====================
PROJECT_DIR="${1:-/home/clawbox/clawbox}"   # $1 = 下载脚本传进来的项目路径
PKG_DIR="$(cd "$(dirname "$0")" && pwd)"    # 自己所在目录 = 解压后的包根
STATE_DIR="/var/lib/clawbox-update"

# ★★★ 文件清单：本次只换 WifiStep.tsx ★★★
PATCH_FILES=("src/components/WifiStep.tsx")

SERVICES=(clawbox-setup.service)   # 前端补丁只需重启 Web 服务，gateway/oled 不动

TS="$(date +%Y%m%d-%H%M%S)"        # 本次更新的时间戳，所有备份文件统一带它

log() { echo "[$(date '+%F %T')] [install] $*"; }

# 状态上报：先写 .tmp 再 mv，原子替换（前端轮询不会读到半截文件）
write_status() {
    local stage="$1" msg="${2:-}"
    printf '{"stage":"%s","msg":"%s","ts":%s}\n' "$stage" "$msg" "$(date +%s)" \
        > "$STATE_DIR/status.json.tmp"
    mv "$STATE_DIR/status.json.tmp" "$STATE_DIR/status.json"
}

# 编译封装成函数：正常流程和回滚各用一次
# 注意：脚本本身是 root 在跑，编译要"降权"成 clawbox ——
# 否则 .next/ 属主变 root，服务读写被拒，还会污染属主环境
build_project() {
    sudo -u clawbox -H bash -lc "cd '$PROJECT_DIR' && npm run build"
}

# ==================== 颈部：守卫 + 备份 ====================
[[ $EUID -eq 0 ]] || { log "需要 root"; exit 1; }

# 守卫：包里文件、板上目标文件，清单里的每一个都要在，缺一个就是废包，直接拒
for f in "${PATCH_FILES[@]}"; do
    [[ -f "$PKG_DIR/$(basename "$f")" ]] || { log "包里缺 $(basename "$f")，废包拒绝执行"; exit 1; }
    [[ -f "$PROJECT_DIR/$f" ]]           || { log "目标文件不存在: $PROJECT_DIR/$f"; exit 1; }
done

# 备份：清单里的每一个文件都备份（上次翻车就是因为替了两个只备了一个）
for f in "${PATCH_FILES[@]}"; do
    cp -a "$PROJECT_DIR/$f" "$PROJECT_DIR/$f.bak.$TS"
    log "已备份: $f → $f.bak.$TS"
done

# 停服务：编译会改写 .next/，避免运行中的服务读到半成品
write_status "stopping" "停止服务"
for s in "${SERVICES[@]}"; do systemctl stop "$s" || true; done

# ==================== 中间：替换 + 编译 ====================
write_status "applying" "替换文件"

# 替换：清单里的每一个文件
# install = 复制 + 设权限 + 设属主一步完成（root 写入的文件必须当场还给 clawbox）
for f in "${PATCH_FILES[@]}"; do
    install -m 644 -o clawbox -g clawbox "$PKG_DIR/$(basename "$f")" "$PROJECT_DIR/$f"
    log "已替换: $f"
done

write_status "building" "编译中"
if ! build_project; then
    # ---- 编译失败：全部还原 + 重编译旧版本 + 起服务 + 报错退出 ----
    log "编译失败，还原全部旧文件"
    for f in "${PATCH_FILES[@]}"; do
        install -m 644 -o clawbox -g clawbox "$PROJECT_DIR/$f.bak.$TS" "$PROJECT_DIR/$f"
        log "已还原: $f"
    done
    build_project || true    # 旧版本大概率能编译过；再失败也不嵌套回滚，留给人工
    for s in "${SERVICES[@]}"; do systemctl start "$s" || true; done
    write_status "failed" "编译失败已回滚"
    exit 1
fi

# ==================== 尾部：版本号 + 重启 + 验收 ====================
# 写本地版本号（下载脚本下次比对的基准；只有走完全程才写，失败不会写）
install -m 644 -o clawbox -g clawbox "$PKG_DIR/version.txt" "$PROJECT_DIR/.update-version"

write_status "restarting" "重启服务"
for s in "${SERVICES[@]}"; do systemctl start "$s"; done

# 健康检查：接口活了才算成功（最多 60 秒 = 12 次 × 5 秒）
for i in $(seq 1 12); do
    curl -fsS --max-time 3 http://127.0.0.1/setup-api/system/info >/dev/null 2>&1 && break
    sleep 5
    [[ $i -eq 12 ]] && { write_status "failed" "服务启动失败"; log "健康检查失败"; exit 1; }
done

write_status "done" "更新完成"
log "补丁完成：${PATCH_FILES[*]} 已更新并重新编译"
exit 0        # 退出码被下载脚本 RET=$? 接住，透传给 systemd