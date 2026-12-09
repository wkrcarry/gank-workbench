#!/bin/sh
set -eu
cd -- "$WORKBENCH_DIRECTORY"
if [ "$WORKBENCH_MODE" = claude ]; then
  if /usr/local/bin/claude; then status=0; else status=$?; fi
  printf '\nClaude Code 已结束（%s），已返回本地 Shell。输入 exit 关闭沙盒。\n' "$status"
fi
exec /bin/bash -i
