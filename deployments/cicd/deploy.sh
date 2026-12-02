#!/usr/bin/env bash
# OpenIM 单机部署脚本（由 GitHub Actions 通过 SSH 调用，也可手动执行）
#
# 用法:
#   ./deploy.sh <openim|chat> <镜像地址:tag>
#   ./deploy.sh rollback <openim|chat>
#
# 行为:
#   1. 把目标镜像写入 .env
#   2. 拉镜像 -> 重建容器
#   3. 轮询端口，60 秒内不就绪则自动回滚到上一个镜像
set -euo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$DIR"

ACTION="${1:-}"
if [ "$ACTION" = "rollback" ]; then
  SERVICE="${2:?用法: deploy.sh rollback <openim|chat>}"
  TARGET_IMAGE=""
else
  SERVICE="${1:?用法: deploy.sh <openim|chat> <镜像地址:tag>}"
  TARGET_IMAGE="${2:?缺少镜像地址}"
fi

case "$SERVICE" in
  openim) VAR=OPENIM_IMAGE; COMPOSE=openim-compose.yml; PORT=10002; CONTAINER=openim-server ;;
  chat)   VAR=CHAT_IMAGE;   COMPOSE=chat-compose.yml;   PORT=10008; CONTAINER=openim-chat ;;
  *) echo "未知服务: $SERVICE（只支持 openim / chat）" >&2; exit 1 ;;
esac

touch .env
CURRENT_IMAGE=$(grep -E "^${VAR}=" .env | tail -1 | cut -d= -f2- || true)
PREV_IMAGE=$(grep -E "^${VAR}_PREV=" .env | tail -1 | cut -d= -f2- || true)

if [ "$ACTION" = "rollback" ]; then
  [ -n "$PREV_IMAGE" ] || { echo "没有可回滚的镜像记录（${VAR}_PREV 为空）" >&2; exit 1; }
  TARGET_IMAGE="$PREV_IMAGE"
  echo "==> 回滚 $SERVICE: $CURRENT_IMAGE -> $TARGET_IMAGE"
fi

# 裸进程占用端口时拒绝部署，避免 10001/10002 冲突
if [ "$SERVICE" = "openim" ] && pgrep -f "_output/bin/.*openim-" >/dev/null 2>&1; then
  echo "!! 检测到 OpenIM 裸进程仍在运行，容器会与 10001/10002 端口冲突。" >&2
  echo "!! 首次迁移请先执行: /opt/open-im-server/stop-all.sh" >&2
  exit 1
fi

echo "==> 当前镜像: ${CURRENT_IMAGE:-无}"
echo "==> 目标镜像: $TARGET_IMAGE"

# 记录回滚点
if [ -n "$CURRENT_IMAGE" ] && [ "$CURRENT_IMAGE" != "$TARGET_IMAGE" ]; then
  sed -i "/^${VAR}_PREV=/d" .env
  echo "${VAR}_PREV=$CURRENT_IMAGE" >> .env
fi
sed -i "/^${VAR}=/d" .env
echo "${VAR}=$TARGET_IMAGE" >> .env

# ACR 私有仓库需要登录；凭据放在 acr.env，避免出现在命令行历史里
if [ -f "$DIR/acr.env" ]; then
  set -a
  # shellcheck disable=SC1091
  . "$DIR/acr.env"
  set +a
  if [ -n "${ACR_REGISTRY:-}" ] && [ -n "${ACR_USERNAME:-}" ] && [ -n "${ACR_PASSWORD:-}" ]; then
    echo "$ACR_PASSWORD" | docker login "$ACR_REGISTRY" -u "$ACR_USERNAME" --password-stdin >/dev/null
    echo "==> 已登录 $ACR_REGISTRY"
  fi
fi

echo "==> 拉取镜像"
docker compose -f "$COMPOSE" pull

echo "==> 重建容器"
docker compose -f "$COMPOSE" up -d --remove-orphans

echo "==> 等待端口 $PORT 就绪"
for _ in $(seq 1 30); do
  if (echo > "/dev/tcp/127.0.0.1/$PORT") >/dev/null 2>&1; then
    echo "==> 部署成功"
    docker ps --filter "name=$CONTAINER" --format '{{.Names}}  {{.Status}}  {{.Image}}'
    docker image prune -f >/dev/null 2>&1 || true
    exit 0
  fi
  sleep 2
done

echo "!! 60 秒内端口 $PORT 未就绪，判定失败" >&2
docker logs --tail 60 "$CONTAINER" >&2 || true

if [ -n "$CURRENT_IMAGE" ] && [ "$CURRENT_IMAGE" != "$TARGET_IMAGE" ]; then
  echo "!! 自动回滚到 $CURRENT_IMAGE" >&2
  sed -i "/^${VAR}=/d" .env
  echo "${VAR}=$CURRENT_IMAGE" >> .env
  docker compose -f "$COMPOSE" up -d --remove-orphans || true
fi
exit 1
