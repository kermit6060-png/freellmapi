#!/usr/bin/env bash
# xuanshu-sync.sh — sync-upstream-build 工作流的 shell 步骤（2026-12-26 第 2 步）
#
# 为什么抽成脚本：工作流里的逻辑能在本地用假仓库 + mock docker 逐步跑（见 review 包
# selftest.sh），joe 审的就是 Actions 实际执行的那份代码。放在 .github/ 下：工作流同步时
# 会连同 patches/ 一起从 fork 旧 main 恢复（git checkout "$FORK_MAIN" -- patches .github），
# 不进 fork 主干源码。
#
# 子命令（都在仓库根目录执行）：
#   upstream-tag          取上游最新 release tag（UPSTREAM_API 可覆盖，GITHUB_TOKEN 有则带上防限流）
#   pset                  补丁集指纹：patches/*.patch（只顶层，不含 retired/）按文件名排序，
#                         对「文件名 + 内容 sha256」整体取 sha256 前 12 位。
#                         任一补丁增、删、改、改名（改名=改应用顺序）→ 指纹变 → 重建。
#   check <ref>           查 ghcr 上镜像标签是否存在：存在 already=true；明确「不存在」 already=false；
#                         其它错误（鉴权、网络）直接失败（红灯可见，不当成「没建过」也不当成「建过」）。
#   sync <tag>            把工作区切到上游 <tag>，恢复 fork 自己的 patches/ 与 .github/（只在 runner 本地，不推送）
#   apply                 按文件名顺序逐个 git apply --check + git apply 全部补丁；任何一个失败即失败；
#                         0 个补丁也失败（绝不发没打补丁的镜像）。
#   verify                通用校验：每个补丁的同名 .verify（每行一个固定字符串，# 开头为注释）必须
#                         在该补丁改动的文件里找得到；补丁新增的 'SELF-FORK CHANGE' 标记总数必须
#                         全部在源码里；既无 .verify 又无标记的补丁判失败（无法证明它还在）。
#   commit <tag> <pset>   把「上游 tag + 全部补丁」提交成 runner 本地提交（不推送），输出其 sha，
#                         作为镜像 label 里的 revision——标签与 label 都指向打过补丁的代码。
#   push <local-img> <tag> <pset>
#                         推送顺序：先浮动标签 <tag>-xuan-shu、latest-xuan-shu，最后推不可变标签
#                         <tag>-xuan-shu-<pset>。不可变标签是「已建过」的唯一标记，最后才写：
#                         中途任何一步失败 → 非零退出（run 红），且不可变标签不存在 → 次日重建重推。
#   repoint <tag> <pset>  已建过时：确保浮动标签指向不可变标签的同一 digest（补丁集回退到旧指纹时，
#                         latest-xuan-shu 要跟着回去）。不一致就用 imagetools create 重指，失败即红。
#
# 环境：IMAGE（ghcr.io/<owner 小写>/freellmapi，必填于 check/push/repoint），GITHUB_OUTPUT（可选）。

set -euo pipefail

PATCH_DIR="${PATCH_DIR:-patches}"
MARKER="${MARKER:-SELF-FORK CHANGE}"
UPSTREAM_API="${UPSTREAM_API:-https://api.github.com/repos/tashfeenahmed/freellmapi/releases/latest}"
UPSTREAM_URL="${UPSTREAM_URL:-https://github.com/tashfeenahmed/freellmapi.git}"

out() {  # out key value  → GITHUB_OUTPUT（有则写）+ stdout
  echo "$1=$2"
  if [ -n "${GITHUB_OUTPUT:-}" ]; then echo "$1=$2" >> "$GITHUB_OUTPUT"; fi
}
die() { echo "::error::$*" >&2; exit 1; }

list_patches() {  # 只取顶层 *.patch，按 C 语言字节序排序；retired/ 等子目录不参与
  local f
  while IFS= read -r f; do printf '%s\n' "$f"; done < <(
    find "$PATCH_DIR" -maxdepth 1 -type f -name '*.patch' -print | LC_ALL=C sort)
}

need_image() { [ -n "${IMAGE:-}" ] || die "IMAGE 未设置（应为 ghcr.io/<owner>/freellmapi）"; }

