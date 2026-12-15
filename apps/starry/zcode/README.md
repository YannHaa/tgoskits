# StarryOS ZCode Harness (`apps/starry/zcode`)

在 StarryOS 上适配并验证 [`zai-org/ZCode`](https://github.com/zai-org/ZCode)（`v4.2.0`，commit `82a618d43999f50b22115cfba5d602ec2c6b9e8b`，`@zcode/cli 0.18.4`）。

## 运行前提

- 运行 `zcode`（基于 Node.js `>= 24`）修改进程标题（`process.title` / libuv `uv_setup_args`）时，需要内核用户栈参数区满足从低到高连续布局（参见 [PR #3357](https://github.com/rcore-os/tgoskits/pull/3357)）。
- 宿主机构建依赖：`bash`、`install`、`readelf`、`e2fsprogs`（`debugfs` / `e2fsck` / `resize2fs` / `dumpe2fs`）。
- 首次从源码构建 `zcode.cjs` 需要宿主机具备 `git`、`node`（`>= 24`）与 `pnpm`；若本地已有预构建产物目录（含 `zcode.cjs` 与 `provider/zcode-builtin.json`），可通过 `ZCODE_DIST_DIR=/path/to/dist` 直接注入，产物会缓存于 `target/zcode/assets/`（不进入 Git）。

## 快速验证（`x86_64`）

```bash
cargo xtask starry app qemu -t zcode --arch x86_64
```

当前阶段覆盖 **Level 1 离线启动检查**（`/usr/bin/zcode-offline-smoke.sh`）：
1. 检验 Alpine v3.23 musl Node.js `v24.x` 及内置 `node:sqlite` 可正常使用；
2. 检验 `zcode --version`（`0.18.4`）、`zcode --help` 与 `zcode doctor --json` 离线正常输出；
3. 检验依赖工具 `bash`、`rg`、`curl`、`git` 在客机内正常可用，最终输出 `STARRY_ZCODE_L1_PASSED`。