cmd_upstream_tag() {
  local json tag
  local auth=()
  if [ -n "${GITHUB_TOKEN:-}" ]; then auth=(-H "Authorization: Bearer ${GITHUB_TOKEN}"); fi
  json="$(curl -fsSL --retry 3 --max-time 30 "${auth[@]}" "$UPSTREAM_API")" || die "取上游 release 失败：$UPSTREAM_API"
  tag="$(printf '%s' "$json" | python3 -c 'import sys,json;print(json.load(sys.stdin).get("tag_name",""))')" || die "上游 release JSON 解析失败"
  [[ "$tag" =~ ^[A-Za-z0-9._-]+$ ]] || die "上游 tag 不合法或为空：'$tag'"
  out tag "$tag"
}

cmd_pset() {
  local files f n=0
  files="$(list_patches)"
  [ -n "$files" ] || die "$PATCH_DIR/ 下没有任何 *.patch：拒绝构建（不能发没打补丁的镜像）"
  local manifest=""
  while IFS= read -r f; do
    n=$((n+1))
    manifest+="$(basename "$f") $(sha256sum < "$f" | cut -d' ' -f1)"$'\n'
    echo "  patch[$n] $(basename "$f")" >&2
  done <<< "$files"
  out pset "$(printf '%s' "$manifest" | sha256sum | cut -c1-12)"
  out count "$n"
}

cmd_check() {
  need_image
  local ref="${1:?check <ref>}" err rc
  set +e
  err="$(docker buildx imagetools inspect "$ref" 2>&1 >/dev/null)"; rc=$?
  set -e
  if [ "$rc" -eq 0 ]; then
    echo "已存在 $ref → 跳过构建" >&2
    out already true
  elif grep -qiE 'not found|manifest unknown|MANIFEST_UNKNOWN|no such manifest|404' <<< "$err"; then
    echo "不存在 $ref → 需要构建" >&2
    out already false
  else
    printf '%s\n' "$err" >&2
    die "查询镜像标签失败（不是「不存在」，可能是鉴权/网络）：$ref"
  fi
}

cmd_sync() {
  local tag="${1:?sync <tag>}" fork_main
  fork_main="$(git rev-parse HEAD)"
  git remote get-url upstream >/dev/null 2>&1 || git remote add upstream "$UPSTREAM_URL"
  git fetch --no-tags upstream "+refs/tags/$tag:refs/tags/$tag"
  git checkout -q -B main "refs/tags/$tag"
  # 恢复 fork 自己的文件（补丁 + 工作流 + 本脚本）；只在 runner 本地，不推送 fork 主干
  git checkout "$fork_main" -- "$PATCH_DIR" .github
  git status --short
}

cmd_apply() {
  local files f n=0
  files="$(list_patches)"
  [ -n "$files" ] || die "$PATCH_DIR/ 下没有任何 *.patch：拒绝构建"
  while IFS= read -r f; do
    n=$((n+1))
    echo "== [$n] $f"
    git apply --check "$f" || die "补丁打不上：$f（上游改了相关代码，或与前面的补丁冲突）"
    git apply "$f"
  done <<< "$files"
  git diff --stat
  echo "已按序应用 $n 个补丁。"
}

touched_files() {  # 补丁改动/新增的文件（+++ b/<path>），去重
  sed -n 's#^+++ b/\(.*\)$#\1#p' "$1" | sed 's/[[:space:]]*$//' | LC_ALL=C sort -u
}

cmd_verify() {
  local files f v needle t want=0 have=0 pw tf
  local -a all_touched=()
  files="$(list_patches)"
  [ -n "$files" ] || die "没有补丁可校验"
  while IFS= read -r f; do
    mapfile -t tf < <(touched_files "$f")
    [ "${#tf[@]}" -gt 0 ] || die "$f 里找不到 '+++ b/<文件>'，不是有效补丁"
    for t in "${tf[@]}"; do [ -f "$t" ] || die "$f 改动的文件 $t 在补丁后不存在"; done
    all_touched+=("${tf[@]}")
    pw="$(grep -c -- "^+.*$MARKER" "$f" || true)"
    want=$((want + pw))
    v="${f%.patch}.verify"
    if [ -f "$v" ]; then
      while IFS= read -r needle || [ -n "$needle" ]; do
        needle="${needle%$'\r'}"
        case "$needle" in ''|'#'*) continue ;; esac
        grep -qF -- "$needle" "${tf[@]}" || die "校验失败 $f：补丁后源码里找不到固定字符串：$needle"
        echo "  ok [$(basename "$f")] $needle"
      done < "$v"
    elif [ "$pw" -eq 0 ]; then
      die "$f 既没有 $(basename "$v") 也没有新增 '$MARKER' 标记：无法证明它在镜像里，拒绝构建"
    fi
  done <<< "$files"
  mapfile -t all_touched < <(printf '%s\n' "${all_touched[@]}" | LC_ALL=C sort -u)
  have="$(cat "${all_touched[@]}" | grep -c -- "$MARKER" || true)"
  echo "'$MARKER' 标记：补丁新增 $want 个，源码里现有 $have 个"
  [ "$have" -ge "$want" ] || die "标记数不足（$have < $want）：有补丁内容没进源码"
}

cmd_commit() {
  local tag="${1:?commit <tag> <pset>}" pset="${2:?}"
  git add -A
  git -c user.name="xuan-shu-ci" -c user.email="xuan-shu-ci@users.noreply.github.com" \
    commit -q --allow-empty -m "xuan-shu build: upstream $tag + patch-set $pset (runner-local, not pushed)"
  out revision "$(git rev-parse HEAD)"
}

digest_of() {  # 打印远端标签的 manifest digest；不存在/失败返回非零
  docker buildx imagetools inspect "$1" --format '{{json .Manifest}}' \
    | python3 -c 'import sys,json;print(json.load(sys.stdin)["digest"])'
}

cmd_push() {
  need_image
  local local_img="${1:?push <local-img> <tag> <pset>}" tag="${2:?}" pset="${3:?}" t imm d1 d2
  imm="$IMAGE:$tag-xuan-shu-$pset"
  # 浮动标签在前，不可变标签（= 已建过标记）最后
  for t in "$IMAGE:$tag-xuan-shu" "$IMAGE:latest-xuan-shu" "$imm"; do
    docker tag "$local_img" "$t"
    docker push "$t" || die "推送失败：$t（不可变标签未写入 → 下次运行会重建重推）"
    echo "pushed $t"
  done
  d1="$(digest_of "$imm")" || die "推送后查不到不可变标签：$imm"
  d2="$(digest_of "$IMAGE:latest-xuan-shu")" || die "推送后查不到 latest-xuan-shu"
  [ "$d1" = "$d2" ] || die "latest-xuan-shu($d2) 与不可变标签($d1) digest 不一致"
  out digest "$d1"
  echo "OK：$imm = $d1"
}

cmd_repoint() {
  need_image
  local tag="${1:?repoint <tag> <pset>}" pset="${2:?}" imm want t cur
  imm="$IMAGE:$tag-xuan-shu-$pset"
  want="$(digest_of "$imm")" || die "查不到不可变标签：$imm"
  local -a fix=()
  for t in "$IMAGE:$tag-xuan-shu" "$IMAGE:latest-xuan-shu"; do
    cur="$(digest_of "$t" 2>/dev/null || echo none)"
    if [ "$cur" != "$want" ]; then fix+=(-t "$t"); echo "需重指 $t（$cur → $want）"; fi
  done
  if [ "${#fix[@]}" -eq 0 ]; then echo "浮动标签已指向 $imm（$want），无事可做"; return 0; fi
  docker buildx imagetools create "${fix[@]}" "$imm" || die "重指浮动标签失败"
  echo "已重指浮动标签 → $want"
}

main() {
  local sub="${1:-}"; shift || true
  case "$sub" in
    upstream-tag) cmd_upstream_tag "$@" ;;
    pset)         cmd_pset "$@" ;;
    check)        cmd_check "$@" ;;
    sync)         cmd_sync "$@" ;;
    apply)        cmd_apply "$@" ;;
    verify)       cmd_verify "$@" ;;
    commit)       cmd_commit "$@" ;;
    push)         cmd_push "$@" ;;
    repoint)      cmd_repoint "$@" ;;
    *) die "用法：$0 {upstream-tag|pset|check <ref>|sync <tag>|apply|verify|commit <tag> <pset>|push <img> <tag> <pset>|repoint <tag> <pset>}" ;;
  esac
}
main "$@"
